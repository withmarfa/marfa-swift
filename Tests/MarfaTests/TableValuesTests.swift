import MarfaCore
import Testing

@testable import Marfa

@Suite struct RowOperations {
    @Test func eachOperationIsAnObjectInTheServersShape() {
        let put: JSONObject = ["op": "put", "values": ["a": 1]]
        #expect(RowOperation.put(values: ["a": 1]).core == put.core)
        let placed: JSONObject = ["op": "put", "id": "r", "values": [:]]
        #expect(RowOperation.put(id: "r", values: [:]).core == placed.core)
        let patch: JSONObject = ["op": "patch", "id": "r", "values": ["a": .null]]
        #expect(RowOperation.patch(id: "r", values: ["a": .null]).core == patch.core)
        let delete: JSONObject = ["op": "delete", "id": "r"]
        #expect(RowOperation.delete(id: "r").core == delete.core)
        let versioned: JSONObject = ["op": "delete", "id": "r", "version": 7]
        #expect(RowOperation.delete(id: "r", version: 7).core == versioned.core)
    }

    @Test func aRowAnswerCarriesItsVersionOrNone() throws {
        let read: JSONObject = ["held": true, "id": "r", "values": [:], "updated_at": "t", "version": 5]
        #expect(try TableAnswer(row: read.core).value.version == 5)
        let waiting: JSONObject = ["held": true, "id": "r", "values": [:], "updated_at": "t"]
        #expect(try TableAnswer(row: waiting.core).value.version == nil)
        let odd: JSONObject = ["held": true, "id": "r", "values": [:], "updated_at": "t", "version": "5"]
        #expect(throws: Marfa.MarfaError.self) { try TableAnswer(row: odd.core) }
    }

    @Test func aGroupsAnswerKeepsANullKeyAndTheGroupsNestedInAGroup() throws {
        let inner: JSONValue = ["key": "b", "row_count": 1, "totals": [:]]
        let answer: JSONObject = [
            "held": false, "row_count": 3, "totals": [:],
            "groups": [
                ["key": "2026-03-01", "row_count": 2, "totals": [:], "groups": [inner]],
                ["key": nil, "row_count": 1, "totals": [:]],
            ],
        ]
        let groups = try TableAnswer(groups: answer.core).value
        #expect(groups.groups.map(\.key) == ["2026-03-01", .null])
        #expect(groups.groups.first?.groups.map(\.key) == ["b"])
        #expect(groups.groups.last?.groups == [])
        let broken: JSONObject = ["held": false, "row_count": 3, "totals": [:], "groups": [["key": "a"]]]
        #expect(throws: Marfa.MarfaError.self) { try TableAnswer(groups: broken.core) }
    }

    @Test func aColumnSortIsNamedAsTheServerSortsIt() {
        #expect(RowsQuery(sort: .column("note"), direction: .descending).core.sort == "values.note")
        #expect(RowsQuery(sort: .updatedAt).core.sort == "updated_at")
        #expect(RowsQuery(sort: .id).core.sort == "id")
        #expect(RowsQuery().core.sort == nil)
        #expect(RowsQuery(limit: -3).core.limit == 0)
    }
}
