import Foundation
import Marfa
import Testing

@Suite(.timeLimit(.minutes(1)))
struct StoreSize {
    @Test func aStoreReportsItsFilesAndGrowsWithWrites() async throws {
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store)
        let empty = try await WorkingCopy.sizeOnDisk(of: store)
        #expect(empty > 0)

        for index in 0..<50 {
            let body = String(repeating: "x", count: 2000) + "\(index)"
            _ = try await copy.items.create(Draft(type: "core.note", properties: ["body": .string(body)]))
        }
        let written = try await WorkingCopy.sizeOnDisk(of: store)
        #expect(written > empty)
        #expect(try await copy.status().items == 50)

        let files = ["", "-wal", "-shm", "-journal"].compactMap {
            try? FileManager.default.attributesOfItem(atPath: store.path + $0)[.size] as? Int64
        }
        #expect(written == files.reduce(0, +))
        await copy.close()
    }

    @Test func aMissingSideFileCountsAsZero() async throws {
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store)
        _ = try await copy.items.create(Draft(type: "core.note", properties: ["body": "kept"]))
        await copy.close()

        let log = URL(fileURLWithPath: store.path + "-wal")
        try? FileManager.default.removeItem(at: log)
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: store.path + "-shm"))
        let alone = try await WorkingCopy.sizeOnDisk(of: store)
        #expect(alone == (try FileManager.default.attributesOfItem(atPath: store.path)[.size] as? Int64))

        try Data(count: 10_000).write(to: log)
        #expect(try await WorkingCopy.sizeOnDisk(of: store) == alone + 10_000)
    }

    @Test func aStoreNeverMadeIsZero() async throws {
        #expect(try await WorkingCopy.sizeOnDisk(of: temporaryStore()) == 0)
    }

    @Test func theFileCacheIsNotCounted() async throws {
        let store = temporaryStore()
        let copy = try await WorkingCopy.open(store: store)
        await copy.close()
        let before = try await WorkingCopy.sizeOnDisk(of: store)
        let cache = URL(fileURLWithPath: store.path + ".blobs")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data(count: 50_000).write(to: cache.appending(path: "file"))
        #expect(try await WorkingCopy.sizeOnDisk(of: store) == before)
    }
}
