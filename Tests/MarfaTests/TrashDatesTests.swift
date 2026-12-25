import Foundation
import Testing

@testable import Marfa
@testable import MarfaAPI

@Suite(.timeLimit(.minutes(1)))
struct TrashDatesTests {
    // As the server does: at most 50 distinct IDs, and a page of 25 where the request names no limit.
    private static func trash(holding rows: [String: String]) -> ScriptedAuthServer {
        ScriptedAuthServer { request in
            guard request.method == "GET", request.path == "/trash" else { return .json(404, [:]) }
            let query = Self.query(request)
            let ids = Set(query["ids"]?.split(separator: ",").map(String.init) ?? [])
            guard (1...50).contains(ids.count) else { return ownerRefused(400, "validation_error") }
            let limit = query["limit"].flatMap(Int.init) ?? 25
            let held = ids.compactMap { rows[$0] }
            return ownerOK(
                """
                {"data":[\(held.prefix(limit).joined(separator: ","))],
                 "next_cursor":\(held.count > limit ? "\"c1\"" : "null"),"retention_days":60}
                """)
        }
    }

    private static func query(_ request: ScriptedAuthServer.Request) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = request.query
        let items = components.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
    }

    private static func row(_ id: String, trashed: String?, eligible: String?) -> String {
        func json(_ text: String?) -> String { text.map { "\"\($0)\"" } ?? "null" }
        return """
            {"id":"\(id)","type":"core.note","version":2,"name":"n","source":"key:k","created_at":"2026-12-01T08:00:00Z",
             "web_url":null,"app_url":null,"trashed_at":\(json(trashed)),"trashed_by":null,
             "eligible_for_deletion_at":\(json(eligible))}
            """
    }

    @Test func anyNumberOfItemsIsAskedForFiftyAtATimeAndEachOnce() async throws {
        let ids = (0..<120).map { _ in ItemID.make() }
        let rows = ids.map {
            ($0, Self.row($0, trashed: "2026-12-01T10:00:00.000Z", eligible: "2027-01-30T10:00:00.000Z"))
        }
        let scripted = Self.trash(holding: Dictionary(uniqueKeysWithValues: rows))
        try await withOwnerServer(scripted) { server in
            let dates = try await server.trashDates(ofItems: ids + ids.prefix(70))
            #expect(dates.map(\.id).sorted() == ids.sorted())
            let asked = scripted.requests.map { Self.query($0)["ids"]?.split(separator: ",").count }
            #expect(asked == [50, 50, 20])
        }
    }

    @Test func noItemsSendNothing() async throws {
        let scripted = ScriptedAuthServer { _ in ownerRefused(400, "validation_error") }
        try await withOwnerServer(scripted) { server in
            let dates = try await server.trashDates(ofItems: [])
            #expect(dates.isEmpty && scripted.requests.isEmpty)
        }
    }

    @Test func aDateIsReadWithAndWithoutAFractionOrAsNoneAndAnItemNotInTheTrashIsLeftOut() async throws {
        let (whole, fraction, dateless, active) = (ItemID.make(), ItemID.make(), ItemID.make(), ItemID.make())
        let scripted = Self.trash(holding: [
            whole: Self.row(whole, trashed: "2026-12-01T10:00:00Z", eligible: "2027-01-30T10:00:00Z"),
            fraction: Self.row(fraction, trashed: "2026-12-01T10:00:00.250Z", eligible: nil),
            dateless: Self.row(dateless, trashed: nil, eligible: "2027-01-30T10:00:00.500Z"),
        ])
        try await withOwnerServer(scripted) { server in
            let dates = try await server.trashDates(ofItems: [whole, fraction, dateless, active])
            let trashed = Date(timeIntervalSince1970: 1_796_119_200)
            let eligible = trashed.addingTimeInterval(60 * 86400)
            #expect(
                Set(dates) == [
                    TrashDates(id: whole, trashedAt: trashed, eligibleForDeletionAt: eligible),
                    TrashDates(id: fraction, trashedAt: trashed.addingTimeInterval(0.25), eligibleForDeletionAt: nil),
                    TrashDates(id: dateless, trashedAt: nil, eligibleForDeletionAt: eligible.addingTimeInterval(0.5)),
                ])
        }
    }

    @Test func aRefusalOfOneRequestThrowsRatherThanAnswerTheRest() async throws {
        let scripted = ScriptedAuthServer { request in
            Self.query(request)["ids"]?.split(separator: ",").count == 50
                ? ownerOK("{\"data\":[],\"next_cursor\":null,\"retention_days\":60}")
                : ownerRefused(403, "insufficient_permission")
        }
        try await withOwnerServer(scripted) { server in
            let ids = (0..<70).map { _ in ItemID.make() }
            guard
                case .forbidden("insufficient_permission", _, _)? = await ownerFailure({
                    try await server.trashDates(ofItems: ids)
                })
            else {
                Issue.record("a refused request did not throw its refusal")
                return
            }
            #expect(scripted.requests.count == 2)
        }
    }

    @Test func anIDThatIsNotAnItemsSendsNothing() async throws {
        let scripted = Self.trash(holding: [:])
        try await withOwnerServer(scripted) { server in
            guard
                case .invalid? = await ownerFailure({
                    try await server.trashDates(ofItems: [ItemID.make(), "a,b"])
                })
            else {
                Issue.record("text that is not an item's ID was not refused as invalid")
                return
            }
            #expect(scripted.requests.isEmpty)
        }
    }
}
