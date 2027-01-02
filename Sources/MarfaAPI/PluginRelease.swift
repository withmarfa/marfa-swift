import Foundation
import Marfa

/// A release version, `MAJOR.MINOR.PATCH`.
public struct PluginVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let major: UInt64
    public let minor: UInt64
    public let patch: UInt64

    public init(major: UInt64, minor: UInt64, patch: UInt64) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Reads three numbers joined by dots, none with a leading zero.
    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [UInt64] = []
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                part == "0" || !part.hasPrefix("0"), let number = UInt64(part)
            else { return nil }
            numbers.append(number)
        }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }

    /// Whether this is `0.0.0`, a development build, which takes any plugin.
    public var isDevelopment: Bool { self == PluginVersion(major: 0, minor: 0, patch: 0) }

    public func takes(_ marfa: PluginVersion) -> Bool { isDevelopment || marfa <= self }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: PluginVersion, rhs: PluginVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// A plugin a release lists.
public struct PluginIndexEntry: Sendable, Hashable, Identifiable {
    public let name: String
    public let title: String
    public let description: String
    /// An Iconify ID.
    public let mark: String
    public let maker: String
    public let marfa: PluginVersion
    public let version: PluginVersion
    public let hasConnector: Bool
    public let bundle: String
    /// The bundle's SHA-256 in hexadecimal, as the release lists it.
    public let sha256: String
    let source: PluginReleaseTag

    /// The version of the release that lists it, such as `0.0.43`.
    ///
    /// The proof does not show that a release is the newest: GitHub's answer to that is trusted.
    public var release: String { source.version }

    public var id: String { name }
}

struct PluginReleaseTag: Sendable, Hashable {
    let address: String
    let version: String

    init?(address: String) {
        guard let last = address.split(separator: "/", omittingEmptySubsequences: false).last, last.hasPrefix("v")
        else { return nil }
        let version = last.dropFirst()
        guard let first = version.utf8.first, (0x30...0x39).contains(first),
            version.utf8.allSatisfy({
                (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0)
                    || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "+")
            })
        else { return nil }
        self.address = address
        self.version = String(version)
    }
}

/// What a plugin's bundle holds, for an app to draw a plugin that is not installed.
///
/// A key this build does not read is left out here, and stays in the bundle's bytes.
public struct PluginBundleContents: Sendable, Hashable {
    public struct TypeDefinition: Sendable, Hashable {
        public let id: String
        public let label: String?
        public let description: String?
        public let parent: String?
        public let icon: String?
        /// Text that tells an agent when to use the type, which an app may not write.
        public let guidance: String?
    }

    public struct EdgeTypeDefinition: Sendable, Hashable {
        public let id: String
        public let label: String?
        public let reverseLabel: String?
        public let description: String?
    }

    public struct ConnectorDefinition: Sendable, Hashable {
        public struct Kind: Sendable, Hashable {
            public let name: String
            public let type: String
            /// `in`, `out` or `both`.
            public let direction: String
        }

        public struct Setting: Sendable, Hashable {
            public let name: String
            public let label: String
            /// `text`, `number`, `boolean` or `choice`.
            public let kind: String
            public let isSecret: Bool
            public let isRequired: Bool
            public let choices: [String]
            public let defaultValue: JSONValue?
        }

        public let source: String
        public let sourceName: String
        public let sourceMark: String?
        public let kinds: [Kind]
        public let settings: [Setting]
        public let edgeTypes: [String]
    }

    public let name: String
    public let title: String
    public let description: String
    public let mark: String
    public let maker: String
    public let marfa: PluginVersion
    public let version: PluginVersion
    public let types: [TypeDefinition]
    public let edgeTypes: [EdgeTypeDefinition]
    public let connector: ConnectorDefinition?
}

