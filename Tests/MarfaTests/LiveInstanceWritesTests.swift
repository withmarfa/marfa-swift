import Foundation
import MarfaAPI
import MarfaTestSupport
import MarfaTypes
import Testing

@testable import Marfa

extension LiveWorkingCopies {
    @Suite(
        .enabled(if: Live.server != nil, "set MARFA_API_URL and MARFA_API_KEY to run against a server"),
        .timeLimit(.minutes(1)))
    struct LiveInstanceWrites {
        private static func definition(_ id: String) -> Components.Schemas.TypeDefinitionInput {
            Components.Schemas.TypeDefinitionInput(
                fields: .init(additionalProperties: ["title": .init(_type: .string)]), id: id)
        }

        private static func expectInstanceChanged(
            sourceLocation: SourceLocation = #_sourceLocation, _ call: () async throws -> some Any
        ) async {
            let failure = await ownerFailure(call)
            if case .instanceChanged? = failure { return }
            Issue.record("expected instanceChanged, got \(String(describing: failure))", sourceLocation: sourceLocation)
        }

        @Test func aWriteNamingAnotherInstanceIsRefusedAndWritesNothingWhileOneNamingThisInstanceIsTaken() async throws
        {
            let server = try #require(Live.server)
            let instance = try #require(try await Live.read("/")["instance_id"]?.string)
            let other = Live.uuidV7()
            let api = Client(server)
            let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let (from, to) = ("app.swift\(suffix).old", "app.swift\(suffix).new")

            await Self.expectInstanceChanged { try await api.check(itemType: Self.definition(from), expecting: other) }
            await Self.expectInstanceChanged {
                try await api.register(itemType: Self.definition(from), expecting: other)
            }
            _ = try await api.check(itemType: Self.definition(from), expecting: instance)
            let registered = try await api.register(itemType: Self.definition(from), expecting: instance)
            _ = try await api.register(itemType: Self.definition(to), expecting: instance)

            await Self.expectInstanceChanged { try await api.previewMove(ofType: from, to: to, expecting: other) }
            #expect(try await api.previewMove(ofType: from, to: to, expecting: instance).matched == 0)
            await Self.expectInstanceChanged { try await api.startMove(ofType: from, to: to, expecting: other) }
            let started = try await api.startMove(ofType: from, to: to, expecting: instance)
            let job = try await api.follow(moveJob: started.id)
            #expect(job.status == .completed)
            await Self.expectInstanceChanged { try await api.cancel(moveJob: job.id, expecting: other) }

            let revision = registered.value2.revision
            await Self.expectInstanceChanged {
                try await api.delete(itemType: from, revision: revision, expecting: other)
            }
            try await api.delete(itemType: from, revision: revision, expecting: instance)
            let held = try await api.getType(path: .init(id: to)).ok.body.json.value2.revision
            try await api.delete(itemType: to, force: true, revision: held, expecting: instance)
        }

        @Test func anOwnerCallNamingAnotherInstanceIsRefusedWhereOneNamingThisInstanceReachesItsOwnAnswer()
            async throws
        {
            let server = try #require(Live.server)
            let instance = try #require(try await Live.read("/")["instance_id"]?.string)
            let other = Live.uuidV7()

            await Self.expectInstanceChanged {
                try await server.updateSource("live-source", name: .set("Named"), expecting: other)
            }
            await Self.expectInstanceChanged {
                try await server.narrow(grant: "missing", to: [], from: [], expecting: other)
            }
            let missing = await ownerFailure {
                try await server.narrow(grant: "missing", to: [], from: [], expecting: instance)
            }
            #expect(missing?.ownerRefusal == .grantNotFound, "\(String(describing: missing))")
            await Self.expectInstanceChanged {
                try await Client(server).changePassword(
                    from: "not the password", to: "another password", expecting: other)
            }
            await Self.expectInstanceChanged {
                try await server.itemCounts(of: ["x"], .rows(table: "t"), expecting: other)
            }

            let file = TestRun.folder.appending(path: "instance-writes-\(UUID()).txt")
            try Data("abc".utf8).write(to: file)
            await Self.expectInstanceChanged { try await server.itemsHoldingBytes(of: [file], expecting: other) }
            #expect(try await server.itemsHoldingBytes(of: [file], expecting: instance).count == 1)
        }
    }
}
