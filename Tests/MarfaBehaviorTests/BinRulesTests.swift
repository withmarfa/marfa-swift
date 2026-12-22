#if DEBUG
import Marfa
import MarfaTesting
import Testing

@Suite(.timeLimit(.minutes(1)))
struct BinRulesOffline {
    static func refusal(of call: () async throws -> Void) async -> String? {
        do {
            try await call()
            return nil
        } catch MarfaError.validation(let code, _, _, _) {
            return code
        } catch MarfaError.notFound(let code, _, _) {
            return code
        } catch {
            return "\(error)"
        }
    }

    @Test(arguments: CopyKind.allCases)
    func anItemInTheBinRefusesEveryWriteToItAsNotFound(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let id = try await ItemsOffline.note("A", in: copy)
        _ = try await copy.items.delete(id)
        let queued = try await copy.queue.all().count

        let writes: [(String, () async throws -> Void)] = [
            ("add tag", { _ = try await copy.tags.add("x", to: id) }),
            ("remove tag", { _ = try await copy.tags.remove("x", from: id) }),
            ("replace tags", { _ = try await copy.metadata.replaceTags(of: id, with: ["x"]) }),
            ("write extension", { _ = try await copy.extensions.write("acme.x", ["a": 1], on: id) }),
            ("delete extension", { _ = try await copy.extensions.delete("acme.x", from: id) }),
            ("delete", { _ = try await copy.items.delete(id) }),
            ("trash named", { _ = try await copy.items.trashNamed(id) }),
        ]
        for (name, write) in writes {
            #expect(await Self.refusal(of: write) == "item_not_found", "\(name)")
        }
        #expect(try await copy.queue.all().count == queued)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aMoveTheGraphDoesNotHoldIsRefusedAndQueuesNothing(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let states: [ItemState] = [.active, .archived, .trashed]
        let held: Set<[ItemState]> = [
            [.active, .archived], [.active, .trashed], [.archived, .active], [.archived, .trashed],
            [.trashed, .active],
        ]
        for from in states {
            for to in states {
                let target = try await ItemsOffline.note("\(from) to \(to)", in: copy)
                if from != .active { _ = try await copy.items.transition(target, to: from) }
                let queued = try await copy.queue.all().count
                let refused = await Self.refusal(of: { _ = try await copy.items.transition(target, to: to) })
                if held.contains([from, to]) {
                    #expect(refused == nil, "\(from) to \(to)")
                } else {
                    #expect(refused == "invalid_transition", "\(from) to \(to)")
                    #expect(try await copy.queue.all().count == queued, "\(from) to \(to)")
                }
            }
        }
        await copy.close()
    }

    @Test func aPartArrivingLateAtAHostInTheBinIsQueued() async throws {
        let parts = EdgeType(
            id: "part-of", label: "Part of", reverseLabel: "Parts", cardinality: "many-to-many",
            cascadeOnDelete: "with-hosts")
        let fake = WorkingCopy.fake(
            itemTypes: [FakeCopyBehavior.noteType], edgeTypes: [parts, FakeCopyBehavior.references])
        let copy = fake.copy
        let part = try await ItemsOffline.note("part", in: copy)
        let host = try await ItemsOffline.note("host", in: copy)
        _ = try await copy.items.delete(host)

        let made = try await copy.edges.create(from: part, to: host, type: "part-of")
        #expect(made.kind == .createEdge)
        #expect(
            await Self.refusal(of: { _ = try await copy.edges.create(from: part, to: host, type: "references") })
                == "item_not_found")
        #expect(
            await Self.refusal(of: { _ = try await copy.edges.create(from: host, to: part, type: "part-of") })
                == "item_not_found")
        await copy.close()
    }
}
#endif
