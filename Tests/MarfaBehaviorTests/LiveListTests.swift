#if DEBUG
import Foundation
import Marfa
import MarfaTestSupport
import Observation
import Synchronization
import Testing

final class ReadLog: Sendable {
    private struct State {
        var limits: [UInt32?] = []
        var asked: [[String]] = []
        var fetched: [String] = []
        var gate: AsyncStream<Void>?
        var idGate: AsyncStream<Void>?
        var wholeGate: AsyncStream<Void>?
        var wholeFailure: (any Error)?
    }

    private let state = Mutex(State())

    var limits: [UInt32?] { state.withLock { $0.limits } }
    var lists: Int { limits.count }
    var asked: [[String]] { state.withLock { $0.asked } }
    var fetched: [String] { state.withLock { $0.fetched } }

    func hold(rowReadsUntil gate: AsyncStream<Void>) { state.withLock { $0.gate = gate } }

    func hold(idReadsUntil gate: AsyncStream<Void>) { state.withLock { $0.idGate = gate } }

    func hold(readOfEveryIDUntil gate: AsyncStream<Void>) { state.withLock { $0.wholeGate = gate } }

    func failNextReadOfEveryID(with error: any Error) { state.withLock { $0.wholeFailure = error } }

    func reads(of copy: WorkingCopy) -> LiveListReads {
        var reads = LiveListReads(copy: copy)
        reads.ids = { filters, sort in
            let (gate, failure) = self.state.withLock { state -> (AsyncStream<Void>?, (any Error)?) in
                state.limits.append(filters.limit)
                defer { state.idGate = nil }
                guard filters.limit == nil else { return (state.idGate, nil) }
                defer { (state.wholeGate, state.wholeFailure) = (nil, nil) }
                return (state.wholeGate ?? state.idGate, state.wholeFailure)
            }
            let listed = try await copy.items.listIDs(filters, sort: sort)
            if let gate { for await _ in gate { break } }
            if let failure { throw failure }
            return listed
        }
        reads.among = { ids, filters, sort in
            self.state.withLock { $0.asked.append(ids) }
            return try await copy.items.listIDs(among: ids, filters, sort: sort)
        }
        reads.rows = { ids in
            let gate = self.state.withLock { state in
                state.fetched += ids
                defer { state.gate = nil }
                return state.gate
            }
            if let gate { for await _ in gate { break } }
            return try await copy.items.get(ids, includingBin: true)
        }
        return reads
    }
}

final class UpdateCount: Sendable {
    private let heard = Mutex<(count: Int, items: Set<String>)>((0, []))

    var value: Int { heard.withLock { $0.count } }
    var items: Set<String> { heard.withLock { $0.items } }

    func follow(_ copy: WorkingCopy) {
        let updates = copy.updates()
        Task {
            for await update in updates {
                heard.withLock { heard in
                    heard.count += 1
                    if case .parts(let parts) = update.reread { heard.items.formUnion(parts.rows.items) }
                }
            }
        }
    }
}

// Reads its rows again after every change to the list, as SwiftUI does for the views it keeps off screen.
@MainActor final class Screen {
    let list: LiveList
    let indexes: [Int]

    init(_ list: LiveList, showing indexes: [Int]) {
        self.list = list
        self.indexes = indexes
    }

    var allHeld: Bool { indexes.allSatisfy { list.item(at: $0) != nil } }

    func show() {
        withObservationTracking {
            for index in indexes { _ = list.item(at: index) }
        } onChange: { [weak self] in
            Task { @MainActor in self?.show() }
        }
    }
}

@MainActor @Suite(.timeLimit(.minutes(2)))
struct LiveLists {
    static func notes(_ count: Int, in copy: WorkingCopy) async throws -> [String] {
        var made: [String] = []
        for index in 0..<count { made.append(try await ItemsOffline.note("n\(index)", in: copy)) }
        return made
    }

    static func open(
        _ copy: WorkingCopy, _ log: ReadLog, filters: ListFilters = ListFilters(), sort: Sort? = nil,
        clock: some Clock<Duration> = ContinuousClock()
    ) -> LiveList {
        LiveList(copy, filters: filters, sort: sort, reads: log.reads(of: copy), clock: clock)
    }

    static func settled(_ list: LiveList, rows: Range<Int> = 0..<0) async throws {
        try await eventually("the list was read") {
            !list.isLoading && rows.allSatisfy { list.item(at: $0) != nil }
        }
    }

