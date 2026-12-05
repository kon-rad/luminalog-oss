import Foundation

/// Wall-clock helpers for voice calls.
enum VoiceCallClock {

    /// Device-local wall clock, e.g. `2026-07-13 14:29 PDT`. Sent to the server so
    /// `PROMPTS.voiceChat` can anchor the assistant's "today"/"now" against the
    /// local timestamps carried in each journal block.
    static func localNowStamp(_ date: Date = Date(), timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        return formatter.string(from: date)
    }
}
