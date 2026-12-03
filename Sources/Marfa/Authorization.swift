import AuthenticationServices
import Foundation
import Synchronization

/// Signs an app in to one Marfa server, with the owner's approval, and keeps the sign-in in the keychain.
///
/// Sign in with a browser through ``signIn(presentingFrom:prefersEphemeralWebBrowserSession:)`` or
/// ``signIn(using:)``, or without one through ``startDeviceSignIn()``. Then open a copy with
/// ``Server/init(url:credential:)``, which renews the access token with the kept refresh token whenever the server
/// refuses it.
///
/// The first sign-in registers the app as a native client and keeps the registration with the tokens. ``signOut()``
/// or a renewal that ends the sign-in deletes the tokens but keeps the client, under the account `<origin> client`.
/// A later sign-in to the same server reuses it when it uses the same grant and, for a browser sign-in, the same
/// redirect, which keeps the client's ID and what the app made under it, such as its keys, webhooks and
/// `app.<vendor>` namespace. A server reset, restored or replaced at the same address no longer holds the kept
/// client, and the sign-in registers a new one. Any other answer to the check registers nothing and is thrown.
///
/// What a reused client can be approved for depends on the server. A current server offers any scope it grants, such
/// as a type the owner made after the app registered. An older server approves only the scopes the client registered
/// and those it offers every client, so it leaves such a type out of a browser sign-in's approval and refuses it for
/// a device sign-in as `invalid_scope`. Every server leaves out another app's `app.<vendor>` namespace that the client
/// did not register. ``Credential/scopesLeftOut`` lists what an approval left out.
///
/// Signing in again replaces the sign-in kept for the server. On the kept client the new sign-in shares the replaced
/// one's grant, so only the replaced access token is revoked. On a new client the replaced grant is ended, as
/// ``signOut()`` does, and ``Credential/replacedGrantStands`` says when the server did not confirm that. If another
/// client's sign-in replaces the kept one while a sign-in on its client is under way, this one keeps nothing and
/// throws ``SignInError/keptSignInChanged``. If the kept sign-in is gone by then, this one is kept and revokes
/// nothing.
///
/// A refresh token can be spent once, so renewals of one sign-in run one at a time: across every copy and
/// ``Folders`` in the process, and across processes that share the keychain, such as an app and its extensions using
/// one ``Keychain/init(accessGroup:)``. A renewal that finds the token already renewed uses the new one without
/// asking the server.
///
/// A renewal whose new tokens the keychain cannot keep ends the sign-in, so calls throw
/// ``MarfaError/signedOut(origin:message:)``, but the app's grant, and everything made under it, stands at the
/// server. A later sign-in reuses the client where the keychain could keep it. Otherwise it registers a new client,
/// which does not reach what the app made under the old one; the owner can remove the old grant.
public struct Authorization: Sendable {
    /// How the app introduces itself to the server.
    public struct Client: Sendable, Hashable {
        /// The name the approval page shows the owner.
        ///
        /// The server keeps the name a client registered with, so a new name shows only on a new client.
        public var name: String
        /// Where the browser returns the approval, or `nil` for an app that signs in only through the device grant.
        ///
        /// A private-use URI whose scheme is a reverse domain name the app controls, with a path and no host, such as
        /// `com.example.notes:/signed-in`. The app claims the scheme in its `CFBundleURLTypes`.
        public var redirect: URL?
        /// The scopes the app asks for, such as `core.note:read` and `core.note:write`. `offline_access` is added, so
        /// the server issues a refresh token.
        public var scopes: [String]

        /// - Parameter permissions: The instance permissions the app asks for, added to `scopes`. The owner may approve
        ///   fewer: ask the ``Credential`` with ``Credential/grants(_:)``.
        public init(
            name: String, redirect: URL? = nil, scopes: [String], permissions: [InstancePermission] = []
        ) {
            self.name = name
            self.redirect = redirect
            self.scopes = scopes + permissions.map(\.rawValue)
        }

        var scope: String {
            var asked: [String] = []
            for scope in scopes + ["offline_access"] where !asked.contains(scope) { asked.append(scope) }
            return asked.joined(separator: " ")
        }
    }

    /// The server's origin.
    public let server: URL
    public let client: Client
    let place: SignInPlace
    let transport: SignInTransport

    /// Signs in to the server at `server`, keeping the sign-in in `keychain` under `service`, with the server's
    /// origin as the account.
    ///
    /// Choose a `service` of the app's own, such as its bundle identifier, so no other app's items share it.
    /// Throws ``SignInError/notAServer`` when `server` is not an `http` or `https` address with a host, or holds a
    /// user or a password.
    public init(server: URL, client: Client, keychain: Keychain = .system, service: String) throws(SignInError) {
        try self.init(server: server, client: client, keychain: keychain, service: service, transport: .standard)
    }

