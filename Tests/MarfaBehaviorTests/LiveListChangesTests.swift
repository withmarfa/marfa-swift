#if DEBUG
import Foundation
import Marfa
import MarfaTestSupport
import Observation
import Synchronization
import Testing

// A list whose updates the test hands over, naming what changed. It follows a copy nothing writes to and reads the one
// the test writes to, whose own updates would name the change first, or on the fake name nothing.
@MainActor struct HandedList {
    let copy: WorkingCopy
    let list: LiveList
    let log = ReadLog()
    let clock = ManualClock()

    init(
        _ copy: WorkingCopy, filters: ListFilters = ListFilters(), sort: Sort? = nil,
        reads change: (inout LiveListReads) -> Void = { _ in }
    ) async throws {
        self.copy = copy
        var reads = log.reads(of: copy)
        change(&reads)
        list = LiveList(
            try await CopyKind.fake.open(), filters: filters, sort: sort, reads: reads, clock: clock)
        try await LiveLists.settled(list, rows: 0..<min(20, list.count))
        try await isIdle()
    }

    var ids: [String] { (0..<list.count).compactMap { list.id(at: $0) } }

    var isRight: Bool {
        get async throws { ids == (try await copy.items.listIDs(list.filters, sort: list.sort).rows) }
    }

    func isIdle() async throws {
        try await eventually("the list is idle") {
            clock.advance(by: .seconds(2))
            return list.isIdle
        }
    }

    func hear(_ items: [String], removed: [String] = []) async throws {
        heard(items, removed: removed)
        try await isIdle()
    }

    func heard(_ items: [String], removed: [String] = []) {
        list.heard(
            CopyUpdate(
                reread: .parts(.init(rows: ChangedRows(items: items, removedItems: removed))), connection: .local,
                lastSynced: nil))
    }

    func close() async {
        await list.copy.close()
        await copy.close()
    }
}

@MainActor @Suite(.timeLimit(.minutes(2)))
struct LiveListChanges {
    nonisolated static let byTitle = Sort(field: .property(name: "title"), direction: .ascending)

    static func title(_ index: Int) -> String { "n\(1_000 + index)" }

    // 300 notes of the list in the order of their titles, and one the filter leaves out.
    static func notes(in copy: WorkingCopy) async throws -> (listed: [String], other: String) {
        var listed: [String] = []
        for index in 0..<300 {
            listed.append(try await ItemsOffline.note(title(index), in: copy, tags: ["keep"]))
        }
        return (listed, try await ItemsOffline.note(title(50) + "b", in: copy))
    }

    enum Kind: CaseIterable {
        case joins, leaves, binned, removed, addedAtTheTop, addedNearTheTop, addedAtTheEnd, addedFarDown, editedFarDown
        case movedToTheTop, movedFarDown

        var sort: Sort {
            self == .movedToTheTop ? Sort(field: .lastActivityAt, direction: .descending) : byTitle
        }

        var readsEveryID: Bool { self == .addedFarDown || self == .movedFarDown }
        var readsItsRow: Bool { self == .addedAtTheTop || self == .movedToTheTop }

        @MainActor func make(_ listed: [String], _ other: String, in copy: WorkingCopy) async throws -> String {
            func added(_ title: String) async throws -> String {
                try await ItemsOffline.note(title, in: copy, tags: ["keep"])
            }
            switch self {
            case .joins: _ = try await copy.tags.add("keep", to: other)
            case .leaves: _ = try await copy.tags.remove("keep", from: listed[250])
            case .binned, .removed: _ = try await copy.items.delete(listed[250])
            case .addedAtTheTop: return try await added("a")
            case .addedNearTheTop: return try await added(title(60) + "b")
            case .addedAtTheEnd: return try await added("z")
            case .addedFarDown: return try await added(title(250) + "b")
            case .editedFarDown: try await LiveLists.retitle(listed[250], title(250) + "b", in: copy)
            case .movedToTheTop: try await LiveLists.retitle(listed[10], "changed", in: copy)
            case .movedFarDown: try await LiveLists.retitle(listed[250], title(200) + "b", in: copy)
            }
            return self == .joins ? other : listed[self == .movedToTheTop ? 10 : 250]
        }
    }

