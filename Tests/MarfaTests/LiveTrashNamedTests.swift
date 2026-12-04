import Foundation
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveTrashNamed {
        private func task(_ copy: WorkingCopy, _ title: String) async throws -> String {
            try #require(
                try await copy.items.create(
                    Draft(type: "core.task", properties: ["title": .string(title)], tier: .library)
                ).itemId)
        }

        private func hydrated(_ edgeType: String) async throws -> WorkingCopy {
            let copy = try await WorkingCopy.open(store: Live.store(), server: Live.server)
            _ = try await copy.hydrate(types: ["core.task"], tier: .library, edgeTypes: [edgeType])
            return copy
        }

        private func verdict(of write: QueuedWrite, in copy: WorkingCopy) async throws -> Verdict? {
            let drained = try await copy.queue.drain()
            return drained.verdicts.first { $0.id == write.id }?.verdict
        }

        @Test func anItemTrashedAloneGoesToTheBinAndLeavesTheItemsLinkedToItActive() async throws {
            let copy = try await hydrated("parent-of")
            let parent = try await task(copy, "settings \(UUID())")
            let child = try await task(copy, "child \(UUID())")
            _ = try await copy.edges.create(from: parent, to: child, type: "parent-of")
            let made = try await copy.queue.drain()
            #expect(made.verdicts.allSatisfy { $0.verdict == .accepted }, "\(made.verdicts)")

            let write = try await copy.items.trashNamed(parent)
            #expect(write.kind == .trashNamedItem && write.baseVersion == 1)
            #expect(try await verdict(of: write, in: copy) == .accepted)

            let binned = try await copy.items.bin(limit: 100).items.map(\.id)
            #expect(binned.contains(parent), "the server's bin holds the item")
            #expect(!binned.contains(child), "the linked item is not in the server's bin")
            #expect(try await copy.items.get(parent) == nil)
            #expect(try await copy.items.get(child)?.state == .active)
            await copy.close()
        }

        @Test func aDeleteOfTheSameItemTakesTheLinkedItemToo() async throws {
            let copy = try await hydrated("parent-of")
            let parent = try await task(copy, "settings \(UUID())")
            let child = try await task(copy, "child \(UUID())")
            _ = try await copy.edges.create(from: parent, to: child, type: "parent-of")
            _ = try await copy.queue.drain()

            let write = try await copy.items.delete(parent)
            #expect(try await verdict(of: write, in: copy) == .accepted)

            let binned = try await copy.items.bin(limit: 100).items.map(\.id)
            #expect(binned.contains(parent) && binned.contains(child), "the witness: a delete cascades")
            await copy.close()
        }

        @Test func aBlockEdgeRefusesTheTrashAndTheRefusalIsTheWritesVerdict() async throws {
            let suffix = UUID().uuidString.prefix(8).lowercased()
            let blocking = "user.blocks-\(suffix)"
            try await Live.writeDefinition(
                [
                    "id": blocking, "label": "Blocks", "cardinality": "many-to-many",
                    "reverse_name": "user.blocked-by-\(suffix)", "cascade_on_delete": "block",
                ], at: "edge-types")
            let copy = try await hydrated(blocking)
            let held = try await task(copy, "held \(UUID())")
            let other = try await task(copy, "other \(UUID())")
            _ = try await copy.edges.create(from: held, to: other, type: blocking)
            let made = try await copy.queue.drain()
            #expect(made.verdicts.allSatisfy { $0.verdict == .accepted }, "\(made.verdicts)")

            let write = try await copy.items.trashNamed(held)
            let answered = try await verdict(of: write, in: copy)

            guard case .refused(let refusal)? = answered else {
                Issue.record("the trash was not refused: \(String(describing: answered))")
                return
            }
            #expect(refusal.code == "edge_constraint_violation")
            #expect(try await copy.items.bin(limit: 100).items.map(\.id).contains(held) == false)
            await copy.close()
        }

        @Test func aStaleVersionIsHeldAsTheWritesVerdictAndTrashesNothing() async throws {
            let copy = try await hydrated("parent-of")
            let id = try await task(copy, "stale \(UUID())")
            _ = try await copy.queue.drain()
            let held = try #require(try await copy.items.get(id))
            let write = try await copy.items.trashNamed(id)
            #expect(write.baseVersion == held.version)

            let other = try await WorkingCopy.open(store: Live.store(), server: Live.server)
            _ = try await other.hydrate(types: ["core.task"], tier: .library)
            _ = try await other.items.update(id, Edit(properties: ["title": "moved on"], baseVersion: held.version))
            _ = try await other.queue.drain()

            let answered = try await verdict(of: write, in: copy)
            #expect(answered == .blocked(reason: .conflictUnresolved, refusal: nil))
            #expect(try await copy.items.bin(limit: 100).items.map(\.id).contains(id) == false)
            await other.close()
            await copy.close()
        }
    }
}