    init(server: URL, client: Client, place: SignInPlace, transport: SignInTransport) {
        self.server = server
        self.client = client
        self.place = place
        self.transport = transport
    }

    init(server: URL, client: Client, keychain: Keychain, service: String, transport: SignInTransport)
        throws(SignInError)
    {
        guard server.user() == nil, server.password() == nil, let origin = origin(of: server),
            let url = URL(string: origin)
        else { throw .notAServer }
        self.server = url
        self.client = client
        place = SignInPlace(keychain: keychain, service: service, account: origin)
        self.transport = transport
    }

    /// The sign-in kept for the server, or `nil` when the app has not signed in, signed out, or the sign-in ended.
    public func credential() throws -> Credential? {
        try place.read().map { Credential(place: place, kept: $0, transport: transport) }
    }

    /// Signs in through the system's web authentication session, which shows the server's pages over `anchor`.
    ///
    /// Once the sign-in is kept, it revokes the replaced sign-in's access token, or, on a new client, ends the replaced
    /// grant, as the class documentation says.
    ///
    /// Throws ``SignInError/canceled`` when the person closes the browser, ``SignInError/denied`` when they decline,
    /// ``SignInError/stateMismatch`` or ``SignInError/issuerMismatch`` for an approval this sign-in did not ask for,
    /// ``SignInError/noRedirect`` when the client names no redirect, ``SignInError/heldElsewhere`` when another
    /// process sharing the keychain holds the sign-in too long, and ``SignInError/keptSignInChanged`` as the class
    /// documentation says. When the check of the kept client gets no answer or an unclear one, it throws
    /// ``SignInError/unavailable(message:)``, ``SignInError/refused(code:message:)`` or
    /// ``SignInError/unreadable(message:)`` with no browser opened and nothing changed. An approval that cannot be
    /// kept is revoked at the server, and the error does not say whether the server confirmed it.
    @MainActor
    public func signIn(
        presentingFrom anchor: ASPresentationAnchor, prefersEphemeralWebBrowserSession: Bool = false
    ) async throws -> Credential {
        try await signIn { url, scheme in
            try await WebSession.present(
                url, scheme: scheme, anchor: anchor, ephemeral: prefersEphemeralWebBrowserSession)
        }
    }

