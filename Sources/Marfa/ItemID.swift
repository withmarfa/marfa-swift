import Foundation
import Synchronization

/// An item's ID, which Marfa takes only as a lowercase UUIDv7 (RFC 9562).
///
/// Make one with ``make()`` or ``make(at:)`` when an app needs the ID before the create, such as to keep a record's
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
        var bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        for position in 0..<6 {
            bytes[position] = UInt8(truncatingIfNeeded: milliseconds >> UInt64(8 * (5 - position)))
        }
        bytes[6] = 0x70 | UInt8(counter >> 8)
        bytes[7] = UInt8(counter & 0xFF)
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }
        return [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]].map { $0.joined() }
            .joined(separator: "-")
    }
}
