import Foundation

public struct SpeechCorrection: Codable, Sendable, Equatable {
    public let rawSpan: String
    public let replacement: String
    public let ruleID: String
    public let reason: String

    public init(rawSpan: String, replacement: String, ruleID: String, reason: String) {
        self.rawSpan = rawSpan
        self.replacement = replacement
        self.ruleID = ruleID
        self.reason = reason
    }
}

public struct SpeechCorrectionResult: Sendable, Equatable {
    public let rawText: String
    public let correctedText: String
    public let corrections: [SpeechCorrection]
}

public enum SpeechCorrector {
    /// Applies only explicit, confirmed aliases. Approximate matches are deliberately left for review.
    public static func correct(_ rawText: String, using profile: SpeechContextProfile?, locale: String) -> SpeechCorrectionResult {
        let normalized = rawText.precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let profile, profile.preferences.correctionMode != .off else {
            return .init(rawText: rawText, correctedText: normalized, corrections: [])
        }

        let aliases = profile.activeTerms(locale: locale).flatMap { term in
            term.aliases.filter { !$0.isEmpty && $0.caseInsensitiveCompare(term.canonical) != .orderedSame }
                .map { (alias: $0, term: term) }
        }
        let ambiguous = Set(Dictionary(grouping: aliases, by: { $0.alias.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: locale)) })
            .filter { Set($0.value.map(\.term.canonical)).count > 1 }.map(\.key))
        let unambiguous = aliases.filter {
            !ambiguous.contains($0.alias.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: locale)))
        }.sorted { left, right in
            if left.alias.count != right.alias.count { return left.alias.count > right.alias.count }
            return left.term.id < right.term.id
        }

        struct Candidate {
            let range: NSRange
            let term: SpeechTerm
        }
        var candidates: [Candidate] = []
        for (alias, term) in unambiguous {
            let escaped = NSRegularExpression.escapedPattern(for: alias)
            guard let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])\(escaped)(?![\\p{L}\\p{N}])", options: [.caseInsensitive]) else { continue }
            candidates += regex.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized))
                .map { Candidate(range: $0.range, term: term) }
        }
        candidates.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.range.length != $1.range.length { return $0.range.length > $1.range.length }
            return $0.term.id < $1.term.id
        }

        var selected: [Candidate] = []
        var end = 0
        for candidate in candidates {
            guard candidate.range.location >= end else { continue }
            selected.append(candidate)
            end = NSMaxRange(candidate.range)
        }

        var text = normalized
        let corrections = selected.compactMap { candidate -> SpeechCorrection? in
            guard let range = Range(candidate.range, in: normalized) else { return nil }
            return .init(rawSpan: String(normalized[range]), replacement: candidate.term.canonical,
                         ruleID: candidate.term.id, reason: "confirmedAlias")
        }
        for candidate in selected.reversed() {
            guard let range = Range(candidate.range, in: text) else { continue }
            text.replaceSubrange(range, with: candidate.term.canonical)
        }
        return .init(rawText: rawText, correctedText: text, corrections: corrections)
    }
}