    func signIn(
        maxAge: UInt64? = nil,
        browser: @MainActor @Sendable (_ authorize: URL, _ scheme: String) async throws -> URL
    ) async throws -> Credential {
        guard let redirect = client.redirect, let scheme = redirect.scheme else { throw SignInError.noRedirect }
        let discovery = try await Discovery.read(place.account, transport)
        let registered = try await registration(discovery, for: "authorization_code", confirming: maxAge != nil)
        let clientId = registered.clientId
        let proof = ProofKey()
        let state = randomText()
        guard var authorize = URLComponents(string: discovery.authorizationEndpoint) else {
            throw SignInError.unreadable(message: "\(discovery.authorizationEndpoint) is not an address")
        }
        authorize.queryItems =
            (authorize.queryItems ?? []) + [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: clientId),
                URLQueryItem(name: "redirect_uri", value: redirect.absoluteString),
                URLQueryItem(name: "scope", value: client.scope),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "code_challenge", value: proof.challenge),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
            ] + (maxAge.map { [URLQueryItem(name: "max_age", value: String($0))] } ?? [])
        // URLComponents leaves `+` as it is, and a form reads it as a space.
        authorize.percentEncodedQuery = authorize.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let address = authorize.url else {
            throw SignInError.unreadable(message: "\(discovery.authorizationEndpoint) is not an address")
        }
        let returned = try await browser(address, scheme)
        let answer = URLComponents(url: returned, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { answer.first { $0.name == name }?.value }
        // Read nothing before `state`: an answer to another request may carry a code an attacker holds.
        guard value("state") == state else { throw SignInError.stateMismatch }
        // Checked before `error` too: a refusal from another server is not this server's answer.
        guard discovery.accepts(issuer: value("iss")) else { throw SignInError.issuerMismatch }
        if let error = value("error") {
            if error == "access_denied" { throw SignInError.denied }
            throw SignInError.refused(code: error, message: value("error_description") ?? error)
        }
        guard let code = value("code"), !code.isEmpty else {
            throw SignInError.unreadable(message: "the approval returned no code")
        }
        let exchanged = try await send(
            try formRequest(
                discovery.tokenEndpoint,
                [
                    ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect.absoluteString),
                    ("client_id", clientId), ("code_verifier", proof.verifier),
                ]), transport)
        guard exchanged.status == 200 else { throw exchanged.refusal() }
        return try await keep(TokenAnswer.read(exchanged), registered: registered, discovery: discovery)
    }

    /// Starts the device grant (RFC 8628), for an app that cannot show a browser: show the person
    /// ``DeviceSignIn/userCode`` and ``DeviceSignIn/verificationURL``, then wait on ``DeviceSignIn/credential()``.
    ///
    /// Throws ``SignInError/refused(code:message:)`` when the server refuses the request. The server refuses as
    /// `invalid_scope` a scope it cannot grant, another app's namespace that the kept client did not register and, on
    /// an older server, a type the owner made after the client registered. Throws
    /// ``SignInError/unavailable(message:)`` when the server cannot be reached, and
    /// ``SignInError/unreadable(message:)`` for an answer this package cannot use.
    public func startDeviceSignIn() async throws -> DeviceSignIn {
        let discovery = try await Discovery.read(place.account, transport)
        let transport = transport
        let scope = client.scope
        func ask(_ registered: Registered) async throws -> Answer {
            try await send(
                try formRequest(
                    discovery.deviceAuthorizationEndpoint, [("client_id", registered.clientId), ("scope", scope)]),
                transport)
        }
        var registered = try await registration(discovery, for: deviceCodeGrant)
        var started = try await ask(registered)
        if registered.reused, started.status == 400 || started.status == 401, started.oauthError == "invalid_client" {
            registered = try await register(discovery, for: deviceCodeGrant)
            started = try await ask(registered)
        }
        guard started.status == 200 else { throw started.refusal() }
        guard let object = started.object, let deviceCode = object["device_code"] as? String,
            let userCode = object["user_code"] as? String,
            let verification = (object["verification_uri"] as? String).flatMap(URL.init(string:)),
            let expiresIn = (object["expires_in"] as? NSNumber)?.doubleValue,
            expiresIn.isFinite, expiresIn >= 0, expiresIn <= DeviceSignIn.longestWait
        else { throw SignInError.unreadable(message: "the device code answer is not one this package reads") }
        let complete = (object["verification_uri_complete"] as? String).flatMap(URL.init(string:))
        for page in [verification, complete].compactMap(\.self) where origin(of: page) != place.account {
            throw SignInError.unreadable(message: "\(place.account) sends the person to \(page), off its own address")
        }
        let interval = max(1, (object["interval"] as? NSNumber)?.intValue ?? 5)
        return DeviceSignIn(
            userCode: userCode, verificationURL: verification, verificationURLComplete: complete,
            expiresAt: transport.now().addingTimeInterval(expiresIn),
            polling: DeviceSignIn.Polling(
                authorization: self, discovery: discovery, registered: registered, deviceCode: deviceCode,
                interval: .seconds(interval)))
    }

    /// Ends the sign-in: deletes its tokens from the keychain, then ends the app's grant at the server.
    ///
    /// The keychain no longer holds the tokens whatever the server answers. It keeps the registered client, so the next
    /// sign-in asks to use it again and keeps its `app.<vendor>` namespaces and the keys it minted. Ending the grant
    /// would end a new sign-in on the same client too, so a sign-in started meanwhile registers a client of its own, and
    /// where the app quit before the server answered, or another process sharing the keychain signs out, the client is
    /// held back for five minutes. A sign-in already under way on the client is ended with the grant.
    ///
    /// The outcome is ``SignOutOutcome/endedAtServer`` only when the server's answers prove the grant ended, and
    /// ``SignOutOutcome/notConfirmed`` otherwise, such as for an expired refresh token, or a sign-in whose last
    /// renewal got no answer, an unreadable answer or none recorded, which is only revoked because it may hold a rotated
    /// grant that no refresh token kept here names. A renewal of the sign-in under way, in this process or another, is
    /// waited for first.
    ///
    /// Once the tokens are deleted, canceling the task, or a server that takes more than a minute, ends the wait with
    /// ``SignOutOutcome/notConfirmed``. The server is still asked, while the app runs.
    ///
    /// Throws ``SignInError/heldElsewhere``, changing nothing, when another process sharing the keychain holds the
    /// sign-in too long.
    @discardableResult
    public func signOut() async throws -> SignOutOutcome {
        let place = place
        let transport = transport
        let began = transport.now()
        let dropped = try await background {
            try place.exclusively(transport) { () throws -> (KeptSignIn, Data?)? in
                let kept = try place.read()
                let marked = kept.flatMap { place.remember(KeptClient($0, endingSince: began)) }
                try place.delete()
                return kept.map { ($0, marked) }
            }
        }
        guard let (kept, marked) = dropped else { return .nothingKept }
        let authorization = self
        let answered = FirstAnswer<SignOutOutcome>()
        EndingClients.shared.begin(kept.clientId, at: place)
        // Not canceled with the caller: the refresh token may be spent before its successor is revoked.
        Task.detached {
            let ended = await authorization.endGrant(kept)
            if let marked { await authorization.release(KeptClient(kept), marked: marked) }
            EndingClients.shared.end(kept.clientId, at: place)
            answered.answer(ended ? .endedAtServer : .notConfirmed)
        }
        let limit = Task {
            guard (try? await Task.sleep(for: transport.requestLimit)) != nil else { return }
            answered.answer(.notConfirmed)
        }
        defer { limit.cancel() }
        return await withTaskCancellationHandler {
            await answered.value
        } onCancel: {
            answered.answer(.notConfirmed)
        }
    }

    private func release(_ client: KeptClient, marked: Data) async {
        let place = place
        let transport = transport
        // A keychain that cannot be had leaves the mark, whose time passes.
        try? await background {
            try place.exclusively(transport) {
                if try place.clientData() == marked { place.remember(client) }
            }
        }
    }

    private func endGrant(_ kept: KeptSignIn) async -> Bool {
        var newest = kept
        var held = false
        // Revoking a refresh token the server no longer holds answers as one that ends the grant, so exchange it first
        // and revoke its successor. An exchange of a token rotated unseen would end only its own chain.
        if !kept.mayBeRotated, let refreshToken = kept.refreshToken,
            let answer = await post(
                [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", kept.clientId)],
                to: kept.tokenEndpoint, advertised: { $0.tokenEndpoint }),
            answer.status == 200, let renewed = try? TokenAnswer.read(answer)
        {
            newest.accessToken = renewed.accessToken
            newest.refreshToken = renewed.refreshToken ?? refreshToken
            held = true
        }
        switch await revoke(newest) {
        case .unknownClient: return !kept.mayBeRotated
        case .accepted: return held
        case .unconfirmed: return false
        }
    }

    private enum Revocation {
        case unknownClient
        // The server answers `200` to a refresh token whether or not it still held it.
        case accepted
        case unconfirmed
    }

    @discardableResult
    private func revoke(_ kept: KeptSignIn, endingGrant: Bool = true) async -> Revocation {
        guard let stored = kept.revocationEndpoint else { return .unconfirmed }
        let refreshToken = endingGrant ? kept.refreshToken : nil
        let (token, hint) = refreshToken.map { ($0, "refresh_token") } ?? (kept.accessToken, "access_token")
        guard
            let answer = await post(
                [("token", token), ("token_type_hint", hint), ("client_id", kept.clientId)], to: stored,
                advertised: { $0.revocationEndpoint })
        else { return .unconfirmed }
        if answer.oauthError == "invalid_client" { return .unknownClient }
        return refreshToken != nil && answer.status == 200 ? .accepted : .unconfirmed
    }

    private func post(
        _ fields: [(String, String)], to stored: String, advertised: (Discovery) -> String?
    ) async -> Answer? {
        let transport = transport
        func ask(_ endpoint: String) async -> Answer? {
            guard let request = try? formRequest(endpoint, fields) else { return nil }
            return try? await send(request, transport)
        }
        guard let answer = await ask(stored) else { return nil }
        guard (answer.status == 404 || answer.status == 410) && answer.oauthError == nil else { return answer }
        guard let discovery = try? await Discovery.read(place.account, transport),
            let endpoint = advertised(discovery), endpoint != stored
        else { return answer }
        return await ask(endpoint)
    }

    // A browser opened with a client the server does not hold leaves the person on an error page, so a browser
    // sign-in checks first. A device sign-in learns from its first request, which shows the person nothing.
    private func registration(_ discovery: Discovery, for grant: String, confirming: Bool = false) async throws
        -> Registered
    {
        let place = place
        let redirect = grant == "authorization_code" ? client.redirect?.absoluteString : nil
        let now = transport.now()
        let hold = transport.signOutHold
        if let kept = try await background({ try place.client(at: now, hold: hold) }), kept.grantTypes.contains(grant),
            kept.redirect == redirect
        {
            let reused = Registered(
                clientId: kept.clientId, grantTypes: kept.grantTypes, redirect: kept.redirect, reused: true)
            if confirming || grant == deviceCodeGrant { return reused }
            if try await serverHolds(kept.clientId, discovery) { return reused }
        }
        return try await register(discovery, for: grant)
    }

    private func serverHolds(_ clientId: String, _ discovery: Discovery) async throws -> Bool {
        guard let endpoint = discovery.revocationEndpoint else {
            throw SignInError.unreadable(
                message: "the server names no revocation endpoint to check the kept client at")
        }
        let answer = try await send(
            try formRequest(endpoint, [("token", "client-check"), ("client_id", clientId)]), transport)
        if answer.status == 200 {
            // A captive portal or a proxy can answer 200 too, with a body of its own.
            let blank = answer.body.allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
            guard blank || answer.object?.isEmpty == true else {
                throw SignInError.unreadable(message: "the revocation endpoint answered a body that is not its own")
            }
            return true
        }
        if answer.status == 400 || answer.status == 401, answer.oauthError == "invalid_client" { return false }
        throw answer.refusal()
    }

    // A registration nothing has approved can be removed by the server, so one is kept only once approved. It names
    // only the grant its flow uses, because the server tells the owner what kind of app it approved from the grants.
    private func register(_ discovery: Discovery, for grant: String) async throws -> Registered {
        let redirect = grant == "authorization_code" ? client.redirect?.absoluteString : nil
        let grantTypes = [grant, "refresh_token"]
        var metadata: [String: Any] = [
            "client_name": client.name,
            "application_type": "native",
            "token_endpoint_auth_method": "none",
            "scope": client.scope,
            "grant_types": grantTypes,
            "response_types": redirect == nil ? [String]() : ["code"],
        ]
        if let redirect { metadata["redirect_uris"] = [redirect] }
        guard let at = URL(string: discovery.registrationEndpoint) else {
            throw SignInError.unreadable(message: "\(discovery.registrationEndpoint) is not an address")
        }
        var request = URLRequest(url: at)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: metadata)
        let answer = try await send(request, transport)
        guard answer.status == 201 || answer.status == 200 else { throw answer.refusal() }
        guard let clientId = answer.object?["client_id"] as? String, !clientId.isEmpty else {
            throw SignInError.unreadable(message: "the registration answered no client_id")
        }
        return Registered(clientId: clientId, grantTypes: grantTypes, redirect: redirect, reused: false)
    }

    struct Registered: Sendable {
        let clientId: String
        let grantTypes: [String]
        let redirect: String?
        let reused: Bool
    }

    private enum Admission { case open, canceled, admitted }

    fileprivate func keep(_ token: TokenAnswer, registered: Registered, discovery: Discovery) async throws
        -> Credential
    {
        let kept = KeptSignIn(
            clientId: registered.clientId, grantTypes: registered.grantTypes, redirect: registered.redirect,
            accessToken: token.accessToken,
            refreshToken: token.refreshToken, scope: token.scope ?? client.scope,
            tokenEndpoint: discovery.tokenEndpoint, revocationEndpoint: discovery.revocationEndpoint)
        let place = place
        let transport = transport
        // A cancel before the write is admitted changes nothing kept. The write is admitted under the lock the
        // cancellation takes and made outside it, so a cancel never waits on the keychain.
        let admission = Mutex(Admission.open)
        let replaced: KeptSignIn?
        do {
            replaced = try await withTaskCancellationHandler {
                try await background {
                    try place.exclusively(transport) { () throws -> KeptSignIn? in
                        let replaced = try place.read()
                        let admitted = admission.withLock { admission in
                            guard admission == .open else { return false }
                            admission = .admitted
                            return true
                        }
                        guard admitted else { throw CancellationError() }
                        // Writing would overwrite another client's sign-in and revoke its grant. An empty slot does not
                        // prove that grant ended: a renewal refused as `invalid_grant` empties it too.
                        if registered.reused, let replaced, replaced.clientId != registered.clientId {
                            throw SignInError.keptSignInChanged
                        }
                        try place.keep(kept)
                        return replaced
                    }
                }
            } onCancel: {
                admission.withLock { admission in
                    if admission == .open { admission = .canceled }
                }
            }
        } catch {
            // End what the person approved but the app cannot use, from a task that a cancel does not reach. On the
            // kept client the grant may be shared by an approval about to be kept, so revoke only the access token.
            let authorization = self
            await Task.detached { _ = await authorization.revoke(kept, endingGrant: !registered.reused) }.value
            throw error
        }
        var replacedGrantStands = false
        if let replaced {
            // Revoking the refresh token on the same client would end the new sign-in's grant too.
            if replaced.clientId == kept.clientId {
                await revoke(replaced, endingGrant: false)
            } else {
                replacedGrantStands = !(await endGrant(replaced))
            }
        }
        let approved = Set(kept.scope?.split(separator: " ").map(String.init) ?? [])
        return Credential(
            place: place, kept: kept, transport: transport, replacedGrantStands: replacedGrantStands,
            scopesLeftOut: client.scope.split(separator: " ").map(String.init).filter { !approved.contains($0) })
    }
}

