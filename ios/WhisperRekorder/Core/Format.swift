import Foundation

// Formatting helpers. Colours are Apple system colours only (no custom palette).

nonisolated enum Format {
    /// 65 → "01:05", 3725 → "1:02:05".
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    /// 27 → "0:27", 3725 → "1:02:05" (durations in lists, Voice Memos style).
    static func short(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// 65 → "1 Min.", 3725 → "1 Std. 2 Min.", 30 → "30 Sek."
    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s) Sek." }
        let h = s / 3600, m = (s % 3600) / 60
        return h > 0 ? "\(h) Std. \(m) Min." : "\(m) Min."
    }

    static let createdFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    static func parseCreated(_ s: String) -> Date? { createdFormatter.date(from: String(s.prefix(19))) }
    static func isoNow(_ date: Date = .now) -> String { createdFormatter.string(from: date) }

    static func time(_ date: Date) -> String { date.formatted(.dateTime.hour().minute()) }

    static func dayAndTime(_ date: Date) -> String {
        date.formatted(.dateTime.locale(Locale(identifier: "de_DE")).weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }

    /// Library section header: Heute, Gestern, weekday (this week), "Monat Jahr".
    static func group(_ date: Date, now: Date = .now) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Heute" }
        if cal.isDateInYesterday(date) { return "Gestern" }
        let de = Locale(identifier: "de_DE")
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day, days < 7, days > 0 {
            return date.formatted(.dateTime.locale(de).weekday(.wide))
        }
        return date.formatted(.dateTime.locale(de).month(.wide).year())
    }
}
