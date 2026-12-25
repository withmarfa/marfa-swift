import Foundation
import MarfaTestSupport
import MarfaTypes
import Testing

@testable import Marfa
@testable import MarfaAPI

private let typeID = "app.x.entry"
private let definition = Components.Schemas.TypeDefinitionInput(
    fields: .init(additionalProperties: ["title": .init(_type: .string)]), id: typeID)

private func client(_ server: Server) -> Client { Client(server, through: nil, timeout: .seconds(30)) }

private func hashedFile() throws -> URL {
    let file = TestRun.folder.appending(path: "instance-writes-\(UUID()).txt")
    try Data("abc".utf8).write(to: file)
    return file
}

private struct InstanceWrite: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let method: String
    let path: String
    let call: @Sendable (_ server: Server, _ instance: String?) async throws -> Void

    init(
        _ name: String, _ method: String, _ path: String,
        call: @escaping @Sendable (Server, String?) async throws -> Void
    ) {
        (testDescription, self.method, self.path, self.call) = (name, method, path, call)
    }
}

private let writes = [
    InstanceWrite("register(itemType:)", "POST", "/types") { server, instance in
        _ = try await client(server).register(itemType: definition, expecting: instance)
    },
    InstanceWrite("delete(itemType:)", "DELETE", "/types/\(typeID)") { server, instance in
        try await client(server).delete(itemType: typeID, revision: "r1", expecting: instance)
    },
    InstanceWrite("check(itemType:)", "POST", "/types/normalize") { server, instance in
        _ = try await client(server).check(itemType: definition, expecting: instance)
    },
    InstanceWrite("previewMove", "POST", "/types/\(typeID)/move") { server, instance in
        _ = try await client(server).previewMove(ofType: typeID, to: "app.x.other", expecting: instance)
    },
    InstanceWrite("startMove", "POST", "/types/\(typeID)/move") { server, instance in
        _ = try await client(server).startMove(ofType: typeID, to: "app.x.other", expecting: instance)
    },
    InstanceWrite("cancel(moveJob:)", "POST", "/items/bulk-actions/jobs/job-1/cancel") { server, instance in
        _ = try await client(server).cancel(moveJob: "job-1", expecting: instance)
    },
    InstanceWrite("changePassword", "PUT", "/owner/password") { server, instance in
        _ = try await client(server).changePassword(from: "old password", to: "new password", expecting: instance)
    },
    InstanceWrite("updateSource", "PATCH", "/sources/s") { server, instance in
        try await server.updateSource("s", name: .set("Named"), expecting: instance)
    },
    InstanceWrite("narrow", "PATCH", "/grants/grt_1") { server, instance in
        _ = try await server.narrow(grant: "grt_1", to: [], from: ["content:read"], expecting: instance)
    },
    InstanceWrite("itemCounts", "POST", "/items/counts") { server, instance in
        _ = try await server.itemCounts(of: ["i1"], .rows(table: "lines"), expecting: instance)
    },
    InstanceWrite("itemsHoldingBytes", "POST", "/items/blobs") { server, instance in
        _ = try await server.itemsHoldingBytes(of: [try hashedFile()], expecting: instance)
    },
]

private let applyingAnAddressChange = InstanceWrite("apply(_:expecting:)", "PATCH", "/config") { server, instance in
    let answer = try JSONDecoder().decode(
        Components.Schemas.AddressCheck.self,
        from: Data(
            #"{"sign_in_address": "https://a.example", "addresses": [], "requires_confirmation": false, "consequences": [], "next_steps": []}"#
                .utf8))
    let check = AddressChangeCheck(change: AddressChange(addresses: .set(["https://a.example"])), answer: answer)
    _ = try await client(server).apply(check, expecting: instance)
}

private let malformedInstances = [
    "", ownerInstance.uppercased(), "6f1f0c3a-2b4d-4e8a-9c1d-3f5a7b9d1e2c",
]

private func answering(
    _ reply: ScriptedAuthServer.Reply
) -> @Sendable (ScriptedAuthServer.Request) -> ScriptedAuthServer.Reply {
    { request in request.method == "GET" ? ownerOK(#"{"data": [], "next_cursor": null}"#) : reply }
}

@Suite(.timeLimit(.minutes(1)))
struct InstanceWritesTests {
    @Test(arguments: writes) fileprivate func aWriteNamesTheInstanceItIsGiven(_ write: InstanceWrite) async throws {
        let scripted = ScriptedAuthServer(answering(ownerOK("{}")))
        try await withOwnerServer(scripted) { server in
            _ = try? await write.call(server, ownerInstance)
            let sent = try #require(scripted.requests(to: write.path).first)
            #expect(sent.method == write.method)
            #expect(sent.headers["X-Marfa-Instance-Id"] == ownerInstance)
        }
    }

    @Test(arguments: writes) fileprivate func aWriteGivenNoInstanceNamesNone(_ write: InstanceWrite) async throws {
        let scripted = ScriptedAuthServer(answering(ownerOK("{}")))
        try await withOwnerServer(scripted) { server in
            _ = try? await write.call(server, nil)
            let sent = try #require(scripted.requests(to: write.path).first)
            #expect(sent.method == write.method)
            #expect(sent.headers["X-Marfa-Instance-Id"] == nil)
        }
    }

    @Test(arguments: writes) fileprivate func anotherInstanceAnsweringIsInstanceChanged(_ write: InstanceWrite)
        async throws
    {
        let scripted = ScriptedAuthServer(answering(ownerRefused(409, "instance_changed")))
        try await withOwnerServer(scripted) { server in
            let refused = await ownerFailure { try await write.call(server, ownerInstance) }
            if case .instanceChanged? = refused {} else { Issue.record("\(String(describing: refused))") }
            #expect(scripted.requests(to: write.path).count == 1)
        }
    }

    @Test(arguments: writes + [applyingAnAddressChange], malformedInstances)
    fileprivate func aMalformedInstanceIsRefusedAsInvalidAndNothingIsSent(_ write: InstanceWrite, _ instance: String)
        async throws
    {
        let scripted = ScriptedAuthServer(answering(ownerRefused(400, "validation_error")))
        try await withOwnerServer(scripted) { server in
            let refused = await ownerFailure { try await write.call(server, instance) }
            if case .invalid? = refused {} else { Issue.record("\(String(describing: refused))") }
            #expect(scripted.requests.isEmpty)
            _ = try? await write.call(server, ownerInstance)
            #expect(!scripted.requests.isEmpty)
        }
    }
}