/// What ``Authorization/signOut()`` found.
public enum SignOutOutcome: Sendable, Hashable {
    /// The server's answers prove that the grant ended.
    case endedAtServer
    /// The keychain held no sign-in, so nothing was revoked.
    ///
    /// A grant the app held may still stand at the server, such as when a renewal could not keep its tokens.
    case nothingKept
    /// The sign-in is deleted here, but nothing proves that the grant ended.
    ///
    /// The server could not be asked, no longer holds the refresh token, may hold a grant the revocation did not
    /// name, or the wait ended early. The grant may still stand until the owner removes the app, so an app can tell
    /// the person to do that.
    case notConfirmed
}

/// A device grant waiting for the person to approve it on another device.
public struct DeviceSignIn: Sendable {
    /// The code the person types on the approval page.
    public let userCode: String
    /// The approval page, where the person signs in and types ``userCode``.
    public let verificationURL: URL
    /// The approval page with ``userCode`` filled in, for a QR code or a link, where the server gives one.
    public let verificationURLComplete: URL?
    /// When the code expires, and ``credential()`` throws ``SignInError/expired``.
    public let expiresAt: Date

    struct Polling: Sendable {
        let authorization: Authorization
        let discovery: Discovery
        let registered: Authorization.Registered
        let deviceCode: String
        let interval: Duration
    }

