import Foundation
import MarfaTestSupport
import MarfaTesting
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "MarfaInstallTests/Fixtures")

private let index = "plugins.json"
private let voiceMemos = "apple-voice-memos.plugin.json"
private let proof = "attestation.sigstore.json"

// The plugins release 0.0.43 as it was published, with the proof the real check takes.
private func published() throws -> [String: Data] {
    var files: [String: Data] = [:]
    for name in [index, voiceMemos, proof] {
        files[name] = try Data(contentsOf: fixtures.appending(path: "plugins-0.0.43-\(name)"))
    }
    return files
}

private func changed(_ data: Data?) throws -> Data {
    var data = try #require(data)
    let place = try #require(data.firstRange(of: Data("Voice Memos".utf8))).lowerBound
    data[place] = UInt8(ascii: "W")
    return data
}

private func failure<T: Sendable>(_ call: () async throws(PluginReleaseError) -> T) async -> PluginReleaseError? {
    do {
        _ = try await call()
        return nil
    } catch {
        return error
    }
}

// Serves releases as GitHub does: each at its tag, and `latest` redirecting to one of them.
private final class PluginServer: Sendable {
    let scripted = ScriptedAuthServer()
    private let releases = Mutex<[String: [String: ScriptedAuthServer.Reply]]>([:])
    private let latest = Mutex("0.0.43")

    init() {
        scripted.answer { request in
            let path = request.path.split(separator: "/").map(String.init)
            guard path.count == 2 else { return .raw(404, Data()) }
            if path[0] == "latest" {
                let location = "\(self.scripted.origin)/v\(self.latest.withLock { $0 })/\(path[1])"
                return .raw(302, Data(), headers: ["Location": location])
            }
            return self.releases.withLock { $0[path[0]]?[path[1]] } ?? .raw(404, Data())
        }
    }

    func publish(_ version: String, _ files: [String: Data]) {
        releases.withLock { $0["v\(version)"] = files.mapValues { .raw(200, $0) } }
        latest.withLock { $0 = version }
    }

    func answer(_ file: String, with reply: ScriptedAuthServer.Reply, version: String = "0.0.43") {
        releases.withLock { $0["v\(version)"]?[file] = reply }
    }

    func address(_ folder: String = "v0.0.43") -> String { "\(scripted.origin)/\(folder)" }

    func release(_ folder: String = "v0.0.43") throws(PluginReleaseError) -> PluginRelease {
        try PluginRelease(
            address: address(folder), through: scripted.transport().session, timeout: .seconds(30),
            proofDownload: ProofDownload(sleep: { _ in }))
    }

    func tries(of file: String) -> Int { scripted.requests.count { $0.path.hasSuffix("/\(file)") } }
}

@Suite(.timeLimit(.minutes(1)))
struct PluginReleaseProofTests {
    private func server(_ change: (inout [String: Data]) throws -> Void = { _ in }) throws -> PluginServer {
        var files = try published()
        try change(&files)
        let server = PluginServer()
        server.publish("0.0.43", files)
        return server
    }

    private func entry(from server: PluginServer, _ folder: String = "v0.0.43") async throws -> PluginIndexEntry {
        try #require(try await server.release(folder).index().first { $0.bundle == voiceMemos })
    }

    @Test(arguments: ["v0.0.43", "latest"]) func aPublishedReleaseIsReadOnceItsProofHolds(folder: String) async throws {
        let server = try server()
        let entry = try await entry(from: server, folder)
        #expect(entry.release == "0.0.43")
        let read = try await server.release(folder).bundle(for: entry)
        #expect(read.bytes == (try published()[voiceMemos]))
        #expect(server.tries(of: proof) == 1)
    }

    @Test func anIndexWithOneByteChangedIsRefused() async throws {
        let server = try server { $0[index] = try changed($0[index]) }
        let error = await failure { () async throws(PluginReleaseError) in try await server.release().index() }
        guard case .proofFailed(server.address(), let reason)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(reason.contains("does not match any subject"))
        #expect(server.tries(of: proof) == 1)
    }