/// A bundle read from a release, whose bytes the release's proof of origin names.
public struct ReleasedPlugin: Sendable, Hashable {
    public let entry: PluginIndexEntry
    /// The bundle's bytes as the release serves them, to install unchanged with
    /// ``Server/install(pluginBundle:expecting:timeout:)``.
    public let bytes: Data
    public let contents: PluginBundleContents
}

/// Why a plugins release could not be read.
public enum PluginReleaseError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The address carries a user name or password.
    case addressCarriesCredentials
    /// The address is not an `http` or `https` address with a host and no query or fragment.
    case addressUnreadable
    /// The release could not be read; `reason` says why.
    case unreachable(address: String, reason: String)
    /// The address names no release tag, so who made the release cannot be checked.
    case releaseUntagged(address: String)
    /// The release serves no proof of who made it.
    case proofMissing(address: String)
    /// The release is not proved to be made by withmarfa/plugins, or its index lists a bundle the proof does not name.
    case proofFailed(address: String, reason: String)
    /// This version of the package cannot check the release's proof, because the proof names a key or a format it does
    /// not know. Whether withmarfa/plugins made the release is not known; an update of the app may be able to tell.
    case proofOutdated(address: String, reason: String)
    /// The release's proof could not be downloaded, so nothing shows who made the release.
    case proofUnavailable(address: String, reason: String)
    /// The bundle's SHA-256 is not the one the index lists.
    case digestMismatch(file: String, found: String, listed: String)
    case canceled

    public var description: String {
        switch self {
        case .addressCarriesCredentials:
            "the plugins address carries a user name or password, which is never sent: use the release address alone"
        case .addressUnreadable:
            "the plugins address is not an http or https address with a host and no query or fragment"
        case .unreachable(let address, let reason): "the plugins release at \(address) could not be read: \(reason)"
        case .releaseUntagged(let address):
            "the plugins release at \(address) names no release tag, so who made it cannot be checked: end the address "
                + "in `v` and a version, or serve its \(PluginRelease.indexFile) as a redirect to such an address"
        case .proofMissing(let address): "the plugins release at \(address) has no proof of who made it"
        case .proofFailed(let address, let reason):
            "the plugins release at \(address) is not proved to be made by withmarfa/plugins: \(reason)"
        case .proofOutdated(let address, let reason):
            "the plugins release at \(address) could not be checked: \(reason)"
        case .proofUnavailable(let address, let reason):
            "the proof of who made the plugins release at \(address) could not be downloaded: \(reason)"
        case .digestMismatch(let file, let found, let listed):
            "\(file) has the SHA-256 \(found), and the release's index lists \(listed)"
        case .canceled: "the read of the plugins release was canceled"
        }
    }
}

/// A plugins release, read the way `marfa plugins install` reads it.
///
/// A release is a folder at one address: `plugins.json`, each bundle, and `attestation.sigstore.json`, the proof that
/// the plugins repository's release workflow made them. Nothing is given back that the proof does not name, at any
/// address.
///
/// A fork's plugin, or one from a release before proofs, installs by giving its bundle file to
/// ``Server/install(pluginBundle:expecting:timeout:)``.
///
/// Reading sends no credential, so an address carrying a user name or password is refused before any request. A
/// redirect is followed up to five times, but not to an address with a user name or password, and not from `https` to
/// `http`.
public struct PluginRelease: Sendable {
    /// The latest release of the plugins repository.
    public static let latestAddress = "https://github.com/withmarfa/plugins/releases/latest/download"

    public static let indexFile = "plugins.json"

    private static let proofFile = "attestation.sigstore.json"

    private static let redirects = 5
    private static let bodyLimit = 16 * 1024 * 1024
    private static let bodyBudget = Duration.seconds(60)

    public let address: String
    private let connection: Connection
    private let proofDownload: ProofDownload
    private let prove: ProofCheck

    // The files `proof` names, once it holds for `index` in release `version`.
    typealias ProofCheck =
        @Sendable (_ version: String, _ proof: Data, _ index: Data) throws(ProofRefusal) -> [ProvenFile]