    let polling: Polling

    static let longestWait: Double = 24 * 60 * 60

    /// Asks the server until the person decides, and keeps the sign-in once they approve.
    ///
    /// It slows by 5 seconds each time the server says `slow_down`, and doubles the interval when the server cannot be
    /// reached or fails with a 5xx status (RFC 8628 section 3.5), until the code expires. Once the sign-in is kept, it
    /// revokes the replaced one as ``Authorization/signIn(presentingFrom:prefersEphemeralWebBrowserSession:)`` does.
    ///
    /// Throws ``SignInError/denied`` when the person declines, ``SignInError/expired`` once the code expires,
    /// ``SignInError/heldElsewhere`` when another process sharing the keychain holds the sign-in too long, and
    /// ``SignInError/keptSignInChanged`` as ``Authorization``'s documentation says. An approval that cannot be kept
    /// is revoked at the server; the error does not say whether the server confirmed it.
    ///
    /// Cancel the task to stop waiting: it throws `CancellationError` until the sign-in is being written, and a cancel
    /// after that is too late.
    public func credential() async throws -> Credential {
        let transport = polling.authorization.transport
        var interval = polling.interval
        var pause = interval
        while true {
            let remaining = expiresAt.timeIntervalSince(transport.now())
            if remaining <= 0 { throw SignInError.expired }
            try await transport.sleep(min(pause, .milliseconds(Int64(min(remaining, Self.longestWait) * 1000))))
            pause = interval
            let answer: Answer
            do {
                answer = try await send(
                    try formRequest(
                        polling.discovery.tokenEndpoint,
                        [
                            ("grant_type", deviceCodeGrant), ("device_code", polling.deviceCode),
                            ("client_id", polling.registered.clientId),
                        ]), transport)
            } catch .canceled {
                throw CancellationError()
            } catch .unavailable {
                interval *= 2
                pause = interval
                continue
            }
            if answer.status == 200 {
                return try await polling.authorization.keep(
                    TokenAnswer.read(answer), registered: polling.registered, discovery: polling.discovery)
            }
            switch (answer.status, answer.code) {
            case (_, "authorization_pending"): continue
            case (_, "slow_down"):
                interval += .seconds(5)
                pause = interval
            case (429, _): pause = max(interval, answer.retryAfter ?? .zero)
            case (_, "access_denied"): throw SignInError.denied
            case (_, "expired_token"): throw SignInError.expired
            case (500..., _):
                interval *= 2
                pause = interval
            default: throw answer.refusal()
            }
        }
    }
}

