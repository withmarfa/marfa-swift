import Foundation
import MarfaTypes
import Testing

@testable import Marfa
@testable import MarfaAPI

private let service = "com.withmarfa.marfa-swift.tests"
private let contract = ["X-Marfa-Contract": String(marfaContractVersion), "Content-Type": "application/json"]

private func answer(_ status: Int, _ body: String) -> ScriptedAuthServer.Reply {
    .raw(status, Data(body.utf8), headers: contract)
}

private func row(
    _ id: String, tags: String = "[]", state: String = "active", tier: String? = #""library""#, extra: String = ""
)
    -> String
{
    let tierPart = tier.map { #","tier":\#($0)"# } ?? ""
    return
        #"{"item":{"id":"\#(id)","type":"core.note","properties":{"title":"T \#(id)","z":1,"a":2},"state":"\#(state)"\#(tierPart),"version":3,"fingerprint":null,"schema_version":1,"source":"api","source_id":"s1","read_only":false,"web_url":"https://m.example/i/\#(id)","app_url":"marfa://i/\#(id)","capture_latitude":1.5,"occurred_at":"2026-01-01T00:00:00.000Z","created_at":"2026-01-01T00:00:00.000Z","updated_at":"2026-01-02T00:00:00.000Z","last_activity_at":"2026-01-02T00:00:00.000Z","trashed_at":null,"restored_at":null,"a_field_from_a_later_server":{"x":[1]}\#(extra)},"metadata":{"item_id":"\#(id)","tags":\#(tags),"extensions":{}}}"#
}

private func page(_ rows: [String], next: String?) -> String {
    #"{"data":[\#(rows.joined(separator: ","))],"next_cursor":\#(next.map { "\"\($0)\"" } ?? "null")}"#
}

private func signedIn(_ scripted: ScriptedAuthServer, _ keychain: Keychain) throws -> Server {
    let authorization = try Authorization(
        server: scripted.url, client: .init(name: "Reads tests", scopes: ["content:read"]), keychain: keychain,
        service: service, transport: scripted.transport())
    try authorization.place.keep(
        KeptSignIn(
            clientId: "client-1", grantTypes: ["refresh_token"], redirect: nil, accessToken: "at-1",
            refreshToken: "rt-1", scope: "content:read offline_access",
            tokenEndpoint: "\(scripted.origin)/oauth/token", revocationEndpoint: "\(scripted.origin)/oauth/revoke"))
    return try Server(url: scripted.url, credential: #require(try authorization.credential()))
}

private func parameters(_ request: ScriptedAuthServer.Request) -> [String: String] {
    var components = URLComponents()
    components.percentEncodedQuery = request.query
    return Dictionary(
        uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}

private let first = "01939b7a-5c3e-7d2f-8a41-0123456789ab"
private let second = "01939b7a-5c3e-7d2f-8a41-0123456789ac"

private func askingFromAZoneWithNoName() async throws {
    setenv("TZ", "EST5", 1)
    let scripted = ScriptedAuthServer { _ in ownerRefused(400, "validation_error") }
    try await withOwnerServer(scripted) { server in
        let relative = "properties.due_at lt today"
        let file = try transferFolder().appendingPathComponent("out.csv")
        let asks: [@Sendable () async throws -> Void] = [
            { _ = try await server.listItems(ListFilters(filter: relative)) },
            { _ = try await server.searchItems("x", filters: SearchFilters(filter: relative)) },
            { _ = try await server.itemStats(filters: ItemStatsFilters(filter: relative)) },
            {
                _ = try await server.previewBulkAction(
                    .transition(to: .archived), matching: BulkFilter(expression: relative))
            },
            { _ = try await server.exportItems(.filter(relative), to: file) },
            { _ = try await server.groups(ofView: ItemID.make()) },
        ]
        for ask in asks {
            guard case .invalid(let message)? = await ownerFailure(ask) else {
                Issue.record("a request went without the reader's zone")
                continue
            }
            #expect(message.contains("timeZone"))
        }
        try #require(scripted.requests.isEmpty)

        _ = await ownerFailure { try await server.listItems(ListFilters(filter: "properties.done eq true")) }
        let tokyo = TimeZone(identifier: "Asia/Tokyo")
        _ = await ownerFailure { try await server.listItems(ListFilters(filter: relative, timeZone: tokyo)) }
        #expect(scripted.requests.map { parameters($0)["time_zone"] } == [nil, "Asia/Tokyo"])
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ServerItemReadsTests {
    @Test func aListMapsEveryFilterAndTheSortToItsParameter() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([], next: nil)) }
            let filters = ListFilters(
                types: ["core.note", "app.*"], states: [.archived, .active], tier: .feed, tags: ["a", "b+c"],
                occurredAfter: "2026-01-01T00:00:00Z", occurredBefore: "2026-02-01T00:00:00Z", source: "api",
                updatedAfter: "2026-01-02T00:00:00Z", updatedBefore: "2026-03-01T00:00:00Z",
                filter: #"status_group neq "completed""#, beneath: first, limit: 7)
            _ = try await signedIn(scripted, keychain).listItems(
                filters, sort: Sort(field: .property(name: "due_at"), direction: .ascending), after: "c1=",
                includeHidden: true)
            let sent = parameters(try #require(scripted.requests(to: "/items").first))
            #expect(
                sent == [
                    "type": "app.*,core.note", "state": "active,archived", "tier": "feed", "tags": "a,b+c",
                    "occurred_after": "2026-01-01T00:00:00Z", "occurred_before": "2026-02-01T00:00:00Z",
                    "source": "api", "updated_after": "2026-01-02T00:00:00Z", "updated_before": "2026-03-01T00:00:00Z",
                    "filter": #"status_group neq "completed""#, "beneath": first, "limit": "7",
                    "sort": "properties.due_at", "direction": "asc", "cursor": "c1=", "include": "metadata,hidden",
                ])
            let request = try #require(scripted.requests(to: "/items").first)
            #expect(request.method == "GET" && request.headers["Authorization"] == "Bearer at-1")
        }
    }

    @Test(arguments: [
        (SortField.createdAt, "created_at"), (.updatedAt, "updated_at"), (.occurredAt, "occurred_at"),
    ])
    func eachSortFieldHasItsName(field: SortField, name: String) async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([], next: nil)) }
            _ = try await signedIn(scripted, keychain).listItems(sort: Sort(field: field, direction: .descending))
            #expect(parameters(try #require(scripted.requests.first))["sort"] == name)
            #expect(parameters(try #require(scripted.requests.first))["direction"] == "desc")
        }
    }

    @Test(arguments: [
        (#"properties.due_at eq today"#, nil, true),
        (#"properties.a eq 1 AND (properties.b eq 2 OR properties.due_at in ["2026", this_week-1])"#, nil, true),
        (#"properties.label eq "today""#, nil, false),
        ("properties.due_at eq tomorrow", nil, false),
        (nil, nil, false),
        ("properties.due_at eq today", "Asia/Tokyo", true),
        (nil, "Asia/Tokyo", true),
    ])
    func aZoneIsSentWhereOneIsNamedOrTheFilterHoldsARelativeDate(filter: String?, named: String?, sends: Bool)
        async throws
    {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { request in
                answer(200, request.path.hasSuffix("/stats") ? "{}" : page([], next: nil))
            }
            let server = try signedIn(scripted, keychain)
            let zone = named.flatMap(TimeZone.init(identifier:))
            _ = try await server.listItems(ListFilters(filter: filter, timeZone: zone))
            _ = try await server.searchItems("x", filters: SearchFilters(filter: filter, timeZone: zone))
            _ = try await server.itemStats(filters: ItemStatsFilters(filter: filter, timeZone: zone))
            let expected = sends ? named ?? TimeZone.current.identifier : nil
            #expect(scripted.requests.map { parameters($0)["time_zone"] } == [expected, expected, expected])
            #expect(scripted.requests.map { parameters($0)["filter"] } == [filter, filter, filter])
        }
    }

    #if os(macOS)
    // `TZ` is the whole process's, so a zone with no name is set in a process of its own.
    @Test func aDeviceZoneWithNoNameIsNeitherSentNorReplaced() async {
        await #expect(processExitsWith: .success) { try await askingFromAZoneWithNoName() }
    }
    #endif

    @Test func aListWithNothingSetAsksOnlyForTheTags() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([], next: nil)) }
            _ = try await signedIn(scripted, keychain).listItems()
            #expect(parameters(try #require(scripted.requests.first)) == ["include": "metadata"])
        }
    }

    @Test func everyStateIsAskedForAndAnyAloneAsksForAll() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([], next: nil)) }
            let server = try signedIn(scripted, keychain)
            _ = try await server.listItems(ListFilters(allStates: true))
            _ = try await server.listItems(ListFilters(states: [.trashed]))
            _ = try await server.listItems(ListFilters(states: []))
            _ = try await server.listItems(ListFilters(types: []))
            let states = scripted.requests.map { parameters($0)["state"] }
            #expect(states == ["any", "trashed", "", nil])
            #expect(parameters(scripted.requests[3])["type"] == "")
        }
    }

    @Test func aStateBesideAllStatesGoesToTheServerToRefuse() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in
                answer(400, #"{"error":{"code":"validation_error","message":"state any stands alone"}}"#)
            }
            do {
                _ = try await signedIn(scripted, keychain).listItems(ListFilters(states: [.active], allStates: true))
                Issue.record("the server's refusal was not thrown")
            } catch let error as MarfaError {
                guard case .validation(let code, _, _, _) = error else { throw error }
                #expect(code == "validation_error")
            }
            #expect(parameters(try #require(scripted.requests.first))["state"] == "active,any")
        }
    }

    @Test func anOffsetIsRefusedBeforeARequest() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([], next: nil)) }
            do {
                _ = try await signedIn(scripted, keychain).listItems(ListFilters(offset: 5))
                Issue.record("an offset was sent")
            } catch let error as MarfaError {
                guard case .invalid = error else { throw error }
            }
            #expect(scripted.requests.isEmpty)
        }
    }

    @Test func aPageAnswersItemsWithTagsAndIgnoresWhatItDoesNotKnow() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let body = page(
                [
                    row(first, tags: #"["x","y"]"#),
                    row(second, state: "trashed", tier: nil, extra: #","read_only_reason":"View only""#),
                ], next: "next-1")
            let scripted = ScriptedAuthServer { _ in answer(200, body) }
            let result = try await signedIn(scripted, keychain).listItems()
            #expect(result.next == "next-1")
            #expect(result.items.map(\.id) == [first, second])
            let held = result.items[0]
            #expect(held.tags == ["x", "y"] && held.state == .active && held.tier == .library)
            #expect(Set(held.properties.keys) == ["title", "z", "a"])
            #expect(held.version == 3 && held.schemaVersion == 1 && held.source == "api" && held.sourceId == "s1")
            #expect(held.captureLatitude == 1.5 && held.captureLongitude == nil && held.readOnly == false)
            #expect(held.updatedAt == "2026-01-02T00:00:00.000Z" && held.title == nil && held.body == nil)
            #expect(result.items[1].state == .trashed && result.items[1].tier == nil)
            #expect(held.readOnlyReason == nil && result.items[1].readOnlyReason == "View only")
        }
    }

    @Test func anEmptyPageWithACursorIsNotTheEnd() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([], next: "more")) }
            let result = try await signedIn(scripted, keychain).listItems()
            #expect(result.items.isEmpty && result.next == "more")
        }
    }

    @Test func theLastPageHasNoCursor() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([row(first)], next: nil)) }
            #expect(try await signedIn(scripted, keychain).listItems().next == nil)
        }
    }

    @Test(arguments: [
        row(first, state: "melted"), row(first, tier: #""attic""#), #"{"item":{"id":"x"},"metadata":{"tags":[]}}"#,
        #"{"item":"no"}"#,
    ])
    func anItemThisBuildCannotReadIsADecodingError(bad: String) async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([bad], next: nil)) }
            do {
                _ = try await signedIn(scripted, keychain).listItems()
                Issue.record("a page with an unreadable item was answered")
            } catch let error as MarfaError {
                guard case .decoding = error else { throw error }
            }
        }
    }

    @Test func aRefusalIsTheServersAndARateLimitKeepsItsWait() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in
                .raw(
                    429, Data(#"{"error":{"code":"rate_limited","message":"slow"}}"#.utf8),
                    headers: contract.merging(["Retry-After": "3"]) { $1 })
            }
            do {
                _ = try await signedIn(scripted, keychain).listItems(ListFilters(filter: "nonsense ==="))
                Issue.record("a 429 was answered")
            } catch let error as MarfaError {
                guard case .rateLimited(_, _, let seconds, _) = error else { throw error }
                #expect(seconds == 3)
            }
        }
    }

    @Test func aSearchMapsTheTextTheFiltersAndTheSort() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let scripted = ScriptedAuthServer { _ in answer(200, page([], next: nil)) }
            let filters = SearchFilters(
                types: ["core.note"], states: [.archived], allStates: false, tier: .library, tags: ["t"],
                occurredAfter: "2026-01-01T00:00:00Z", occurredBefore: "2026-02-01T00:00:00Z", filter: "x eq 1",
                beneath: first)
            _ = try await signedIn(scripted, keychain).searchItems(
                "a & b+c \"phrase\"", filters: filters, sort: Sort(direction: .ascending), after: "c", limit: 5,
                includeHidden: true)
            let request = try #require(scripted.requests(to: "/search").first)
            #expect(
                parameters(request) == [
                    "q": "a & b+c \"phrase\"", "type": "core.note", "state": "archived", "tier": "library",
                    "tags": "t", "occurred_after": "2026-01-01T00:00:00Z", "occurred_before": "2026-02-01T00:00:00Z",
                    "filter": "x eq 1", "beneath": first, "direction": "asc", "cursor": "c", "limit": "5",
                    "include": "hidden",
                ])
        }
    }

    @Test func aHitCarriesItsItemScoreSnippetAndRow() async throws {
        try await inIsolatedKeychainAsync { keychain, _ async throws in
            let own = row(first, tags: #"["x"]"#)
            let onRow = row(second)
            let body =
                #"{"data":[{"item":\#(String(own.dropFirst(8).dropLast(#","metadata":{"item_id":"\#(first)","tags":["x"],"extensions":{}}}"#.count))),"metadata":{"tags":["x"]},"relevance_score":2.5,"snippet_html":"a <mark>b</mark>"},"#
                + #"{"item":\#(String(onRow.dropFirst(8).dropLast(#","metadata":{"item_id":"\#(second)","tags":[],"extensions":{}}}"#.count))),"metadata":{"tags":[]},"relevance_score":1,"row":{"table":"lines","id":"r1","column":"text"}}],"next_cursor":"n"}"#
            let scripted = ScriptedAuthServer { _ in answer(200, body) }
            let result = try await signedIn(scripted, keychain).searchItems("b")
            #expect(result.next == "n" && result.hits.count == 2)
            #expect(result.hits[0].item.id == first && result.hits[0].item.tags == ["x"])
            #expect(result.hits[0].score == 2.5 && result.hits[0].snippet == "a <mark>b</mark>")
            #expect(result.hits[0].row == nil)
            #expect(result.hits[1].item.id == second && result.hits[1].snippet == "")
            #expect(result.hits[1].row == SearchHit.Row(table: "lines", id: "r1", column: "text"))
        }
    }
}
