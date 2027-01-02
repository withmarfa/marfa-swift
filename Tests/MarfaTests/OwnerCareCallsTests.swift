import Foundation
import MarfaTestSupport
import MarfaTypes
import Synchronization
import Testing

@testable import Marfa
@testable import MarfaAPI

private let hash = "sha256:" + String(repeating: "a", count: 64)

extension MarfaError {
    fileprivate var isInvalid: Bool {
        if case .invalid = self { return true }
        return false
    }
}

private func scratchFile() -> URL {
    let folder = TestRun.folder.appendingPathComponent("owner-calls-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent("file")
}

private let backupJSON =
    "{\"name\":\"b1\",\"instance_id\":\"\(ownerInstance)\",\"created_at\":\"2026-12-01T10:00:00.000Z\",\"size_bytes\":4096}"

@Suite(.timeLimit(.minutes(1)))
struct OwnerMaintenanceTests {
    @Test func attentionKeepsAKindAnOlderBuildDoesNotKnow() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerOK(
                "{\"data\":[{\"kind\":\"backup\",\"reference\":\"r\",\"title\":\"t\",\"description\":\"d\"},"
                    + "{\"kind\":\"quota\",\"reference\":\"q\",\"title\":\"t\",\"description\":\"d\"}]}")
        }
        try await withOwnerServer(scripted) { server in
            let kinds = try await server.attention().map(\.kind)
            #expect(kinds == [.backup, .other("quota")])
        }
        let none = ScriptedAuthServer { _ in ownerOK("{\"data\":[]}") }
        try await withOwnerServer(none) { server in
            let items = try await server.attention()
            #expect(items.isEmpty)
        }
    }

    @Test func attentionGivesTheSettingsThatClearAnEntry() async throws {
        let entry = #""kind":"backup","reference":"r","title":"t","description":"d""#
        let scripted = ScriptedAuthServer { _ in
            ownerOK(
                "{\"data\":[{\(entry),\"settings\":[\"backup_path\",\"object_store_bucket\"]},"
                    + "{\(entry)},{\(entry),\"settings\":null}]}")
        }
        try await withOwnerServer(scripted) { server in
            let settings = try await server.attention().map(\.settings)
            #expect(settings == [["backup_path", "object_store_bucket"], [], []])
        }
    }

    @Test func auditPagesEndAtANullCursorAndAnEmptyListReadsAsEmpty() async throws {
        let entry = """
            {"id":"a1","created_at":"2026-12-01T10:00:00.000Z","actor":{"kind":"passkey","id":"s1","name":"Ann"},
             "key_id":null,"action":"config.update","resource_type":"config","resource_id":null,"client_ip":null,
             "details":{"keys":["name"]}}
            """
        let scripted = ScriptedAuthServer { request in
            request.query?.contains("cursor=c1") == true
                ? ownerOK("{\"data\":[],\"next_cursor\":null}")
                : ownerOK("{\"data\":[\(entry)],\"next_cursor\":\"c1\"}")
        }
        try await withOwnerServer(scripted) { server in
            let first = try await server.auditLog(AuditFilter(action: "config.update"), limit: 50)
            #expect(first.entries.count == 1 && first.next == "c1")
            #expect(first.entries[0].actor == .signIn(kind: .other("passkey"), id: "s1", name: "Ann"))
            #expect(first.entries[0].createdAt == Date(timeIntervalSince1970: 1_796_119_200))
            let query = try #require(scripted.requests.first?.query)
            #expect(query.contains("action=config.update") && query.contains("limit=50"))
            let last = try await server.auditLog(after: "c1")
            #expect(last.entries.isEmpty && last.next == nil)
            #expect(await ownerFailure { try await server.auditLog(limit: 201) }?.isInvalid == true)
            #expect(await ownerFailure { try await server.auditLog(limit: 0) }?.isInvalid == true)
            #expect(scripted.requests.count == 2)
        }
    }

    @Test func aListThatCannotAskForAnotherPageRefusesToPassOffAShortOne() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"data\":[],\"next_cursor\":\"more\"}") }
        try await withOwnerServer(scripted) { server in
            guard case .decoding? = await ownerFailure({ try await server.housekeepingJobs() }) else {
                Issue.record("a named next page read as a whole answer")
                return
            }
            guard case .decoding? = await ownerFailure({ try await server.backups() }) else {
                Issue.record("a named next page read as a whole answer")
                return
            }
            guard case .decoding? = await ownerFailure({ try await server.keptConnectorSources() }) else {
                Issue.record("a named next page read as a whole answer")
                return
            }
        }
        let end = ScriptedAuthServer { _ in ownerOK("{\"data\":[],\"next_cursor\":null}") }
        try await withOwnerServer(end) { server in
            let jobs = try await server.housekeepingJobs()
            let backups = try await server.backups()
            #expect(jobs.isEmpty && backups.isEmpty)
        }
    }

    @Test func theUnusedFilesComePageByPageWithTheTotalsOfTheWholeList() async throws {
        let hash = "sha256:" + String(repeating: "a", count: 64)
        @Sendable func page(_ next: String, found: String) -> String {
            "{\"data\":[{\"hash\":\"\(hash)\",\"mime_type\":\"image/png\",\"size_bytes\":9,\"reported_at\":\"2026-12-01T10:00:00Z\"}],"
                + "\"next_cursor\":\(next),\"count\":2,\"size_bytes\":18,\"found_at\":\(found)}"
        }
        let scripted = ScriptedAuthServer { request in
            request.query?.contains("cursor=c1") == true
                ? ownerOK(page("null", found: "\"2026-12-01T10:00:00Z\""))
                : ownerOK(page("\"c1\"", found: "null"))
        }
        try await withOwnerServer(scripted) { server in
            let first = try await server.blobOrphans(limit: 1)
            #expect(first.next == "c1" && first.count == 2 && first.size == 18 && first.foundAt == nil)
            let last = try await server.blobOrphans(after: first.next, limit: 1)
            #expect(last.next == nil && last.foundAt != nil && last.orphans.count == 1)
            #expect(scripted.requests.first?.query?.contains("limit=1") == true)
            guard case .invalid? = await ownerFailure({ try await server.blobOrphans(limit: 201) }) else {
                Issue.record("a limit over 200 was sent")
                return
            }
        }
    }

    @Test func housekeepingRunsAreRefusedWithTypedCases() async throws {
        let scripted = ScriptedAuthServer { request in
            switch request.path {
            case "/housekeeping/ghost/run": ownerRefused(404, "housekeeping_job_not_found")
            case "/housekeeping/busy/run": ownerRefused(409, "housekeeping_job_running")
            case "/housekeeping/slow/run": ownerRefused(429, "rate_limited", headers: ["Retry-After": "7"])
            default:
                ownerOK(
                    "{\"name\":\"trash\",\"started_at\":\"2026-12-01T10:00:00Z\",\"finished_at\":\"2026-12-01T10:00:01Z\","
                        + "\"outcome\":\"exploded\",\"result\":null,\"error\":\"boom\"}")
            }
        }
        try await withOwnerServer(scripted) { server in
            #expect(
                await ownerFailure { try await server.runHousekeeping("ghost") }?.ownerRefusal
                    == .housekeepingJobNotFound)
            #expect(
                await ownerFailure { try await server.runHousekeeping("busy") }?.ownerRefusal == .housekeepingJobRunning
            )
            guard
                case .rateLimited(_, _, let wait, _)? = await ownerFailure({ try await server.runHousekeeping("slow") })
            else {
                Issue.record("a 429 was not a rate limit")
                return
            }
            #expect(wait == 7)
            let run = try await server.runHousekeeping("trash")
            #expect(run.outcome == .other("exploded") && run.error == "boom")
            #expect(await ownerFailure { try await server.runHousekeeping("Bad Name") }?.isInvalid == true)
        }
    }

    @Test func confirmingTheClockSendsAPostAndReadsTheTimeTheServerTrusts() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("{\"confirmed_at\":\"2026-12-01T10:00:00Z\"}") }
        try await withOwnerServer(scripted) { server in
            let confirmed = try await server.confirmClock(expecting: ownerInstance)
            #expect(confirmed == Date(timeIntervalSince1970: 1_796_119_200))
            #expect(scripted.requests[0].method == "POST" && scripted.requests[0].path == "/clock/confirm")
            #expect(scripted.requests[0].headers["X-Marfa-Instance-Id"] == ownerInstance)
        }
    }

    @Test(
        arguments: [
            (409, "an_unrelated_code", OwnerRefusal?.none),
            (503, "write_contention", .writeContention),
            (409, "backup_parts_missing", .backupPartsMissing(parts: [])),
            (409, "export_entry_unrestorable", .entryUnrestorable(entry: nil)),
            (409, "link_taken", .linkTaken),
            (409, "connector_source_held", .sourceHeld(plugin: nil, keyID: nil)),
            (404, "blob_copy_not_found", .blobCopyNotFound),
            (409, "copy_held_by_backup", .copyHeldByBackup),
            (409, "sign_in_address_check_failed", .signInAddressCheckFailed(reason: nil)),
            (409, "no_public_listener", .noPublicListener),
            (409, "type_has_subtypes", .typeHasSubtypes),
        ])
    func eachRefusalCodeIsTyped(status: Int, code: String, refusal: OwnerRefusal?) async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(status, code) }
        try await withOwnerServer(scripted) { server in
            #expect(await ownerFailure { try await server.runHousekeeping("x") }?.ownerRefusal == refusal)
        }
    }

    @Test func aSourceHeldNamesItsPluginAndKey() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerRefused(409, "connector_source_held", details: ["plugin": "mail", "key_id": "k1"])
        }
        try await withOwnerServer(scripted) { server in
            #expect(
                await ownerFailure { try await server.runHousekeeping("x") }?.ownerRefusal
                    == .sourceHeld(plugin: "mail", keyID: "k1"))
        }
    }

    @Test func anUpdateWithNoneAvailableOrNoWayToApplyItIsTyped() async throws {
        let status = """
            {"release":"0.1.0","check_enabled":true,"checked_at":"2026-12-01T10:00:00Z","check_error":null,"latest":null,
             "available":false,"method":"manual","step":"Run the installer","progress":{"state":"hovering","release":null},
             "last":{"outcome":"rolled_back","release":"0.2.0","finished_at":"2026-12-01T09:00:00Z","reason":"health"}}
            """
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("GET", "/update"): ownerOK(status)
            default: ownerRefused(409, "update_not_ready")
            }
        }
        try await withOwnerServer(scripted) { server in
            let current = try await server.updateStatus()
            #expect(!current.isAvailable && current.latest == nil && current.method == .manual)
            #expect(current.progress.state == .other("hovering") && current.last?.outcome == .rolledBack)
            #expect(await ownerFailure { try await server.startUpdate() }?.ownerRefusal == .updateNotReady)
        }
        let unable = ScriptedAuthServer { _ in
            ownerRefused(409, "update_unavailable", details: ["release": "0.2.0", "step": "Run the installer"])
        }
        try await withOwnerServer(unable) { server in
            #expect(
                await ownerFailure { try await server.startUpdate() }?.ownerRefusal
                    == .updateUnavailable(release: "0.2.0", step: "Run the installer"))
        }
    }

    @Test func anEmptyBodyAnswerIsAReadingErrorNotACrash() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK("[]") }
        try await withOwnerServer(scripted) { server in
            guard case .decoding? = await ownerFailure({ try await server.metrics() }) else {
                Issue.record("a malformed answer was not a decoding error")
                return
            }
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerConfigTests {
    private let config = """
        {"instance_id":"i1","name":"Home","version_recent_days":7,"backup_path":"/data/b","enforcement_revision":"r1",
         "enforcement":{"strict_mode":{"types":["x.a"]}},"secrets_set":["heartbeat_url"],"future_setting":{"a":1},
         "telemetry_enabled":false,"addresses":["https://a.example"]}
        """

    @Test func theServerTakesAChangeOfEveryKnownSetting() {
        let unknown = KnownSettings.names.filter {
            Operations.UpdateConfig.Input.Body.JsonPayload.CodingKeys(rawValue: $0) == nil
        }
        #expect(unknown.isEmpty)
    }

    @Test func aConfigReadsTypedAndKeepsWhatItDoesNotKnow() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(config) }
        try await withOwnerServer(scripted) { server in
            let read = try await server.config()
            #expect(read[.versionRecentDays] == 7 && read[.name] == "Home" && read[.telemetryEnabled] == false)
            #expect(read[.addresses] == ["https://a.example"] && read[.versionMaxVersions] == nil)
            #expect(read.enforcement.strictMode == ["x.a"] && read.enforcementRevision == "r1")
            #expect(read.secretsSet == ["heartbeat_url"])
            #expect(read.otherSettings.keys == ["future_setting"])
            #expect(
                ConfigKey<String>.backupPath.needsRecentSignIn && !ConfigKey<Int>.versionRecentDays.needsRecentSignIn)
            #expect(ConfigKey<String>.heartbeatUrl.isSecret)
        }
    }

    @Test func aChangeSendsOnlyWhatItNamesAndAClearGoesOutAsNull() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(config) }
        try await withOwnerServer(scripted) { server in
            var change = ConfigChange()
            change.set(.versionRecentDays, to: 9)
            change.clear(.name)
            #expect(!change.needsRecentSignIn)
            _ = try await server.updateConfig(change, expecting: ownerInstance)
            var replacement = change
            replacement.set(.backupPath, to: "/x")
            #expect(replacement.needsRecentSignIn)
            _ = try await server.replaceConfig(replacement)
            #expect(scripted.requests[0].method == "PATCH" && scripted.requests[1].method == "PUT")
            #expect(scripted.requests[0].json as NSDictionary == ["version_recent_days": 9, "name": NSNull()])
            #expect(scripted.requests[1].json as NSDictionary == ["version_recent_days": 9, "backup_path": "/x"])
            #expect(scripted.requests[0].headers["X-Marfa-Instance-Id"] == ownerInstance)
        }
    }

    @Test func aGatedSettingNeedsAFreshSignInAndAKeyIsToldToUseAnApp() async throws {
        let scripted = ScriptedAuthServer { request in
            request.json["backup_path"] != nil
                ? .json(
                    401, ["error": ["code": "insufficient_user_authentication", "message": "confirm"]],
                    headers: ownerContract.merging([
                        "WWW-Authenticate": "Bearer error=\"insufficient_user_authentication\", max_age=900"
                    ]) { $1 })
                : ownerRefused(403, "app_sign_in_required")
        }
        try await withOwnerServer(scripted) { server in
            var change = ConfigChange()
            change.set(.backupPath, to: "/x")
            guard
                case .confirmationRequired(let age, _, _)? = await ownerFailure({
                    try await server.updateConfig(change)
                })
            else {
                Issue.record("a gated setting was not a confirmation challenge")
                return
            }
            #expect(age == 900)
            var other = ConfigChange()
            other.set(.name, to: "x")
            guard case .appSignInRequired? = await ownerFailure({ try await server.updateConfig(other) }) else {
                Issue.record("a key's refusal was not appSignInRequired")
                return
            }
        }
    }

    @Test func aSignInAddressMoveIsRefusedUntilConfirmedAndNamesItsConsequences() async throws {
        let scripted = ScriptedAuthServer { request in
            request.json["confirm_sign_in_address_change"] == nil
                ? ownerRefused(
                    409, "sign_in_address_change_unconfirmed",
                    details: [
                        "consequences": [
                            (["code": "passkeys_unusable", "sentence": "Passkeys stop working.", "count": 2]
                                as [String: any Sendable])
                        ]
                    ])
                : ownerRefused(409, "version_conflict")
        }
        try await withOwnerServer(scripted) { server in
            var change = ConfigChange()
            change.set(.signInAddress, to: "https://new.example")
            let first = await ownerFailure { try await server.updateConfig(change) }?.ownerRefusal
            guard case .signInAddressChangeUnconfirmed(let consequences)? = first else {
                Issue.record("an unconfirmed move was not typed")
                return
            }
            #expect(consequences.map(\.code) == [.passkeysUnusable] && consequences.first?.count == 2)
            change.confirmsSignInAddressChange = true
            #expect(
                await ownerFailure { try await server.updateConfig(change) }?.ownerRefusal
                    == .changedSinceRead(currentVersion: nil))
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerBackupTests {
    @Test func aBackupRunAndItsRefusalsAreTyped() async throws {
        let scripted = ScriptedAuthServer { request in
            switch request.path {
            case "/backups":
                request.method == "GET"
                    ? ownerOK("{\"data\":[\(backupJSON)],\"next_cursor\":null}")
                    : ownerOK(
                        "{\"outcome\":\"put\",\"backup\":\(backupJSON),\"sent_bytes\":10,\"removed\":1,\"unremoved\":0,"
                            + "\"blobs_lost\":[\"sha256:x\"],\"blobs_waiting\":2}")
            case "/backups/folder/adopt":
                ownerRefused(409, "no_backup_destination")
            default:
                ownerRefused(404, "backup_not_found")
            }
        }
        try await withOwnerServer(scripted) { server in
            let listed = try await server.backups()
            #expect(listed.first?.size == 4096 && listed.first?.instanceID == ownerInstance)
            let run = try await server.runBackup()
            #expect(run.outcome == .put && run.removed == 1 && run.blobsLost == ["sha256:x"] && run.blobsWaiting == 2)
            #expect(await ownerFailure { try await server.adoptBackupFolder() }?.ownerRefusal == .noBackupDestination)
            #expect(await ownerFailure { try await server.restoreBackup(listed[0]) }?.ownerRefusal == .backupNotFound)
            #expect(scripted.requests.last?.path == "/backups/\(ownerInstance)/b1/restore")
        }
    }

    @Test func aRestoreReadsLeniently() async throws {
        let scripted = ScriptedAuthServer { request in
            if request.path == "/backups" { return ownerOK("{\"data\":[\(backupJSON)],\"next_cursor\":null}") }
            return request.query?.contains("allow_missing_files=true") == true
                ? ownerOK(
                    "{\"imported\":3,\"edges_imported\":1.0,\"blobs_missing\":[\"sha256:x\"],"
                        + "\"enforcement_added\":[\"strict_mode\",\"newest\"],"
                        + "\"not_restored\":[{\"kind\":\"keys\",\"message\":\"Mint keys again\"},{\"kind\":\"zzz\",\"message\":\"m\"}],"
                        + "\"previous_instance\":{\"instance_id\":\"p\",\"destination\":\"folder\",\"kept_by_previous_instance\":[\"b\"],\"message\":\"m\"},"
                        + "\"backup\":{\"name\":\"b1\",\"instance_id\":\"\(ownerInstance)\"},\"future\":1}")
                : ownerRefused(409, "backup_files_missing", details: ["missing_blobs": ["sha256:x", "sha256:y"]])
        }
        try await withOwnerServer(scripted) { server in
            let summary = try #require(try await server.backups().first)
            #expect(
                await ownerFailure { try await server.restoreBackup(summary) }?.ownerRefusal
                    == .backupFilesMissing(blobs: ["sha256:x", "sha256:y"]))
            let report = try await server.restoreBackup(summary, allowMissingFiles: true)
            #expect(report.imported == 3 && report.edgesImported == 1 && report.duplicates == 0)
            #expect(report.blobsMissing == ["sha256:x"] && report.enforcementAdded == [.strictMode, .other("newest")])
            #expect(report.notRestored.map(\.kind) == [.keys, .other("zzz")])
            #expect(report.previousInstance?.keptByPreviousInstance == ["b"] && report.backup?.name == "b1")
        }
    }

    @Test func aRestoreRefusedForWantingAFreshSignInRestoresNothing() async throws {
        let scripted = ScriptedAuthServer { _ in
            .json(
                401, ["error": ["code": "insufficient_user_authentication", "message": "confirm it's you"]],
                headers: ownerContract.merging([
                    "WWW-Authenticate": "Bearer error=\"insufficient_user_authentication\", max_age=900"
                ]) { $1 })
        }
        try await withOwnerServer(scripted) { server in
            let archive = scratchFile()
            try Data(repeating: 0, count: 2048).write(to: archive)
            defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
            guard
                case .confirmationRequired(let age, _, _)? = await ownerFailure({
                    try await server.restoreArchive(from: archive)
                })
            else {
                Issue.record("an unconfirmed restore was not a confirmation challenge")
                return
            }
            #expect(age == 900 && scripted.requests.count == 1)
            let missing = scratchFile()
            guard case .io? = await ownerFailure({ try await server.restoreArchive(from: missing) }) else {
                Issue.record("a missing file was not an io error")
                return
            }
            #expect(scripted.requests.count == 1)
        }
    }

    @Test func aRestoreWhileAnotherRunsOrAStoreIsSlowIsTyped() async throws {
        let scripted = ScriptedAuthServer { request in
            request.method == "POST" && request.path == "/restore"
                ? ownerRefused(503, "write_contention", details: ["reason": "restore_running"])
                : ownerRefused(503, "blob_store_unavailable")
        }
        try await withOwnerServer(scripted) { server in
            let archive = scratchFile()
            try Data(repeating: 0, count: 1024).write(to: archive)
            defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
            #expect(
                await ownerFailure { try await server.restoreArchive(from: archive) }?.ownerRefusal == .restoreRunning)
            #expect(await ownerFailure { try await server.runBackup() }?.ownerRefusal == .storeUnavailable)
        }
    }

    private static func tarEnd() -> Data { Data(repeating: 0, count: 1024) }

    @Test func anArchiveWithNoReadableFileListIsKeptApartWhole() async throws {
        var tar = Data(repeating: 7, count: 2048)
        tar.append(Self.tarEnd())
        let body = tar
        let scripted = ScriptedAuthServer { _ in
            .raw(
                200, body,
                headers: ownerContract.merging([
                    "Content-Type": "application/x-tar", "Content-Length": String(body.count),
                ]) {
                    $1
                })
        }
        try await withOwnerServer(scripted) { server in
            let destination = scratchFile()
            defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
            let written = try await server.exportArchive(
                to: destination, filter: ArchiveFilter(type: "x.a", state: .any))
            let onDisk = try Data(contentsOf: written.savedAt)
            #expect(written.byteCount == Int64(body.count) && onDisk == body)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(written.files == .unreadable && written.missingFiles.isEmpty)
            let query = try #require(scripted.requests.first?.query)
            #expect(query.contains("format=archive") && query.contains("type=x.a") && query.contains("state=any"))
        }
    }

    @Test func aCutOffDownloadLeavesTheDestinationAsItWas() async throws {
        let whole = Data(repeating: 7, count: 4096) + Self.tarEnd()
        let cutShort = ScriptedAuthServer { _ in
            .raw(
                200, whole.prefix(3000), headers: ownerContract.merging(["Content-Length": String(whole.count)]) { $1 })
        }
        let noLength = ScriptedAuthServer { _ in .raw(200, whole.prefix(3000), headers: ownerContract) }
        for scripted in [cutShort, noLength] {
            try await withOwnerServer(scripted) { server in
                let destination = scratchFile()
                defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
                try Data("kept".utf8).write(to: destination)
                guard case .network? = await ownerFailure({ try await server.exportArchive(to: destination) }) else {
                    Issue.record("a cut-off archive did not throw a network error")
                    return
                }
                #expect(try Data(contentsOf: destination) == Data("kept".utf8))
                let beside = try FileManager.default.contentsOfDirectory(
                    atPath: destination.deletingLastPathComponent().path)
                #expect(beside == [destination.lastPathComponent])
            }
        }
    }

    @Test func aRefusedExportWritesNothingAndATextExportNeedsNoTrailer() async throws {
        let scripted = ScriptedAuthServer { request in
            request.query?.contains("format=ndjson") == true
                ? .raw(200, Data("{\"a\":1}\n".utf8), headers: ownerContract)
                : ownerRefused(409, "enforcement_unreadable")
        }
        try await withOwnerServer(scripted) { server in
            let destination = scratchFile()
            defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
            #expect(
                await ownerFailure { try await server.exportArchive(to: destination) }?.ownerRefusal
                    == .enforcementUnreadable)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            let text = try await server.exportArchive(to: destination, format: .ndjson, includingFiles: false)
            #expect(text.files == .noFileList)
            #expect(try String(contentsOf: destination, encoding: .utf8) == "{\"a\":1}\n")
            #expect(scripted.requests.last?.query?.contains("files=false") == true)
            let folder = scratchFile().appendingPathComponent("no/such/file")
            guard case .io? = await ownerFailure({ try await server.exportArchive(to: folder) }) else {
                Issue.record("a missing folder was not an io error")
                return
            }
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerBlobCloudBulkTests {
    @Test func aLinkCarriesItsExpiryAndTheHashIsCheckedBeforeSending() async throws {
        let scripted = ScriptedAuthServer { request in
            request.path.hasSuffix("/url")
                ? ownerOK("{\"url\":\"https://files.example/x?sig=1\",\"ttl_seconds\":604800}")
                : ownerRefused(404, "blob_not_found")
        }
        try await withOwnerServer(scripted) { server in
            let before = Date()
            let link = try await server.blobLink(hash, lifetime: .seconds(10_000_000))
            #expect(link.lifetime == .seconds(604_800) && link.url.host() == "files.example")
            #expect(link.expiresAt >= before.addingTimeInterval(604_800))
            #expect(scripted.requests[0].query == "ttl_seconds=10000000")
            #expect(await ownerFailure { try await server.blobLink("abc") }?.isInvalid == true)
            #expect(await ownerFailure { try await server.blobLink(hash, lifetime: .seconds(0)) }?.isInvalid == true)
            #expect(scripted.requests.count == 1)
            scripted.answer { _ in ownerRefused(404, "blob_not_found") }
            #expect(await ownerFailure { try await server.blobLink(hash) }?.ownerRefusal == .blobNotFound)
        }
    }

    @Test func copiesStoresAndOrphansReadAndACopyDeletionIsRefusedByRule() async throws {
        let scripted = ScriptedAuthServer { request in
            switch (request.method, request.path) {
            case ("DELETE", _): ownerRefused(409, "copies_below_minimum")
            case (_, let path) where path.hasSuffix("/copies"):
                ownerOK(
                    "{\"data\":[{\"store_id\":\"s1\",\"kind\":\"tape\",\"detached\":false,\"recorded_at\":\"2026-12-01T10:00:00Z\",\"verified_at\":null}],\"next_cursor\":null}"
                )
            case (_, "/blobs/stores"):
                ownerOK(
                    "{\"data\":[{\"id\":\"s1\",\"kind\":\"disk\",\"locator\":\"/blobs\",\"attached_at\":\"2026-12-01T10:00:00Z\",\"detached_at\":null,\"error\":null}],\"next_cursor\":null,\"min_copies\":2}"
                )
            default:
                ownerOK(
                    "{\"data\":[{\"hash\":\"\(hash)\",\"mime_type\":\"image/png\",\"size_bytes\":9,\"reported_at\":\"2026-12-01T10:00:00Z\"}],\"next_cursor\":null,\"count\":1,\"size_bytes\":9,\"found_at\":null}"
                )
            }
        }
        try await withOwnerServer(scripted) { server in
            let copies = try await server.blobCopies(hash)
            #expect(copies.first?.kind == .other("tape") && copies.first?.verifiedAt == nil)
            #expect(try await server.blobStores().minCopies == 2)
            #expect(try await server.blobOrphans().orphans.first?.size == 9)
            #expect(
                await ownerFailure { try await server.deleteBlobCopy(hash, in: "s1") }?.ownerRefusal
                    == .copiesBelowMinimum)
            #expect(
                scripted.requests.last?.path == "/blobs/\(hash.replacingOccurrences(of: ":", with: "%3A"))/copies/s1"
                    || scripted.requests.last?.path.hasSuffix("/copies/s1") == true)
        }
    }

    @Test func theCloudLinkReadsEveryStateAndKeepsAnUnknownOne() async throws {
        let linking = """
            {"state":"linking","linking":{"user_code":"ABCD","approval_url":"https://cloud.example/approve","expires_at":"2026-12-01T10:15:00Z"}}
            """
        let linked = """
            {"state":"hibernating","name":"home","address":"https://home.cloud.example","linked_at":"2026-12-01T10:00:00Z",
             "connector":{"state":"connected","since":"2026-12-01T10:00:00Z"},
             "sign_in_address":{"state":"waiting","address":"https://home.cloud.example",
              "next_step":{"request":{"method":"PATCH","path":"/config","body":{"sign_in_address":"https://home.cloud.example","confirm_sign_in_address_change":true}},"command":"marfa config"}}}
            """
        let scripted = ScriptedAuthServer { request in
            switch request.method {
            case "POST":
                request.json["sign_in_address"] == nil
                    ? ownerRefused(409, "cloud_link_exists") : ownerOK(linking, status: 201)
            case "DELETE": ownerOK("{\"state\":\"not_linked\",\"service_told\":false}")
            default: ownerOK(linked)
            }
        }
        try await withOwnerServer(scripted) { server in
            let read = try await server.cloudLink()
            #expect(read.state == .other("hibernating") && read.connector?.state == .connected)
            #expect(read.signInAddress?.nextStep?.command == "marfa config")
            let started = try await server.startCloudLink(signInAddress: .keep)
            #expect(started.approval?.userCode == "ABCD" && started.state == .linking)
            #expect(await ownerFailure { try await server.startCloudLink() }?.ownerRefusal == .cloudLinkExists)
            #expect(try await server.unlinkCloud(confirmingSignInAddressChange: true) == false)
            #expect(scripted.requests.last?.query == "confirm_sign_in_address_change=true")
        }
        let down = ScriptedAuthServer { _ in ownerRefused(503, "cloud_unavailable", details: ["reason": "unreachable"])
        }
        try await withOwnerServer(down) { server in
            #expect(
                await ownerFailure { try await server.startCloudLink() }?.ownerRefusal
                    == .cloudUnavailable(reason: "unreachable"))
        }
    }

    private let job = """
        {"id":"j1","action":"transition","status":"%@","matched":3,"processed":3,"succeeded":3,"errored":0,
         "started_at":"2026-12-01T10:00:00Z","finished_at":"2026-12-01T10:00:02Z"}
        """

    private func jobJSON(_ status: String) -> String { job.replacingOccurrences(of: "%@", with: status) }

    @Test func aPreviewAndAJobAreToldApartAndTheBodyCarriesTheAction() async throws {
        let scripted = ScriptedAuthServer { request in
            request.json["dry_run"] as? Bool == true
                ? ownerOK(
                    "{\"action\":\"purge\",\"matched\":2,\"succeeded\":0,\"errored\":0,\"dry_run\":true,\"ids\":[\"a\",\"b\"]}"
                )
                : ownerOK(jobJSON("queued"), status: 202)
        }
        try await withOwnerServer(scripted) { server in
            let preview = try await server.previewBulkAction(
                .purge(confirmed: false), matching: BulkFilter(state: .trashed, tags: ["x"]))
            #expect(preview.isDryRun && preview.ids == ["a", "b"])
            let sent = scripted.requests[0].json
            #expect(sent["action"] as? String == "purge" && sent["confirm"] == nil)
            #expect((sent["filter"] as? NSDictionary) == ["state": "trashed", "tags": ["x"]])
            let started = try await server.startBulkAction(
                .purge(confirmed: true, expectedIDs: ["a"]), idempotencyKey: "k1")
            #expect(started.id == "j1" && started.status == .queued && !started.isFinished)
            #expect(scripted.requests[1].json["confirm"] as? String == "PURGE")
            #expect(scripted.requests[1].headers["Idempotency-Key"] == "k1")
            #expect(
                await ownerFailure { try await server.startBulkAction(.updateTags(add: [], remove: [])) }?.isInvalid
                    == true)
            #expect(
                await ownerFailure { try await server.startBulkAction(.transition(to: .archived), maxItems: 0) }?
                    .isInvalid
                    == true)
        }
    }

    @Test func aBulkActionSendsAZoneOnlyForARelativeDateOrANamedOne() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(400, "validation_error") }
        try await withOwnerServer(scripted) { server in
            for filter in [
                BulkFilter(expression: "properties.due_at lt today"),
                BulkFilter(expression: "properties.due_at lt today", timeZone: TimeZone(identifier: "Asia/Tokyo")),
                BulkFilter(expression: "properties.done eq true"),
            ] {
                let archive = BulkAction.transition(to: .archived)
                _ = await ownerFailure { try await server.previewBulkAction(archive, matching: filter) }
                _ = await ownerFailure { try await server.startBulkAction(archive, matching: filter) }
            }
            let zones = scripted.requests.map { ($0.json["filter"] as? [String: Any])?["time_zone"] as? String }
            let device = try Server.deviceTimeZone
            #expect(zones == [device, device, "Asia/Tokyo", "Asia/Tokyo", nil, nil])
        }
    }

    @Test func aServerCountsAViewsGroupsInTheDevicesZoneUnlessOneIsNamed() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(#"{"groups":[]}"#) }
        try await withOwnerServer(scripted) { server in
            let view = ItemID.make()
            _ = try await server.groups(ofView: view)
            _ = try await server.groups(ofView: view, timeZone: TimeZone(identifier: "Asia/Tokyo"))
            let sent = scripted.requests.map { $0.query?.removingPercentEncoding }
            #expect(sent == ["time_zone=\(try Server.deviceTimeZone)", "time_zone=Asia/Tokyo"])
        }
    }

    @Test func bulkRefusalsAreTyped() async throws {
        let scripted = ScriptedAuthServer { request in
            switch request.json["max_items"] as? Int {
            case 1?: ownerRefused(400, "bulk_cap_exceeded", details: ["cap": 1])
            case 2?: ownerRefused(422, "idempotency_key_reused")
            default: ownerRefused(400, "bulk_confirmation_required")
            }
        }
        try await withOwnerServer(scripted) { server in
            #expect(
                await ownerFailure { try await server.startBulkAction(.purge(confirmed: false)) }?.ownerRefusal
                    == .purgeNotConfirmed)
            #expect(
                await ownerFailure { try await server.startBulkAction(.purge(confirmed: true), maxItems: 1) }?
                    .ownerRefusal
                    == .bulkCapExceeded(cap: 1))
            #expect(
                await ownerFailure {
                    try await server.startBulkAction(.purge(confirmed: true), maxItems: 2, idempotencyKey: "k")
                }?.ownerRefusal == .idempotencyKeyReused)
        }
    }

    @Test func aJobFinishingOrBeingCanceledWhilePolledEndsTheWait() async throws {
        let polls = Mutex(0)
        let scripted = ScriptedAuthServer { request in
            if request.method == "POST" { return ownerOK(jobJSON("canceled")) }
            return polls.withLock {
                $0 += 1
                return $0 < 3 ? ownerOK(jobJSON("in_progress")) : ownerOK(jobJSON($0 == 3 ? "canceled" : "completed"))
            }
        }
        try await withOwnerServer(scripted) { server in
            let queued = try await server.bulkJob("j1")
            #expect(queued.status == .inProgress)
            let finished = try await server.finishedBulkJob(queued, pollingEvery: .milliseconds(5))
            #expect(finished.status == .canceled && finished.isFinished && polls.withLock { $0 } == 3)
            #expect(try await server.cancelBulkJob("j1").status == .canceled)
            #expect(scripted.requests.last?.path == "/items/bulk-actions/jobs/j1/cancel")
            scripted.answer { _ in ownerRefused(404, "bulk_job_not_found") }
            #expect(await ownerFailure { try await server.bulkJob("nope") }?.ownerRefusal == .bulkJobNotFound)
        }
    }

    @Test func aWaitStopsWhenItsTaskIsCanceledAndTheJobGoesOn() async throws {
        let scripted = ScriptedAuthServer { _ in ownerOK(jobJSON("in_progress")) }
        try await withOwnerServer(scripted) { server in
            let running = try await server.bulkJob("j1")
            let waiting = Task { try await server.finishedBulkJob(running, pollingEvery: .seconds(30)) }
            waiting.cancel()
            do {
                _ = try await waiting.value
                Issue.record("a canceled wait finished")
            } catch let error as MarfaError {
                guard case .canceled = error else {
                    Issue.record("a canceled wait threw \(error)")
                    return
                }
            }
            #expect(scripted.requests.allSatisfy { $0.method == "GET" })
        }
    }

    @Test func emptyingTheTrashReadsOnePageAtATimeAndNamesWhatStayed() async throws {
        let scripted = ScriptedAuthServer { request in
            request.query?.contains("cursor=c1") == true
                ? ownerOK("{\"purged\":0,\"failures\":[],\"next_cursor\":null}")
                : ownerOK(
                    "{\"purged\":5,\"failures\":[{\"id\":\"i1\",\"code\":\"internal_error\",\"message\":\"m\",\"details\":{\"write_outcome\":\"unknown\"}},"
                        + "{\"id\":\"i2\",\"code\":\"version_conflict\",\"message\":\"m\"}],\"next_cursor\":\"c1\"}")
        }
        try await withOwnerServer(scripted) { server in
            let first = try await server.emptyTrash()
            #expect(first.purged == 5 && first.next == "c1")
            #expect(first.failures.map(\.outcomeIsUnknown) == [true, false])
            let last = try await server.emptyTrash(after: "c1")
            #expect(last.purged == 0 && last.failures.isEmpty && last.next == nil)
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OwnerCareReviewTests {
    @Test func anUploadThatGetsAnUnrecognisedAnswerReportsAWriteWasSent() async throws {
        let scripted = ScriptedAuthServer { _ in .raw(200, Data("{}".utf8)) }
        try await withOwnerServer(scripted) { server in
            let archive = scratchFile()
            try Data(repeating: 0, count: 1024).write(to: archive)
            defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
            guard
                case .contractMismatch(_, _, _, let writeSent, _, _)? = await ownerFailure({
                    try await server.restoreArchive(from: archive)
                })
            else {
                Issue.record("an unrecognised answer to a restore was not a contract mismatch")
                return
            }
            #expect(writeSent)
            let destination = scratchFile()
            defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
            guard
                case .contractMismatch(_, _, _, let readSent, _, _)? = await ownerFailure({
                    try await server.exportArchive(to: destination)
                })
            else {
                Issue.record("an unrecognised answer to an export was not a contract mismatch")
                return
            }
            #expect(!readSent)
        }
    }

    @Test func aWaitStopsAtAJobStatusThisBuildDoesNotKnow() async throws {
        let job = """
            {"id":"j1","action":"transition","status":"paused","matched":3,"processed":1,"succeeded":1,"errored":0,
             "started_at":"2026-12-01T10:00:00Z"}
            """
        let scripted = ScriptedAuthServer { _ in ownerOK(job) }
        try await withOwnerServer(scripted) { server in
            let unknown = try await server.bulkJob("j1")
            #expect(unknown.status == .other("paused") && !unknown.isFinished)
            let answered = try await server.finishedBulkJob(unknown, pollingEvery: .milliseconds(5))
            #expect(answered.status == .other("paused"))
            #expect(scripted.requests.count == 1)
        }
    }

    @Test func aBlobLinkNeverPrintsItsAddress() async throws {
        let scripted = ScriptedAuthServer { _ in
            ownerOK("{\"url\":\"https://files.example/x?sig=topsecretsig\",\"ttl_seconds\":60}")
        }
        try await withOwnerServer(scripted) { server in
            let link = try await server.blobLink(hash)
            var dumped = ""
            dump(link, to: &dumped)
            for text in [String(describing: link), String(reflecting: link), "\(link)", dumped] {
                #expect(!text.contains("topsecretsig") && !text.contains("files.example"))
            }
            #expect(link.url.query == "sig=topsecretsig")
        }
    }

    @Test func aConfigChangeNeverPrintsASecretValueAndGatesEveryStepUpSetting() {
        var change = ConfigChange()
        change.set(.heartbeatUrl, to: "https://beat.example/hunter2")
        change.set(.otelExporterOtlpHeaders, to: "authorization=hunter2")
        change.set(.versionRecentDays, to: 9)
        var dumped = ""
        dump(change, to: &dumped)
        for text in [String(describing: change), String(reflecting: change), "\(change)", dumped] {
            #expect(!text.contains("hunter2") && !text.contains("beat.example"))
            #expect(text.contains("version_recent_days") && text.contains("9"))
        }
        #expect(!change.needsRecentSignIn)

        for key in [
            ConfigKey<Bool>.allowPrivateAddresses.name, ConfigKey<Bool>.objectStorePathStyle.name,
            ConfigKey<String>.backupPath.name, ConfigKey<String>.signInAddress.name,
            ConfigKey<String>.objectStoreAccessKeyId.name, ConfigKey<String>.objectStoreBucket.name,
            ConfigKey<String>.objectStoreEndpoint.name, ConfigKey<String>.objectStorePrefix.name,
            ConfigKey<String>.objectStoreRegion.name,
        ] {
            #expect(KnownSettings.needingRecentSignIn.contains(key))
        }
        var moving = ConfigChange()
        moving.set(.signInAddress, to: "https://marfa.example")
        #expect(moving.needsRecentSignIn && ConfigKey<String>.signInAddress.needsRecentSignIn)
        #expect(!ConfigKey<String>.objectStoreSecretAccessKey.needsRecentSignIn)
        #expect(ConfigKey<String>.heartbeatUrl.isSecret && !ConfigKey<String>.name.isSecret)
    }
}
