import Foundation
import Testing

@testable import Marfa

@Suite(.timeLimit(.minutes(1)))
struct RelativeDateReads {
    // 25 hours apart, so today in one is never today in the other. Yesterday is asked for too, so that a midnight
    // during the test changes no answer.
    static let ahead = TimeZone(identifier: "Pacific/Kiritimati")
    static let behind = TimeZone(identifier: "Pacific/Pago_Pago")
    static let recent = "properties.due_at in [today, today-1]"

    static func due(_ day: String, in copy: WorkingCopy) async throws -> String {
        try #require(
            try await copy.items.create(
                Draft(type: "core.task", properties: ["title": "Pay rent", "due_at": .string(day)])
            ).itemId)
    }

    static func day(in zone: TimeZone?) throws -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(zone)
        return ItemDate.day(.now, calendar: calendar)
    }

    @Test func everyReadCountsFromTodayInTheZoneItNames() async throws {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        let id = try await Self.due(try Self.day(in: Self.ahead), in: copy)
        for (zone, expected) in [(Self.ahead, [id]), (Self.behind, [])] {
            let filters = ListFilters(filter: Self.recent, timeZone: zone)
            #expect(try await copy.items.list(filters).map(\.id) == expected)
            #expect(try await copy.items.listIDs(filters).rows == expected)
            #expect(try await copy.items.listIDs(among: [id], filters).ids == expected)
            let search = SearchFilters(filter: Self.recent, timeZone: zone)
            #expect(try await copy.search("rent", filters: search).map(\.item.id) == expected)
            #expect(try await Reading<Rows<Item>>.list(filters).read(copy).map(\.id) == expected)
            #expect(try await Reading<Rows<Item>>.search("rent", filters: search).read(copy).map(\.id) == expected)
        }
        await copy.close()
    }

    @Test func aFilterSaysWhenItsAnswerNextChangesInItsZone() async throws {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        let zone = try #require(TimeZone(identifier: "Asia/Kathmandu"))
        let next = try #require(try await copy.items.filterChangesAt(Self.recent, timeZone: zone))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        #expect(next == calendar.startOfDay(for: next))
        #expect(next.timeIntervalSinceNow > -60 && next.timeIntervalSinceNow <= 86_400)
        #expect(try await copy.items.filterChangesAt(#"properties.due_at eq "today""#) == nil)

        let asks = Reading<Rows<Item>>.list(ListFilters(filter: Self.recent, timeZone: zone))
        #expect(try await asks.changesAt?(copy) == next)
        #expect(Reading<Rows<Item>>.list().changesAt == nil)
        await copy.close()
    }

    #if os(macOS)
    // `TZ` is the whole process's, so the day turns in a process of its own.
    @Test func openListsShowTheNewDayWhenItTurns() async {
        await #expect(processExitsWith: .success) { try await openingListsAcrossMidnight() }
    }
    #endif
}

@MainActor private func openingListsAcrossMidnight() async throws {
    let copy = try await WorkingCopy.open(store: temporaryStore())
    let now = Int(Date.now.timeIntervalSince1970)
    // The clock in the zone reads 23:59:50 now, and the zone lies within 12 hours of UTC.
    let offset = (86_390 - now % 86_400 + 43_200) % 86_400 - 43_200
    let days = [0, 86_400].map { ItemDate.instant(Date(timeIntervalSince1970: Double(now + offset + $0))).prefix(10) }
    let first = try await RelativeDateReads.due(String(days[0]), in: copy)
    let second = try await RelativeDateReads.due(String(days[1]), in: copy)

    let size = abs(offset)
    // POSIX counts an offset west of Greenwich.
    let west = String(format: "%@%02d:%02d:%02d", offset < 0 ? "" : "-", size / 3600, size / 60 % 60, size % 60)
    setenv("TZ", "<DAY>\(west)", 1)
    let filters = ListFilters(filter: "properties.due_at eq today")
    let list = LiveList(copy, filters: filters)
    let query = LiveQuery(copy, reading: .list(filters))
    try await eventually("both show today's item") { list.id(at: 0) == first && query.value.map(\.id) == [first] }
    try await eventually("both show the next day's item") {
        list.id(at: 0) == second && list.count == 1 && query.value.map(\.id) == [second]
    }
    await copy.close()
}