/// A sign-in kept in the keychain, which a ``Server`` sends and renews.
public struct Credential: Sendable, Hashable, CustomStringConvertible {
    /// The origin of the server the sign-in is for.
    public let server: URL
    /// The scopes the owner approved, which may be fewer than the app asked for.
    public let scopes: [String]
    /// The client ID the server registered for this sign-in, which the server reports as the maker of the records an
    /// app makes, such as a webhook's `maker.id`.
    ///
    /// A renewal and a confirmation keep it. A later sign-in keeps it while it reuses the kept client, and otherwise
    /// registers a new client, so records made earlier carry the old ID. A credential held across another sign-in
    /// keeps the ID it was made with. It identifies the client and is not a secret.
    public let clientID: String
    /// Whether the grant of the sign-in this one replaced still stands at the server.
    ///
    /// `true` only on a credential a sign-in returned, when it replaced a sign-in on another registered client and the
    /// server did not confirm that the replaced grant ended. The new sign-in is kept either way, and the replaced grant
    /// stands until the owner revokes it, so an app can tell the person to remove it from the server's connected apps.
    public let replacedGrantStands: Bool
    /// The scopes the app asked for that the owner's approval left out, in the order the app named them.
    ///
    /// Filled only on a credential a sign-in returned. An app can tell the person what it cannot do rather than fail
    /// later.
    public let scopesLeftOut: [String]
    let place: SignInPlace
    let transport: SignInTransport

    init(
        place: SignInPlace, kept: KeptSignIn, transport: SignInTransport, replacedGrantStands: Bool = false,
        scopesLeftOut: [String] = []
    ) {
        server = URL(string: place.account) ?? URL(filePath: "/")
        scopes = (kept.scope ?? "").split(separator: " ").map(String.init)
        clientID = kept.clientId
        self.replacedGrantStands = replacedGrantStands
        self.scopesLeftOut = scopesLeftOut
        self.place = place
        self.transport = transport
    }

