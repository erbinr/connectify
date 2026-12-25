import Foundation

/// Dates and times as the app writes them: "ahora", "hace 5 min", "Hoy", "Jueves 10 de diciembre".
public enum TimeText {
    private static let locale = Locale(identifier: "es")

    /// For lists: the time if it is from today, the weekday within a week, the date before that.
    public static func short(_ date: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date else { return "" }
        if calendar.isDate(date, inSameDayAs: now) { return clock(date, calendar: calendar) }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day, days < 7 {
            return format(date, "EEE", calendar).replacingOccurrences(of: ".", with: "")
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return format(date, sameYear ? "d MMM" : "d/M/yy", calendar)
    }

    /// The time inside a bubble.
    public static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        format(date, "HH:mm", calendar)
    }

    /// The day separator of a chat.
    public static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Hoy" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Ayer" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let text = format(date, sameYear ? "EEEE d 'de' MMMM" : "EEEE d 'de' MMMM 'de' y", calendar)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Under a name: "en línea", "últ. vez hace 5 min", "últ. vez ayer a las 18:20".
    public static func lastSeen(online: Bool, at date: Date?, now: Date = Date(), calendar: Calendar = .current) -> String? {
        if online { return "en línea" }
        guard let date else { return nil }
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 { return "últ. vez hace un momento" }
        if elapsed < 3600 { return "últ. vez hace \(Int(elapsed / 60)) min" }
        if calendar.isDate(date, inSameDayAs: now) { return "últ. vez hoy a las \(clock(date, calendar: calendar))" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "últ. vez ayer a las \(clock(date, calendar: calendar))"
        }
        return "últ. vez el \(format(date, "d MMM", calendar))"
    }

    public static func duration(ms: Int) -> String {
        let seconds = max(0, ms / 1000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // Making a DateFormatter is slow and every bubble asks for one: they are kept ready.
    nonisolated(unsafe) private static let formatters = NSCache<NSString, DateFormatter>()

    private static func format(_ date: Date, _ pattern: String, _ calendar: Calendar) -> String {
        let key = "\(pattern)|\(calendar.identifier)|\(calendar.timeZone.identifier)" as NSString
        if let ready = formatters.object(forKey: key) { return ready.string(from: date) }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = pattern
        formatters.setObject(formatter, forKey: key)
        return formatter.string(from: date)
    }
}

/// The rules the server applies, repeated here so that forms can answer while the person types.
public enum Rules {
    public static let minAge = 13
    public static let pinAlphabet = "0123456789AEIOU"
    public static let pinLength = 6

    /// Lowercase letters, digits and underscore, 3 to 20.
    public static func cleanUsername(_ raw: String) -> String {
        let trimmed = raw.lowercased().trimmingCharacters(in: .whitespaces)
        let body = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        return String(body.filter { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }.prefix(20))
    }

    public static func isUsername(_ value: String) -> Bool {
        (3...20).contains(value.count) && value == cleanUsername(value)
    }

    /// What was typed, reduced to the characters a PIN can have.
    public static func cleanPin(_ raw: String) -> String {
        String(raw.uppercased().filter { pinAlphabet.contains($0) }.prefix(pinLength))
    }

    public static func isPin(_ value: String) -> Bool {
        value.count == pinLength && value == cleanPin(value)
    }

    public static func age(birth: Date, now: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> Int {
        calendar.dateComponents([.year], from: birth, to: now).year ?? 0
    }

    /// `yyyy-MM-dd`, as the server wants the birth date.
    public static func dayString(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func date(fromDay text: String, calendar: Calendar = .current) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

/// The shape of a voice note: 50 bars from 0 to 255.
public enum Waveform {
    public static let bars = 50
    public static let minDurationMs = 500
    public static let maxDurationMs = 300_000

    /// Sums up microphone levels (0 to 1) into 50 bars, keeping the peak of each stretch.
    public static func encode(_ levels: [Double]) -> [Int] {
        guard !levels.isEmpty else { return Array(repeating: 0, count: bars) }
        return (0..<bars).map { bar in
            let start = bar * levels.count / bars
            let end = max(start + 1, (bar + 1) * levels.count / bars)
            let peak = levels[min(start, levels.count - 1)..<min(end, levels.count)].max() ?? 0
            return Int((min(max(peak, 0), 1) * 255).rounded())
        }
    }

    /// Heights from 0 to 1 to draw. Without a stored shape, all the same.
    public static func heights(_ stored: [Int]?) -> [Double] {
        guard let stored, stored.count == bars else { return Array(repeating: 0.3, count: bars) }
        return stored.map { min(max(Double($0) / 255, 0), 1) }
    }
}
