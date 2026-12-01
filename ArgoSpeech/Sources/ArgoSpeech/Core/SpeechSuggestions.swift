import Foundation

/// A possible terminology edit for the host to show to the person. Suggestions never edit text.
public struct SpeechTermSuggestion: Sendable, Equatable {
    public let observed: String
    public let canonical: String
    public let termID: String
    public let editDistance: Int
    public let phoneticMatch: Bool
}

public enum SpeechSuggestionFinder {
    /// Finds bounded one-to-four-word candidates. Automatic fuzzy replacement requires
    /// a measured threshold and is intentionally absent from this API.
    public static func suggest(in text: String, profile: SpeechContextProfile,
                               locale: String, limit: Int = 3) -> [SpeechTermSuggestion] {
        guard limit > 0 else { return [] }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        var suggestions: [SpeechTermSuggestion] = []
        for term in profile.activeTerms(locale: locale) {
            let canonicalWords = term.canonical.split(whereSeparator: \.isWhitespace).map(String.init)
            guard (1...4).contains(canonicalWords.count) else { continue }
            for start in words.indices {
                for length in 1...min(4, words.count - start) {
                    let observed = words[start..<(start + length)].joined(separator: " ")
                    let lhs = normalized(observed)
                    let rhs = normalized(term.canonical)
                    guard lhs != rhs, !lhs.isEmpty, !rhs.isEmpty else { continue }
                    let distance = editDistance(lhs, rhs, maximum: 2)
                    let phonetic = canonicalWords.count == 1 && length == 1 && soundex(lhs) == soundex(rhs)
                    guard distance <= 2 || phonetic else { continue }
                    suggestions.append(.init(observed: observed, canonical: term.canonical,
                                             termID: term.id, editDistance: distance,
                                             phoneticMatch: phonetic))
                }
            }
        }
        suggestions.sort {
            if $0.editDistance != $1.editDistance { return $0.editDistance < $1.editDistance }
            if $0.phoneticMatch != $1.phoneticMatch { return $0.phoneticMatch }
            return $0.termID < $1.termID
        }
        var seen = Set<String>()
        return Array(suggestions.filter { seen.insert("\($0.observed)|\($0.termID)").inserted }.prefix(limit))
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber || $0.isWhitespace }
    }

    private static func editDistance(_ lhs: String, _ rhs: String, maximum: Int) -> Int {
        let a = Array(lhs), b = Array(rhs)
        guard abs(a.count - b.count) <= maximum else { return maximum + 1 }
        var previous = Array(0...b.count)
        for (row, character) in a.enumerated() {
            var current = Array(repeating: 0, count: b.count + 1)
            current[0] = row + 1
            for column in b.indices {
                current[column + 1] = min(previous[column + 1] + 1,
                                          current[column] + 1,
                                          previous[column] + (character == b[column] ? 0 : 1))
            }
            if current.min()! > maximum { return maximum + 1 }
            previous = current
        }
        return previous[b.count]
    }

    private static func soundex(_ text: String) -> String {
        let letters = text.uppercased().filter { $0.isASCII && $0.isLetter }
        guard let first = letters.first else { return "" }
        func digit(_ letter: Character) -> Character {
            switch letter {
            case "B", "F", "P", "V": return "1"
            case "C", "G", "J", "K", "Q", "S", "X", "Z": return "2"
            case "D", "T": return "3"
            case "L": return "4"
            case "M", "N": return "5"
            case "R": return "6"
            default: return "0"
            }
        }
        var code = String(first)
        var last = digit(first)
        for letter in letters.dropFirst() {
            let next = digit(letter)
            if next != "0" && next != last { code.append(next) }
            last = next
            if code.count == 4 { break }
        }
        return String((code + "000").prefix(4))
    }
}

/// Counts only short replacement edits explicitly made by a person. No term is activated.
public struct SpeechEditSuggestionCollector: Sendable {
    private var counts: [Key: Int] = [:]
    public let repetitionsRequired: Int

    public init(repetitionsRequired: Int = 3) {
        self.repetitionsRequired = max(2, repetitionsRequired)
    }

    public mutating func observe(raw: String, edited: String) -> SpeechEditSuggestion? {
        let before = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        let after = edited.split(whereSeparator: \.isWhitespace).map(String.init)
        var prefix = 0
        while prefix < min(before.count, after.count), before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(before.count, after.count) - prefix,
              before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
        let removed = before[prefix..<(before.count - suffix)]
        let inserted = after[prefix..<(after.count - suffix)]
        guard (1...4).contains(removed.count), (1...4).contains(inserted.count),
              removed.joined(separator: " ") != inserted.joined(separator: " ") else { return nil }
        let key = Key(raw: removed.joined(separator: " "), replacement: inserted.joined(separator: " "))
        counts[key, default: 0] += 1
        guard counts[key] == repetitionsRequired else { return nil }
        return .init(raw: key.raw, replacement: key.replacement, observations: counts[key]!)
    }

    private struct Key: Hashable, Sendable { let raw: String; let replacement: String }
}

public struct SpeechEditSuggestion: Sendable, Equatable {
    public let raw: String
    public let replacement: String
    public let observations: Int
}