    func accessToken() throws -> String? { try place.read()?.accessToken }

    /// Whether the owner approved `permission` for this sign-in.
    ///
    /// This reads the approval kept with the credential; the server decides each call.
    public func grants(_ permission: InstancePermission) -> Bool { scopes.contains(permission.rawValue) }

    func reauthorization() throws -> Authorization {
        guard let kept = try place.read() else { throw SignInError.notSignedIn }
        guard let redirect = kept.redirect.flatMap(URL.init(string:)) else { throw SignInError.noRedirect }
        let scopes = (kept.scope ?? "").split(separator: " ").map(String.init)
        return Authorization(
            server: server, client: .init(name: "", redirect: redirect, scopes: scopes), place: place,
            transport: transport)
    }

    public static func == (lhs: Credential, rhs: Credential) -> Bool { lhs.place == rhs.place }
    public func hash(into hasher: inout Hasher) { hasher.combine(place) }

    /// Never shows a token.
    public var description: String { "Credential(\(server.absoluteString))" }
}

/// An instance permission an app can ask for, by the name the server gives it.
///
/// `connectors.host` is not here: only a connector host's own key holds it, and a sign-in that asks for it is
/// refused. A permission opens the operations it names and no item; what an app reads and writes is the type, edge
/// and profile scopes it asks for. Ask for permissions in ``Authorization/Client/init(name:redirect:scopes:permissions:)``;
/// the owner may approve fewer.
public enum InstancePermission: String, Sendable, Hashable, CaseIterable {
    /// Reads the audit log.
    case auditRead = "audit.read"
    /// Lists, makes and restores backups, and adopts a backup folder.
    case backupsManage = "backups.manage"
    /// Manages blob bytes and copies across the instance, without reaching any item's content.
    case blobsManage = "blobs.manage"
    /// Reads and changes the instance's settings, and checks a change of address.
    case configManage = "config.manage"
    /// Reads and administers connector registrations, their runs and their endpoints, deletes registrations and
    /// clears a registration's retained state.
    case connectorsManage = "connectors.manage"
    /// Lists, narrows and revokes other apps' access.
    case grantsManage = "grants.manage"
    /// Updates the server, runs housekeeping, cancels bulk jobs and confirms the clock.
    case instanceMaintain = "instance.maintain"
    /// Reads the server's health, update status, what needs attention, metrics and housekeeping status.
    case instanceRead = "instance.read"
    /// Lists and empties the trash and purges trashed items.
    case itemsPurge = "items.purge"
    /// Lists and revokes every key, changes their metadata and narrows their access.
    case keysManage = "keys.manage"
    /// Makes keys within the app's own access, and lists, changes and revokes the keys within that access.
    case keysMint = "keys.mint"
    /// Removes and replaces type and edge type definitions the app's maps allow it to write.
    case schemaWrite = "schema.write"
    /// Lists, renames and ends the owner's sign-ins and passkeys, and gets the link that adds a passkey.
    case signInsManage = "sign_ins.manage"
    /// Reads, registers, changes and removes the outbound subscriptions that send the instance's events out.
    case webhooksManage = "webhooks.manage"
}

/// Why a sign-in did not finish.
///
/// None repeats a token.
public enum SignInError: Error, Sendable, Hashable, CustomStringConvertible {
    /// Why the request for sign-in metadata failed.
    public enum DiscoveryTransportReason: Sendable, Hashable, CustomStringConvertible {
        /// The server name could not be resolved.
        case dnsFailure
        /// The connection failed or the request timed out.
        case connectionFailed
        /// The server certificate failed trust evaluation.
        case untrustedCertificate

        public var description: String {
            switch self {
            case .dnsFailure: "The server name could not be resolved."
            case .connectionFailed: "The server could not be contacted."
            case .untrustedCertificate: "The server certificate could not be trusted."
            }
        }
    }

    /// The person closed the browser before deciding.
    case canceled
    /// The person declined to approve the app.
    case denied
    /// The device code expired before the person decided.
    case expired
    /// The browser returned an approval whose `state` is not the one this sign-in sent, so it is refused.
    case stateMismatch
    /// The browser returned an approval whose `iss` is not the issuer the server named, or has none although the
    /// server says it sends one, so it is refused (RFC 9207).
    case issuerMismatch
    /// The keychain holds no sign-in for the server.
    case notSignedIn
    /// The address is not an `http` or `https` address with a host, or it holds a user or a password, so it names
    /// no server to sign in to.
    case notAServer
    /// The address is on another server than the one the sign-in is for.
    case otherServer
    /// A browser sign-in needs ``Authorization/Client/redirect``, an address with a scheme, and the client
    /// names none.
    case noRedirect
    /// The server refused, with the OAuth error `code`.
    case refused(code: String, message: String)
    /// A recognized transport failure while reading the server's sign-in metadata.
    case discoveryTransport(reason: DiscoveryTransportReason)
    /// The server could not be reached, or the browser could not open.
    case unavailable(message: String)
    /// Another process sharing the keychain, such as an app extension, held the sign-in too long, so the
    /// keychain was left as it was.
    case heldElsewhere
    /// While this sign-in was on the kept client, another client's sign-in replaced the kept one, in this process or
    /// another sharing the keychain.
    ///
    /// This sign-in was not kept, and the package asked the server to revoke only its access token, because keeping it
    /// would have overwritten the other sign-in and revoked its grant. A new sign-in replaces the one the keychain
    /// holds.
    case keptSignInChanged
    /// The server answered something this package cannot use, or named another server as the one that signs
    /// in to it.
    case unreadable(message: String)

