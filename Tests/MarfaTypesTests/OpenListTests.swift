import Foundation
import MarfaTypes
import Testing

private typealias Schemas = Components.Schemas

private func read<T: Codable>(_ type: T.Type, _ json: String) throws -> T {
    let sent = Data(json.utf8)
    let value = try JSONDecoder().decode(type, from: sent)
    let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary
    #expect(try written == JSONSerialization.jsonObject(with: sent) as? NSDictionary)
    return value
}

private let item =
    #"{"id":"i1","type":"core.note","state":"active","tier":"library","properties":{"title":"A note"},"created_at":"2026-09-24T00:00:00Z","updated_at":"2026-09-24T00:00:00Z","last_activity_at":"2026-09-24T00:00:00Z","occurred_at":"2026-09-24T00:00:00Z","version":1,"source":"s","read_only":false,"schema_version":1,"web_url":"https://marfa.example/i/i1","app_url":"marfa://instance-1/i1"}"#

private let rows =
    #"{"event_type":"rows.changed","item":{"id":"i1","type":"acme.sheet","source":"s"},"table":"lines","batch":"b1","last_activity_at":"2026-10-05T14:12:08.000Z","rows":[],"event_fingerprint":"f"}"#

private func entry(actor: String) -> String {
    #"{"actor":\#(actor),"id":"a1","created_at":"2026-10-03T10:09:45.373Z","key_id":"k1","action":"config.update","resource_type":"config","resource_id":"r1","client_ip":"203.0.113.24","details":{}}"#
}

@Test func anAttentionListReadsAKindAddedSince() throws {
    let page = try read(
        Schemas.AttentionPage.self,
        #"{"data":[{"kind":"backup","reference":"r1","title":"t","description":"d"},{"kind":"battery","reference":"r2","title":"t","description":"d"}]}"#
    )
    #expect(page.data.map(\.kind) == [.backup, .other("battery")])
}

@Test func aKnownWordIsItsOwnCase() throws {
    typealias Kind = Schemas.AttentionConcern.KindPayload
    #expect(Kind.allCases.contains(.health))
    for kind in Kind.allCases {
        #expect(Kind(rawValue: kind.rawValue) == kind)
        // `==` compares the words, so it takes `.other` holding a known word for that word's case.
        if case .other(let word) = Kind(rawValue: kind.rawValue) { Issue.record("\(word) is read as unknown") }
    }
    #expect(Kind(rawValue: "battery") == .other("battery"))
    #expect(Set([Kind.other("battery"), .other("battery"), .other("lamp"), .health]).count == 3)
    #expect(try JSONDecoder().decode([Kind].self, from: Data(#"["health"]"#.utf8)) == [.health])
    #expect(throws: DecodingError.self) { try JSONDecoder().decode([Kind].self, from: Data("[1]".utf8)) }
}

@Test func anAttentionWebhookReadsAKindAddedSince() throws {
    let event = try read(
        Schemas.WebhookEvent.self,
        #"{"event_type":"attention.raised","attention":{"kind":"battery","reference":"r","description":"d"},"delivery_id":"d1","delivered_at":"2026-10-05T14:12:08.000Z"}"#
    )
    guard case .WebhookAttentionEvent(let raised) = event else {
        Issue.record("read as \(event)")
        return
    }
    #expect(raised.value1.attention.kind == .other("battery"))
}

@Test func theEventStreamTellsItsFramesApart() throws {
    let changed = try read(Schemas.EventStreamFrame.self, rows)
    guard case .RowsChangedFrame = changed else {
        Issue.record("rows.changed read as \(changed)")
        return
    }
    for (word, expected) in [
        ("item.created", Schemas.ItemEventFrame.EventTypePayload.item_created), ("item.pinned", .other("item.pinned")),
    ] {
        let frame = try read(
            Schemas.EventStreamFrame.self, #"{"event_type":"\#(word)","item":\#(item),"event_fingerprint":"f"}"#)
        guard case .ItemEventFrame(let event) = frame else {
            Issue.record("\(word) read as \(frame)")
            return
        }
        #expect(event.eventType == expected)
    }
}

@Test func anItemFrameRefusesTheWordsOfOtherFrames() throws {
    let frame = #"{"event_type":"rows.changed","item":\#(item),"event_fingerprint":"f"}"#
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(Schemas.ItemEventFrame.self, from: Data(frame.utf8))
    }
    #expect(Schemas.ItemEventFrame.EventTypePayload(rawValue: "edge.created") == nil)
}

@Test func anAuditEntryTellsTheServerFromAKindOfActorAddedSince() throws {
    let server = try read(
        Schemas.AuditEntry.self, entry(actor: #"{"kind":"server","id":"server","name":"Marfa"}"#)
    ).actor.value
    #expect(server?.value1 == nil && server?.value2?.kind == .server)
    let added = try read(
        Schemas.AuditEntry.self, entry(actor: #"{"kind":"robot","id":"r1","name":"Mower"}"#)
    ).actor.value
    #expect(added?.value1?.kind == .other("robot") && added?.value2 == nil)
}

@Test func aNullableListReadsAWordAddedSinceAndNull() throws {
    func job(_ outcome: String) throws -> Schemas.HousekeepingJob {
        try JSONDecoder().decode(
            Schemas.HousekeepingJob.self,
            from: Data(
                #"{"name":"j","interval_seconds":1,"next_run_at":"now","running_since":null,"last_started_at":null,"last_finished_at":null,"last_outcome":\#(outcome),"last_error":null,"last_result":null}"#
                    .utf8))
    }
    #expect(try job(#""skipped_twice""#).lastOutcome.value == .other("skipped_twice"))
    #expect(try job("null").lastOutcome == .null)
}

@Test func aRefusalCodeAddedSinceIsNotRead() throws {
    typealias Code = Schemas.VersionConflictError.CodePayload
    #expect(try JSONDecoder().decode(Code.self, from: Data(#""version_conflict""#.utf8)) == .versionConflict)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(Code.self, from: Data(#""added_since""#.utf8)) }
}