    /// A release at `address`, or the latest release where it is `nil` or blank.
    ///
    /// `timeout` is how long a request waits for the server to send more. Throws ``PluginReleaseError`` for an
    /// address that carries a user name or password, or is not `http` or `https` with a host and no query or
    /// fragment; neither error carries the address.
    public init(address: String? = nil, timeout: Duration = .seconds(30)) throws(PluginReleaseError) {
        try self.init(address: address, through: nil, timeout: timeout)
    }

    init(
        address: String?, through base: URLSession?, timeout: Duration, proofDownload: ProofDownload = ProofDownload(),
        prove: @escaping ProofCheck = PluginRelease.provenByCore
    ) throws(PluginReleaseError) {
        let given = address.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        var text = given.isEmpty ? Self.latestAddress : given
        while text.hasSuffix("/") { text.removeLast() }
        guard let parts = URLComponents(string: text) else { throw .addressUnreadable }
        if parts.user != nil || parts.password != nil { throw .addressCarriesCredentials }
        guard let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = parts.host, !host.isEmpty, parts.query == nil, parts.fragment == nil
        else { throw .addressUnreadable }
        self.address = text
        connection = Connection(base: base, timeout: timeout)
        self.proofDownload = proofDownload
        self.prove = prove
    }

    private static let provenByCore: ProofCheck = { version, proof, index throws(ProofRefusal) in
        try Marfa.provenFiles(.plugins, version: version, proof: proof, file: indexFile, sha256: sha256Hex(of: index))
    }

    /// The plugins the release lists, in its order.
    ///
    /// Throws ``PluginReleaseError/unreachable(address:reason:)`` when `plugins.json` cannot be read, is not in
    /// index format 1, or lists an entry this build cannot use, and another ``PluginReleaseError`` when the release's
    /// proof cannot be downloaded, does not hold for `plugins.json`, or does not name each bundle with the SHA-256
    /// listed.
    public func index() async throws(PluginReleaseError) -> [PluginIndexEntry] {
        let release = try await tagged()
        let bytes = try await get(Self.indexFile, of: release)
        let named = Set(
            try await provenFiles(of: release, index: bytes)
                .map { ProvenFile(name: $0.name, sha256: $0.sha256.lowercased()) })
        func unreachable(_ reason: String) -> PluginReleaseError {
            .unreachable(address: release.address, reason: reason)
        }
        do {
            let index = try JSONDecoder().decode(IndexWire.self, from: bytes)
            guard index.format == 1 else {
                throw unreachable("\(Self.indexFile) is not in index format 1, which this build reads")
            }
            return try index.plugins.map { wire in
                let entry = try Self.entry(from: wire, in: release)
                guard named.contains(ProvenFile(name: entry.bundle, sha256: entry.sha256.lowercased())) else {
                    throw PluginReleaseError.proofFailed(
                        address: release.address,
                        reason: "the proof does not name \(entry.bundle) with the SHA-256 \(Self.indexFile) lists")
                }
                return entry
            }
        } catch let error as PluginReleaseError {
            throw error
        } catch {
            throw unreachable("\(Self.indexFile) is not an index this build reads")
        }
    }

    /// The bundle `entry` lists, read from the release that listed it, even when a newer one is now the latest.
    ///
    /// Throws ``PluginReleaseError/digestMismatch(file:found:listed:)`` for bytes that differ from the index's SHA-256,
    /// which the release's proof names, and ``PluginReleaseError/unreachable(address:reason:)`` for a bundle that
    /// cannot be read or is of another plugin.
    public func bundle(for entry: PluginIndexEntry) async throws(PluginReleaseError) -> ReleasedPlugin {
        let file = entry.bundle
        let bytes = try await get(file, of: entry.source)
        let found = sha256Hex(of: bytes)
        guard found == entry.sha256.lowercased() else {
            throw .digestMismatch(file: file, found: found, listed: entry.sha256)
        }
        func unreachable(_ reason: String) -> PluginReleaseError {
            .unreachable(address: entry.source.address, reason: reason)
        }
        let contents: PluginBundleContents
        do {
            contents = try Self.contents(of: JSONDecoder().decode(BundleWire.self, from: bytes))
        } catch {
            throw unreachable("\(file) is not a plugin bundle this build reads")
        }
        guard contents.name == entry.name else { throw unreachable("\(file) holds another plugin than \(entry.name)") }
        return ReleasedPlugin(entry: entry, bytes: bytes, contents: contents)
    }

