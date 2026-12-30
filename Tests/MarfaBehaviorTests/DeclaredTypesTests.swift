#if DEBUG
import Foundation
import Marfa
import Testing

@Suite(.timeLimit(.minutes(1)))
struct DeclaredTypesOffline {
    static let definition: JSONObject = [
        "id": "app.readinglist.entry", "fields": ["title": ["type": "string", "required": true]],
    ]

    @Test(arguments: CopyKind.allCases)
    func aDeclarationIsHeldWithTheFieldsAndVersionARegistrationNeeds(kind: CopyKind) async throws {
        let copy = try await kind.open()
        #expect(try await copy.declaredTypes().isEmpty)
        try await copy.declareTypes([Self.definition, ["id": "app.readinglist.list", "label": "List"]])
        let held = try await copy.declaredTypes()
        #expect(
            held == [
                [
                    "id": "app.readinglist.entry", "fields": ["title": ["type": "string", "required": true]],
                    "version": 0,
                ],
                ["id": "app.readinglist.list", "label": "List", "fields": [:], "version": 0],
            ])
        let write = try await copy.items.create(
            Draft(type: "app.readinglist.entry", properties: ["title": "Read this"]))
        #expect(write.verdict == nil)
        #expect(write.body["tier"] == "library")
        let type = try await copy.catalog.itemType("app.readinglist.entry")
        #expect(type.fields.map(\.name) == ["title"])
        #expect(type.fields.first?.required == true)
        #expect(type.fields.first?.declaredBy == "app.readinglist.entry")
        try await copy.declareTypes([])
        #expect(try await copy.declaredTypes().isEmpty)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func localCatalogChangesAreToldToObservers(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let heard = Heard(copy.changes())
        try await copy.declareTypes([Self.definition])
        try await eventually("the declared catalog was told") {
            heard.all.contains { $0.origin == .refreshed(.catalog) }
        }
        #expect(try await copy.catalog.itemType("app.readinglist.entry").id == "app.readinglist.entry")
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anInvalidReplacementPreservesDeclarationsAndRefusesUnknownTypes(kind: CopyKind) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([Self.definition])
        let before = try await copy.declaredTypes()
        await #expect {
            try await copy.declareTypes([["fields": [:]]])
        } throws: { error in
            if case MarfaError.invalid = error { true } else { false }
        }
        #expect(try await copy.declaredTypes() == before)
        await #expect {
            _ = try await copy.items.create(Draft(type: "app.other.entry", properties: ["title": "Unknown"]))
        } throws: { error in
            if case MarfaError.unknownType = error { true } else { false }
        }
        #expect(try await copy.queue.all().isEmpty)
        _ = try await copy.items.create(Draft(type: "app.readinglist.entry", properties: ["title": "Known"]))
        #expect(try await copy.queue.all().count == 1)
        await copy.close()
    }

    @Test(
        arguments: CopyKind.allCases,
        [
            "app.readinglist", "app.readinglist.entry.extra", "keys.entry", "app.Readinglist.entry",
            "app..entry", "app.reading.2entry", "core.note", "system.folder", "marfa.thing", "audit.log.entry",
        ])
    func anInvalidRegistrationIdentifierPreservesTheDeclarationSet(kind: CopyKind, id: String) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([Self.definition])
        let before = try await copy.declaredTypes()
        await #expect {
            try await copy.declareTypes([["id": .string(id), "fields": [:]]])
        } throws: { error in
            if case MarfaError.invalid = error { true } else { false }
        }
        #expect(try await copy.declaredTypes() == before)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases, ["app.a.b", "app.a-b.c_d"])
    func anAppIdentifierInTheGrammarIsDeclared(kind: CopyKind, id: String) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([["id": .string(id)]])
        #expect(try await copy.declaredTypes().map { $0["id"] } == [.string(id)])
        await copy.close()
    }

    @Test(
        arguments: CopyKind.allCases,
        ["user.recipe", "acme.memo", "x.y", "common.entry", "acme.calendar.event", "acme-publisher.recipe"])
    func aDeclarationOutsideAppTypesIsRefusedAndLeavesTheSetAsItWas(kind: CopyKind, id: String) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([Self.definition])
        let before = try await copy.declaredTypes()
        await #expect {
            try await copy.declareTypes([["id": .string(id), "fields": [:]]])
        } throws: { error in
            guard case MarfaError.invalid(let message) = error else { return false }
            return message.contains("\(id) is not an app type")
        }
        #expect(try await copy.declaredTypes() == before)
        await copy.close()
    }

    @Test(
        arguments: CopyKind.allCases,
        [
            "audit", "backups", "blobs", "config", "connectors", "content", "edge", "extension", "grants", "instance",
            "items", "keys", "metadata", "profile", "schema", "sign_ins", "space", "webhooks",
        ])
    func aRootMarfaReservesHoldsNoTypeToDeclareOrToFilterBy(kind: CopyKind, root: String) async throws {
        let copy = try await kind.open()
        let id = "\(root).entry"
        await #expect {
            try await copy.declareTypes([["id": .string(id)]])
        } throws: { error in
            guard case MarfaError.invalid(let message) = error else { return false }
            return message.hasPrefix("not a type to declare: \"\(id)\"")
        }
        await #expect {
            _ = try await copy.items.list(ListFilters(types: [id]))
        } throws: { error in
            guard case MarfaError.validation(_, let message, _, _) = error else { return false }
            return message.hasSuffix("Invalid type identifier: \(id)")
        }
        #expect(try await copy.items.list(ListFilters(types: ["\(root).*"])).isEmpty)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases, ["common.entry", "common.entry.deep"])
    func aSharedTypeIsATypeToFilterByAndNeverOneToDeclare(kind: CopyKind, id: String) async throws {
        let copy = try await kind.open()
        await #expect {
            try await copy.declareTypes([["id": .string(id)]])
        } throws: { error in
            guard case MarfaError.invalid(let message) = error else { return false }
            return message.contains("\(id) is not an app type")
        }
        await #expect {
            _ = try await copy.items.list(ListFilters(types: [id]))
        } throws: { error in
            guard case MarfaError.unknownType(let message, _) = error else { return false }
            return message == "Unknown type: \(id)"
        }
        #expect(try await copy.items.list(ListFilters(types: ["common.*"])).isEmpty)
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aDeclaredTypeInheritsItsParentsFieldsAndHints(kind: CopyKind) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([
            ["id": "app.notes.memo", "parent": "core.note", "display_hints": ["title_field": "heading"]],
            ["id": "app.notes.plain", "parent": "app.notes.memo", "fields": ["heading": ["type": "string"]]],
            ["id": "app.notes.base", "fields": ["zeta": ["type": "string"], "alpha": ["type": "string"]]],
            [
                "id": "app.notes.child", "parent": "app.notes.base",
                "fields": ["beta": ["type": "string"], "zeta": ["type": "string", "label": "Last"]],
            ],
        ])
        let child = try await copy.catalog.itemType("app.notes.child")
        #expect(
            child.fields.map(\.name) == ["zeta", "alpha", "beta"], "declared order, a redefined field in its place")
        #expect(child.fields.first?.label == "Last")
        let memo = try await copy.catalog.itemType("app.notes.memo")
        #expect(memo.parent == "core.note")
        #expect(memo.titleField == "heading")
        #expect(memo.fields.map(\.name).contains("body"))
        #expect(memo.fields.first { $0.name == "body" }?.declaredBy == "core.note")
        let plain = try await copy.catalog.itemType("app.notes.plain")
        #expect(plain.titleField == "heading")
        #expect(plain.fields.first { $0.name == "heading" }?.declaredBy == "app.notes.plain")
        #expect(plain.fields.first { $0.name == "body" }?.required == false, "inherited as the note declares it")
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func anAppTypeIsNotOfferedToCreateAndAShippedTypeIs(kind: CopyKind) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([["id": "app.notes.memo", "parent": "core.note"]])
        #expect(try await copy.catalog.itemType("app.notes.memo").creatable == false, "hidden types are made by apps")
        #expect(try await copy.catalog.itemType("core.note").creatable == true, "a shipped type is the owner's own")
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aTypeIsNamedFromItsBodyUnlessTheNearestTypeThatSaysSaysNot(kind: CopyKind) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([
            ["id": "app.notes.quote", "parent": "core.note", "display_hints": ["name_from_body": false]],
            ["id": "app.notes.pull", "parent": "app.notes.quote"],
            ["id": "app.notes.again", "parent": "app.notes.pull", "display_hints": ["name_from_body": true]],
            ["id": "app.notes.plain", "parent": "core.note"],
        ])
        #expect(try await copy.catalog.itemType("app.notes.quote").nameFromBody == false)
        #expect(try await copy.catalog.itemType("app.notes.pull").nameFromBody == false, "inherited from its parent")
        #expect(try await copy.catalog.itemType("app.notes.again").nameFromBody == true, "its own hint wins")
        #expect(try await copy.catalog.itemType("app.notes.plain").nameFromBody == true, "true where no type says")
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func eachDisplayHintComesFromTheNearestTypeThatSetsIt(kind: CopyKind) async throws {
        let copy = try await kind.open()
        try await copy.declareTypes([
            [
                "id": "app.notes.base", "parent": "core.note",
                "display_hints": ["title_field": "heading", "icon": "lucide:notebook-pen"],
            ],
            ["id": "app.notes.memo", "parent": "app.notes.base", "display_hints": ["body_field": "text"]],
            ["id": "app.notes.starred", "parent": "app.notes.memo", "display_hints": ["icon": "lucide:star"]],
            ["id": "app.notes.bare", "parent": "app.notes.starred"],
            ["id": "app.notes.orphan"],
        ])
        let memo = try await copy.catalog.itemType("app.notes.memo")
        #expect(memo.titleField == "heading" && memo.bodyField == "text" && memo.icon == "lucide:notebook-pen")
        let starred = try await copy.catalog.itemType("app.notes.starred")
        #expect(starred.titleField == "heading" && starred.bodyField == "text" && starred.icon == "lucide:star")
        #expect(try await copy.catalog.itemType("app.notes.bare").icon == "lucide:star")
        #expect(try await copy.catalog.itemType("app.notes.orphan").icon == nil, "no type in its chain sets one")
        await copy.close()
    }

    @Test(arguments: CopyKind.allCases)
    func aDeclarationNamingAnUnknownParentOrABadFieldIsRefused(kind: CopyKind) async throws {
        let copy = try await kind.open()
        let refused: [JSONObject] = [
            ["id": "app.a.b", "parent": "app.nowhere.type"],
            ["id": "app.a.b", "fields": "no"],
            ["id": "app.a.b", "fields": ["x": ["type": "blob"]]],
            ["id": "app.a.b", "fields": ["x": ["required": true]]],
        ]
        for definition in refused {
            await #expect {
                try await copy.declareTypes([definition])
            } throws: { error in
                if case MarfaError.invalid = error { true } else { false }
            }
        }
        #expect(try await copy.declaredTypes().isEmpty)
        await copy.close()
    }
}
#endif
