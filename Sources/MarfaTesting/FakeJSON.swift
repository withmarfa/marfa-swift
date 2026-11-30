#if DEBUG
import Foundation
import enum Marfa.ItemID
import MarfaCore

/// What the core does to a property value, done the same way: the binding's
/// refusals, the form the server answers in, and the limit on a write's depth.
enum Properties {
    /// The deepest nesting the core reads, counting a write's own levels.
    static let depthLimit = 64

    /// The refusals the binding makes before the core sees a value: a number
    /// that is not finite, a key that repeats, and nesting past the limit.
    static func cross(_ object: JsonObject) throws {
        try cross(.object(object), depth: 0)
    }

    /// The core's refusal of the first whole number, in document order and at
    /// any depth, that Marfa would serve back with other digits.
    ///
    /// A number with
    /// a fraction or an exponent names a float and is never judged. Each write
    /// calls it where the core does, after the refusals that come first there.
    static func keptAsWritten(_ object: JsonObject) throws {
        try keptAsWritten(.object(object), path: [])
    }

    private static func keptAsWritten(_ value: JsonValue, path: [String]) throws {
        switch value {
        case .integer(let number):
            guard !Integers.kept(number) else { return }
            let served = Integers.served(number).map { ", which it serves as \($0)" } ?? ""
            throw Refuse.validation(
                "invalid_properties",
                "\(path.joined(separator: ".")): Must be a whole number that Marfa serves back with the same digits, not \(number)\(served). An integer field takes a whole number from -9007199254740991 to 9007199254740991, and a property that takes text takes it as a string."
            )
        case .array(let items):
            for (index, item) in items.enumerated() { try keptAsWritten(item, path: path + [String(index)]) }
        case .object(let object):
            for member in object.members { try keptAsWritten(member.value, path: path + [member.key]) }
        case .null, .bool, .number, .string:
            break
        }
    }

    private static func cross(_ value: JsonValue, depth: Int) throws {
        switch value {
        case .number(let number):
            guard number.isFinite else { throw Refuse.invalid("a number in the JSON is not finite") }
        case .array(let items):
            try nested(depth)
            for item in items { try cross(item, depth: depth + 1) }
        case .object(let object):
            try nested(depth)
            var seen = Set<[UInt8]>()
            for member in object.members {
                try cross(member.value, depth: depth + 1)
                guard seen.insert(Array(member.key.utf8)).inserted else {
                    throw Refuse.invalid("the key \"\(member.key)\" appears twice in one JSON object")
                }
            }
        case .null, .bool, .integer, .string:
            break
        }
    }

    private static func nested(_ depth: Int) throws {
        guard depth < depthLimit else { throw Refuse.invalid("JSON nested deeper than \(depthLimit)") }
    }

    /// Refuses a write whose body nests deeper than the server reads.
    static func refuseTooDeep(_ body: JsonObject) throws {
        guard depth(.object(body)) <= depthLimit else {
            throw Refuse.invalid(
                "a write nests its JSON deeper than \(depthLimit) levels, counting the write's own")
        }
    }

    static func depth(_ value: JsonValue) -> Int {
        switch value {
        case .array(let items): 1 + (items.map(depth).max() ?? 0)
        case .object(let object): 1 + (object.members.map { depth($0.value) }.max() ?? 0)
        case .null, .bool, .integer, .number, .string: 0
        }
    }

    /// Properties as the copy answers them: a whole number is an integer, and the keys stay in the order given.
    static func served(_ object: JsonObject) -> JsonObject {
        JsonObject(members: object.members.map { JsonMember(key: $0.key, value: whole($0.value)) })
    }

    private static func whole(_ value: JsonValue) -> JsonValue {
        switch value {
        case .number(let number):
            if number.rounded() == number, let integer = Int64(exactly: number) { .integer(integer) } else { value }
        case .array(let items): .array(items.map(whole))
        case .object(let object):
            .object(JsonObject(members: object.members.map { JsonMember(key: $0.key, value: whole($0.value)) }))
        case .null, .bool, .integer, .string: value
        }
    }

    /// An edit's properties laid over the held ones: a null names a property
    /// the server drops, so it changes nothing.
    static func merged(
        _ held: JsonObject, with edit: JsonObject, replacing: Bool, clearing cleared: [String] = [],
        dropping: Bool = true
    ) -> JsonObject {
        let given = dropping ? edit.members.filter { $0.value != .null } : edit.members
        guard !replacing else { return served(JsonObject(members: given)) }
        var members = held.members.filter { member in !cleared.contains { $0.isBytes(member.key) } }
        for member in given {
            if let at = members.firstIndex(where: { $0.key.utf8.elementsEqual(member.key.utf8) }) {
                members[at] = member
            } else {
                members.append(member)
            }
        }
        return served(JsonObject(members: members))
    }

    /// What a whole-properties edit changed from `read`, laid over `row`.
    ///
    /// A value it changed, a property it read and left out removed, and every other property the row's own.
    /// `skipping` names a property the edit no longer lays.
    static func laid(
        _ row: JsonObject, sent: JsonObject, read: JsonObject, skipping: (String) -> Bool
    ) -> JsonObject {
        var members = row.members
        func at(_ key: String) -> Int? { members.firstIndex { $0.key.isBytes(key) } }
        for was in read.members where !skipping(was.key) {
            if let sentValue = value(sent, was.key) {
                if sentValue == .null {
                    if let index = at(was.key) { members.remove(at: index) }
                } else if !sentValue.sameBytes(was.value) {
                    let member = JsonMember(key: was.key, value: sentValue)
                    if let index = at(was.key) { members[index] = member } else { members.append(member) }
                }
            } else if let index = at(was.key) {
                members.remove(at: index)
            }
        }
        for member in sent.members where member.value != .null && !skipping(member.key) {
            if value(read, member.key) == nil, at(member.key) == nil { members.append(member) }
        }
        return served(JsonObject(members: members))
    }

