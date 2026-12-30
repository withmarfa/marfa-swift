import Foundation
import Observation

package struct LiveListReads: Sendable {
    package var ids: @Sendable (ListFilters, Sort?) async throws -> Rows<String>
    package var among: @Sendable ([String], ListFilters, Sort?) async throws -> ListedAmong
    package var rows: @Sendable ([String]) async throws -> Rows<Item>
    package var changesAt: @Sendable (ListFilters) async throws -> Date?

    package init(copy: WorkingCopy) {
        ids = { filters, sort in try await copy.items.listIDs(filters, sort: sort) }
        among = { ids, filters, sort in try await copy.items.listIDs(among: ids, filters, sort: sort) }
        rows = { ids in try await copy.items.get(ids, includingBin: true) }
        changesAt = { filters in
            guard let filter = filters.filter else { return nil }
            return try await copy.items.filterChangesAt(filter, timeZone: filters.timeZone)
        }
    }
}

/// The ordered item IDs a filter and sort select, and the rows on screen, read from a working copy and kept current as
/// the copy changes.
///
/// Create it on the main actor. It holds every ID but reads a row only when a view asks for it with
/// ``item(at:)`` or ``prefetch(_:)``, a window of rows plus a margin around it, so its cost follows the screen and not
/// the list. A long list shows its first rows before it has read every ID; see ``completeness``.
///
/// On a copy update it asks the copy only about the items the update names, however long the list is: whether the list
/// holds each one now, and beside which IDs. It then reads again the held rows among them. An update that names only
/// items the list neither held nor gains reads no row and redraws nothing, unless the types changed.
///
/// It reads every ID again where that can't settle the list: an item lands past the first 100 IDs, other than at the
/// end or where it was; more than about 300 items changed at once; one item's change can move another, as a parent's can
/// under `beneath`; the types changed; ``filters`` has a `limit` or an `offset`; or ``completeness`` is `.partial`.
///
/// When the types changed it also reads every row it holds again, since their titles can change, and keeps the old rows
/// until then. After ``Reread/everything`` it drops the rows it held, and reads those around the window.
///
/// Where the filter holds a relative date, such as today, it also reads every ID again when the day turns, and when the
/// device's clock or time zone changes.
///
/// When changes follow one another, the list rests between its reads: at least 100 milliseconds, and longer when a read
/// takes longer, but never more than two seconds after a change. A change after a quiet spell is read at once.
@MainActor @Observable
public final class LiveList {
    /// The copy the list reads.
    public let copy: WorkingCopy

    /// The items the list selects.
    ///
    /// Assigning it clears the list and reads the IDs, and the first rows, again at once.
    public var filters: ListFilters {
        didSet { restart() }
    }

    /// The order of the list; the copy's own order for `nil`.
    ///
    /// Assigning it clears the list and reads the IDs, and the first rows, again at once.
    public var sort: Sort? {
        didSet { restart() }
    }

    /// How many IDs the list holds, which is how many items it selects only when ``completeness`` is not `.partial`.
    public var count: Int { ids.count }

    /// Whether the copy was whole when the IDs were read; `.partial` before the first read, and while a long list
    /// holds only its first IDs.
    ///
    /// It stays `.partial` when the read of every ID fails after the first rows were shown.
    public private(set) var completeness = Completeness.partial

    /// Whether every ID is being read, for the first time or again.
    public private(set) var isLoading = true

    /// Why the last read failed, and `nil` after a read succeeds.
    ///
    /// The IDs and rows stay what the last successful read answered, and no row is read on demand while this is set.
    public private(set) var error: (any Error)?

    /// What the copy is doing with its server, as the latest update said; `.connecting` until the first update arrives.
    public private(set) var connection = CopyConnection.connecting

    private var ids: [String] = []
    private var rows: [String: Item] = [:]

    @ObservationIgnored private var schedule = ReadSchedule()
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var pending = Pending()
    @ObservationIgnored private var anchor = 0..<LiveList.firstWindow
    @ObservationIgnored private var asked: Range<Int>?
    @ObservationIgnored private var lastUse: [String: Int] = [:]
    @ObservationIgnored private var readsStarted = 0
    @ObservationIgnored private var absent: Set<String> = []
    @ObservationIgnored private var fetchRequested = false
    @ObservationIgnored private var restUntil = Duration.zero
    nonisolated private let tasks = Tasks()
    nonisolated private let dates: DateWatch
    private let reads: LiveListReads
    private let clock: Feed.RefillClock

