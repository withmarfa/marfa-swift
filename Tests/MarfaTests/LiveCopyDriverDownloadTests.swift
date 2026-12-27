import Foundation
import MarfaTestSupport
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveCopyDriverDownload {
        @Test func aDownloadKeepsAndThenSendsUnsentWritesAndKeepsPinsAndAttachments() async throws {
            let copy = try await Live.hydrated()
            let driver = LiveCopyDriverEdits.driver(over: copy)
            let note = try #require(
                try await driver.write { try await $0.items.create(Live.note("downloaded again \(UUID())")) }.itemId)
            let attached = try await driver.write {
                try await $0.items.attach(to: note, file: try Live.file("attached \(UUID())"))
            }
            await driver.sendNow()
            #expect(driver.counts == SyncCounts.none)
            let (file, hash) = (try #require(attached.item.itemId), try #require(attached.upload.blob))
            _ = try await copy.pin(file)
            _ = try await copy.blobs.fetchKept()
            let attachments = try #require(try await copy.blobs.cache().attachments)
            let version = try #require(try await copy.items.get(note)).version

            let elsewhere = try await Live.hydrated()
            _ = try await elsewhere.items.update(
                note, Edit(properties: ["body": "from elsewhere"], baseVersion: version))
            #expect(try await elsewhere.queue.drain().undelivered == 0)
            _ = try await driver.updateAsRead(note, Edit(properties: ["title": "mine"], baseVersion: version))
            let text = "waiting to be sent \(UUID())"
            let added = try await driver.write { try await $0.items.addFile(try Live.file(text)) }
            #expect(driver.counts.unsent == 3)

            try await driver.downloadAgain()

            #expect(try await copy.status().hydration == .complete)
            #expect(try await copy.status().pinned.contains(file))
            #expect(try await copy.items.get(file) != nil)
            #expect(try await copy.blobs.isHeld(hash))
            #expect(try await copy.blobs.cache().attachments?.held == attachments.held)
            try await eventually("everything was sent") { driver.counts == SyncCounts.none }
            let served = try await Live.read("items/\(note)")["item"]?.object?["properties"]?.object
            #expect(served?["title"]?.string == "mine" && served?["body"]?.string == "from elsewhere")
            #expect(try await copy.items.get(note)?.properties["body"] == "from elsewhere")
            let upload = try #require(added.upload.blob)
            let sent = try await elsewhere.blobs.withFile(upload) { try String(contentsOf: $0, encoding: .utf8) }
            #expect(sent == text)
            await driver.close()
            await elsewhere.close()
        }

        @Test func theCacheReportsWhatRemovingTheFetchedFilesTakes() async throws {
            let elsewhere = try await WorkingCopy.open(store: Live.store(), server: Live.server)
            _ = try await elsewhere.hydrate(types: ["core.file"], tier: .feed)
            let opened = "opened \(UUID())"
            let shared = try await elsewhere.items.addFile(try Live.file(opened))
            #expect(try await elsewhere.queue.drain().undelivered == 0)

            let copy = try await WorkingCopy.open(store: Live.store(), server: Live.server, fileBudget: .keepAll)
            _ = try await copy.hydrate(types: ["core.note"], tier: .feed)
            #expect(try await copy.blobs.cache().removable == 0)
            let note = try #require(try await copy.items.create(Live.note("holds a file \(UUID())")).itemId)
            _ = try await copy.items.attach(to: note, file: try Live.file("attached \(UUID())"))
            #expect(try await copy.queue.drain().undelivered == 0)
            _ = try await copy.items.addFile(try Live.file("waiting \(UUID())"))
            try await copy.blobs.withFile(try #require(shared.upload.blob)) { _ in }

            let before = try await copy.blobs.cache()
            #expect(before.removable == UInt64(opened.utf8.count))
            #expect(try #require(before.held) > UInt64(opened.utf8.count))
            #expect(try await copy.blobs.removeFetchedFiles() == before.removable)
            let after = try await copy.blobs.cache()
            #expect(after.removable == 0)
            #expect(after.held == before.held.map { $0 - UInt64(opened.utf8.count) })
            await copy.close()
            await elsewhere.close()
        }
    }
}
