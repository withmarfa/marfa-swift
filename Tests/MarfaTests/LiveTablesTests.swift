import Foundation
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(3)))
    struct LiveTables {
        private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> [String:
            JSONValue]
        {
            let server = try #require(Live.server)
            var request = URLRequest(url: server.url.appending(path: path))
            request.httpMethod = method
            request.setValue("Bearer \(server.key)", forHTTPHeaderField: "Authorization")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = try #require((response as? HTTPURLResponse)?.statusCode)
            try #require((200..<300).contains(status), "\(method) \(path) answered \(status)")
            return try JSONDecoder().decode([String: JSONValue].self, from: data)
        }

        private func mintKey(for type: String, suffix: String) async throws -> (id: String, server: Server) {
            let minted = try await request(
                "POST", "keys",
                body: [
                    "label": "Swift tables test", "source": "swift-\(suffix)", "default_tier": "library",
                    "type_permissions": [type: "write"], "metadata_permissions": ["types": "write", "tags": "write"],
                ])
            return (
                try #require(minted["id"]?.string),
                try Server(url: try #require(Live.server).url, key: try #require(minted["key"]?.string))
            )
        }

        private func definition(_ type: String) -> JSONObject {
            [
                "id": .string(type), "fields": ["title": ["type": "string", "required": true]],
                "tables": [
                    "steps": [
                        "columns": [
                            "count": ["type": "integer", "adds_up": "sum"], "note": ["type": "string"],
                            "day": ["type": "date"],
                        ]
                    ]
                ],
            ]
        }

        private func row(_ suffix: String) -> String {
            "019a0000-0000-7000-8000-\(suffix)"
        }

        private func copyHoldingSteps(_ server: Server, type: String, item: String?) async throws -> (
            WorkingCopy, String
        ) {
            let copy = try await WorkingCopy.open(store: Live.store(), server: server)
            try await copy.declareTypes([definition(type)])
            var itemId = item
            if itemId == nil {
                let made = try await copy.items.create(
                    Draft(type: type, properties: ["title": "Steps"], tier: .library))
                itemId = made.itemId
            }
            let hydrated = try await copy.hydrate(types: [type], tier: .library)
            #expect(hydrated.unregisteredTypes.isEmpty)
            if item == nil {
                let drained = try await copy.queue.drain()
                #expect(drained.verdicts.allSatisfy { $0.verdict == .accepted }, "\(drained)")
                _ = try await copy.queue.forgetAnswered()
            }
            return (copy, try #require(itemId))
        }

        @Test func aTableIsHeldFilledReadWrittenAndUndone() async throws {
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let type = "app.swift\(suffix).steps"
            let minted = try await mintKey(for: type, suffix: suffix)
            let (copy, item) = try await copyHoldingSteps(minted.server, type: type, item: nil)
            let first = row("0000000000a1")
            do {
                let asked = try await copy.tables.rows(of: item, in: "steps")
                #expect(!asked.held && asked.value.rows.isEmpty)

                let hold = try await copy.tables.hold("steps", ofType: type)
                #expect(!hold.wasHeld)
                #expect(hold.fill?.whole == 1, "\(hold)")
                let held = try await copy.tables.held()
                #expect(held.choices == [TableChoice(type: type, table: "steps")])
                #expect(held.tables == [HeldTable(itemId: item, table: "steps", state: .whole, rows: 0)])
                #expect(try await copy.tables.hold("steps", ofType: type).wasHeld)

                let written = try await copy.tables.write(
                    [.put(id: first, values: ["count": 2, "note": "first"])], to: "steps", of: item)
                #expect(written.kind == .writeRows && written.verdict == nil)

                let shown = try await copy.tables.rows(of: item, in: "steps")
                #expect(shown.held)
                #expect(shown.value.rows.map(\.id) == [first])
                #expect(shown.value.rows.first?.values["note"] == "first")
                let one = try await copy.tables.row(first, of: item, in: "steps")
                #expect(one.held && one.value.values["count"] == 2)
                let totals = try await copy.tables.totals(of: item, in: "steps")
                #expect(totals.held && totals.value.rowCount == 1)

                let drained = try await copy.queue.drain()
                #expect(drained.verdicts.first { $0.id == written.id }?.verdict == .accepted, "\(drained)")
                let answered = try #require(try await copy.queue.all().first { $0.id == written.id })
                let batch = try #require(answered.rowBatch, "\(String(describing: answered.answer))")

                let sorted = try await copy.tables.rows(
                    of: item, in: "steps", RowsQuery(limit: 10, sort: .column("count"), direction: .descending))
                #expect(sorted.held && sorted.value.rows.map(\.id) == [first] && sorted.value.nextCursor == nil)

                let undone = try await copy.tables.undo(batch: batch, in: "steps", of: item)
                #expect(undone.kind == .undoRows)
                let undoDrained = try await copy.queue.drain()
                #expect(undoDrained.verdicts.first { $0.id == undone.id }?.verdict == .accepted, "\(undoDrained)")
                _ = try await copy.catchUp()
                try await eventually("the undo's row change arrives") {
                    try await copy.tables.rows(of: item, in: "steps").value.rows.isEmpty
                }

                #expect(try await copy.tables.letGo("steps", ofType: type))
                #expect(try await copy.tables.held() == HeldTables())
                #expect(!(try await copy.tables.rows(of: item, in: "steps").held))
                await copy.close()
                _ = try await request("DELETE", "keys/\(minted.id)")
            } catch {
                await copy.close()
                _ = try? await request("DELETE", "keys/\(minted.id)")
                throw error
            }
        }

        @Test func aTableTheFollowFillsIsToldToTheStreamsWithItsItem() async throws {
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let type = "app.swift\(suffix).steps"
            let minted = try await mintKey(for: type, suffix: suffix)
            let (copy, item) = try await copyHoldingSteps(minted.server, type: type, item: nil)
            let heard = Heard(copy.changes())
            do {
                let witness = try await request(
                    "POST", "items", body: ["type": type, "properties": ["title": "Witness"], "tier": "library"])
                let witnessId = try #require(witness["item"]?.object?["id"]?.string)
                try await eventually("the follow told the other writer's item", within: 30) {
                    heard.all.contains { if case .server = $0.origin { $0.itemId == witnessId } else { false } }
                }

                let hold = try await copy.tables.hold("steps", ofType: type)
                #expect(hold.fill == nil, "the hold filled the table itself: \(hold)")
                let filled = Change(origin: .refreshed(.tables), itemId: item, edgeId: nil)
                try await eventually("the follow told the table it filled", within: 30) {
                    heard.all.contains(filled)
                }
                #expect(heard.all.filter { $0 == filled }.count == 1)
                #expect(
                    try await copy.tables.held().tables.contains {
                        $0.itemId == item && $0.table == "steps" && $0.state == .whole
                    })
                heard.stop()
                await copy.close()
                _ = try await request("DELETE", "keys/\(minted.id)")
            } catch {
                heard.stop()
                await copy.close()
                _ = try? await request("DELETE", "keys/\(minted.id)")
                throw error
            }
        }

        @Test func aPutWithNoIdIsGivenOneAndShownAtOnce() async throws {
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let type = "app.swift\(suffix).steps"
            let minted = try await mintKey(for: type, suffix: suffix)
            let (copy, item) = try await copyHoldingSteps(minted.server, type: type, item: nil)
            do {
                _ = try await copy.tables.hold("steps", ofType: type)
                let written = try await copy.tables.write([.put(values: ["note": "anonymous"])], to: "steps", of: item)
                let shown = try await copy.tables.rows(of: item, in: "steps")
                #expect(shown.value.rows.count == 1 && shown.value.rows.first?.values["note"] == "anonymous")
                let drained = try await copy.queue.drain()
                #expect(drained.verdicts.first { $0.id == written.id }?.verdict == .accepted, "\(drained)")
                #expect(try await copy.tables.rows(of: item, in: "steps").value.rows.count == 1)
                await copy.close()
                _ = try await request("DELETE", "keys/\(minted.id)")
            } catch {
                await copy.close()
                _ = try? await request("DELETE", "keys/\(minted.id)")
                throw error
            }
        }

        @Test func aWriteThatReplacesACellAnotherWriterSetIsConflictedAndNamesIt() async throws {
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let type = "app.swift\(suffix).steps"
            let minted = try await mintKey(for: type, suffix: suffix)
            let (mine, item) = try await copyHoldingSteps(minted.server, type: type, item: nil)
            let (theirs, _) = try await copyHoldingSteps(minted.server, type: type, item: item)
            let shared = row("0000000000b2")
            do {
                _ = try await mine.tables.hold("steps", ofType: type)
                _ = try await theirs.tables.hold("steps", ofType: type)
                _ = try await mine.tables.write(
                    [.put(id: shared, values: ["count": 1, "note": "start"])], to: "steps", of: item)
                _ = try await mine.queue.drain()
                _ = try await theirs.catchUp()
                #expect(try await theirs.tables.row(shared, of: item, in: "steps").value.values["count"] == 1)

                _ = try await theirs.tables.write([.patch(id: shared, values: ["count": 5])], to: "steps", of: item)
                let theirAnswer = try await theirs.queue.drain()
                #expect(theirAnswer.verdicts.allSatisfy { $0.verdict == .accepted }, "\(theirAnswer)")

                let replacing = try await mine.tables.write(
                    [.patch(id: shared, values: ["count": 9])], to: "steps", of: item)
                let answer = try await mine.queue.drain()
                let verdict = try #require(answer.verdicts.first { $0.id == replacing.id }?.verdict, "\(answer)")
                guard case .conflicted(nil, _, let conflicts) = verdict else {
                    Issue.record("expected a row conflict, got \(verdict)")
                    throw CancellationError()
                }
                #expect(conflicts == [RowConflict(row: shared, column: "count")])

                await mine.close()
                await theirs.close()
                _ = try await request("DELETE", "keys/\(minted.id)")
            } catch {
                await mine.close()
                await theirs.close()
                _ = try? await request("DELETE", "keys/\(minted.id)")
                throw error
            }
        }

        private func withSteps(
            _ body: (WorkingCopy, String, String, Server) async throws -> Void
        ) async throws {
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let type = "app.swift\(suffix).steps"
            let minted = try await mintKey(for: type, suffix: suffix)
            let (copy, item) = try await copyHoldingSteps(minted.server, type: type, item: nil)
            do {
                try await body(copy, type, item, minted.server)
                await copy.close()
                _ = try await request("DELETE", "keys/\(minted.id)")
            } catch {
                await copy.close()
                _ = try? await request("DELETE", "keys/\(minted.id)")
                throw error
            }
        }

        @Test(arguments: [true, false]) func aReadNamingColumnsCutsValuesAndKeepsIdAndVersion(held: Bool) async throws {
            try await withSteps { copy, type, item, _ in
                if held { _ = try await copy.tables.hold("steps", ofType: type) }
                let first = row("0000000000c1")
                _ = try await copy.tables.write(
                    [.put(id: first, values: ["count": 2, "note": "first"])], to: "steps", of: item)
                _ = try await copy.queue.drain()
                let page = try await copy.tables.rows(of: item, in: "steps", RowsQuery(columns: ["count"]))
                #expect(page.held == held)
                let cut = try #require(page.value.rows.first)
                #expect(cut.id == first && cut.values == ["count": 2], "\(cut)")
                #expect(cut.version != nil, "\(cut)")
                let one = try await copy.tables.row(first, of: item, in: "steps", columns: ["note"])
                #expect(one.held == held && one.value.values == ["note": "first"])

                await #expect {
                    _ = try await copy.tables.rows(of: item, in: "steps", RowsQuery(columns: ["nope"]))
                } throws: { error in
                    if case .validation(_, let message, _, _)? = error as? MarfaError {
                        message.contains("columns")
                    } else {
                        false
                    }
                }
            }
        }

        @Test(arguments: [true, false]) func totalsAreGroupedByAColumnAndByADateBucket(held: Bool) async throws {
            try await withSteps { copy, type, item, _ in
                if held { _ = try await copy.tables.hold("steps", ofType: type) }
                _ = try await copy.tables.write(
                    [
                        .put(id: row("0000000000d1"), values: ["count": 2, "note": "a", "day": "2026-03-04"]),
                        .put(id: row("0000000000d2"), values: ["count": 3, "note": "a", "day": "2026-03-20"]),
                        .put(id: row("0000000000d3"), values: ["count": 5, "note": "b", "day": "2026-04-01"]),
                    ], to: "steps", of: item)
                _ = try await copy.queue.drain()
                let answer = try await copy.tables.groups(
                    of: item, in: "steps", by: [RowGrouping(column: "note")], timeZone: TimeZone(identifier: "UTC"))
                #expect(answer.held == held)
                #expect(answer.value.rowCount == 3)
                #expect(answer.value.groups.map(\.key) == ["a", "b"])
                #expect(answer.value.groups.map(\.rowCount) == [2, 1])

                let months = try await copy.tables.groups(
                    of: item, in: "steps",
                    by: [RowGrouping(column: "day", bucket: .month), RowGrouping(column: "note")])
                #expect(months.held == held)
                #expect(months.value.groups.map(\.key) == ["2026-03-01", "2026-04-01"])
                #expect(months.value.groups.first?.groups.map(\.key) == ["a"])
                #expect(months.value.groups.first?.totals["count"] == ["sum": 5])
            }
        }

        @Test func aRowReadCarriesItsVersionAndADeleteNamingAStaleOneIsRefused() async throws {
            try await withSteps { copy, type, item, _ in
                _ = try await copy.tables.hold("steps", ofType: type)
                let shared = row("0000000000e1")
                _ = try await copy.tables.write([.put(id: shared, values: ["count": 1])], to: "steps", of: item)
                let waiting = try await copy.tables.row(shared, of: item, in: "steps")
                #expect(waiting.value.version == nil)
                _ = try await copy.queue.drain()
                let read = try await copy.tables.row(shared, of: item, in: "steps")
                let version = try #require(read.value.version)

                _ = try await copy.tables.write([.patch(id: shared, values: ["count": 4])], to: "steps", of: item)
                _ = try await copy.queue.drain()
                let moved = try await copy.tables.row(shared, of: item, in: "steps")
                #expect(try #require(moved.value.version) > version)

                let stale = try await copy.tables.write([.delete(id: shared, version: version)], to: "steps", of: item)
                let refused = try await copy.queue.drain()
                let verdict = try #require(refused.verdicts.first { $0.id == stale.id }?.verdict, "\(refused)")
                guard case .refused(let refusal) = verdict else {
                    Issue.record("expected a refusal, got \(verdict)")
                    throw CancellationError()
                }
                #expect(refusal.reason == "row_changed")
                let shown = try await copy.tables.row(shared, of: item, in: "steps")
                #expect(shown.value.values["count"] == 4)

                let current = try #require(shown.value.version)
                let landed = try await copy.tables.write([.delete(id: shared, version: current)], to: "steps", of: item)
                let accepted = try await copy.queue.drain()
                #expect(accepted.verdicts.first { $0.id == landed.id }?.verdict == .accepted, "\(accepted)")
            }
        }
    }
}