    nonisolated static let batch = 100
    package nonisolated static let margin = 25
    package nonisolated static let heldLimit = 600
    package nonisolated static let firstWindow = 20
    package nonisolated static let head = firstWindow + margin
    nonisolated static let restPerRead = 10
    nonisolated static let shortestRest = Duration.milliseconds(100)
    nonisolated static let longestWait = Duration.seconds(2)

    private struct Pending {
        var readBy: Duration? = atOnce
        var everyID = true
        var everyHeldRow = false
        var everything = true
        var changed: Set<String> = []

        static let none = Pending(readBy: nil, everyID: false, everything: false)
        static let atOnce = Duration.zero
        static let limit = 5_000
    }

    /// Reads the IDs `filters` and `sort` select from `copy` and keeps them current until the list is released.
    public convenience init(_ copy: WorkingCopy, filters: ListFilters = ListFilters(), sort: Sort? = nil) {
        self.init(copy, filters: filters, sort: sort, reads: LiveListReads(copy: copy))
    }

    package init(
        _ copy: WorkingCopy, filters: ListFilters = ListFilters(), sort: Sort? = nil, reads: LiveListReads,
        clock: some Clock<Duration> = ContinuousClock()
    ) {
        self.copy = copy
        self.filters = filters
        self.sort = sort
        self.reads = reads
        self.clock = Feed.RefillClock(clock)
        dates = DateWatch(clock: self.clock)
        start()
    }

    /// The ID at `index`, or `nil` past the end of the list.
    public func id(at index: Int) -> String? {
        ids.indices.contains(index) ? ids[index] : nil
    }

    /// The row at `index`, or `nil` before it is read or past the end of the list.
    ///
    /// A row not read yet is read, with the rows around it, and the list changes when they arrive.
    public func item(at index: Int) -> Item? {
        guard ids.indices.contains(index) else { return nil }
        if let row = rows[ids[index]] {
            lastUse[row.id] = readsStarted
            return row
        }
        if !absent.contains(ids[index]) {
            ask(index)
            requestFetch()
        }
        return nil
    }

    /// Tells the list which indices are on screen, so it reads their rows, and the rows around them, ahead of the
    /// view asking.
    ///
    /// The list keeps those rows, and reads any that go missing, until the next call or a change to ``filters`` or
    /// ``sort``. Indices past the end of the list are left out.
    public func prefetch(_ visible: Range<Int>) {
        let range = max(0, visible.lowerBound)..<max(0, visible.upperBound)
        guard !range.isEmpty else { return }
        anchor = range
        if missingRows(near: anchor) { requestFetch() }
    }

