import Foundation
import Testing

@testable import Marfa

private func refusal(_ error: any Error) -> (code: String, message: String)? {
    if case MarfaError.validation(let code, let message, _, _)? = error as? MarfaError { (code, message) } else { nil }
}

@Suite(.timeLimit(.minutes(1)))
struct FilterModel {
    @Test(arguments: [true, false], [FilterOperator.eq, .neq])
    func thePartFieldRoundTrips(value: Bool, comparison: FilterOperator) throws {
        let expression = FilterExpression(
            conditions: [.condition(FilterCondition(field: .part, operator: comparison, value: .bool(value)))])
        let text = try expression.encoded()
        #expect(text == "part \(comparison == .eq ? "eq" : "neq") \(value)")
        #expect(try FilterExpression(decoding: text) == expression)
        #expect(FilterField.part.operators == [.eq, .neq, .in])
    }

    @Test func aValueWithQuotesBackslashesCommasAndEmojiRoundTrips() throws {
        let value = #"He said "hi", \o/ 🎉👩‍👩‍👧 (really)"#
        let expression = FilterExpression(
            join: .any,
            conditions: [
                .condition(FilterCondition(field: .property("title"), operator: .eq, value: .text(value))),
                .condition(FilterCondition(field: .tags, operator: .contains, value: .text("a,b"))),
            ])
        let text = try expression.encoded()
        #expect(try FilterExpression(decoding: text) == expression)
    }

    @Test func severalConditionsOfEveryKindOfFieldAreReadBack() throws {
        let expression = FilterExpression(
            join: .all,
            conditions: [
                .condition(
                    FilterCondition(field: .system(.updatedAt), operator: .gte, value: .text("2026-01-01T00:00:00Z"))),
                .condition(FilterCondition(field: .property("pages"), operator: .gt, value: .number(12.5))),
                .condition(FilterCondition(field: .property("done"), operator: .eq, value: .bool(true))),
                .condition(FilterCondition(field: .statusGroup, operator: .neq, value: .text("completed"))),
                .condition(FilterCondition(field: .edge(type: "parent-of", direction: .backref), operator: .exists)),
                .condition(FilterCondition(field: .property("cover"), operator: .notExists)),
            ])
        let text = try expression.encoded()
        let read = try FilterExpression(decoding: text)
        #expect(read.conditions.count == 6)
        #expect(read == expression)
    }

    @Test func aSingleConditionReadsBackWithTheJoinAll() throws {
        let one = FilterCondition(field: .system(.type), operator: .eq, value: .text("core.note"))
        let read = try FilterExpression(decoding: FilterExpression(join: .any, conditions: [.condition(one)]).encoded())
        #expect(read == FilterExpression(join: .all, conditions: [.condition(one)]))
    }

