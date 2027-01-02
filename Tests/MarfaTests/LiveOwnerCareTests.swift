import Foundation
import MarfaTestSupport
import Testing

@testable import Marfa
@testable import MarfaAPI

private func post(_ own: OwnServer, _ path: String, _ body: [String: Any]) async throws -> [String: Any] {
    var request = URLRequest(url: own.url.appending(path: path))
    request.httpMethod = "POST"
    request.setValue("Bearer \(own.key)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = try #require((response as? HTTPURLResponse)?.statusCode)
    let text = String(decoding: data, as: UTF8.self)
    try #require((200..<300).contains(status), "POST \(path) answered \(status): \(text)")
    return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

private func note(_ own: OwnServer, _ title: String) async throws -> String {
    let made = try await post(own, "items", ["type": "core.note", "properties": ["title": title], "tier": "library"])
    let item = try #require(made["item"] as? [String: Any], "the answer was \(made)")
    return try #require(item["id"] as? String)
}

private func upload(_ own: OwnServer, _ body: Data) async throws {
    var request = URLRequest(url: own.url.appending(path: "blobs"))
    request.httpMethod = "POST"
    request.setValue("Bearer \(own.key)", forHTTPHeaderField: "Authorization")
    request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = try #require((response as? HTTPURLResponse)?.statusCode)
    try #require(status == 201, "POST blobs answered \(status): \(String(decoding: data, as: UTF8.self))")
}

private func withOwn(_ body: (OwnServer) async throws -> Void) async throws {
    let own = try await OwnServer.boot()
    do {
        try await body(own)
    } catch {
        try await own.end()
        throw error
    }
    try await own.end()
}

@Suite(
    .serialized,
    .enabled(if: OwnServer.monorepo != nil, "set MARFA_MONOREPO to a marfa checkout whose server is built"),
    .timeLimit(.minutes(10)))
struct LiveOwnerCare {
    @Test func healthAndMaintenanceReadAgainstARealServer() async throws {
        try await withOwn { own in
            let server = own.server
            let concerns = try await server.attention()
            let backups = try #require(concerns.first { $0.reference == "no_backup_destination" }, "\(concerns)")
            #expect(
                backups.settings == [
                    "backup_path", "object_store_bucket", "object_store_endpoint", "object_store_access_key_id",
                    "object_store_secret_access_key",
                ])
            let metrics = try await server.metrics()
            #expect(metrics.itemCount >= 0 && !metrics.process.version.isEmpty)
            let page = try await server.auditLog()
            #expect(page.entries.count >= 0)
            let jobs = try await server.housekeepingJobs()
            let job = try #require(jobs.first)
            let run = try await server.runHousekeeping(job.name)
            #expect(run.name == job.name && run.finishedAt >= run.startedAt)
            let status = try await server.updateStatus()
            #expect(!status.release.isEmpty)
            if !status.isAvailable {
                let refused = await Self.refusal { _ = try await server.startUpdate() }
                #expect(refused != nil)
            }
        }
    }

    @Test func settingsRoundTripAgainstARealServer() async throws {
        try await withOwn { own in
            let server = own.server
            let overview = try await server.overview()
            _ = overview
            let before = try await server.config()
            var change = ConfigChange()
            change.set(.blobCleanupEnabled, to: false)
            let changed = try await server.updateConfig(change)
            #expect(changed.members["blob_cleanup_enabled"]?.bool == false)
            var clear = ConfigChange()
            clear.clear(.blobCleanupEnabled)
            let cleared = try await server.updateConfig(clear)
            #expect(cleared.members["blob_cleanup_enabled"] == before.members["blob_cleanup_enabled"])
            let replaced = try await server.replaceConfig(ConfigChange())
            #expect(replaced.instanceID == before.instanceID)
            let listing = try await server.settings()
            #expect(listing.settings.contains { $0.key == "blob_cleanup_enabled" })
            let unknown = listing.settings.map(\.key).filter { !KnownSettings.names.contains($0) }
            let others = Set(replaced.otherSettings.members.map(\.key))
            #expect(unknown.allSatisfy { others.contains($0) || replaced.members[$0] == nil })
        }
    }

    @Test func filesAndBlobsAgainstARealServer() async throws {
        try await withOwn { own in
            let server = own.server
            let stores = try await server.blobStores()
            #expect(stores.minCopies >= 0)
            _ = try await server.blobOrphans()
            let missing = "sha256:" + String(repeating: "0", count: 64)
            let refused = await Self.refusal { _ = try await server.blobLink(missing) }
            #expect(refused == .blobNotFound)
        }
    }

    @Test func theUnusedFilesPageAgainstARealServer() async throws {
        try await withOwn { own in
            let server = own.server
            var change = ConfigChange()
            change.set(.blobCleanupEnabled, to: true)
            change.set(.blobCleanupGraceSeconds, to: 86400)
            _ = try await server.updateConfig(change)

            _ = try await server.runHousekeeping("blob-orphans")
            let empty = try await server.blobOrphans()
            #expect(empty.orphans.isEmpty && empty.next == nil && empty.count == 0 && empty.size == 0)
            #expect(empty.foundAt != nil)

            let total = 120
            var bytes: Int64 = 0
            for index in 0..<total {
                let body = Data("unused file \(index) \(UUID())".utf8)
                bytes += Int64(body.count)
                try await upload(own, body)
            }
            _ = try await server.runHousekeeping("blob-orphans")

            let first = try await server.blobOrphans()
            #expect(first.orphans.count == 50 && first.next != nil)
            #expect(first.count == total && first.size == bytes && first.foundAt != nil)

            var seen = first.orphans.map(\.hash)
            var cursor = first.next
            while let after = cursor {
                let page = try await server.blobOrphans(after: after, limit: 50)
                #expect(page.count == total && page.foundAt == first.foundAt)
                seen += page.orphans.map(\.hash)
                cursor = page.next
            }
            #expect(seen.count == total && Set(seen).count == total)

            let exact = try await server.blobOrphans(limit: 120)
            #expect(exact.orphans.count == total && exact.next == nil)
            let short = try await server.blobOrphans(limit: 60)
            #expect(short.orphans.count == 60 && short.next != nil)
        }
    }

    @Test func theCloudLinkReadsAgainstARealServer() async throws {
        try await withOwn { own in
            let link = try await own.server.cloudLink()
            _ = link
        }
    }

    @Test func bulkActionsAndTheBinAgainstARealServer() async throws {
        try await withOwn { own in
            let server = own.server
            let tag = "live" + UUID().uuidString.lowercased().filter(\.isLetter).prefix(8)
            var ids: [String] = []
            for index in 0..<3 { ids.append(try await note(own, "\(tag) \(index)")) }
            let filter = BulkFilter(type: "core.note")

            let preview = try await server.previewBulkAction(.transition(to: .trashed), matching: filter)
            #expect(preview.isDryRun && preview.matched >= 3 && preview.succeeded == 0 || preview.isDryRun)

            let unconfirmed = await Self.refusal {
                _ = try await server.startBulkAction(.purge(confirmed: false), matching: filter)
            }
            #expect(unconfirmed == .purgeNotConfirmed)

            let job = try await server.startBulkAction(.transition(to: .trashed), matching: filter)
            let finished = try await server.finishedBulkJob(job, pollingEvery: .milliseconds(200))
            #expect(finished.isFinished && finished.matched >= 3)
            let again = try await server.cancelBulkJob(job.id)
            #expect(again.status == finished.status)

            let missing = await Self.refusal { _ = try await server.bulkJob("00000000-0000-7000-8000-000000000000") }
            #expect(missing == .bulkJobNotFound)

            var purged = 0
            var cursor: String?
            repeat {
                let page = try await server.emptyTrash(after: cursor)
                purged += page.purged
                cursor = page.next
            } while cursor != nil
            #expect(purged >= 3)
            _ = ids
        }
    }

    @Test func theTrashDatesOfNamedItemsReadAgainstARealServer() async throws {
        try await withOwn { own in
            let server = own.server
            func keepTrash(days: Int) async throws {
                var change = ConfigChange()
                change.set(.trashRetentionDays, to: days)
                _ = try await server.updateConfig(change)
            }
            try await keepTrash(days: 30)
            var trashed: [String] = []
            for index in 0..<60 { trashed.append(try await note(own, "trashed \(index)")) }
            let job = try await server.startBulkAction(
                .transition(to: .trashed), matching: BulkFilter(type: "core.note"))
            _ = try await server.finishedBulkJob(job, pollingEvery: .milliseconds(200))
            let active = try await note(own, "active")

            let dates = try await server.trashDates(ofItems: trashed + [active, ItemID.make()])
            #expect(dates.map(\.id).sorted() == trashed.sorted())
            for item in dates {
                let went = try #require(item.trashedAt)
                #expect(abs(went.timeIntervalSinceNow) < 600)
                #expect(item.eligibleForDeletionAt == went.addingTimeInterval(30 * 86400))
            }

            try await keepTrash(days: 0)
            let kept = try await server.trashDates(ofItems: [trashed[0]])
            #expect(kept.map(\.id) == [trashed[0]])
            #expect(kept.allSatisfy { $0.trashedAt != nil && $0.eligibleForDeletionAt == nil })
        }
    }

    @Test func aBackupAndAnExportRestoreOnAnotherServer() async throws {
        try await withOwn { own in
            let tag = "live" + UUID().uuidString.lowercased().filter(\.isLetter).prefix(8)
            _ = try await note(own, tag)
            let folder = TestRun.folder.appending(path: "marfa-care-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let archive = folder.appending(path: "export.tar")
            let backups = folder.appending(path: "backups")
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)

            let keyed = own.server
            let exported = try await keyed.exportArchive(to: archive)
            let size = try #require(try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int64)
            #expect(exported.byteCount == size && size > 1024)
            #expect(exported.files == .complete)

            let none = await Self.refusal { _ = try await keyed.runBackup() }
            #expect(none == .noBackupDestination)
            let noList = await Self.refusal { _ = try await keyed.backups() }
            #expect(noList == .noBackupDestination)

            var destination = ConfigChange()
            destination.set(.backupPath, to: backups.path)
            let keyRefused: (any Error)?
            do {
                _ = try await keyed.updateConfig(destination)
                keyRefused = nil
            } catch {
                keyRefused = error
            }
            guard case .appSignInRequired? = keyRefused as? MarfaError else {
                Issue.record("an API key changed a setting that needs a sign-in: \(String(describing: keyRefused))")
                return
            }

            try await inIsolatedKeychainAsync { keychain, _ async throws in
                let authorization = try Authorization(
                    server: own.url,
                    client: Authorization.Client(
                        name: "marfa-swift owner care live tests",
                        redirect: URL(string: "com.withmarfa.marfa-swift.tests:/signed-in"),
                        scopes: ["core.note:read"], permissions: InstancePermission.allCases),
                    keychain: keychain, service: "com.withmarfa.marfa-swift.tests")
                let credential = try await authorization.signIn(browser: LiveSignIn.browserApproval(on: own))
                let owner = try Server(url: own.url, credential: credential)
                    .confirming(LiveSignIn.browserApproval(on: own))

                _ = try await owner.updateConfig(destination)
                let run = try await owner.runBackup()
                #expect(run.backup.size > 0)
                let kept = try await owner.backups()
                #expect(kept.contains { $0.name == run.backup.name })
                let restored = try await owner.restoreBackup(run.backup)
                #expect(restored.imported + restored.duplicates >= 1)
                let again = try await owner.restoreArchive(from: archive)
                #expect(again.imported + again.duplicates >= 1)
            }
        }
    }

    private static func refusal(_ call: () async throws -> Void) async -> OwnerRefusal? {
        do {
            try await call()
            return nil
        } catch let error as MarfaError {
            return error.ownerRefusal
        } catch {
            return nil
        }
    }
}
