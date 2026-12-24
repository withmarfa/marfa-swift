import Foundation
import Observation

package struct LiveListReads: Sendable {
    package var ids: @Sendable (ListFilters, Sort?) async throws -> Rows<String>
    package var rows: @Sendable ([String]) async throws -> Rows<Item>

    init(copy: WorkingCopy) {
        ids = { filters, sort in try await copy.items.listIDs(filters, sort: sort) }
        rows = { ids in try await copy.items.get(ids, includingBin: true) }
    }

    package init(
        ids: @escaping @Sendable (ListFilters, Sort?) async throws -> Rows<String>,
        rows: @escaping @Sendable ([String]) async throws -> Rows<Item>
    ) {
        self.ids = ids
        self.rows = rows
    }
}

/// The ordered item IDs a filter and sort select, and the rows on screen, read from a working copy and kept current as
/// the copy changes.
///
/// Create it on the main actor. It holds every ID but reads a row only when a view asks for it with
/// ``item(at:)`` or ``prefetch(_:)``, a window of rows plus a margin around it, so its cost follows the screen and not
/// the list. A long list shows its first rows before it has read every ID; see ``completeness``.
///
/// On a copy update it reads the IDs again when any item was added, removed or changed, since an edit can move an item
/// or take it out of the filter, and reads again only the held rows the update names. After
/// ``Reread/everything`` it reads the IDs again and the rows around the window, and drops the rows it held.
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

    /// Whether the IDs are being read for the first time or again.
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
            if pending.changed.count > Pending.limit { pending.everything = true }
        }
        if Self.needsEveryID(after: update.reread) { pending.everyID = true }
        guard pending.everyID || !pending.changed.isEmpty else { return }
        let latest = clock.now + Self.longestWait
        pending.readBy = min(pending.readBy ?? latest, latest)
        changed()
    }

    nonisolated private static func needsEveryID(after reread: Reread) -> Bool {
        switch reread {
        case .everything: true
        case .parts(let parts): !parts.rows.items.isEmpty || !parts.rows.removedItems.isEmpty || parts.catalog
        }
    }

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
        var dropAll: Bool
        var changed: Set<String>
        var windows: [Range<Int>]
        var listed: [String]
        var held: [String: Item]
        var absent: Set<String>
    }

    private struct Outcome {
        var listed: [String]
        var hasMore: Bool
        var completeness: Completeness?
        var fresh: [String: Item]
        var missing: Set<String>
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
            began: now, takesChanges: takesChanges, relist: taken.everyID,
            headOnly: ids.isEmpty && filters.limit == nil && filters.offset == nil, dropAll: taken.everything,
            changed: taken.changed, windows: windows, listed: ids, held: rows, absent: absent)
        if plan.relist { isLoading = true }
        let (reads, filters, sort) = (reads, filters, sort)
        let task = Task { @concurrent [weak self] in
            let result: Result<Outcome, any Error>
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

    private func wait(until due: Duration) -> Task<Void, Never> {
        let clock = clock
        return Task { @concurrent [weak self] in
            do { try await clock.sleep(for: due - clock.now) } catch { return }
            await self?.changed()
        }
    }

    nonisolated private static func read(_ plan: Plan, _ reads: LiveListReads, _ filters: ListFilters, _ sort: Sort?)
        async throws -> Outcome
    {
        var listed = plan.listed
        var completeness: Completeness?
        var hasMore = false
        if plan.relist {
            var filters = filters
            if plan.headOnly { filters.limit = UInt32(Self.head) }
            let answer = try await reads.ids(filters, sort)
            listed = answer.rows
            hasMore = plan.headOnly && listed.count >= Self.head
            completeness = hasMore ? .partial : answer.completeness
        }
        let held = plan.dropAll ? [:] : plan.held
        var wanted = Set<String>()
        for window in plan.windows {
            for index in near(window).clamped(to: listed.indices) { wanted.insert(listed[index]) }
        }
        wanted = wanted.filter { held[$0] == nil || plan.changed.contains($0) }
        if !plan.relist { wanted = wanted.filter { !plan.absent.contains($0) } }
        let listedSet = plan.relist ? Set(listed) : []
        let stale = held.keys.filter {
            plan.changed.contains($0) && (!plan.relist || listedSet.contains($0))
        }
        let fetching = Array(wanted.union(stale))

        var fresh: [String: Item] = [:]
        for start in stride(from: 0, to: fetching.count, by: Self.batch) {
            let chunk = Array(fetching[start..<min(fetching.count, start + Self.batch)])
            for item in try await reads.rows(chunk).rows { fresh[item.id] = item }
        }
        return Outcome(
            listed: listed, hasMore: hasMore, completeness: completeness, fresh: fresh,
            missing: Set(fetching).subtracting(fresh.keys))
    }

    private func finishRead(_ number: Int, _ plan: Plan, _ result: Result<Outcome, any Error>) {
        guard schedule.end(number) != .obsolete else { return }
        if plan.takesChanges {
            let now = clock.now
            restUntil = now + max((now - plan.began) * Self.restPerRead, Self.shortestRest)
        }
        apply(plan, result)
        if startRead() { return }
        isLoading = false
        finishWaiting()
    }

    private func apply(_ plan: Plan, _ result: Result<Outcome, any Error>) {
        switch result {
        case .success(let outcome):
            if plan.relist {
                if ids != outcome.listed { ids = outcome.listed }
                if let completeness = outcome.completeness, self.completeness != completeness {
                    self.completeness = completeness
                }
                absent = []
            }
            let listed = plan.relist ? Set(outcome.listed) : nil
            var kept = plan.dropAll ? [:] : rows
            if let listed { kept = kept.filter { listed.contains($0.key) } }
            for (id, item) in outcome.fresh where listed?.contains(id) ?? true {
                kept[id] = item
                lastUse[id] = readsStarted
            }
            absent.formUnion(outcome.missing)
            if plan.dropAll || !outcome.fresh.isEmpty || kept.count != rows.count {
                rows = trimmed(kept)
                lastUse = lastUse.filter { rows[$0.key] != nil }
            }
            if error != nil { error = nil }
            if outcome.hasMore { readEveryIDAtOnce() }
        case .failure(let failure):
            pending.everyID = pending.everyID || plan.relist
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
