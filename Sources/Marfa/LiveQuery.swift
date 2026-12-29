import Foundation
import Observation
import Synchronization

/// What a ``LiveQuery`` reads from its working copy, and what it shows until the first read ends.
///
/// `init(placeholder:changesAt:_:)` makes any read the statics here do not cover.
public struct Reading<Value: Sendable & Equatable>: Sendable {
    let placeholder: Value
    let changesAt: (@Sendable (WorkingCopy) async throws -> Date?)?
    let read: @Sendable (WorkingCopy) async throws -> Value

    /// A reading whose `read` runs against the query's copy each time the query refreshes; it can run often and while
    /// the copy is closing, so it only reads.
    ///
    /// `changesAt` says when the answer next changes by the date alone, such as ``Items/filterChangesAt(_:timeZone:)``
    /// for a filter with a relative date. The query asks it before each read, and reads again at that time and when the
    /// device's clock or time zone changes.
    public init(
        placeholder: Value, changesAt: (@Sendable (WorkingCopy) async throws -> Date?)? = nil,
        _ read: @escaping @Sendable (WorkingCopy) async throws -> Value
    ) {
        self.placeholder = placeholder
        self.changesAt = changesAt
        self.read = read
    }
}

extension Reading where Value == Rows<Item> {
    /// The items `filters` select, as `items.list(_:sort:)` answers them.
    public static func list(_ filters: ListFilters = ListFilters(), sort: Sort? = nil) -> Reading {
        Reading(placeholder: .unread, changesAt: datesTurn(in: filters.filter, filters.timeZone)) { copy in
            try await copy.items.list(filters, sort: sort)
        }
    }

    /// The items a full-text search finds, best match first.
    ///
    /// Without a `limit` the result holds the copy's default number of hits.
    public static func search(_ text: String, filters: SearchFilters = SearchFilters(), limit: Int? = nil) -> Reading {
        Reading(placeholder: .unread, changesAt: datesTurn(in: filters.filter, filters.timeZone)) { copy in
            let hits =
                if let limit {
                    try await copy.search(text, filters: filters, limit: limit)
                } else {
                    try await copy.search(text, filters: filters)
                }
            return Rows(hits.map(\.item), completeness: hits.completeness)
        }
    }

    private static func datesTurn(
        in filter: String?, _ timeZone: TimeZone?
    ) -> (@Sendable (WorkingCopy) async throws -> Date?)? {
        guard let filter else { return nil }
        return { copy in try await copy.items.filterChangesAt(filter, timeZone: timeZone) }
    }
}

extension Reading where Value == Item? {
    /// One item, `nil` while the copy does not hold it or it is in the bin.
    ///
    /// While a hydration fills the copy, an item not held yet fails the read with `hydrationIncomplete`.
    public static func item(_ id: String) -> Reading {
        Reading(placeholder: nil) { copy in try await copy.items.get(id) }
    }
}

extension Reading where Value == [QueuedWrite] {
    /// Every write the queue holds, as `queue.all()` answers.
    public static var queue: Reading {
        Reading(placeholder: []) { copy in try await copy.queue.all() }
    }
}

/// Rows, or one item, read from a working copy and read again whenever the copy changes, for a view to show.
///
/// Where a filter holds a relative date, such as today, it also reads again when the day turns, and when the device's
/// clock or time zone changes.
///
/// Create it on the main actor; it reads its copy for life, so a view for another copy makes another query. Assign
/// ``reading`` to change what it reads.
///
/// It does not page: a reload reads and compares the whole result, so an app with many rows bounds it with
/// `ListFilters.limit`.
@MainActor @Observable
public final class LiveQuery<Value: Sendable & Equatable> {
    /// The copy the query reads.
    public let copy: WorkingCopy

    /// What the query reads.
    ///
    /// Assigning it starts a new read at once and drops the answer of any read still running.
    public var reading: Reading<Value> {
        didSet {
            dates.stop()
            startRead()
        }
    }

    /// What the last successful read answered, or the reading's placeholder before one.
    public private(set) var value: Value

    /// Whether a read is running: from the query's creation until its first read ends, and during every later one.
    public private(set) var isLoading = true

    /// Why the last read failed, and `nil` after a read succeeds; ``value`` stays what the last successful read
    /// answered.
    public private(set) var error: (any Error)?

