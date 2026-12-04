import Foundation
import MarfaAPI
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(2)))
    struct LiveViewGroups {
        @Test func theServerAnswersAViewsGroupsWithANullKeyAndAsACopyDoes() async throws {
            let server = try #require(Live.server)
            let copy = try await WorkingCopy.open(store: Live.store(), server: server)
            _ = try await copy.hydrate(types: ["*", "system.view"], tier: .all)
            let body = "groups-\(UUID().uuidString.lowercased())"
            _ = try await copy.items.create(
                Draft(type: "core.note", properties: ["title": "Has body", "body": .string(body)]))
            _ = try await copy.items.create(Draft(type: "core.note", properties: ["title": "Has none"]))
            let drained = try await copy.queue.drain()
            #expect(drained.verdicts.allSatisfy { $0.verdict == .accepted }, "\(drained.verdicts)")
            let view = try await Live.writeView([
                "title": .string("Groups \(body)"), "group": ["by": "properties.body"],
            ])
            _ = try await copy.catchUp()
            do {
                let groups = try await server.groups(ofView: view)
                #expect(groups.first { $0.key == .string(body) }?.count == 1, "\(groups)")
                let none = try #require(groups.first { $0.key == JSONValue.null }, "\(groups)")
                #expect(none.count >= 1)
                #expect(groups.last?.key == JSONValue.null, "the null group comes last: \(groups)")

                let held = try await copy.items.groups(inView: view)
                #expect(held.rows.map(\.key) == groups.map(\.key), "\(held.rows) against \(groups)")
                #expect(held.rows.map(\.count) == groups.map(\.count))
                try await Live.deleteView(view)
            } catch {
                try? await Live.deleteView(view)
                await copy.close()
                throw error
            }
            await copy.close()
        }

        @Test func aViewThatGroupsNothingAnswersOneNullGroupOfEveryItem() async throws {
            let server = try #require(Live.server)
            let view = try await Live.writeView(["title": .string("Ungrouped \(UUID())")])
            do {
                let groups = try await server.groups(ofView: view, timeZone: TimeZone(identifier: "Europe/London"))
                #expect(groups.count == 1 && groups.first?.key == JSONValue.null, "\(groups)")
                try await Live.deleteView(view)
            } catch {
                try? await Live.deleteView(view)
                throw error
            }
        }

        @Test func aViewTheServerDoesNotHoldIsNotFound() async throws {
            let server = try #require(Live.server)
            do {
                _ = try await server.groups(ofView: Live.uuidV7())
                Issue.record("an unknown view answered groups")
            } catch .notFound {}
        }

        @Test func aMalformedViewIDIsRefusedBeforeAnythingIsSent() async throws {
            let server = try #require(Live.server)
            do {
                _ = try await server.groups(ofView: "not-an-id")
                Issue.record("a malformed ID was sent")
            } catch .invalid {}
        }
    }
}
