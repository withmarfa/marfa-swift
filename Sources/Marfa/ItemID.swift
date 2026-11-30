import CryptoKit
import Foundation
import Synchronization

/// An item's ID, which Marfa takes only as a lowercase UUIDv7 (RFC 9562).
///
/// Make one with ``make()``, ``make(at:)`` or ``make(at:seed:)`` when an app needs the ID before the create, such as to keep a record's
/// ID when it moves into Marfa, and pass it as ``Draft/id``. A `Draft` with no ID gets one from the core.
public enum ItemID {
    /// Whether `text` is an item ID: a lowercase UUIDv7, in the form `xxxxxxxx-xxxx-7xxx-yxxx-xxxxxxxxxxxx` with `y`
    /// one of `8`, `9`, `a` or `b`.
    ///
    /// Uppercase text, other UUID versions and anything malformed are not item IDs.
    public static func isValid(_ text: String) -> Bool {
        text.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil
    }

    /// A new item ID for the current time.
    ///
    /// An ID made later in this process sorts after every one made before it, as the core's do.
    public static func make() -> String {
        let (milliseconds, counter) = clock.withLock { clock -> (UInt64, UInt16) in
            let now = milliseconds(of: .now)
            if now > clock.milliseconds {
                clock = Clock(milliseconds: now, counter: 0)
            } else if clock.counter < 0x0FFF {
                clock.counter += 1
            } else {
                clock = Clock(milliseconds: clock.milliseconds + 1, counter: 0)
            }
            return (clock.milliseconds, clock.counter)
        }
        return text(milliseconds: milliseconds, counter: counter)
    }

    /// A new item ID that carries `date`, so IDs made for older records keep those records' order.
    ///
    /// IDs for different milliseconds sort by `date`. Two made for the same millisecond sort in no fixed order. A date
    /// before 1970, after the year 10889 or not finite is held to the nearest time an ID can carry.
    public static func make(at date: Date) -> String {
        text(milliseconds: milliseconds(of: date), counter: UInt16.random(in: 0...0x0FFF))
    }

    /// An item ID that carries `date` and is the same for the same `date` and `seed`, so an app can make a
    /// record's ID again from what it knows about the record.
    ///
    /// The ID's other bits come from a SHA-256 hash of the date's millisecond and the seed's UTF-8 bytes, and stay the
    /// same in later releases. Different seeds or dates give different IDs. A seed is any text, such as the record's
    /// ID in the app it came from; text that is canonically equivalent but encoded differently is a different seed.
    /// Two items made from one date and seed would share an ID, so make a seed for each item. A date is held to what an
    /// ID can carry, as in ``make(at:)``.
    public static func make(at date: Date, seed: String) -> String {
        let milliseconds = milliseconds(of: date)
        var input = Data()
        withUnsafeBytes(of: milliseconds.bigEndian) { input.append(contentsOf: $0) }
        input.append(contentsOf: seed.utf8)
        return text(milliseconds: milliseconds, tail: Array(SHA256.hash(data: input).prefix(10)))
    }

    private struct Clock {
        var milliseconds: UInt64 = 0
        var counter: UInt16 = 0
    }

    private static let clock = Mutex(Clock())

    private static func milliseconds(of date: Date) -> UInt64 {
        let limit = Double(1 << 48) - 1
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded(.down)
        if milliseconds.isNaN { return 0 }
        return UInt64(min(max(milliseconds, 0), limit))
    }

    private static func text(milliseconds: UInt64, counter: UInt16) -> String {
        var tail = (0..<10).map { _ in UInt8.random(in: .min ... .max) }
        tail[0] = UInt8(counter >> 8)
        tail[1] = UInt8(counter & 0xFF)
        return text(milliseconds: milliseconds, tail: tail)
    }

    /// The ID of `milliseconds` and ten more bytes, with the version and variant bits set over them.
    private static func text(milliseconds: UInt64, tail: [UInt8]) -> String {
        var bytes = (0..<6).map { UInt8(truncatingIfNeeded: milliseconds >> UInt64(8 * (5 - $0))) } + tail
        bytes[6] = 0x70 | (bytes[6] & 0x0F)
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }
        return [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]].map { $0.joined() }
            .joined(separator: "-")
    }
}