    static func value(_ object: JsonObject, _ key: String) -> JsonValue? {
        object.members.first { $0.key.isBytes(key) }?.value
    }

    static func string(_ object: JsonObject, _ key: String) -> String? {
        if case .string(let text)? = value(object, key) { text } else { nil }
    }

    static func bool(_ object: JsonObject, _ key: String) -> Bool? {
        if case .bool(let flag)? = value(object, key) { flag } else { nil }
    }

    static func strings(_ object: JsonObject, _ key: String) -> [String] {
        guard case .array(let items)? = value(object, key) else { return [] }
        return items.compactMap { if case .string(let text) = $0 { text } else { nil } }
    }

    static func object(_ object: JsonObject, _ key: String) -> JsonObject? {
        if case .object(let found)? = value(object, key) { found } else { nil }
    }
}

/// Marfa holds a number as a 64-bit float and serves it as JavaScript prints
/// it: the shortest digits that name the float.
enum Integers {
    /// Fewest digits a whole number can have and still be beyond a float's
    /// exact range, 2^53.
    private static let minimumDigits = 16

    /// Whether the number is served back with the digits it was written with.
    static func kept(_ number: Int64) -> Bool {
        let digits = number.magnitude.description
        return digits.count < minimumDigits || served(number) == String(number)
    }

    /// The digits JavaScript prints for the float the number rounds to.
    static func served(_ number: Int64) -> String? {
        let float = Double(number)
        guard float.isFinite else { return nil }
        // Swift prints the shortest digits that name the float, as JavaScript
        // does, but writes a large one with an exponent.
        let text = float.magnitude.description
        let (mantissa, exponent): (Substring, Int) =
            if let mark = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
                (text[..<mark], Int(text[text.index(after: mark)...]) ?? 0)
            } else {
                (text[...], 0)
            }
        let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
        let whole = parts[0]
        var fraction = parts.count > 1 ? parts[1] : ""
        while fraction.last == "0" { fraction = fraction.dropLast() }
        var digits = String(whole) + fraction
        let places = whole.count + exponent
        guard places >= digits.count else { return nil }
        digits += String(repeating: "0", count: places - digits.count)
        return (float < 0 ? "-" : "") + digits
    }
}

/// The errors the core raises, with the messages it gives them.
enum Refuse {
    static func invalid(_ message: String) -> MarfaCore.MarfaError {
        .Invalid(message: message)
    }

    static func notFound(_ code: String, _ message: String) -> MarfaCore.MarfaError {
        .NotFound(code: code, message: "not found (\(code)): \(message)", server: nil)
    }

    static func validation(_ code: String, _ message: String, details: JsonValue? = nil) -> MarfaCore.MarfaError {
        .Validation(code: code, message: "validation (\(code)): \(message)", details: details, server: nil)
    }

    /// A refusal's `details`, with its members in the order given, as the core writes them.
    static func details(_ members: KeyValuePairs<String, JsonValue>) -> JsonValue {
        .object(JsonObject(members: members.map { JsonMember(key: $0.key, value: $0.value) }))
    }

    /// The core's refusal of a concrete type in a list or search that its catalog does not hold.
    static func unknownTypeInQuery(_ name: String) -> MarfaCore.MarfaError {
        .UnknownType(message: "Unknown type: \(name)", server: nil)
    }

    static func unknownType(_ message: String) -> MarfaCore.MarfaError {
        .UnknownType(message: "unknown type: \(message)", server: nil)
    }

    static func item(_ id: String) -> MarfaCore.MarfaError {
        notFound("item_not_found", "\(id) is not a row this copy holds")
    }

    static func edge(_ id: String) -> MarfaCore.MarfaError {
        notFound("edge_not_found", "\(id) is not an edge this copy holds")
    }

    static let noServer = MarfaCore.MarfaError.NoServer(message: "no server configured for this call")

    static func write(_ id: String) -> MarfaCore.MarfaError {
        notFound("queued_write_not_found", "\(id) is not a write this queue holds")
    }
}

/// Times in the form the core makes them.
enum Minted {
    static func now() -> String {
        Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
#endif

extension String {
    /// Equal as bytes, not as Unicode: `é` and `e` with a combining accent differ, as they do to the core.
    func isBytes(_ other: String) -> Bool { utf8.elementsEqual(other.utf8) }
}

extension JsonValue {
    /// The same stored bytes: a string Swift calls equal can still differ in UTF-8.
    func sameBytes(_ other: JsonValue) -> Bool {
        switch (self, other) {
        case (.null, .null): true
        case (.bool(let left), .bool(let right)): left == right
        case (.integer(let left), .integer(let right)): left == right
        case (.number(let left), .number(let right)): left == right
        case (.string(let left), .string(let right)): left.isBytes(right)
        case (.array(let left), .array(let right)):
            left.count == right.count && zip(left, right).allSatisfy { $0.sameBytes($1) }
        case (.object(let left), .object(let right)):
            left.members.count == right.members.count
                && zip(left.members, right.members).allSatisfy {
                    $0.key.isBytes($1.key) && $0.value.sameBytes($1.value)
                }
        default: false
        }
    }
}
