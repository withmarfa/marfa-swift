#if os(macOS)
import Foundation
import Marfa
import Testing

@testable import MarfaInstall

// Only through the workbench's `local-install.sh`, which names a throwaway root, name and port and removes the run
// afterwards even when a step fails.
private enum LiveInstall {
    static let environment = ProcessInfo.processInfo.environment
    static let root = environment["MARFA_INSTALL_TEST_ROOT"].map { URL(filePath: $0, directoryHint: .isDirectory) }
    static let name = environment["MARFA_INSTALL_TEST_NAME"]
    static let port = environment["MARFA_INSTALL_TEST_PORT"].flatMap(UInt16.init)
    static var ready: Bool { root != nil && name != nil && port != nil }
}

@Suite(
    .enabled(if: LiveInstall.ready, "set MARFA_INSTALL_TEST_ROOT, _NAME and _PORT, as local-install.sh does"),
    .timeLimit(.minutes(10)), .serialized)
struct LiveLocalMarfaTests {
    @Test func installsGivesASetupLinkStopsStartsAndRemovesKeepingMarfa() async throws {
        let root = try #require(LiveInstall.root)
        let port = try #require(LiveInstall.port)
        var settings = InstallConfiguration()
        settings.programs = root.appending(path: "bin", directoryHint: .isDirectory)
        settings.serverFolder = root.appending(path: "marfa-server", directoryHint: .isDirectory)
        settings.name = try #require(LiveInstall.name)
        settings.port = port
        settings.autostart = false
        let local = LocalMarfa(configuration: settings)
        let address = try #require(URL(string: "http://localhost:\(port)"))

        #expect(try await local.status() == .notInstalled)
        let progress = Recorded<LocalMarfa.Progress>()
        let report = try await local.install { progress.add($0) }
        #expect(progress.all.first == .downloading(release: nil))
        #expect(progress.all.contains { if case .installing(.some) = $0 { true } else { false } })
        #expect(progress.all.last == .starting)
        #expect(!report.claimed && !report.autostart && report.name == settings.name)
        #expect(report.address == address && report.localAddress == address && report.port == Int(port))
        let setup = try #require(report.setupURL)
        #expect(setup.absoluteString.hasPrefix("\(address.absoluteString)/setup#handoff="))
        #expect((report.setupExpiresAt ?? .distantPast) > Date())

        #expect(try await Server(url: address, key: "").checkAddress() == .claim)

        let marfa = try #require(try await local.status().found)
        let link = try #require(try await local.setupLink(for: marfa))
        #expect(link.url.absoluteString.hasPrefix("\(address.absoluteString)/setup#handoff="))
        #expect(link.url != setup)

        guard case .installed(_, let running) = try await local.status() else {
            Issue.record("the install is not there")
            return
        }
        #expect(running.running && running.answering && running.claimed == false && running.port == Int(port))
        #expect(running.release == report.release)

        try await local.stop(marfa)
        guard case .installed(_, let stopped) = try await local.status() else {
            Issue.record("the install is not there")
            return
        }
        #expect(!stopped.running && !stopped.answering)
        try await local.start(marfa)
        guard case .installed(_, let started) = try await local.status() else {
            Issue.record("the install is not there")
            return
        }
        #expect(started.running && started.answering)

        var pinned = settings
        pinned.release = report.release
        let again = Recorded<LocalMarfa.Progress>()
        try await LocalMarfa(configuration: pinned).installPrograms(for: marfa) { again.add($0) }
        #expect(again.all.contains(.installing(release: report.release)))
        let upgraded = try await local.upgrade(marfa)
        #expect(!upgraded.changed && upgraded.release == report.release)
        guard case .installed(_, let afterUpgrade) = try await local.status() else {
            Issue.record("the install is not there")
            return
        }
        #expect(afterUpgrade.running && afterUpgrade.answering)

        let removed = try await local.remove(marfa)
        #expect(removed.kept.isEmpty && removed.keptFor.isEmpty && removed.deleted.contains("marfa-server"))
        let programs = try FileManager.default.contentsOfDirectory(atPath: settings.programs.plainPath)
        #expect(programs.contains("marfa"))
        #expect(!programs.contains("marfa-server") && !programs.contains("cloudflared"))
        #expect(FileManager.default.fileExists(atPath: settings.serverFolder.appending(path: "marfa.env").plainPath))
        #expect(try await local.status() == .removedKeepingData)
        guard case .unreachable = await (try Server(url: address, key: "")).checkAddress(timeout: .seconds(2)) else {
            Issue.record("the server still answers")
            return
        }
    }
}
#endif