    /// What the copy is doing with its server, as the latest update said; `.connecting` until the first update arrives.
    ///
    /// It says nothing of a failed read; see ``error``.
    public private(set) var connection = CopyConnection.connecting

    @ObservationIgnored private var schedule = ReadSchedule()
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    nonisolated private let tasks = Tasks()
    nonisolated private let dates: DateWatch

    /// Reads `copy` as `reading` says, and keeps reading as the copy changes until the query is released.
    public convenience init(_ copy: WorkingCopy, reading: Reading<Value>) {
        self.init(copy, reading: reading, clock: ContinuousClock())
    }

    package init(_ copy: WorkingCopy, reading: Reading<Value>, clock: some Clock<Duration>) {
        dates = DateWatch(clock: Feed.RefillClock(clock))
        self.copy = copy
        self.reading = reading
        value = reading.placeholder
        follow()
    }

    /// Reads now, and returns after a read that began after this call.
    public func refresh() async {
        changed()
        guard schedule.running else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func follow() {
        let updates = copy.updates()
        let task = Task { @concurrent [weak self] in
            for await update in updates {
                guard let query = self else { return }
                await query.heard(update)
            }
        }
        tasks.replaceFollow(task)
    }

    private func heard(_ update: CopyUpdate) {
        if connection != update.connection { connection = update.connection }
        if !update.reread.isEmpty { changed() }
    }

    private func changed() {
        if schedule.heard() { startRead() }
    }

    private func startRead() {
        let number = schedule.start()
        isLoading = true
        let (reading, copy) = (reading, copy)
        let task = Task { @concurrent [weak self] in
            // Asked before the read, or a midnight between the two would be missed.
            if let changesAt = reading.changesAt {
                do { await self?.watchDates(until: try await changesAt(copy), number) } catch {}
            }
            let result: Result<Value, any Error>
            do {
                result = .success(try await reading.read(copy))
            } catch {
                result = .failure(error)
            }
            await self?.finishRead(number, result)
        }
        tasks.replaceRead(task)
    }

    private func watchDates(until next: Date?, _ number: Int) {
        guard number == schedule.current else { return }
        dates.watch(until: next) { [weak self] in await self?.changed() }
    }

    private func finishRead(_ number: Int, _ result: Result<Value, any Error>) {
        switch schedule.end(number) {
        case .obsolete:
            return
        case .again:
            apply(result)
            startRead()
        case .idle:
            apply(result)
            isLoading = false
            finishWaiting()
        }
    }

    private func apply(_ result: Result<Value, any Error>) {
        switch result {
        case .success(let answer):
            value = answer
            if error != nil { error = nil }
        case .failure(let failure):
            error = failure
        }
    }

    private func finishWaiting() {
        guard !schedule.running else { return }
        for waiter in waiting.drain() { waiter.resume() }
    }
}

struct ReadSchedule {
    private(set) var current = 0
    private(set) var running = false
    private var changedMeanwhile = false

    enum End {
        case obsolete
        case again
        case idle
    }

    mutating func heard() -> Bool {
        guard running else { return true }
        changedMeanwhile = true
        return false
    }

    mutating func start() -> Int {
        current += 1
        running = true
        changedMeanwhile = false
        return current
    }

    mutating func end(_ number: Int) -> End {
        guard running, number == current else { return .obsolete }
        if changedMeanwhile { return .again }
        running = false
        return .idle
    }
}

// Held apart from the query so its `deinit`, which cannot touch main actor state, can cancel them. The tasks hold
// the query weakly and this not at all, or `deinit` would never run.
final class Tasks: Sendable {
    private struct Held {
        var follow: Task<Void, Never>?
        var read: Task<Void, Never>?
        var wait: Task<Void, Never>?
    }

    private let held = Mutex(Held())

    func replaceFollow(_ task: Task<Void, Never>) {
        held.withLock {
            $0.follow?.cancel()
            $0.follow = task
        }
    }

    func replaceRead(_ task: Task<Void, Never>) {
        held.withLock {
            $0.read?.cancel()
            $0.read = task
        }
    }

    func replaceWait(_ task: Task<Void, Never>?) {
        held.withLock {
            $0.wait?.cancel()
            $0.wait = task
        }
    }

    deinit {
        held.withLock {
            $0.follow?.cancel()
            $0.read?.cancel()
            $0.wait?.cancel()
        }
    }
}
