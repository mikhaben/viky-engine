import Foundation

public enum MeetingHallucinationFilter {
    /// Below this mean-abs amplitude a known filler phrase is a decode over silence rather than
    /// speech. Parrot gates its own phrase list at exactly this value and measured a real session
    /// at 49% input volume speaking at 0.0014 mean-abs, well under it
    /// (`Parrot/Parrot/Services/TranscriptionEngine.swift:1012-1022` and `:362-380`).
    public static let energyFloor: Float = 0.006

    /// Whole-string silence hallucinations from Parrot, plus the matching Russian and Ukrainian
    /// forms. They are checked only below `energyFloor`.
    private static let phrases: Set<String> = [
        "you",
        "okay",
        "thank you for watching",
        "thanks for watching",
        "subscribe",
        "ты",
        "вы",
        "окей",
        "хорошо",
        "спасибо за просмотр",
        "подпишись",
        "подпишитесь",
        "подписывайтесь",
        "ти",
        "ви",
        "гаразд",
        "добре",
        "дякую за перегляд",
        "підпишись",
        "підпишіться",
        "підписуйтесь",
    ]

    public static func keeps(text: String, meanAbs: Float) -> Bool {
        guard meanAbs < energyFloor else { return true }
        return !phrases.contains(normalize(text))
    }

    private static func normalize(_ text: String) -> String {
        var normalized = text.lowercased()
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized = normalized.trimmingCharacters(in: .punctuationCharacters)
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
