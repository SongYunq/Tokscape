import Foundation

public enum UsageFormatters {
    public static func formatCompactTokens(_ value: Int64) -> String {
        let negative = value < 0
        let absValue = value.magnitude
        let prefix = negative ? "-" : ""

        if absValue >= 100_000_000 {
            let scaled = (Double(absValue) / 100_000_000.0 * 10.0).rounded() / 10.0
            return "\(prefix)\(formatOneDecimal(scaled))亿"
        } else if absValue >= 10_000 {
            let scaled = (Double(absValue) / 10_000.0 * 10.0).rounded() / 10.0
            if scaled >= 10_000 {
                let yi = (Double(absValue) / 100_000_000.0 * 10.0).rounded() / 10.0
                return "\(prefix)\(formatOneDecimal(yi))亿"
            }
            return "\(prefix)\(formatOneDecimal(scaled))万"
        } else {
            return formatExactTokens(value)
        }
    }

    public static func formatExactTokens(_ value: Int64) -> String {
        let negative = value < 0
        let digits = Array(String(value.magnitude))
        var out: [Character] = []
        out.reserveCapacity(digits.count + digits.count / 3 + (negative ? 1 : 0))
        if negative { out.append("-") }
        let count = digits.count
        for (i, ch) in digits.enumerated() {
            if i > 0 && (count - i) % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return String(out)
    }

    public static func formatDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped >= 3600 {
            let totalMinutes = Int((Double(clamped) / 60.0).rounded())
            let hours = totalMinutes / 60
            let minutes = totalMinutes % 60
            if minutes == 0 {
                return "\(hours) 小时"
            }
            return "\(hours) 小时 \(minutes) 分"
        } else if clamped >= 60 {
            let minutes = Int((Double(clamped) / 60.0).rounded())
            return "\(minutes) 分"
        } else {
            return "\(clamped) 秒"
        }
    }

    public static func formatStreak(_ days: Int) -> String {
        "\(max(0, days)) 天"
    }

    public static func formatPercentage(_ ratio: Double) -> String {
        let clamped = max(0, min(1, ratio))
        let pct = (clamped * 1000.0).rounded() / 10.0
        return "\(formatOneDecimal(pct))%"
    }

    public static func formatRelativeTime(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let diff = Int(exactly: seconds.rounded(.towardZero)) ?? Int.max
        if diff < 10 {
            return "刚刚"
        } else if diff < 60 {
            return "\(diff) 秒前"
        } else if diff < 3600 {
            return "\(diff / 60) 分钟前"
        } else if diff < 86400 {
            return "\(diff / 3600) 小时前"
        } else {
            return "\(diff / 86400) 天前"
        }
    }

    public static func friendlyModelName(_ raw: String) -> String {
        var name = raw
        if name.hasPrefix("gemini-4-") {
            name = String(name.dropFirst("gemini-4-".count))
        } else if name.hasPrefix("gemini-") {
            name = String(name.dropFirst("gemini-".count))
        }
        return name
            .split(separator: "-")
            .map { part in
                let s = String(part)
                switch s.lowercased() {
                case "xhigh": return "XHigh"
                case "high": return "High"
                case "medium": return "Medium"
                case "low": return "Low"
                case "tiered": return "Tiered"
                default: return s.prefix(1).uppercased() + s.dropFirst()
                }
            }
            .joined(separator: " ")
    }

    private static func formatOneDecimal(_ value: Double) -> String {
        let rounded = (value * 10.0).rounded() / 10.0
        if abs(rounded - rounded.rounded()) < 0.001 {
            return String(Int64(rounded.rounded()))
        }
        return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), rounded)
    }
}

