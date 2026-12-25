import Foundation

/// How the API writes JSON: camelCase keys and ISO 8601 dates.
public enum JSONCoding: Sendable {
    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = Timestamp.parse(raw) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(raw)")
        }
        return decoder
    }()

    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Timestamp.format(date))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

/// Dates as Postgres and JavaScript write them: `2026-12-25T19:30:00.123456+00:00`, `2026-12-25T19:30:00Z`
/// and the like. Parsed by hand so that it reads the same on every system and keeps the microseconds,
/// which the order of two messages can depend on.
public enum Timestamp: Sendable {
    public static func parse(_ raw: String) -> Date? {
        let text = Array(raw.utf8)
        var index = 0

        func digits(_ count: Int) -> Int? {
            guard index + count <= text.count else { return nil }
            var value = 0
            for offset in 0..<count {
                let byte = text[index + offset]
                guard byte >= 48, byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            index += count
            return value
        }
        func skip(_ character: Character) -> Bool {
            guard index < text.count, text[index] == character.asciiValue else { return false }
            index += 1
            return true
        }

        guard let year = digits(4), skip("-"), let month = digits(2), skip("-"), let day = digits(2) else { return nil }
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        var seconds = Double(daysFromCivil(year: year, month: month, day: day)) * 86_400
        if index == text.count { return Date(timeIntervalSince1970: seconds) }

        guard skip("T") || skip("t") || skip(" ") else { return nil }
        guard let hour = digits(2), skip(":"), let minute = digits(2) else { return nil }
        var second = 0
        var fraction = 0.0
        if skip(":") {
            guard let value = digits(2) else { return nil }
            second = value
            if skip(".") || skip(",") {
                var scale = 0.1
                var any = false
                while index < text.count, text[index] >= 48, text[index] <= 57 {
                    fraction += Double(text[index] - 48) * scale
                    scale /= 10
                    index += 1
                    any = true
                }
                guard any else { return nil }
            }
        }
        guard hour < 24, minute < 60, second < 61 else { return nil }
        seconds += Double(hour * 3600 + minute * 60 + second) + fraction

        if index == text.count || skip("Z") || skip("z") {
            return index == text.count ? Date(timeIntervalSince1970: seconds) : nil
        }
        let sign: Double
        if skip("+") { sign = 1 } else if skip("-") { sign = -1 } else { return nil }
        guard let offsetHours = digits(2) else { return nil }
        var offsetMinutes = 0
        if index < text.count {
            _ = skip(":")
            guard let value = digits(2) else { return nil }
            offsetMinutes = value
        }
        guard index == text.count else { return nil }
        seconds -= sign * Double(offsetHours * 3600 + offsetMinutes * 60)
        return Date(timeIntervalSince1970: seconds)
    }

    /// `2026-12-25T19:30:00.123Z`
    public static func format(_ date: Date) -> String {
        let total = (date.timeIntervalSince1970 * 1000).rounded()
        let millis = Int(total.truncatingRemainder(dividingBy: 1000) + 1000) % 1000
        let wholeSeconds = Int(((total - Double(millis)) / 1000).rounded())
        let days = Int((Double(wholeSeconds) / 86_400).rounded(.down))
        let rest = wholeSeconds - days * 86_400
        let (year, month, day) = civilFromDays(days)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            year, month, day, rest / 3600, (rest % 3600) / 60, rest % 60, millis
        )
    }

    // Days since 1970-01-01 in the proleptic Gregorian calendar (Howard Hinnant's algorithms).
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func civilFromDays(_ days: Int) -> (year: Int, month: Int, day: Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }
}
