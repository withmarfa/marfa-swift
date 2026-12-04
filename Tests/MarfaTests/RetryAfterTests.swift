import Foundation
import Testing

@testable import Marfa

struct RetryAfterTests {
    private static let date = "Sun, 06 Nov 1994 08:49:37 GMT"

    @Test(arguments: [("7", 7), ("  12\t", 12), ("0", 0), ("+3", 3)] as [(String, UInt64)])
    func readsWholeSecondsTrimmed(header: String, expected: UInt64) {
        #expect(retryAfterSeconds(header, date: nil) == expected)
    }

    @Test func readsADateAgainstTheAnswersOwnDateHeader() {
        #expect(retryAfterSeconds("Sun, 06 Nov 1994 08:49:42 GMT", date: Self.date) == 5)
        #expect(retryAfterSeconds(" Mon, 07 Nov 1994 08:49:37 GMT ", date: Self.date) == 86_400)
    }

    @Test func clampsADateInThePastToZero() {
        #expect(retryAfterSeconds("Sun, 06 Nov 1994 08:49:30 GMT", date: Self.date) == 0)
    }

    @Test func readsADateAgainstTheClockWithNoDateHeader() {
        let now = Date(timeIntervalSince1970: 784_111_777)
        #expect(retryAfterSeconds("Sun, 06 Nov 1994 08:49:42 GMT", date: nil, now: now) == 5)
        #expect(retryAfterSeconds("Sun, 06 Nov 1994 08:49:42 GMT", date: "not a date", now: now) == 5)
    }

    @Test func agreesWithFoundationAboutTheMomentADateNames() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        for text in ["Thu, 01 Jan 1970 00:00:00 GMT", "Tue, 29 Feb 2028 23:59:59 GMT", "Fri, 04 Dec 2026 12:00:00 GMT"]
        {
            let moment = try #require(formatter.date(from: text))
            let now = moment.addingTimeInterval(-90)
            #expect(retryAfterSeconds(text, date: nil, now: now) == 90, "\(text)")
        }
    }

    @Test(arguments: [nil, "", "soon", "-5", "1.5", "Sunday, 06-Nov-94 08:49:42 GMT", "Sun, 06 Nov 1994 08:49:42 UTC"])
    func readsNothingElseAsAWait(header: String?) {
        #expect(retryAfterSeconds(header, date: Self.date) == nil)
    }
}