    public var description: String {
        switch self {
        case .canceled: "The sign-in was canceled."
        case .denied: "The app was not approved."
        case .expired: "The code expired before the app was approved."
        case .stateMismatch: "The approval was not for this sign-in."
        case .issuerMismatch: "The approval did not come from the server this sign-in is for."
        case .notSignedIn: "The app is not signed in to this server."
        case .notAServer: "The address is not an http or https server address."
        case .otherServer: "The sign-in is for another server."
        case .noRedirect: "The app names no redirect address for a browser sign-in."
        case .heldElsewhere: "Another process is using the sign-in."
        case .keptSignInChanged: "The app signed in again elsewhere while this sign-in was approved."
        case .refused(let code, let message): "The server refused the sign-in (\(code)): \(message)"
        case .discoveryTransport(let reason): reason.description
        case .unavailable(let message), .unreadable(let message): message
        }
    }
}

@MainActor
protocol BrowserSession: AnyObject {
    func start() -> Bool
    func cancel()
}

extension ASWebAuthenticationSession: BrowserSession {}

@MainActor
final class WebSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    // `completion` is `Sendable` so it does not inherit main-actor isolation: the system calls it on a queue of
    // its own, where a main-actor closure stops the app.
    typealias Maker =
        @MainActor (
            _ url: URL, _ scheme: String, _ ephemeral: Bool, _ context: WebSession,
            _ completion: @escaping @Sendable (URL?, (any Error)?) -> Void
        ) -> any BrowserSession

    private let anchor: ASPresentationAnchor
    private var session: (any BrowserSession)?

    private init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { anchor }
    }

    static let system: Maker = { url, scheme, ephemeral, context, completion in
        let session = ASWebAuthenticationSession(
            url: url, callback: .customScheme(scheme), completionHandler: completion)
        session.presentationContextProvider = context
        session.prefersEphemeralWebBrowserSession = ephemeral
        return session
    }

    // The one answer a sign-in's continuation takes: whoever gives it first counts. Not actor-isolated, because the
    // system calls the completion handler on a queue of its own, where a main-actor closure stops the app.
    final class Answer: Sendable {
        private enum State {
            case waiting
            case taken(CheckedContinuation<URL, any Error>)
            case given(Result<URL, any Error>)
            case done
        }

        private let state = Mutex(State.waiting)

        func take(_ continuation: CheckedContinuation<URL, any Error>) {
            let early: Result<URL, any Error>? = state.withLock { state in
                if case .given(let result) = state {
                    state = .done
                    return result
                }
                state = .taken(continuation)
                return nil
            }
            if let early { continuation.resume(with: early) }
        }

        func resume(returning url: URL) { give(.success(url)) }
        func resume(throwing error: any Error) { give(.failure(error)) }

        private func give(_ result: Result<URL, any Error>) {
            let taken: CheckedContinuation<URL, any Error>? = state.withLock { state in
                switch state {
                case .waiting:
                    state = .given(result)
                    return nil
                case .taken(let continuation):
                    state = .done
                    return continuation
                case .given, .done:
                    return nil
                }
            }
            taken?.resume(with: result)
        }

        var completion: @Sendable (URL?, (any Error)?) -> Void {
            { returned, error in
                if let returned {
                    self.resume(returning: returned)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    self.resume(throwing: SignInError.canceled)
                } else {
                    self.resume(throwing: error ?? SignInError.canceled)
                }
            }
        }
    }

    static func present(
        _ url: URL, scheme: String, anchor: ASPresentationAnchor, ephemeral: Bool, make: Maker = system
    ) async throws -> URL {
        let context = WebSession(anchor: anchor)
        let answer = Answer()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                answer.take(continuation)
                let started = make(url, scheme, ephemeral, context, answer.completion)
                context.session = started
                if !started.start() {
                    answer.resume(throwing: SignInError.unavailable(message: "The browser could not open."))
                }
            }
        } onCancel: {
            // A canceled session may not call its completion handler, so answer here; a later call finds it given.
            answer.resume(throwing: SignInError.canceled)
            Task { @MainActor in context.session?.cancel() }
        }
    }
}