    @Test func aTextOfExactlyTheLimitIsTakenAndOneUnitMoreIsRefusedWithTheServersCode() throws {
        func expression(units: Int) -> FilterExpression {
            let prefix = FilterExpression(
                conditions: [.condition(FilterCondition(field: .property("t"), operator: .eq, value: .text("")))])
            let overhead = (try? prefix.encoded().utf16.count) ?? 0
            return FilterExpression(
                conditions: [
                    .condition(
                        FilterCondition(
                            field: .property("t"), operator: .eq,
                            value: .text(String(repeating: "x", count: units - overhead))))
                ])
        }
        #expect(try expression(units: 2_048).encoded().utf16.count == 2_048)
        #expect {
            try expression(units: 2_049).encoded()
        } throws: { error in
            guard let (code, message) = refusal(error) else { return false }
            return code == "validation_error" && !message.isEmpty
        }
    }

    @Test func aTextValueMayEndInABackslash() throws {
        let expression = FilterExpression(
            conditions: [.condition(FilterCondition(field: .property("t"), operator: .eq, value: .text(#"ends\"#)))])
        #expect(try FilterExpression(decoding: expression.encoded()) == expression)
    }

    @Test func aFilterTheServerRefusesIsNotDecoded() {
        #expect { try FilterExpression(decoding: "not a filter ((") } throws: {
            refusal($0)?.code == "validation_error"
        }
    }

    @Test func aFieldListsTheOperatorsTheGrammarTakesOnIt() {
        #expect(FilterField.system(.id).operators.contains(.eq))
        let tags = FilterField.tags.operators
        #expect(!tags.isEmpty)
        #expect(FilterField.property("x").operators.contains(.exists))
        #expect(FilterField.property("x").operators.contains(.in))
    }

    private static func condition(
        _ field: FilterField, _ operator: FilterOperator, _ value: FilterValue? = nil
    ) -> FilterNode {
        .condition(FilterCondition(field: field, operator: `operator`, value: value))
    }

    @Test func aGroupedFilterRoundTripsAndKeepsItsJoins() throws {
        let expression = FilterExpression(
            join: .all,
            conditions: [
                Self.condition(.system(.type), .eq, .text("core.note")),
                .group(
                    FilterExpression(
                        join: .any,
                        conditions: [
                            Self.condition(.property("done"), .eq, .bool(true)),
                            Self.condition(.property("pages"), .gt, .number(10)),
                        ])),
            ])
        let text = try expression.encoded()
        #expect(text == #"type eq "core.note" AND (properties.done eq true OR properties.pages gt 10)"#)
        #expect(try FilterExpression(decoding: text) == expression)
    }

    @Test func aGroupOfOneNodeReadsBackWithTheJoinAll() throws {
        let one = Self.condition(.property("done"), .eq, .bool(true))
        let expression = FilterExpression(
            join: .any,
            conditions: [one, .group(FilterExpression(join: .any, conditions: [one]))])
        let read = try FilterExpression(decoding: expression.encoded())
        #expect(read == FilterExpression(join: .any, conditions: [one, .group(FilterExpression(conditions: [one]))]))
    }

    @Test func aGroupInsideAGroupIsRefusedWhenEncodedAndWhenDecoded() throws {
        let one = Self.condition(.property("done"), .eq, .bool(true))
        let inner = FilterExpression(join: .any, conditions: [one, one])
        let nested = FilterExpression(
            conditions: [.group(FilterExpression(join: .any, conditions: [one, .group(inner)]))])
        #expect { try nested.encoded() } throws: { refusal($0)?.code == "validation_error" }
        let text = #"(properties.a eq 1 AND (properties.b eq 2 OR properties.c eq 3))"#
        #expect { try FilterExpression(decoding: text) } throws: {
            refusal($0)?.code == "validation_error"
        }
    }

    @Test(arguments: [FilterField.property("kind"), .tags, .system(.type)])
    func anInListRoundTrips(field: FilterField) throws {
        let list = FilterValue.list([.text("a"), .text(#"b "quoted", \"#), .text("c")])
        let expression = FilterExpression(conditions: [Self.condition(field, .in, list)])
        let text = try expression.encoded()
        #expect(text.contains(" in ["))
        #expect(try FilterExpression(decoding: text) == expression)
    }

    @Test func anInListOfNumbersAndOneValueRoundTrips() throws {
        let numbers = FilterExpression(
            conditions: [Self.condition(.property("pages"), .in, .list([.number(1), .number(2.5)]))])
        #expect(try FilterExpression(decoding: numbers.encoded()) == numbers)
        let single = FilterExpression(conditions: [Self.condition(.property("kind"), .in, .list([.text("a")]))])
        #expect(try FilterExpression(decoding: single.encoded()) == single)
    }

    @Test(arguments: [
        (DateBucket.day, 0, "today"), (.day, -7, "today-7"), (.week, 1, "this_week+1"),
        (.month, 9999, "this_month+9999"), (.year, -9999, "this_year-9999"),
    ])
    func aRelativeDateRoundTripsAloneInAListAndInAGroup(unit: DateBucket, offset: Int, word: String) throws {
        let date = FilterValue.relative(unit: unit, offset: offset)
        let expression = FilterExpression(conditions: [
            Self.condition(.property("due_at"), .lte, date),
            Self.condition(.property("due_at"), .in, .list([date, .text("2026-12-28")])),
            .group(FilterExpression(join: .any, conditions: [Self.condition(.system(.createdAt), .neq, date)])),
        ])
        let text = try expression.encoded()
        #expect(text.hasPrefix("properties.due_at lte \(word) AND"))
        #expect(try FilterExpression(decoding: text).conditions.prefix(2) == expression.conditions.prefix(2))
        for node in expression.conditions {
            #expect(try FilterExpression(decoding: FilterExpression(conditions: [node]).encoded()).holdsRelativeDate)
        }
        let quoted = FilterExpression(conditions: [Self.condition(.property("label"), .eq, .text(word))])
        #expect(try !FilterExpression(decoding: quoted.encoded()).holdsRelativeDate)
    }

    @Test(arguments: [-10_000, 10_000, Int.min, .max])
    func aRelativeDateTooFarFromTodayIsRefused(offset: Int) {
        let far = FilterExpression(conditions: [
            Self.condition(.property("due_at"), .eq, .relative(unit: .day, offset: offset))
        ])
        #expect { try far.encoded() } throws: { refusal($0)?.code == "validation_error" }
    }

    @Test func anInListOfFiftyIsTakenAndOfNoneOrFiftyOneIsRefused() throws {
        func expression(count: Int) -> FilterExpression {
            FilterExpression(
                conditions: [
                    Self.condition(.property("kind"), .in, .list((0..<count).map { .text("v\($0)") }))
                ])
        }
        #expect(try FilterExpression(decoding: expression(count: 50).encoded()) == expression(count: 50))
        for count in [0, 51] {
            #expect { try expression(count: count).encoded() } throws: { refusal($0)?.code == "validation_error" }
        }
    }

    @Test func anInWithoutAListOrAListWithoutInIsRefused() {
        let cases: [(FilterOperator, FilterValue?)] = [
            (.in, nil), (.in, .text("a")), (.eq, .list([.text("a")])), (.exists, .list([.text("a")])),
            (.in, .list([.list([.text("a")])])),
        ]
        for (comparison, value) in cases {
            let expression = FilterExpression(conditions: [Self.condition(.property("kind"), comparison, value)])
            #expect { try expression.encoded() } throws: { refusal($0)?.code == "validation_error" }
        }
    }

    @Test func tenConditionsAcrossGroupsAreTakenAndElevenAreRefused() throws {
        func expression(count: Int) -> FilterExpression {
            let half = count / 2
            return FilterExpression(
                conditions: [
                    .group(
                        FilterExpression(
                            join: .any,
                            conditions: (0..<half).map { Self.condition(.property("a"), .eq, .number(Double($0))) })),
                    .group(
                        FilterExpression(
                            join: .any,
                            conditions: (half..<count).map {
                                Self.condition(.property("b"), .eq, .number(Double($0)))
                            })),
                ])
        }
        #expect(try FilterExpression(decoding: expression(count: 10).encoded()) == expression(count: 10))
        #expect { try expression(count: 11).encoded() } throws: { refusal($0)?.code == "validation_error" }
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func aNumberThatIsNotFiniteIsRefusedAloneAndInAList(number: Double) {
        let alone = FilterExpression(conditions: [Self.condition(.property("pages"), .eq, .number(number))])
        #expect { try alone.encoded() } throws: { refusal($0)?.code == "validation_error" }
        let listed = FilterExpression(
            conditions: [Self.condition(.property("pages"), .in, .list([.number(1), .number(number)]))])
        #expect { try listed.encoded() } throws: { refusal($0)?.code == "validation_error" }
    }

    @Test func anEmptyGroupAndAnEmptyExpressionAreRefused() {
        let one = Self.condition(.property("done"), .eq, .bool(true))
        let emptyGroup = FilterExpression(conditions: [one, .group(FilterExpression(join: .any, conditions: []))])
        #expect { try emptyGroup.encoded() } throws: { refusal($0)?.code == "validation_error" }
        #expect { try FilterExpression(conditions: []).encoded() } throws: { refusal($0)?.code == "validation_error" }
        #expect { try FilterExpression(decoding: "properties.done eq true AND ()") } throws: {
            refusal($0)?.code == "validation_error"
        }
    }

    @Test func aNullInAListIsRefusedWhenDecoded() {
        #expect { try FilterExpression(decoding: "properties.kind in [\"a\", null]") } throws: {
            refusal($0)?.code == "validation_error"
        }
    }

    @Test func anInFilterSelectsTheItemsAnOrOfEqSelects() async throws {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        for title in ["Keep", "Also", "Skip"] {
            _ = try await copy.items.create(Draft(type: "core.note", properties: ["title": JSONValue.string(title)]))
        }
        let text = try FilterExpression(
            conditions: [Self.condition(.property("title"), .in, .list([.text("Keep"), .text("Also")]))]
        ).encoded()
        let found = try await copy.items.list(ListFilters(types: ["core.note"], filter: text))
        #expect(Set(found.map { $0.title }) == ["Keep", "Also"])
        await copy.close()
    }

    @Test func anEncodedFilterIsTheTextAListingTakes() async throws {
        let copy = try await WorkingCopy.open(store: temporaryStore())
        _ = try await copy.items.create(Draft(type: "core.note", properties: ["title": "Keep"]))
        _ = try await copy.items.create(Draft(type: "core.note", properties: ["title": "Skip"]))
        let text = try FilterExpression(
            conditions: [.condition(FilterCondition(field: .property("title"), operator: .eq, value: .text("Keep")))]
        ).encoded()
        let found = try await copy.items.list(ListFilters(types: ["core.note"], filter: text))
        #expect(found.map { $0.title } == ["Keep"])
        await copy.close()
    }
}