    static func quiet(_ log: ReadLog, _ list: LiveList) async throws {
        var last = -1
        while true {
            let now = log.fetched.count + log.lists * 1_000_000
            if now == last && !list.isLoading { return }
            last = now
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    // Updates still arrive after a write returns: the copy reads its changes for each follower, and the list's update
    // then hops to the main actor. Another follower going still for a while stands for the list's going still.
    static func drained(_ updates: UpdateCount, past mark: Int) async throws {
        try await eventually("an update arrived") { updates.value > mark }
        var last = updates.value
        while true {
            try await Task.sleep(for: .milliseconds(300))
            if updates.value == last { return }
            last = updates.value
        }
    }

    static func retitle(_ id: String, _ title: String, in copy: WorkingCopy) async throws {
        let held = try #require(try await copy.items.get(id))
        _ = try await copy.items.update(id, Edit(properties: ["title": .string(title)], baseVersion: held.version))
    }

    @Test(arguments: CopyKind.allCases)
    func aLongListReadsOnlyTheRowsOfItsWindow(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(300, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)

        #expect(list.count == 300)
        #expect(list.completeness == .complete && list.error == nil)
        #expect(log.fetched.count <= LiveList.firstWindow + LiveList.margin)
        #expect(list.item(at: 299) == nil)
        #expect(list.id(at: 299) != nil)
        let ids = try await copy.items.listIDs().rows
        #expect((0..<300).allSatisfy { list.id(at: $0) == ids[$0] })
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func scrollingReadsTheRowsOfTheNewWindowAndNoMore(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(400, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        let before = log.fetched.count

        list.prefetch(200..<220)
        try await Self.settled(list, rows: 200..<220)
        #expect(log.fetched.count - before <= 20 + 2 * LiveList.margin)
        #expect(Set(log.fetched).count == log.fetched.count)
        #expect(list.item(at: 100) == nil)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aFarRowAskedForAfterThePrefetchDoesNotDropTheWindow(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(400, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        let window = try (200..<220).map { try #require(list.id(at: $0)) }

        list.prefetch(200..<220)
        #expect(list.item(at: 350) == nil)
        #expect(list.item(at: 390) == nil)
        try await eventually("the window's rows were read") { Set(log.fetched).isSuperset(of: window) }
        try await eventually("the window's rows are held") { (200..<220).allSatisfy { list.item(at: $0) != nil } }

        #expect(list.item(at: 10) != nil)
        try await eventually("the far row was read") { list.item(at: 390) != nil }
        #expect((200..<220).allSatisfy { list.item(at: $0) != nil })
        #expect(Set(log.fetched).count == log.fetched.count)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aHeldRowAskedForReadsNothingAroundIt(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(400, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        let beyond = try (45..<65).map { try #require(list.id(at: $0)) }
        let window = try (200..<220).map { try #require(list.id(at: $0)) }

        list.prefetch(200..<220)
        #expect(list.item(at: 40) != nil)
        try await eventually("the window's rows were read") { Set(log.fetched).isSuperset(of: window) }
        #expect(Set(log.fetched).isDisjoint(with: beyond))

        // The witness: a row not held, asked for the same way, reads the rows around it.
        #expect(list.item(at: 50) == nil)
        try await eventually("the rows around a missing row were read") { Set(log.fetched).isSuperset(of: beyond) }
        await copy.close()
    }

    static func readFarRowsPastTheLimit(_ list: LiveList, _ log: ReadLog) async throws {
        for index in stride(from: 100, to: 900 - LiveList.margin, by: 2 * LiveList.margin + 10) {
            try await eventually("row \(index) was read") { list.item(at: index) != nil }
        }
        #expect(Set(log.fetched).count > LiveList.heldLimit)
    }

    @Test(arguments: CopyKind.allCases)
    func trimmingKeepsTheRowsAroundThePrefetchedWindow(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(900, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        list.prefetch(0..<20)
        try await Self.settled(list, rows: 0..<20)
        let window = try (0..<20 + LiveList.margin).map { try #require(list.id(at: $0)) }

        try await Self.readFarRowsPastTheLimit(list, log)

        #expect((0..<20 + LiveList.margin).allSatisfy { list.item(at: $0) != nil })
        let counts = Dictionary(log.fetched.map { ($0, 1) }, uniquingKeysWith: +)
        #expect(window.allSatisfy { counts[$0] == 1 })
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func offScreenViewsThatAskAfterEveryChangeSettleWithoutReadingForever(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(900, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        list.prefetch(0..<20)
        try await Self.settled(list, rows: 0..<20)
        try await Self.readFarRowsPastTheLimit(list, log)

        let offScreen = stride(from: 130, to: 880, by: 2 * LiveList.margin + 30)
        let screen = Screen(list, showing: Array(0..<20) + Array(offScreen))
        screen.show()
        try await eventually("every row the views show is held") { screen.allHeld }
        let fetched = log.fetched.count
        // A list that evicts and reads these rows again keeps reading within this wait.
        try await Task.sleep(for: .milliseconds(500))

        #expect(log.fetched.count == fetched)
        #expect(screen.allHeld)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func readingEveryHeldRowAgainIsNoUseOfOneSoTheRowsViewsAskForAreKept(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(900, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        try await Self.readFarRowsPastTheLimit(list, log)
        let used = stride(from: 400, to: 880, by: 10)
        try await eventually("the rows views ask for are held") { used.allSatisfy { list.item(at: $0) != nil } }

        let lists = log.lists
        list.heard(LiveListPace.change())
        try await eventually("the list read again") { log.lists == lists + 1 && !list.isLoading }
        list.prefetch(100..<120)
        try await eventually("the new window was read") { (100..<120).allSatisfy { list.item(at: $0) != nil } }

        #expect(used.allSatisfy { list.item(at: $0) != nil })
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aWindowPrefetchedDuringTheRelistIsReadWithoutAsking(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(400, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(idReadsUntil: gate)
        let lists = log.lists
        let sort = Sort(field: .property(name: "title"), direction: .ascending)

        list.sort = sort
        try await eventually("the relist is held") { log.lists > lists }
        list.prefetch(200..<220)
        release.yield()
        try await Self.quiet(log, list)

        let window = try await copy.items.listIDs(ListFilters(), sort: sort).rows[200..<220]
        #expect(Set(log.fetched).isSuperset(of: window))
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aSortChangeReadsTheTopOfTheNewOrderAndNotThePrefetchedWindow(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(400, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        list.prefetch(300..<320)
        try await Self.settled(list, rows: 300..<320)
        try await Self.quiet(log, list)
        let before = log.fetched.count
        let sort = Sort(field: .property(name: "title"), direction: .ascending)

        list.sort = sort
        try await Self.quiet(log, list)

        let top = try await copy.items.listIDs(ListFilters(), sort: sort).rows.prefix(LiveList.firstWindow)
        let read = log.fetched[before...]
        #expect(Set(read).isSuperset(of: top))
        #expect(read.count <= LiveList.firstWindow + LiveList.margin)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anEditToAVisibleRowReadsThatRowAndShowsIt(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(100, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        let target = try #require(list.id(at: 3))
        let (listsBefore, fetchedBefore) = (log.lists, log.fetched.count)

        try await Self.retitle(target, "changed", in: copy)
        try await eventually("the row shows the edit") { list.item(at: 3)?.title == "changed" }

        // The fake's own updates name no rows.
        let reread = Array(log.fetched[fetchedBefore...])
        switch kind {
        case .real: #expect(log.lists == listsBefore && reread == [target])
        case .fake: #expect(log.lists == listsBefore + 1 && reread.contains(target))
        }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anAddAndARemovalChangeTheCountAndTheOrder(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let made = try await Self.notes(30, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<10)
        #expect(list.id(at: 0) == made.last)

        let added = try await ItemsOffline.note("added", in: copy)
        try await eventually("the add is counted") { list.count == 31 }
        #expect(list.id(at: 0) == added)
        try await eventually("the new row shows") { list.item(at: 0)?.title == "added" }

        _ = try await copy.items.delete(added)
        try await eventually("the removal is counted") { list.count == 30 }
        #expect(list.id(at: 0) == made.last)
        try await eventually("the row beneath shows") { list.item(at: 0)?.id == made.last }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aMovedItemLandsAtItsNewIndex(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let made = try await Self.notes(30, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log, sort: Sort(field: .property(name: "title"), direction: .ascending))
        try await Self.settled(list, rows: 0..<10)
        #expect(list.id(at: 0) == made.first)

        try await Self.retitle(made[0], "zz", in: copy)
        try await eventually("the item moved to the end") { list.id(at: 29) == made[0] }
        #expect(list.id(at: 0) == made[1])
        try await eventually("the moved row shows at its new index") { list.item(at: 29)?.title == "zz" }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anItemTheEditTakesOutOfTheFilterLeavesTheList(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let tagged = try await ItemsOffline.note("tagged", in: copy, tags: ["keep"])
        _ = try await ItemsOffline.note("other", in: copy)
        let list = Self.open(copy, ReadLog(), filters: ListFilters(tags: ["keep"]))
        try await Self.settled(list, rows: 0..<1)
        #expect(list.count == 1 && list.id(at: 0) == tagged)

        _ = try await copy.tags.remove("keep", from: tagged)
        try await eventually("the item left the list") { list.count == 0 }
        #expect(list.item(at: 0) == nil)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aFilterThatMatchesNothingIsAnEmptyCompleteList(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await ItemsOffline.note("n", in: copy)
        let list = Self.open(copy, ReadLog(), filters: ListFilters(tags: ["absent"]))
        try await Self.settled(list)
        #expect(list.count == 0 && list.completeness == .complete && list.error == nil)
        #expect(list.item(at: 0) == nil && list.id(at: 0) == nil)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anIndexPastTheCountAfterAShrinkAnswersNil(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let made = try await Self.notes(5, in: copy)
        let list = Self.open(copy, ReadLog())
        try await Self.settled(list, rows: 0..<5)
        #expect(list.item(at: 4) != nil)

        for id in made.prefix(3) { _ = try await copy.items.delete(id) }
        try await eventually("the list shrank") { list.count == 2 }
        #expect(list.item(at: 4) == nil && list.id(at: 4) == nil)
        #expect(list.item(at: -1) == nil && list.id(at: -1) == nil)
        list.prefetch(0..<50)
        try await Self.settled(list, rows: 0..<2)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aHeldRowWantedWhileTheListShrinksInFlightIsNotACrash(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(5, in: copy)
        let shrunk = Mutex<(gate: AsyncStream<Void>, count: Int)?>(nil)
        var reads = LiveListReads(copy: copy)
        reads.ids = { filters, sort in
            let listed = try await copy.items.listIDs(filters, sort: sort)
            let taken = shrunk.withLock { state -> (gate: AsyncStream<Void>, count: Int)? in
                defer { state = nil }
                return state
            }
            guard let held = taken else { return listed }
            for await _ in held.gate { break }
            return Rows(Array(listed.rows.prefix(held.count)), completeness: listed.completeness)
        }
        let list = LiveList(copy, reads: reads)
        try await Self.settled(list, rows: 0..<5)

        let (gate, release) = AsyncStream<Void>.makeStream()
        shrunk.withLock { $0 = (gate, 2) }
        let refreshing = Task { await list.refresh() }
        try await eventually("the relist is held") { shrunk.withLock { $0 == nil } }
        #expect(list.item(at: 4) != nil)
        release.yield()
        await refreshing.value

        #expect(list.count == 2 && list.item(at: 4) == nil)
        try await Self.settled(list, rows: 0..<2)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aRefusedSortIsAnErrorAndNotACrash(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await ItemsOffline.note("n", in: copy)
        let list = Self.open(copy, ReadLog(), sort: Sort(field: .property(name: "Bad Name"), direction: .ascending))
        try await eventually("the refusal arrives") { list.error != nil }
        #expect(list.count == 0 && list.item(at: 0) == nil)
        #expect(!list.isLoading)

        list.sort = nil
        try await eventually("the list is read") { list.error == nil && list.count == 1 }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aBurstOfWritesWhileAReadRunsIsCoalescedIntoOneMoreRead(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let updates = UpdateCount()
        updates.follow(copy)
        _ = try await Self.notes(1, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<1)
        try await Self.drained(updates, past: 0)
        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(idReadsUntil: gate)
        let (before, mark) = (log.lists, updates.value)

        list.heard(CopyUpdate(reread: .everything, connection: .local, lastSynced: nil))
        try await eventually("a read is waiting on the gate") { log.lists > before }
        _ = try await Self.notes(1_000, in: copy)
        try await Self.drained(updates, past: mark)
        #expect(log.lists == before + 1)
        release.yield()
        try await eventually("every item is counted", within: 60) { list.count == 1_001 }
        try await eventually("the list is idle") { !list.isLoading }
        #expect(log.lists == before + 2)
        try await Self.settled(list, rows: 0..<20)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aRowDeletedWhileItsReadIsInFlightLeavesTheListRight(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let made = try await Self.notes(10, in: copy)
        let log = ReadLog()
        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(rowReadsUntil: gate)
        let list = Self.open(copy, log)
        try await eventually("the row read began") { !log.fetched.isEmpty }

        _ = try await copy.items.delete(made[9])
        release.yield()
        try await eventually("the list dropped the item") { list.count == 9 }
        try await Self.settled(list, rows: 0..<9)
        #expect(list.error == nil)
        #expect((0..<9).allSatisfy { list.item(at: $0)?.id != made[9] })
        await copy.close()
    }

    @Test func aPartialAnswerIsReportedAndReadAgainWhenTheCopyIsWhole() async throws {
        let copy = try await CopyKind.real.open()
        _ = try await Self.notes(3, in: copy)
        let completeness = Mutex(Completeness.partial)
        var reads = LiveListReads(copy: copy)
        reads.ids = { filters, sort in
            let listed = try await copy.items.listIDs(filters, sort: sort)
            return Rows(listed.rows, completeness: completeness.withLock { $0 })
        }
        reads.among = { ids, filters, sort in
            var listed = try await copy.items.listIDs(among: ids, filters, sort: sort)
            listed.completeness = completeness.withLock { $0 }
            return listed
        }
        let list = LiveList(copy, reads: reads)
        try await Self.settled(list, rows: 0..<3)
        #expect(list.completeness == .partial)

        completeness.withLock { $0 = .complete }
        _ = try await ItemsOffline.note("more", in: copy)
        try await eventually("the list is whole") { list.completeness == .complete && list.count == 4 }

        completeness.withLock { $0 = .partial }
        _ = try await ItemsOffline.note("filling", in: copy)
        try await eventually("the list says the copy is filling") { list.completeness == .partial && list.count == 5 }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func rereadEverythingListsOnceAndReadsTheWindowAgainAndNoMore(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(300, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        let (lists, fetched) = (log.lists, log.fetched.count)

        list.heard(CopyUpdate(reread: .everything, connection: .local, lastSynced: nil))
        try await eventually("the list read again") { log.lists == lists + 1 && !list.isLoading }
        try await Self.settled(list, rows: 0..<20)

        #expect(log.lists == lists + 1)
        let reread = log.fetched.count - fetched
        #expect(reread >= 20 && reread <= LiveList.firstWindow + LiveList.margin)
        #expect(list.count == 300)
        await copy.close()
    }

    static func entry(titled field: String) -> JSONObject {
        [
            "id": "app.review.entry", "fields": ["one": ["type": "string"], "two": ["type": "string"]],
            "display_hints": ["title_field": .string(field)],
        ]
    }

    @Test(arguments: CopyKind.allCases)
    func aNewTitleFieldShowsInEveryHeldRowAndTheOldTitlesStayUntilThen(kind: CopyKind) async throws {
        let copy = try await kind.open(declaring: [Self.entry(titled: "one")])
        for index in 0..<300 {
            let properties: JSONObject = ["one": .string("one \(index)"), "two": .string("two \(index)")]
            _ = try await copy.items.create(Draft(type: "app.review.entry", properties: properties))
        }
        let log = ReadLog()
        let list = Self.open(copy, log, filters: ListFilters(types: ["app.review.entry"]))
        try await Self.settled(list, rows: 0..<20)
        // Rows off screen are held too, more of them in all than one page reads.
        list.prefetch(200..<220)
        try await Self.settled(list, rows: 200..<220)
        try await Self.quiet(log, list)
        let shown = Array(0..<20) + Array(200..<220)
        let titles = { shown.map { list.item(at: $0)?.title } }
        let (old, held) = (titles(), log.fetched)
        #expect(held.count > 100 && Set(held).count == held.count)
        #expect(old.allSatisfy { $0?.hasPrefix("one ") == true })

        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(rowReadsUntil: gate)
        try await copy.declareTypes([Self.entry(titled: "two")])
        try await eventually("the rows are read again") { log.fetched.count > held.count }
        #expect(titles() == old)

        release.yield()
        try await eventually("the new titles show") { titles().allSatisfy { $0?.hasPrefix("two ") == true } }
        try await Self.quiet(log, list)
        let fresh = try await copy.items.get(shown.compactMap(list.id(at:))).rows
        #expect(titles() == fresh.map(\.title))
        let again = log.fetched[held.count...]
        #expect(again.count == held.count && Set(again) == Set(held))
        await copy.close()
    }

    @Test(arguments: ["attached-to", "comments-on"])
    func aListFilteredByPartFollowsAnEdgeAloneThroughTheRealCore(edgeType: String) async throws {
        let copy = try await CopyKind.real.open()
        let item = try await ItemsOffline.note("item", in: copy)
        let host = try await ItemsOffline.note("host", in: copy)
        let list = Self.open(copy, ReadLog(), filters: ListFilters(filter: "part eq false"))
        try await Self.settled(list)
        #expect(list.count == 2)

        let edge = try #require(try await copy.edges.create(from: item, to: host, type: edgeType).edgeId)
        try await eventually("the part left the list") { list.count == 1 }
        #expect(list.id(at: 0) == host)

        _ = try await copy.edges.delete(edge)
        try await eventually("the item came back") { list.count == 2 }
        await copy.close()
    }

    @Test func aListFilteredByAnEdgeFollowsAnEdgeAloneThroughTheRealCore() async throws {
        let copy = try await CopyKind.real.open()
        let item = try await ItemsOffline.note("item", in: copy)
        let host = try await ItemsOffline.note("host", in: copy)
        let linked = try FilterExpression(
            conditions: [
                .condition(
                    FilterCondition(field: .edge(type: "references", direction: .outbound), operator: .exists))
            ]
        ).encoded()
        let list = Self.open(copy, ReadLog(), filters: ListFilters(filter: linked))
        try await Self.settled(list)
        #expect(list.count == 0)

        let edge = try #require(try await copy.edges.create(from: item, to: host, type: "references").edgeId)
        try await eventually("the item entered the list") { list.id(at: 0) == item }
        #expect(list.count == 1)

        _ = try await copy.edges.delete(edge)
        try await eventually("the item left the list") { list.count == 0 }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func refreshReadsTheIDsAgain(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(3, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<3)
        let before = log.lists

        await list.refresh()
        #expect(log.lists > before)
        #expect(list.count == 3)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aReadOfRowsAloneIsNotLoading(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(300, in: copy)
        let log = ReadLog()
        let list = Self.open(copy, log)
        try await Self.settled(list, rows: 0..<20)
        let (everyID, releaseEveryID) = AsyncStream<Void>.makeStream()
        let (rows, releaseRows) = AsyncStream<Void>.makeStream()
        log.hold(idReadsUntil: everyID)
        let lists = log.lists
        let refreshing = Task { await list.refresh() }
        try await eventually("the read of every ID is held") { log.lists == lists + 1 }

        #expect(list.isLoading && list.item(at: 200) == nil)
        log.hold(rowReadsUntil: rows)
        let fetched = log.fetched.count
        releaseEveryID.yield()
        try await eventually("the read of the rows is held") { log.fetched.count > fetched }
        #expect(!list.isLoading && list.item(at: 200) == nil)
        releaseRows.yield()
        await refreshing.value
        #expect(list.item(at: 200) != nil)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func droppingTheListStopsItsWork(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await Self.notes(5, in: copy)
        let log = ReadLog()
        weak var released: LiveList?
        do {
            let list = Self.open(copy, log)
            try await Self.settled(list, rows: 0..<5)
            released = list
        }
        try await eventually("the list was released") { released == nil }
        let (lists, fetched) = (log.lists, log.fetched.count)

        _ = try await ItemsOffline.note("after", in: copy)
        try await Task.sleep(for: .milliseconds(400))
        #expect(log.lists == lists && log.fetched.count == fetched)
        await copy.close()
    }
}

@MainActor @Suite(.timeLimit(.minutes(2)))
struct LiveListFirstRows {
    @Test(arguments: CopyKind.allCases)
    func theFirstRowsShowWhileEveryIDIsStillBeingRead(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await LiveLists.notes(300, in: copy)
        let log = ReadLog()
        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(readOfEveryIDUntil: gate)
        let list = LiveLists.open(copy, log)

        try await eventually("the first rows show") { (0..<20).allSatisfy { list.item(at: $0) != nil } }
        try await eventually("the read of every ID began") { log.limits == [UInt32(LiveList.head), nil] }
        #expect(list.count == LiveList.head)
        #expect(list.completeness == .partial && list.isLoading && list.error == nil)

        release.yield()
        try await LiveLists.settled(list, rows: 0..<20)
        #expect(list.count == 300 && list.completeness == .complete)
        #expect(log.lists == 2)
        #expect(log.fetched.count == LiveList.head)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases, [LiveList.head - 1, LiveList.head])
    func onlyAnAnswerShorterThanItsLimitIsTheWholeList(kind: CopyKind, count: Int) async throws {
        let copy = try await kind.open()
        _ = try await LiveLists.notes(count, in: copy)
        let log = ReadLog()
        let list = LiveLists.open(copy, log)
        try await LiveLists.settled(list, rows: 0..<count)

        #expect(list.count == count && list.completeness == .complete)
        #expect(log.lists == (count < LiveList.head ? 1 : 2))
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases, [ListFilters(limit: 60), ListFilters(limit: 10, offset: 5)])
    func aListWithItsOwnLimitReadsItsIDsOnce(kind: CopyKind, filters: ListFilters) async throws {
        let copy = try await kind.open()
        _ = try await LiveLists.notes(100, in: copy)
        let log = ReadLog()
        let list = LiveLists.open(copy, log, filters: filters)
        try await LiveLists.settled(list, rows: 0..<10)

        #expect(log.limits == [filters.limit])
        #expect(list.count == Int(filters.limit ?? 0) && list.completeness == .complete)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func filtersAssignedBetweenTheTwoReadsLeaveNothingOfTheOldList(kind: CopyKind) async throws {
        let copy = try await kind.open()
        var kept: [String] = []
        for index in 0..<60 {
            kept.append(try await ItemsOffline.note("kept \(index)", in: copy, tags: ["keep"]))
        }
        _ = try await LiveLists.notes(100, in: copy)
        let log = ReadLog()
        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(readOfEveryIDUntil: gate)
        let list = LiveLists.open(copy, log)
        try await eventually("the read of every ID is held") { log.lists == 2 && list.count == LiveList.head }

        list.filters = ListFilters(tags: ["keep"])
        #expect(list.count == 0 && list.item(at: 0) == nil && list.completeness == .partial)
        release.yield()
        try await LiveLists.settled(list, rows: 0..<20)
        try await LiveLists.quiet(log, list)

        #expect(list.count == 60 && list.completeness == .complete)
        #expect(Set((0..<60).compactMap { list.id(at: $0) }) == Set(kept))
        #expect(log.lists == 4)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aFailedReadOfEveryIDKeepsTheFirstRowsAndTheNextChangeReadsItAgain(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await LiveLists.notes(100, in: copy)
        let log = ReadLog()
        log.failNextReadOfEveryID(with: NeverHappened(what: "the read"))
        let list = LiveLists.open(copy, log)
        try await eventually("the failure arrives") { list.error != nil && !list.isLoading }

        #expect(list.count == LiveList.head && list.completeness == .partial)
        #expect((0..<20).allSatisfy { list.item(at: $0) != nil })
        #expect(log.lists == 2)

        _ = try await ItemsOffline.note("more", in: copy)
        try await eventually("every ID is read") { list.count == 101 && list.completeness == .complete }
        try await LiveLists.settled(list, rows: 0..<20)
        #expect(list.error == nil)
        #expect(log.limits[1...].allSatisfy { $0 == nil })
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func changesAndAPrefetchBetweenTheTwoReadsAllShow(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let made = try await LiveLists.notes(300, in: copy)
        let log = ReadLog()
        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(readOfEveryIDUntil: gate)
        let list = LiveLists.open(copy, log)
        try await eventually("the read of every ID is held") { log.lists == 2 && list.count == LiveList.head }

        let edited = try #require(list.id(at: 3))
        let deleted = try #require(list.id(at: 5))
        try await LiveLists.retitle(edited, "changed", in: copy)
        _ = try await copy.items.delete(deleted)
        let added = try await ItemsOffline.note("added", in: copy)
        list.prefetch(200..<220)
        #expect(list.item(at: 200) == nil)
        release.yield()

        try await eventually("the add and the removal are counted") {
            list.count == 300 && list.completeness == .complete && list.id(at: 0) == added
        }
        try await eventually("the edit shows") { list.item(at: 4)?.title == "changed" }
        try await LiveLists.quiet(log, list)
        let ids = try await copy.items.listIDs().rows
        #expect(ids.count == 300 && !ids.contains(deleted) && Set(ids).isSubset(of: made + [added]))
        #expect((0..<300).allSatisfy { list.id(at: $0) == ids[$0] })
        #expect(Set(log.fetched).isSuperset(of: ids[200..<220]))
        await copy.close()
    }
}

@MainActor @Suite(.timeLimit(.minutes(2)))
struct LiveListPace {
    static let took = Duration.milliseconds(100)

    // An update that costs a read of every ID, as every one that names the catalog does.
    static func change(_ items: [String] = []) -> CopyUpdate {
        CopyUpdate(
            reread: .parts(.init(rows: ChangedRows(items: items), catalog: true)), connection: .local, lastSynced: nil)
    }

    // Reads after a quiet spell. The clock moves only while the read is held, so that read is the one that took `took`.
    static func readEveryID(
        of list: LiveList, taking took: Duration = took, _ log: ReadLog, _ clock: ManualClock,
        meanwhile: () async throws -> Void = {}
    ) async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        log.hold(readOfEveryIDUntil: gate)
        let before = log.lists
        clock.advance(by: .seconds(2))
        list.heard(change())
        try await eventually("a read of every ID is held") { log.lists == before + 1 }
        try await meanwhile()
        clock.advance(by: took)
        release.yield()
        try await eventually("the read ended") { !list.isLoading }
    }

    static func opened(_ kind: CopyKind) async throws -> (WorkingCopy, LiveList, ReadLog, ManualClock) {
        let copy = try await kind.open()
        _ = try await LiveLists.notes(100, in: copy)
        let (log, clock) = (ReadLog(), ManualClock())
        let list = LiveLists.open(copy, log, clock: clock)
        try await LiveLists.settled(list, rows: 0..<20)
        return (copy, list, log, clock)
    }

    @Test(arguments: CopyKind.allCases)
    func aBurstDuringAndAfterAReadOfEveryIDCostsOneMoreReadAfterThePace(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        let (before, fetched) = (log.lists, log.fetched.count)
        try await Self.readEveryID(of: list, log, clock) {
            for _ in 0..<50 { list.heard(Self.change()) }
        }
        for _ in 0..<50 { list.heard(Self.change()) }
        try await eventually("the next read waits") { clock.waiting == 1 && !list.isLoading }

        clock.advance(by: Self.took * 10 - .milliseconds(1))
        try await LiveLists.quiet(log, list)
        #expect(log.lists == before + 1)

        clock.advance(by: .milliseconds(1))
        try await eventually("the burst was read") { log.lists == before + 2 && !list.isLoading }
        clock.advance(by: .seconds(60))
        try await LiveLists.quiet(log, list)
        #expect(log.lists == before + 2)
        #expect(log.fetched.count == fetched + 2 * LiveList.head, "each read takes the held rows, and no others")
        #expect(clock.waiting == 0)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aChangeWaitsTwoSecondsAtMostHoweverManyFollowIt(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        try await Self.readEveryID(of: list, taking: .seconds(1), log, clock)
        let before = log.lists

        list.heard(Self.change())
        try await eventually("the read waits") { clock.waiting == 1 }
        clock.advance(by: .seconds(1))
        list.heard(Self.change())
        try await eventually("the later change was heard") { clock.waiting == 1 && !list.isLoading }
        clock.advance(by: .milliseconds(999))
        try await LiveLists.quiet(log, list)
        #expect(log.lists == before)

        clock.advance(by: .milliseconds(1))
        try await eventually("the change was read") { log.lists == before + 1 && !list.isLoading }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aChangeAfterAQuickReadWaitsAHundredMilliseconds(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        try await Self.readEveryID(of: list, taking: .milliseconds(1), log, clock)
        let before = log.lists

        list.heard(Self.change())
        try await eventually("the read waits") { clock.waiting == 1 }
        clock.advance(by: .milliseconds(99))
        try await LiveLists.quiet(log, list)
        #expect(log.lists == before)
        clock.advance(by: .milliseconds(1))
        try await eventually("the change was read") { log.lists == before + 1 && !list.isLoading }
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aChangeAfterAQuietSpellIsReadWithNoWait(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        try await Self.readEveryID(of: list, log, clock)
        clock.advance(by: Self.took * 10)
        let before = log.lists

        list.heard(Self.change())
        try await eventually("the change was read") { log.lists == before + 1 && !list.isLoading }
        #expect(clock.waiting == 0)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func theScreenReadsItsRowsWhileAChangeWaits(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        try await Self.readEveryID(of: list, log, clock)
        let (before, held) = (log.lists, try #require(list.id(at: 3)))
        let fetched = log.fetched.count

        list.heard(Self.change([held]))
        try await eventually("the change waits") { clock.waiting == 1 }
        #expect(list.item(at: 50) == nil)
        try await eventually("the row asked for was read") { list.item(at: 50) != nil }
        list.prefetch(80..<90)
        try await eventually("the new window was read") { (80..<90).allSatisfy { list.item(at: $0) != nil } }
        #expect(log.lists == before)
        #expect(!log.fetched[fetched...].contains(held))
        try await eventually("the change still waits") { clock.waiting == 1 }

        clock.advance(by: Self.took * 10)
        try await eventually("the change was read") { log.lists == before + 1 && !list.isLoading }
        #expect(log.fetched[fetched...].contains(held))
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func refreshAndANewSortDoNotWait(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        try await Self.readEveryID(of: list, log, clock)
        list.heard(Self.change())
        try await eventually("a read waits") { clock.waiting == 1 }
        let before = log.lists

        await list.refresh()
        #expect(log.lists == before + 1)
        #expect(clock.waiting == 0)

        try await Self.readEveryID(of: list, log, clock)
        list.heard(Self.change())
        try await eventually("a read waits") { clock.waiting == 1 }
        list.sort = Sort(field: .property(name: "title"), direction: .ascending)
        try await LiveLists.settled(list, rows: 0..<20)
        #expect(list.count == 100 && list.completeness == .complete)
        #expect(clock.waiting == 0)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aChangeHeardWhileAFailingReadRunsIsReadAfterThePace(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        log.failNextReadOfEveryID(with: NeverHappened(what: "the read"))
        try await Self.readEveryID(of: list, log, clock) {
            list.heard(Self.change())
            list.prefetch(80..<90)
        }
        #expect(list.error != nil && list.count == 100)
        let before = log.lists
        try await LiveLists.quiet(log, list)
        #expect(list.error != nil && log.lists == before && clock.waiting == 1)

        clock.advance(by: Self.took * 10)
        try await eventually("every ID was read") { log.lists == before + 1 && !list.isLoading }
        #expect(list.error == nil && (80..<90).allSatisfy { list.item(at: $0) != nil })
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anUpdateThatNamesNoRowReadsWhatAFailedReadLeft(kind: CopyKind) async throws {
        let (copy, list, log, clock) = try await Self.opened(kind)
        log.failNextReadOfEveryID(with: NeverHappened(what: "the read"))
        try await Self.readEveryID(of: list, log, clock)
        #expect(list.error != nil && clock.waiting == 0)
        clock.advance(by: Self.took * 10)
        let (before, fetched) = (log.lists, log.fetched.count)

        list.heard(CopyUpdate(reread: .parts(.init(queue: true)), connection: .local, lastSynced: nil))
        try await eventually("every ID was read") { log.lists == before + 1 && !list.isLoading }
        #expect(list.error == nil)
        #expect(log.fetched.count == fetched + LiveList.head, "the held rows were not read again")
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func releasingTheListEndsTheWait(kind: CopyKind) async throws {
        let copy = try await kind.open()
        _ = try await LiveLists.notes(100, in: copy)
        let (log, clock) = (ReadLog(), ManualClock())
        do {
            let list = LiveLists.open(copy, log, clock: clock)
            try await LiveLists.settled(list, rows: 0..<20)
            try await Self.readEveryID(of: list, log, clock)
            list.heard(Self.change())
            try await eventually("a read waits") { clock.waiting == 1 }
        }
        try await eventually("the wait ended") { clock.waiting == 0 }
        await copy.close()
    }

    @Test func aRunOfChangesReachesEveryFollowerAndTheListInFarFewerUpdates() async throws {
        let copy = try await CopyKind.real.open()
        let made = try await LiveLists.notes(300, in: copy)
        let followers = [UpdateCount(), UpdateCount()]
        for follower in followers { follower.follow(copy) }
        let sort = Sort(field: .property(name: "title"), direction: .ascending)
        let list = LiveLists.open(copy, ReadLog(), sort: sort)
        try await LiveLists.settled(list, rows: 0..<20)
        try await eventually("the first updates") { followers.allSatisfy { $0.value == 1 } }

        let started = ContinuousClock.now
        for (index, id) in made.enumerated() { try await LiveLists.retitle(id, "z\(999 - index)", in: copy) }
        try await eventually("every follower heard every change") {
            followers.allSatisfy { $0.items == Set(made) }
        }
        let most = Int((ContinuousClock.now - started) / .milliseconds(100)) + 1
        #expect(followers.allSatisfy { $0.value - 1 <= most })

        try await eventually("the list shows the run") {
            (0..<300).allSatisfy { list.id(at: $0) == made[299 - $0] }
                && (0..<20).allSatisfy { list.item(at: $0)?.title == "z\(700 + $0)" }
        }
        await copy.close()
    }
}
#endif