    @Test(arguments: CopyKind.allCases, Kind.allCases)
    func aChangedItemTakesItsPlace(copyKind: CopyKind, kind: Kind) async throws {
        let copy = try await copyKind.open()
        let (listed, other) = try await Self.notes(in: copy)
        let handed = try await HandedList(copy, filters: ListFilters(tags: ["keep"]), sort: kind.sort)
        let (log, before) = (handed.log, handed.ids)
        let (lists, fetched) = (log.lists, log.fetched.count)

        let changed = try await kind.make(listed, other, in: copy)
        #expect(try await handed.isRight == (kind == .editedFarDown))
        try await handed.hear(kind == .removed ? [] : [changed], removed: kind == .removed ? [changed] : [])

        #expect(try await handed.isRight)
        #expect((handed.ids == before) == (kind == .editedFarDown))
        #expect(log.lists == lists + (kind.readsEveryID ? 1 : 0))
        #expect(Array(log.fetched[fetched...]) == (kind.readsItsRow ? [changed] : []))
        #expect(handed.list.error == nil && handed.list.completeness == .complete)
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aChangeToAnItemTheListDoesNotHoldReadsNoIDsAndNoRowsAndRedrawsNothing(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let (_, other) = try await Self.notes(in: copy)
        let handed = try await HandedList(copy, filters: ListFilters(tags: ["keep"]))
        let (list, log) = (handed.list, handed.log)
        let (lists, fetched) = (log.lists, log.fetched.count)
        let redrawn = Mutex(false)
        withObservationTracking {
            _ = (list.count, list.item(at: 0), list.completeness, list.isLoading, list.error == nil, list.connection)
        } onChange: {
            redrawn.withLock { $0 = true }
        }

        try await LiveLists.retitle(other, "changed", in: copy)
        try await handed.hear([other])
        #expect(log.asked == [[other]])
        #expect(log.lists == lists && log.fetched.count == fetched)
        #expect(!redrawn.withLock { $0 })

        // The witness: the same edit to a row the list shows.
        let shown = try #require(list.id(at: 0))
        try await LiveLists.retitle(shown, "changed", in: copy)
        try await handed.hear([shown])
        #expect(log.lists == lists && Array(log.fetched[fetched...]) == [shown])
        #expect(redrawn.withLock { $0 } && list.item(at: 0)?.title == "changed")
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aParentUnderBeneathReadsEveryIDAndAChildDoesNot(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let made = try await LiveLists.notes(4, in: copy)
        for (parent, child) in [(0, 1), (2, 3)] {
            _ = try await copy.edges.create(from: made[parent], to: made[child], type: "parent-of")
        }
        let handed = try await HandedList(copy, filters: ListFilters(beneath: made[0]))
        #expect(Set(handed.ids) == [made[0], made[1]])
        let lists = handed.log.lists

        try await LiveLists.retitle(made[3], "changed", in: copy)
        try await handed.hear([made[3]])
        #expect(handed.log.lists == lists)

        _ = try await copy.edges.create(from: made[1], to: made[2], type: "parent-of")
        try await handed.hear([made[1], made[2]])
        #expect(handed.log.lists == lists + 1)
        #expect(Set(handed.ids) == Set(made))
        #expect(try await handed.isRight)
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases, [ListFilters(limit: 60), ListFilters(offset: 1)])
    func aListWithItsOwnLimitOrOffsetReadsEveryIDOnAChange(kind: CopyKind, filters: ListFilters) async throws {
        let copy = try await kind.open()
        let made = try await LiveLists.notes(100, in: copy)
        let handed = try await HandedList(copy, filters: filters)
        let lists = handed.log.lists

        _ = try await copy.items.delete(made[90])
        try await handed.hear([made[90]])
        #expect(handed.log.lists == lists + 1 && handed.log.asked.isEmpty)
        #expect(try await handed.isRight)
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases)
    func moreThanAThousandChangesReadEveryIDAndAThousandNeedNot(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await LiveLists.notes(3, in: copy)
        let handed = try await HandedList(copy)
        let lists = handed.log.lists

        let absent = (0..<1_001).map { "absent-\($0)" }
        try await handed.hear(Array(absent.prefix(1_000)))
        #expect(handed.log.lists == lists)
        try await handed.hear(absent)
        #expect(handed.log.lists == lists + 1)
        #expect(try await handed.isRight)
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aRowAskedForAlongWithAChangeThatNeedsEveryIDIsRead(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let listed = try await Self.notes(in: copy).listed
        let handed = try await HandedList(copy, sort: Self.byTitle)
        let lists = handed.log.lists

        try await LiveLists.retitle(listed[200], Self.title(150) + "b", in: copy)
        #expect(handed.list.item(at: 280) == nil)
        try await handed.hear([listed[200]])
        #expect(handed.log.lists == lists + 1)
        #expect(handed.log.fetched.contains(try #require(handed.list.id(at: 280))))
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anItemPlacedBesideOneThatHadMovedUnheardIsPutRightWhenThatOneIsNamed(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let listed = try await Self.notes(in: copy).listed
        let handed = try await HandedList(copy, filters: ListFilters(tags: ["keep"]), sort: Self.byTitle)

        // Both now belong before the item at 150, and the list hears only about the second.
        try await LiveLists.retitle(listed[151], Self.title(149) + "b", in: copy)
        try await LiveLists.retitle(listed[152], Self.title(149) + "c", in: copy)
        try await handed.hear([listed[152]])
        #expect(handed.ids == listed)

        _ = try await copy.tags.remove("keep", from: listed[151])
        try await handed.hear([listed[151]])
        #expect(try await handed.isRight)
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anItemAddedWhenTheLastOneHasLeftUnheardIsNotTakenForTheLast(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let listed = try await Self.notes(in: copy).listed
        let handed = try await HandedList(copy, filters: ListFilters(tags: ["keep"]), sort: Self.byTitle)

        _ = try await copy.tags.remove("keep", from: listed[299])
        let added = try await ItemsOffline.note(Self.title(200) + "b", in: copy, tags: ["keep"])
        try await handed.hear([added])
        try await handed.hear([listed[299]])
        #expect(try await handed.isRight)
        await handed.close()
    }

    @Test(arguments: CopyKind.allCases)
    func theNextChangeWaitsAHundredMilliseconds(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let made = try await LiveLists.notes(3, in: copy)
        let handed = try await HandedList(copy)
        let (list, log, clock) = (handed.list, handed.log, handed.clock)

        handed.heard([made[0]])
        try await eventually("the change was read at once") { list.isIdle }
        let asked = log.asked.count
        #expect(asked == 2)
        handed.heard([made[1]])
        try await eventually("the next change waits") { clock.waiting == 1 }
        clock.advance(by: .milliseconds(99))
        #expect(!list.isIdle && log.asked.count == asked)
        clock.advance(by: .milliseconds(1))
        try await eventually("the next change was read") { list.isIdle }
        #expect(log.asked.count == asked + 2)
        await handed.close()
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

// Random writes to one copy. A write the copy refuses, such as a second edge between two items, changes nothing.
@MainActor final class RandomWrites {
    struct Write: Sendable, CustomStringConvertible {
        let description: String
        let run: @MainActor () async throws -> Void
    }

    private let copy: WorkingCopy
    private var random: SeededGenerator
    private var made: [String]
    let root: String

    init(_ copy: WorkingCopy, seed: UInt64) async throws {
        self.copy = copy
        random = SeededGenerator(state: seed)
        root = try await ItemsOffline.note("m", in: copy)
        made = [root]
        for _ in 0..<250 { try await create().run() }
        for _ in 0..<30 { try? await link(from: chance(3) ? root : any(), "parent-of").run() }
    }

    func chance(_ one: Int) -> Bool { Int.random(in: 0..<one, using: &random) == 0 }

    private func any() -> String { made.randomElement(using: &random)! }

    private func title() -> String { "t\(Int.random(in: 1_000..<2_000, using: &random))" }

    private func create() -> Write {
        let (title, tags, type) = (title(), chance(2) ? ["a"] : [], chance(3) ? "core.task" : "core.note")
        let day = Int.random(in: 10..<28, using: &random)
        return Write(description: "create \(title)") { [self] in
            let draft = Draft(
                type: type, properties: ["title": .string(title)], tags: tags, occurredAt: "2026-03-\(day)T00:00:00Z")
            let id = try #require(try await copy.items.create(draft).itemId)
            made.append(id)
        }
    }

    private func link(from source: String, _ type: String) -> Write {
        let target = any()
        return Write(description: "\(type) from \(source) to \(target)") { [copy] in
            _ = try await copy.edges.create(from: source, to: target, type: type)
        }
    }

    private func unlink() -> Write {
        let (id, first) = (any(), chance(2))
        return Write(description: "remove an edge of \(id)") { [copy] in
            let edges = try await copy.edges.from(id) + copy.edges.to(id)
            if let edge = first ? edges.first : edges.last { _ = try await copy.edges.delete(edge.id) }
        }
    }

    func next() -> Write {
        let id = any()
        switch Int.random(in: 0..<20, using: &random) {
        case 0..<3: return create()
        case 3..<9:
            let title = title()
            return Write(description: "retitle \(id) \(title)") { [copy] in
                if try await copy.items.get(id) != nil { try await LiveLists.retitle(id, title, in: copy) }
            }
        case 9..<11:
            return Write(description: "tag \(id)") { [copy] in _ = try await copy.tags.add("a", to: id) }
        case 11..<13:
            return Write(description: "untag \(id)") { [copy] in _ = try await copy.tags.remove("a", from: id) }
        case 13: return Write(description: "bin \(id)") { [copy] in _ = try await copy.items.delete(id) }
        case 14: return Write(description: "restore \(id)") { [copy] in _ = try await copy.items.restore(id) }
        case 15: return link(from: chance(3) ? root : id, "parent-of")
        case 16: return link(from: id, "attached-to")
        case 17: return link(from: id, "references")
        default: return unlink()
        }
    }
}

@MainActor @Suite(.timeLimit(.minutes(5)))
struct LiveListRandomChanges {
    // A write no list has heard of, made as one list is about to ask where its changed items go.
    @MainActor private final class Unheard {
        var armed: (list: Int, question: Int, write: RandomWrites.Write)?

        func asked(by list: Int) async {
            guard let (due, question, write) = armed, due == list else { return }
            armed = question == 1 ? nil : (due, question - 1, write)
            if question == 1 { try? await write.run() }
        }
    }

    static func lists(beneath root: String) throws -> [(filters: ListFilters, sort: Sort?)] {
        let linked = try FilterExpression(conditions: [
            .condition(FilterCondition(field: .edge(type: "references", direction: .outbound), operator: .exists))
        ]).encoded()
        let title = Sort(field: .property(name: "title"), direction: .ascending)
        return [
            (ListFilters(), title),
            (ListFilters(), Sort(field: .lastActivityAt, direction: .descending)),
            (ListFilters(filter: "part eq false"), nil),
            (ListFilters(filter: "part eq false"), title),
            (ListFilters(types: ["core.task"]), Sort(field: .occurredAt, direction: .descending)),
            (ListFilters(tags: ["a"]), title),
            (ListFilters(beneath: root), title),
            (ListFilters(filter: linked), title),
            (ListFilters(states: [.trashed]), nil),
        ]
    }

    @Test(arguments: [411, 822] as [UInt64])
    func everyListStaysWhatAFreshReadAnswers(seed: UInt64) async throws {
        let copy = try await CopyKind.real.open()
        let writes = try await RandomWrites(copy, seed: seed)
        let unheard = Unheard()
        var lists: [HandedList] = []
        for (index, shape) in try Self.lists(beneath: writes.root).enumerated() {
            lists.append(
                try await HandedList(copy, filters: shape.filters, sort: shape.sort) { reads in
                    let among = reads.among
                    reads.among = { ids, filters, sort in
                        await unheard.asked(by: index)
                        return try await among(ids, filters, sort)
                    }
                })
        }
        let opened = lists.map(\.log.lists)
        var cursor = try await copy.changes(since: nil).next
        func handOver() async throws {
            guard case .named(let rows, let next) = try await copy.changes(since: cursor) else {
                throw NeverHappened(what: "the changes were named")
            }
            cursor = next
            for list in lists { list.heard(rows.items, removed: rows.removedItems) }
            try await eventually("every list is idle") {
                for list in lists { list.clock.advance(by: .seconds(2)) }
                return lists.allSatisfy(\.list.isIdle)
            }
        }

        for step in 0..<200 {
            var run: [String] = []
            for _ in 0..<(writes.chance(4) ? 5 : 1) {
                let write = writes.next()
                run.append(write.description)
                try? await write.run()
            }
            if writes.chance(2) {
                let late = writes.next()
                run.append("unheard: \(late)")
                unheard.armed = (writes.chance(2) ? 0 : 3, writes.chance(2) ? 1 : 2, late)
            }
            try await handOver()
            unheard.armed = nil
            try await handOver()
            for (index, list) in lists.enumerated() {
                try #require(try await list.isRight, "seed \(seed), step \(step), list \(index), after \(run)")
            }
        }
        let wholeReads = zip(lists, opened).map { $0.log.lists - $1 }
        #expect(wholeReads.reduce(0, +) < 200 * lists.count / 3, "\(wholeReads)")
        for list in lists { await list.list.copy.close() }
        await copy.close()
    }
}
#endif
