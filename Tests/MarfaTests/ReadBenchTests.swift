import Foundation
import MarfaCore
import Testing

@testable import Marfa

@Suite(.serialized)
struct ReadBench {
    static let rows = ProcessInfo.processInfo.environment["MARFA_READ_BENCH_ROWS"].flatMap(Int.init)

    @MainActor
    @Test(.enabled(if: rows != nil, "set MARFA_READ_BENCH_ROWS to the number of notes to time"))
    func timesAWholeListingTheIDListingsAndTheBatchReads() async throws {
        let count = try #require(Self.rows)
        let copy = try await WorkingCopy.open(store: temporaryStore())
        let body = String(repeating: "A line of a note's body, with [[a link]] in it. ", count: 6)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let seeding = ContinuousClock.now
        for index in 0..<count {
            let spread = TimeInterval((index * 7_919) % count) * 60
            _ = try await copy.items.create(
                Draft(
                    type: "core.note",
                    properties: ["title": .string("Note \(index)"), "body": .string(body)],
                    occurredAt: origin.addingTimeInterval(spread).formatted(.iso8601)))
        }
        print("seeded \(count) notes in \(ContinuousClock.now - seeding)")

        let filters = Marfa.ListFilters(allStates: true)
        let listed = try await copy.items.list(filters)
        #expect(listed.count == count)

        let everything = try await Self.timed { _ = try await copy.items.list(filters) }
        var lines: [String] = []
        for field in [Marfa.SortField.createdAt, .updatedAt, .occurredAt, .lastActivityAt] {
            let sort = Marfa.Sort(field: field, direction: .descending)
            let rows = try await Self.timed { _ = try await copy.items.list(filters, sort: sort) }
            let ids = try await Self.timed { _ = try await copy.items.listIDs(filters, sort: sort) }
            lines.append("  \(field) desc: items.list \(rows), items.listIDs \(ids)")
        }
        let deep = Marfa.ListFilters(allStates: true, limit: 50, offset: UInt32(min(40_000, max(0, count - 50))))
        let deepRows = try await Self.timed { _ = try await copy.items.list(deep) }
        let deepIDs = try await Self.timed { _ = try await copy.items.listIDs(deep) }
        lines.append("  offset \(deep.offset ?? 0), limit 50: items.list \(deepRows), items.listIDs \(deepIDs)")

        let packed = Listing(items: listed.rows, completeness: listed.completeness)
        let decode = try await Self.timed { _ = try packed.answer }
        let fifty = try await copy.items.listIDs(filters).rows.prefix(50).map { $0 }
        let batch = try await Self.timed { _ = try await copy.items.get(fifty) }

        let thousand = Array(try await copy.items.listIDs(filters).rows.prefix(1_000))
        let links = try await Self.timed { _ = try await copy.items.links(in: thousand) }

        let opening = try await Self.timed {
            let list = LiveList(copy, filters: filters)
            while (0..<20).contains(where: { list.item(at: $0) == nil }) {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        let whole = try await Self.timed {
            let list = LiveList(copy, filters: filters)
            while list.isLoading { try await Task.sleep(for: .milliseconds(1)) }
            #expect(list.count == count)
        }

        print(
            """
            read bench, \(count) notes, \(Self.build) build (median of 5):
              items.list(allStates) of every row into Swift: \(everything)
              of which decoding the rows: \(decode)
            \(lines.joined(separator: "\n"))
              items.get of 50 ids: \(batch)
              items.links(in:) of 1,000 ids: \(links)
              LiveList from open to the first 20 rows: \(opening)
              LiveList from open to every ID: \(whole)
            """)
        await copy.close()
    }

    private static var build: String {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }

    @MainActor private static func timed(_ work: () async throws -> Void) async throws -> Duration {
        try await median {
            let start = ContinuousClock.now
            try await work()
            return ContinuousClock.now - start
        }
    }

    @MainActor private static func median(_ work: () async throws -> Duration) async throws -> Duration {
        var times: [Duration] = []
        for _ in 0..<5 { times.append(try await work()) }
        return times.sorted()[2]
    }
}