public enum DateKeyHelper {
    /// Convert Unix epoch seconds to `YYYY-MM-DD` in the given time zone without allocating DateFormatter.
    public static func dateString(fromUnixSeconds seconds: TimeInterval, timeZone: TimeZone) -> String {
        let offset = TimeInterval(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: seconds)))
        let localDays = Int64(floor((seconds + offset) / 86_400.0))
        let (y, m, d) = civilFromDays(localDays)
        return formatYMD(year: y, month: m, day: d)
    }

    public static func dateString(from date: Date, timeZone: TimeZone) -> String {
        dateString(fromUnixSeconds: date.timeIntervalSince1970, timeZone: timeZone)
    }

    /// Days since 1970-01-01 using Howard Hinnant's civil-from-days / days-from-civil algorithm.
    public static func dayNumber(fromDateString key: String) -> Int64? {
        guard let (y, m, d) = parseYMD(key) else { return nil }
        return daysFromCivil(year: y, month: m, day: d)
    }

    public static func dateString(fromDayNumber z: Int64) -> String {
        let (y, m, d) = civilFromDays(z)
        return formatYMD(year: y, month: m, day: d)
    }

    /// Returns the Monday `YYYY-MM-DD` of the ISO week containing the given `YYYY-MM-DD`.
    public static func weekStartDate(for dateString: String) -> String? {
        guard let z = dayNumber(fromDateString: dateString) else { return nil }
        // 1970-01-01 was Thursday (index 3 if Monday=0..Sunday=6).
        let weekday = ((z + 3) % 7 + 7) % 7
        return self.dateString(fromDayNumber: z - weekday)
    }

    /// Returns weekday index where Monday = 0, ..., Sunday = 6.
    public static func mondayBasedWeekday(forDayNumber z: Int64) -> Int {
        Int(((z + 3) % 7 + 7) % 7)
    }

    /// Returns weekday index where Sunday = 0, Monday = 1, ..., Saturday = 6.
    public static func sundayBasedWeekday(forDayNumber z: Int64) -> Int {
        Int(((z + 4) % 7 + 7) % 7)
    }

    public static func chineseWeekdayName(forDateString dateString: String) -> String {
        guard let z = dayNumber(fromDateString: dateString) else { return "" }
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        return names[sundayBasedWeekday(forDayNumber: z)]
    }

    public static func monthAndDay(forDateString dateString: String) -> (year: Int, month: Int, day: Int)? {
        parseYMD(dateString)
    }

    public static func formatDisplayDate(_ dateString: String) -> String {
        guard let (y, m, d) = parseYMD(dateString) else { return dateString }
        return "\(y)年\(m)月\(d)日"
    }

    public static func formatShortDate(_ dateString: String) -> String {
        guard let (_, m, d) = parseYMD(dateString) else { return dateString }
        return "\(m)月\(d)日"
    }

    public static func formatWeekRange(startDate: String) -> String {
        guard let startDay = dayNumber(fromDateString: startDate) else { return startDate }
        let endDate = self.dateString(fromDayNumber: startDay + 6)
        return "\(formatShortDate(startDate)) - \(formatShortDate(endDate))"
    }

    /// Fast parser for RFC3339 timestamps such as `2026-12-19T17:28:03Z` or with fractional seconds / offset.
    public static func parseRFC3339Seconds(utf8 bytes: UnsafeBufferPointer<UInt8>) -> TimeInterval? {
        guard bytes.count >= 19 else { return nil }
        guard let year = parseDigits(bytes, start: 0, count: 4),
              bytes[4] == 0x2D,
              let month = parseDigits(bytes, start: 5, count: 2),
              bytes[7] == 0x2D,
              let day = parseDigits(bytes, start: 8, count: 2),
              bytes[10] == 0x54 || bytes[10] == 0x74 || bytes[10] == 0x20,
              let hour = parseDigits(bytes, start: 11, count: 2),
              bytes[13] == 0x3A,
              let minute = parseDigits(bytes, start: 14, count: 2),
              bytes[16] == 0x3A,
              let second = parseDigits(bytes, start: 17, count: 2)
        else {
            return nil
        }

        let days = daysFromCivil(year: year, month: month, day: day)
        var total = Double(days) * 86_400.0 + Double(hour * 3600 + minute * 60 + second)
        var idx = 19

        // Fractional seconds
        if idx < bytes.count, bytes[idx] == 0x2E {
            idx += 1
            var frac = 0.0
            var scale = 0.1
            while idx < bytes.count {
                let c = bytes[idx]
                if c >= 0x30 && c <= 0x39 {
                    frac += Double(c - 0x30) * scale
                    scale *= 0.1
                    idx += 1
                } else {
                    break
                }
            }
            total += frac
        }

        // Timezone suffix
        if idx < bytes.count {
            let tz = bytes[idx]
            if tz == 0x5A || tz == 0x7A {
                // UTC
            } else if tz == 0x2B || tz == 0x2D {
                let sign: Double = (tz == 0x2B) ? 1.0 : -1.0
                if idx + 5 < bytes.count,
                   let tzH = parseDigits(bytes, start: idx + 1, count: 2),
                   bytes[idx + 3] == 0x3A,
                   let tzM = parseDigits(bytes, start: idx + 4, count: 2) {
                    total -= sign * Double(tzH * 3600 + tzM * 60)
                } else if idx + 4 < bytes.count,
                          let tzH = parseDigits(bytes, start: idx + 1, count: 2),
                          let tzM = parseDigits(bytes, start: idx + 3, count: 2) {
                    total -= sign * Double(tzH * 3600 + tzM * 60)
                }
            }
        }
        return total
    }

    public static func parseRFC3339Seconds(_ string: String) -> TimeInterval? {
        var str = string
        return str.withUTF8 { buf in
            parseRFC3339Seconds(utf8: buf)
        }
    }

    private static func parseDigits(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, count: Int) -> Int? {
        guard start + count <= bytes.count else { return nil }
        var value = 0
        for i in start..<(start + count) {
            let b = bytes[i]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            value = value * 10 + Int(b - 0x30)
        }
        return value
    }

    private static func parseYMD(_ key: String) -> (Int, Int, Int)? {
        let bytes = Array(key.utf8)
        guard bytes.count >= 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int? {
            var v = 0
            for i in start..<(start + count) {
                let b = bytes[i]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                v = v * 10 + Int(b - 0x30)
            }
            return v
        }
        guard let y = digits(0, 4),
              let m = digits(5, 2), (1...12).contains(m),
              let d = digits(8, 2), (1...31).contains(d)
        else { return nil }
        return (y, m, d)
    }

    private static func formatYMD(year: Int, month: Int, day: Int) -> String {
        String(format: "%04d-%02d-%02d", locale: Locale(identifier: "en_US_POSIX"), year, month, day)
    }

    // Howard Hinnant's algorithms (proleptic Gregorian calendar)
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year - (month <= 2 ? 1 : 0))
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let d = Int64(day)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civilFromDays(_ z: Int64) -> (Int, Int, Int) {
        let shifted = z + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let doe = shifted - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        let year = y + (m <= 2 ? 1 : 0)
        return (Int(year), Int(m), Int(d))
    }
}