    // The one address both calls read from, so a release published in between changes nothing.
    private func tagged() async throws(PluginReleaseError) -> PluginReleaseTag {
        if let tag = PluginReleaseTag(address: address) { return tag }
        let file = Self.indexFile
        let answer: Answer
        do {
            answer = try await ask("\(address)/\(file)", for: file)
        } catch {
            throw Self.failure(error, reading: address)
        }
        switch answer {
        case .body(let bytes, _):
            bytes.task.cancel()
            throw .releaseUntagged(address: address)
        case .redirect(let target):
            guard target.hasSuffix("/\(file)"),
                let tag = PluginReleaseTag(address: String(target.dropLast(file.count + 1)))
            else { throw .releaseUntagged(address: address) }
            return tag
        }
    }

    private func provenFiles(of release: PluginReleaseTag, index: Data) async throws(PluginReleaseError)
        -> [ProvenFile]
    {
        let fetched = await proofDownload.fetch { timeLimit in
            await fetch(Self.proofFile, of: release, limit: ProofDownload.sizeLimit, timeLimit: timeLimit)
        }
        switch fetched {
        case .success(let proof):
            do {
                return try prove(release.version, proof, index)
            } catch {
                throw error.isOutdated
                    ? .proofOutdated(address: release.address, reason: error.reason)
                    : .proofFailed(address: release.address, reason: error.reason)
            }
        case .failure(let failure) where failure.cause == .canceled:
            throw .canceled
        case .failure(let failure) where failure.cause == .status(404):
            throw .proofMissing(address: release.address)
        case .failure(let failure):
            throw .proofUnavailable(address: release.address, reason: failure.reason)
        }
    }

    private static func failure(_ failure: FetchFailure, reading address: String) -> PluginReleaseError {
        failure.cause == .canceled ? .canceled : .unreachable(address: address, reason: failure.reason)
    }

    private static func entry(from wire: IndexWire.Entry, in release: PluginReleaseTag) throws(PluginReleaseError)
        -> PluginIndexEntry
    {
        func unreachable(_ reason: String) -> PluginReleaseError {
            .unreachable(address: release.address, reason: reason)
        }
        guard Self.isName(wire.name) else {
            throw unreachable("\(Self.indexFile) lists a plugin with an unusable name")
        }
        guard wire.bundle == "\(wire.name).plugin.json" else {
            throw unreachable("\(Self.indexFile) names no bundle file \(wire.name).plugin.json for \(wire.name)")
        }
        guard wire.sha256.utf8.count == 64, wire.sha256.utf8.allSatisfy(Self.isHexByte) else {
            throw unreachable("\(Self.indexFile) gives no SHA-256 for \(wire.name)")
        }
        guard let marfa = PluginVersion(wire.marfa), let version = PluginVersion(wire.version) else {
            throw unreachable("\(Self.indexFile) gives \(wire.name) a version that is not MAJOR.MINOR.PATCH")
        }
        return PluginIndexEntry(
            name: wire.name, title: wire.title, description: wire.description, mark: wire.mark, maker: wire.maker,
            marfa: marfa, version: version, hasConnector: wire.hasConnector ?? false, bundle: wire.bundle,
            sha256: wire.sha256, source: release)
    }