    @Test func aProofThatNamesAnUnknownLogIsToldApartFromOneThatDoesNotHold() async throws {
        let server = try server { $0[proof] = try namingAnUnknownLog(#require($0[proof])) }
        let error = await failure { () async throws(PluginReleaseError) in try await server.release().index() }
        guard case .proofOutdated(server.address(), let reason)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(reason.hasPrefix("This version cannot tell whether the proof of release 0.0.43's origin holds:"))
        #expect(error?.description.hasSuffix(reason) == true)
    }

    @Test func aBundleWithOneByteChangedIsRefused() async throws {
        let server = try server { $0[voiceMemos] = try changed($0[voiceMemos]) }
        let entry = try await entry(from: server)
        let error = await failure { () async throws(PluginReleaseError) in try await server.release().bundle(for: entry)
        }
        guard case .digestMismatch(voiceMemos, _, entry.sha256)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    @Test func anIndexListingABundleTheProofDoesNotNameIsRefused() async throws {
        let server = try server()
        let listed = try await server.release().index()
        let named = listed.map { ProvenFile(name: $0.bundle, sha256: $0.sha256) }
        let others = named.filter { $0.name != voiceMemos }
        func read(naming files: [ProvenFile]) async -> PluginReleaseError? {
            await failure { () async throws(PluginReleaseError) in
                try await PluginRelease(
                    address: server.address(), through: server.scripted.transport().session, timeout: .seconds(30),
                    prove: { _, _, _ in files }
                ).index()
            }
        }
        for files in [others, others + [ProvenFile(name: voiceMemos, sha256: others[0].sha256)]] {
            guard case .proofFailed(server.address(), let reason)? = await read(naming: files) else {
                Issue.record("the index was taken")
                continue
            }
            #expect(reason.contains(voiceMemos))
        }
        // The witness: the same files, each named, whatever the case of the digests.
        #expect(await read(naming: named.map { ProvenFile(name: $0.name, sha256: $0.sha256.uppercased()) }) == nil)
    }

    @Test func aReleaseServedUnderAnotherTagIsRefused() async throws {
        let server = try server()
        server.publish("0.0.44", try published())
        for folder in ["v0.0.44", "latest"] {
            let error = await failure { () async throws(PluginReleaseError) in try await server.release(folder).index()
            }
            guard case .proofFailed(server.address("v0.0.44"), _)? = error else {
                Issue.record("\(folder): \(String(describing: error))")
                continue
            }
        }
    }

    @Test func aReleaseWithNoProofIsRefused() async throws {
        let server = try server { $0[proof] = nil }
        let error = await failure { () async throws(PluginReleaseError) in try await server.release().index() }
        #expect(error == .proofMissing(address: server.address()))
        #expect(server.tries(of: proof) == 1)
    }

    @Test(arguments: ["", "{}", "[]", "not json"]) func aBodyThatIsNotAProofIsRefusedWithoutTryingAgain(body: String)
        async throws
    {
        let server = try server { $0[proof] = Data(body.utf8) }
        let error = await failure { () async throws(PluginReleaseError) in try await server.release().index() }
        guard case .proofFailed? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(server.tries(of: proof) == 1)
    }

    @Test func aProofThatIsTooLargeOrRefusedWasNotDownloadedAndIsNotTriedAgain() async throws {
        for (reply, why) in [
            (ScriptedAuthServer.Reply.raw(200, Data(count: ProofDownload.sizeLimit + 1)), "larger than"),
            (.raw(403, Data()), "answered 403"), (.raw(410, Data()), "answered 410"),
        ] {
            let server = try server()
            server.answer(proof, with: reply)
            let error = await failure { () async throws(PluginReleaseError) in try await server.release().index() }
            guard case .proofUnavailable(server.address(), let reason)? = error else {
                Issue.record("\(why): \(String(describing: error))")
                continue
            }
            #expect(reason.contains(why))
            #expect(server.tries(of: proof) == 1)
        }
    }

    @Test func aProofThatCannotBeDownloadedIsUnavailableAfterThreeTries() async throws {
        for reply in [
            ScriptedAuthServer.Reply.raw(503, Data()), .raw(429, Data()), .raw(408, Data()),
            .failure(.cannotConnectToHost), .failure(.timedOut),
        ] {
            let server = try server()
            server.answer(proof, with: reply)
            let error = await failure { () async throws(PluginReleaseError) in try await server.release().index() }
            guard case .proofUnavailable(server.address(), _)? = error else {
                Issue.record("\(reply): \(String(describing: error))")
                continue
            }
            #expect(server.tries(of: proof) == 3)
        }
    }

    @Test func anAddressThatLeadsToNoTagIsRefusedAndListsNothing() async throws {
        let server = try server()
        let files = try published()
        for (location, folder) in [
            (nil, "folder"), ("/v0.0.43/other.json", "folder"), ("/current/plugins.json", "folder"),
            ("/v/plugins.json", "folder"), ("/vnext/plugins.json", "folder"), ("/v0.0.43/plugins.json?x=1", "folder"),
        ] {
            server.scripted.answer { request in
                if request.path == "/\(folder)/plugins.json", let location {
                    return .raw(302, Data(), headers: ["Location": location])
                }
                return .raw(200, files[String(request.path.split(separator: "/").last ?? "")] ?? Data())
            }
            let error = await failure { () async throws(PluginReleaseError) in
                try await server.release(folder).index()
            }
            #expect(error == .releaseUntagged(address: server.address(folder)), "\(location ?? "none")")
        }
    }

    @Test func aTagIsReadAsTheCommandLineReadsIt() {
        for (address, version) in [
            ("https://e.test/v0.0.43", "0.0.43"), ("https://e.test/v1.0.0-rc.1+b2", "1.0.0-rc.1+b2"),
            ("https://e.test/v1/x", nil), ("https://e.test/0.0.43", nil), ("https://e.test/vv1", nil),
            ("https://e.test/v1%2F2", nil), ("https://e.test/v\u{0663}.0", nil), ("https://e.test/v1.0\u{301}", nil),
            ("https://e.test/v", nil), ("https://e.test/V1", nil),
        ] {
            #expect(PluginReleaseTag(address: address)?.version == version, "\(address)")
        }
    }

    @Test func aReleasePublishedBetweenTheTwoCallsChangesNothing() async throws {
        let server = try server()
        let entry = try await entry(from: server, "latest")
        server.publish("0.0.44", [index: Data(), voiceMemos: Data("newer".utf8), proof: Data()])
        let read = try await server.release("latest").bundle(for: entry)
        #expect(read.bytes == (try published()[voiceMemos]) && read.entry.release == "0.0.43")
        // The witness: the latest release is now the other one.
        let error = await failure { () async throws(PluginReleaseError) in try await server.release("latest").index() }
        guard case .proofFailed(server.address("v0.0.44"), _)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    @Test func aProofThatNeverArrivesEndsWithItsTrysTimeLimit() async throws {
        let server = try server()
        server.answer(proof, with: .raw(503, Data()))
        // From the first wait on, the server is silent and the clock stands still 50 ms before the deadline.
        let start = ContinuousClock.now
        let asked = Mutex(false)
        let download = ProofDownload(
            now: {
                asked.withLock { asked in
                    defer { asked = true }
                    return asked ? start + ProofDownload.budget - .milliseconds(50) : start
                }
            }, sleep: { _ in server.answer(proof, with: .silence) })
        let release = try PluginRelease(
            address: server.address(), through: server.scripted.transport().session, timeout: .seconds(600),
            proofDownload: download)
        let error = await failure { () async throws(PluginReleaseError) in try await release.index() }
        #expect(
            error
                == .proofUnavailable(
                    address: server.address(), reason: "attestation.sigstore.json did not arrive in time"))
        #expect(server.tries(of: proof) == 3)
    }

    @Test func aCancelDuringTheProofsDownloadIsCanceled() async throws {
        let server = try server()
        server.answer(proof, with: .silence)
        let release = try server.release()
        let reading = Task { await failure { () async throws(PluginReleaseError) in try await release.index() } }
        // The cancel must land while the proof's answer is held, not before the proof is asked for.
        while server.tries(of: proof) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        reading.cancel()
        #expect(await reading.value == .canceled)
        #expect(server.tries(of: proof) == 1)
    }

    @Test func aTestsOwnReleaseIsReadWithNoRealProof() async throws {
        let server = try server()
        let release = try PluginRelease.acceptingAnyProof(at: server.address())
        #expect(release.address == server.address())
        #expect(throws: PluginReleaseError.addressCarriesCredentials) {
            try PluginRelease.acceptingAnyProof(at: "https://user@example.test/v1")
        }
    }
}
