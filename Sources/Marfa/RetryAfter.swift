import Foundation

// `Retry-After` as the core reads it: whole seconds, or an IMF-fixdate taken against the answer's own `Date`, so a
// clock that disagrees with the server's never turns a short wait into a long one. Nothing else is a wait: a wait of
// zero would have the caller ask again at once.
package func retryAfterSeconds(_ retryAfter: String?, date: String?, now: Date = Date()) -> UInt64? {
    guard let raw = retryAfter?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    if let seconds = UInt64(raw) { return seconds }
    guard let until = httpDate(raw) else { return nil }
    let from = date.flatMap(httpDate) ?? Int64(now.timeIntervalSince1970)
    return UInt64(max(until - from, 0))
}

private let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

private func httpDate(_ raw: String) -> Int64? {
    let parts = raw.split(whereSeparator: \.isWhitespace)
    guard parts.count == 6, parts[5] == "GMT" else { return nil }
    func number(_ text: Substring, _ most: Int) -> Int64? {
        guard !text.isEmpty, text.count <= most, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int64(text)
    }
    let clock = parts[4].split(separator: ":", omittingEmptySubsequences: false)
    guard let day = number(parts[1], 2), let month = months.firstIndex(of: String(parts[2])),
        let year = number(parts[3], 4), clock.count == 3, let hour = number(clock[0], 2),
        let minute = number(clock[1], 2), let second = number(clock[2], 2)
    else { return nil }
    return daysFromCivil(year: year, month: Int64(month + 1), day: day) * 86_400 + hour * 3_600 + minute * 60 + second
}

private func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
    let shifted = month <= 2 ? year - 1 : year
    let era = (shifted >= 0 ? shifted : shifted - 399) / 400
    let yearOfEra = shifted - era * 400
    let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097 + dayOfEra - 719_468
}