    private static func isHexByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    /// Lowercase words and numbers joined by hyphens, starting with a word, at most 64 characters.
    private static func isName(_ name: String) -> Bool {
        name.utf8.count <= 64 && name.utf8.first.map { (0x61...0x7a).contains($0) } == true
            && name.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { word in
                !word.isEmpty && word.utf8.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) }
            }
    }

    private static func contents(of wire: BundleWire) throws -> PluginBundleContents {
        guard let marfa = PluginVersion(wire.marfa), let version = PluginVersion(wire.version) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return PluginBundleContents(
            name: wire.name, title: wire.title, description: wire.description, mark: wire.mark, maker: wire.maker,
            marfa: marfa, version: version,
            types: wire.types.map {
                .init(
                    id: $0.id, label: $0.label, description: $0.description, parent: $0.parent,
                    icon: $0.displayHints?.icon, guidance: $0.guidance)
            },
            edgeTypes: wire.edgeTypes.map {
                .init(id: $0.id, label: $0.label, reverseLabel: $0.reverseLabel, description: $0.description)
            },
            connector: wire.connector.map { connector in
                .init(
                    source: connector.source, sourceName: connector.sourceName, sourceMark: connector.sourceMark,
                    kinds: connector.kinds.map { .init(name: $0.name, type: $0.type, direction: $0.direction) },
                    settings: (connector.settings ?? []).map {
                        .init(
                            name: $0.name, label: $0.label, kind: $0.kind, isSecret: $0.secret ?? false,
                            isRequired: $0.required, choices: $0.choices ?? [], defaultValue: $0.default)
                    },
                    edgeTypes: connector.edgeTypes ?? [])
            })
    }

    private func get(_ file: String, of release: PluginReleaseTag) async throws(PluginReleaseError) -> Data {
        switch await fetch(file, of: release, limit: Self.bodyLimit, timeLimit: Self.bodyBudget) {
        case .success(let bytes): return bytes
        case .failure(let failure): throw Self.failure(failure, reading: release.address)
        }
    }

    private func fetch(_ file: String, of release: PluginReleaseTag, limit: Int, timeLimit: Duration) async
        -> Result<Data, FetchFailure>
    {
        await withTaskGroup(of: Result<Data, FetchFailure>.self) { group in
            group.addTask {
                do throws(FetchFailure) {
                    return .success(try await follow("\(release.address)/\(file)", for: file, limit: limit))
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                guard (try? await Task.sleep(for: timeLimit)) != nil else { return .failure(.canceled) }
                return .failure(FetchFailure(cause: .unreachable, reason: "\(file) did not arrive in time"))
            }
            defer { group.cancelAll() }
            return await group.next() ?? .failure(.canceled)
        }
    }

    private func follow(_ address: String, for file: String, limit: Int) async throws(FetchFailure) -> Data {
        var at = address
        for _ in 0...Self.redirects {
            switch try await ask(at, for: file) {
            case .redirect(let target): at = target
            case .body(let bytes, let length): return try await Self.read(bytes, length: length, of: file, limit: limit)
            }
        }
        throw FetchFailure(cause: .unreachable, reason: "too many redirects for \(file)")
    }

    private enum Answer {
        case body(URLSession.AsyncBytes, length: Int64)
        case redirect(to: String)
    }

    private func ask(_ address: String, for file: String) async throws(FetchFailure) -> Answer {
        func refused(_ reason: String) -> FetchFailure { FetchFailure(cause: .unreachable, reason: reason) }
        guard let url = URL(string: address) else { throw refused("a redirect led to no address") }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await connection.session.bytes(for: request)
        } catch {
            throw FetchFailure(error, reason: error.localizedDescription)
        }
        guard let response = response as? HTTPURLResponse else { throw refused("\(file) was not answered with http") }
        let status = response.statusCode
        if (200..<300).contains(status) { return .body(bytes, length: response.expectedContentLength) }
        guard [301, 302, 303, 307, 308].contains(status) else {
            throw FetchFailure(answer: response, reason: "answered \(status) for \(file)")
        }
        guard let location = response.value(forHTTPHeaderField: "Location"),
            let next = URL(string: location, relativeTo: url)?.absoluteURL
        else {
            throw FetchFailure(
                answer: response, reason: "answered \(status) for \(file) without an address to go to")
        }
        if url.scheme?.lowercased() == "https", next.scheme?.lowercased() == "http" {
            throw refused("a redirect from https to http is refused")
        }
        guard let parts = URLComponents(url: next, resolvingAgainstBaseURL: true), parts.user == nil,
            parts.password == nil
        else { throw refused("a redirect led to an address carrying a user name or password") }
        return .redirect(to: next.absoluteString)
    }

    private static func read(_ bytes: URLSession.AsyncBytes, length: Int64, of file: String, limit: Int)
        async throws(FetchFailure) -> Data
    {
        let tooLarge = FetchFailure(cause: .tooLarge, reason: "\(file) is larger than \(limit) bytes")
        guard length <= Int64(limit) else { throw tooLarge }
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < limit else { throw tooLarge }
                data.append(byte)
            }
        } catch let failure as FetchFailure {
            throw failure
        } catch {
            throw FetchFailure(error, reason: "\(file): \(error.localizedDescription)")
        }
        return data
    }
}