    /// Reads now, and returns after a read that began after this call.
    public func refresh() async {
        readEveryIDAtOnce()
        changed()
        guard schedule.running else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func start() {
        let updates = copy.updates()
        let task = Task { @concurrent [weak self] in
            for await update in updates {
                guard let list = self else { return }
                await list.heard(update)
            }
        }
        tasks.replaceFollow(task)
    }

    private func restart() {
        dates.stop()
        ids = []
        rows = [:]
        absent = []
        completeness = .partial
        error = nil
        anchor = 0..<Self.firstWindow
        asked = nil
        lastUse = [:]
        pending = Pending()
        startRead()
    }

    private func ask(_ index: Int) {
        guard !Self.near(anchor).contains(index) else { return }
        guard let held = asked, Self.near(held).contains(index) else {
            asked = index..<index + 1
            return
        }
        let joined = min(held.lowerBound, index)..<max(held.upperBound, index + 1)
        asked = joined.count <= Self.batch ? joined : index..<index + 1
    }

    nonisolated private static func near(_ window: Range<Int>) -> Range<Int> {
        max(0, window.lowerBound - margin)..<(window.upperBound + margin)
    }

    private func missingRows(near window: Range<Int>) -> Bool {
        let range = Self.near(window).clamped(to: ids.indices)
        return range.contains { rows[ids[$0]] == nil && !absent.contains(ids[$0]) }
    }

    private func requestFetch() {
        guard error == nil, !fetchRequested else { return }
        fetchRequested = true
        Task { [weak self] in
            guard let list = self else { return }
            list.fetchRequested = false
            list.changed()
        }
    }

    package func heard(_ update: CopyUpdate) {
        if connection != update.connection { connection = update.connection }
        switch update.reread {
        case .everything:
            pending.everything = true
        case .parts(let parts):
            pending.changed.formUnion(parts.rows.items)
            pending.changed.formUnion(parts.rows.removedItems)
            if parts.catalog { (pending.everyID, pending.everyHeldRow) = (true, true) }
            if pending.changed.count > Pending.limit { pending.everything = true }
        }
        if pending.everything { pending.everyID = true }
        guard pending.everyID || !pending.changed.isEmpty else { return }
        let latest = clock.now + Self.longestWait
        pending.readBy = min(pending.readBy ?? latest, latest)
        changed()
    }

    package var isIdle: Bool { !schedule.running && pending.readBy == nil }

    private var canPlaceChanges: Bool { completeness != .partial && filters.limit == nil && filters.offset == nil }

    private func readEveryIDAtOnce() {
        pending.everyID = true
        pending.readBy = Pending.atOnce
    }

    private func changed() {
        if !schedule.running { startRead() }
    }

    private struct Plan {
        var began: Duration
        var takesChanges: Bool
        var relist: Bool
        var headOnly: Bool
        var everyHeldRow: Bool
        var dropAll: Bool
        var changed: Set<String>
        var windows: [Range<Int>]
        var listed: [String]
        var completeness: Completeness
        var rows: [String: Item]
        var absent: Set<String>
    }

    private struct Outcome {
        var listed: [String]?
        var hasMore: Bool
        var completeness: Completeness
        var rows: [String: Item]
        var fresh: [String]
        var absent: Set<String>
    }

    @discardableResult
    private func startRead() -> Bool {
        let now = clock.now
        let due = pending.readBy.map { min($0, restUntil) }
        let takesChanges = due.map { $0 <= now } ?? false
        tasks.replaceWait(takesChanges ? nil : due.map(wait(until:)))
        let windows = [anchor] + (asked.map { [$0] } ?? [])
        guard takesChanges || error == nil && windows.contains(where: missingRows(near:)) else { return false }
        let number = schedule.start()
        readsStarted += 1
        asked = nil
        let taken = takesChanges ? pending : .none
        if takesChanges { pending = .none }
        let plan = Plan(
            began: now, takesChanges: takesChanges,
            relist: taken.everyID || !taken.changed.isEmpty && !canPlaceChanges,
            headOnly: ids.isEmpty && filters.limit == nil && filters.offset == nil, everyHeldRow: taken.everyHeldRow,
            dropAll: taken.everything, changed: taken.changed, windows: windows, listed: ids,
            completeness: completeness, rows: rows, absent: absent)
        if isLoading != plan.relist { isLoading = plan.relist }
        let (reads, filters, sort) = (reads, filters, sort)
        let task = Task { @concurrent [weak self] in
            // Asked before the read, or a midnight between the two would be missed.
            if plan.relist {
                do { await self?.watchDates(until: try await reads.changesAt(filters), number) } catch {}
            }
            let result: Result<Outcome?, any Error>
            do {
                result = .success(try await Self.read(plan, reads, filters, sort))
            } catch {
                result = .failure(error)
            }
            await self?.finishRead(number, plan, result)
        }
        tasks.replaceRead(task)
        return true
    }

    private func watchDates(until next: Date?, _ number: Int) {
        guard number == schedule.current else { return }
        dates.watch(until: next) { [weak self] in await self?.dateChanged() }
    }

    private func dateChanged() {
        readEveryIDAtOnce()
        changed()
    }

    private func wait(until due: Duration) -> Task<Void, Never> {
        let clock = clock
        return Task { @concurrent [weak self] in
            do { try await clock.sleep(for: due - clock.now) } catch { return }
            await self?.changed()
        }
    }

    // `nil` where the changes can only be placed by reading every ID.
    nonisolated private static func read(_ plan: Plan, _ reads: LiveListReads, _ filters: ListFilters, _ sort: Sort?)
        async throws -> Outcome?
    {
        var (listed, completeness, rows, absent) = (plan.listed, plan.completeness, plan.rows, plan.absent)
        var hasMore = false
        if plan.relist {
            var filters = filters
            if plan.headOnly { filters.limit = UInt32(Self.head) }
            let answer = try await reads.ids(filters, sort)
            listed = answer.rows
            hasMore = plan.headOnly && listed.count >= Self.head
            completeness = hasMore ? .partial : answer.completeness
            let ids = Set(listed)
            rows = plan.dropAll ? [:] : rows.filter { ids.contains($0.key) }
            absent = []
        } else if !plan.changed.isEmpty {
            guard let placed = try? await place(plan, reads, filters, sort) else { return nil }
            listed = placed.listed
            for id in placed.left { rows[id] = nil }
            absent.subtract(plan.changed)
        }
        var fetching = plan.everyHeldRow ? Set(rows.keys) : plan.changed.filter { rows[$0] != nil }
        for window in plan.windows {
            for id in listed[near(window).clamped(to: listed.indices)] where rows[id] == nil && !absent.contains(id) {
                fetching.insert(id)
            }
        }
        let wanted = Array(fetching)
        var fresh: [String] = []
        for start in stride(from: 0, to: wanted.count, by: Self.batch) {
            let chunk = Array(wanted[start..<min(wanted.count, start + Self.batch)])
            for item in try await reads.rows(chunk).rows {
                rows[item.id] = item
                fresh.append(item.id)
            }
        }
        return Outcome(
            listed: listed == plan.listed ? nil : listed, hasMore: hasMore, completeness: completeness, rows: rows,
            fresh: fresh, absent: absent.union(fetching.subtracting(fresh)))
    }

    nonisolated private static func place(
        _ plan: Plan, _ reads: LiveListReads, _ filters: ListFilters, _ sort: Sort?
    ) async throws -> (listed: [String], left: Set<String>)? {
        // Asked without the anchors, or one that is a parent or holds a part answers `everything` for every change.
        let changed = try await reads.among(Array(plan.changed), filters, sort)
        guard !changed.everything, changed.completeness == plan.completeness else { return nil }
        guard !changed.ids.isEmpty || plan.listed.contains(where: plan.changed.contains) else {
            return (plan.listed, [])
        }
        let placement = ListPlacement(of: plan.changed, in: plan.listed)
        let answer = try await reads.among(placement.question(placing: changed.ids), filters, sort)
        guard answer.completeness == plan.completeness, let listed = placement.list(answer.ids) else { return nil }
        return (listed, plan.changed.subtracting(answer.ids))
    }

    private func finishRead(_ number: Int, _ plan: Plan, _ result: Result<Outcome?, any Error>) {
        guard schedule.end(number) != .obsolete else { return }
        if plan.takesChanges {
            let now = clock.now
            restUntil = now + max((now - plan.began) * Self.restPerRead, Self.shortestRest)
        }
        apply(plan, result)
        if startRead() { return }
        if isLoading { isLoading = false }
        finishWaiting()
    }

    private func apply(_ plan: Plan, _ result: Result<Outcome?, any Error>) {
        switch result {
        case .success(let outcome?):
            if let listed = outcome.listed { ids = listed }
            if completeness != outcome.completeness { completeness = outcome.completeness }
            absent = outcome.absent
            if plan.dropAll || !outcome.fresh.isEmpty || outcome.rows.count != rows.count {
                for id in outcome.fresh where rows[id] == nil { lastUse[id] = readsStarted }
                rows = trimmed(outcome.rows)
                lastUse = lastUse.filter { rows[$0.key] != nil }
            }
            if error != nil { error = nil }
            if outcome.hasMore { readEveryIDAtOnce() }
        case .success(nil):
            asked = asked ?? plan.windows.dropFirst().first
            pending.changed.formUnion(plan.changed)
            readEveryIDAtOnce()
        case .failure(let failure):
            pending.everyID = pending.everyID || plan.relist
            pending.everyHeldRow = pending.everyHeldRow || plan.everyHeldRow
            pending.everything = pending.everything || plan.dropAll
            pending.changed.formUnion(plan.changed)
            error = failure
        }
    }

    // Evicting by least recent use keeps the rows of the views SwiftUI still evaluates off screen; evicting by distance
    // from the window makes those views ask again after every change and read forever.
    private func trimmed(_ kept: [String: Item]) -> [String: Item] {
        guard kept.count > Self.heldLimit else { return kept }
        let window = Set(Self.near(anchor).clamped(to: ids.indices).map { ids[$0] })
        var trimmed = kept.filter { window.contains($0.key) }
        let others = kept.keys.filter { !window.contains($0) }.sorted {
            lastUse[$0, default: 0] > lastUse[$1, default: 0]
        }
        for id in others.prefix(max(0, Self.heldLimit - trimmed.count)) { trimmed[id] = kept[id] }
        return trimmed
    }

    private func finishWaiting() {
        guard !schedule.running else { return }
        for waiter in waiting.drain() { waiter.resume() }
    }
}