#if DEBUG
extension PluginRelease {
    package static func unproved(address: String, timeout: Duration) throws(PluginReleaseError) -> PluginRelease {
        try PluginRelease(address: address, through: nil, timeout: timeout, prove: takingAnyProof)
    }

    static let takingAnyProof: ProofCheck = { _, _, index in
        let listed = try? JSONDecoder().decode(IndexWire.self, from: index).plugins
        return (listed ?? []).map { ProvenFile(name: $0.bundle, sha256: $0.sha256) }
    }
}
#endif

private struct IndexWire: Decodable {
    struct Entry: Decodable {
        let name: String
        let title: String
        let description: String
        let mark: String
        let maker: String
        let marfa: String
        let version: String
        let hasConnector: Bool?
        let bundle: String
        let sha256: String

        enum CodingKeys: String, CodingKey {
            case name, title, description, mark, maker, marfa, version, bundle, sha256
            case hasConnector = "has_connector"
        }
    }

    let format: Int
    let plugins: [Entry]
}

private struct BundleWire: Decodable {
    struct TypeDefinition: Decodable {
        struct Hints: Decodable { let icon: String? }
        let id: String
        let label: String?
        let description: String?
        let parent: String?
        let guidance: String?
        let displayHints: Hints?

        enum CodingKeys: String, CodingKey {
            case id, label, description, parent, guidance
            case displayHints = "display_hints"
        }
    }

    struct EdgeTypeDefinition: Decodable {
        let id: String
        let label: String?
        let reverseLabel: String?
        let description: String?

        enum CodingKeys: String, CodingKey {
            case id, label, description
            case reverseLabel = "reverse_label"
        }
    }

    struct Connector: Decodable {
        struct Kind: Decodable {
            let name: String
            let type: String
            let direction: String
        }

        struct Setting: Decodable {
            let name: String
            let label: String
            let kind: String
            let secret: Bool?
            let required: Bool
            let choices: [String]?
            let `default`: JSONValue?
        }

        let source: String
        let sourceName: String
        let sourceMark: String?
        let kinds: [Kind]
        let settings: [Setting]?
        let edgeTypes: [String]?

        enum CodingKeys: String, CodingKey {
            case source, kinds, settings
            case sourceName = "source_name"
            case sourceMark = "source_mark"
            case edgeTypes = "edge_types"
        }
    }

    let name: String
    let title: String
    let description: String
    let mark: String
    let maker: String
    let marfa: String
    let version: String
    let types: [TypeDefinition]
    let edgeTypes: [EdgeTypeDefinition]
    let connector: Connector?

    enum CodingKeys: String, CodingKey {
        case name, title, description, mark, maker, marfa, version, types, connector
        case edgeTypes = "edge_types"
    }
}
