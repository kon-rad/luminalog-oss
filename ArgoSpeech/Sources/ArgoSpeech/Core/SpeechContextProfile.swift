import Foundation

public struct SpeechContextProfile: Codable, Sendable, Equatable {
    public static let currentFormat = "argo-speech-context"
    public static let currentVersion = 1

    public var format: String
    public var version: Int
    public var locales: [String]
    public var terms: [SpeechTerm]
    public var preferences: SpeechPreferences

    public init(locales: [String], terms: [SpeechTerm] = [], preferences: SpeechPreferences = .init()) {
        self.format = Self.currentFormat
        self.version = Self.currentVersion
        self.locales = locales
        self.terms = terms
        self.preferences = preferences
    }

    public func validate() throws {
        guard format == Self.currentFormat, version == Self.currentVersion else {
            throw SpeechProfileError.unsupportedFormat
        }
        guard !locales.isEmpty, locales.allSatisfy({ !$0.isEmpty }) else {
            throw SpeechProfileError.invalidLocale
        }
        var ids = Set<String>()
        for term in terms {
            guard !term.id.isEmpty, !term.canonical.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !term.locale.isEmpty, locales.contains(term.locale), term.boost.isFinite,
                  term.boost >= 0, term.boost <= 1, ids.insert(term.id).inserted else {
                throw SpeechProfileError.invalidTerm
            }
        }
    }

    public static func load(from url: URL) throws -> Self {
        let profile = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try profile.validate()
        return profile
    }

    public func write(to url: URL) throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    public func activeTerms(locale: String, limit: Int = 64) -> [SpeechTerm] {
        guard limit > 0 else { return [] }
        return Array(terms.filter { $0.enabled && $0.confirmed && $0.locale == locale }.prefix(limit))
    }
}

public struct SpeechTerm: Codable, Sendable, Equatable, Identifiable {
    public enum Match: String, Codable, Sendable { case wholePhrase }

    public var id: String
    public var canonical: String
    public var aliases: [String]
    public var locale: String
    public var match: Match
    public var boost: Double
    public var confirmed: Bool
    public var enabled: Bool

    public init(id: String, canonical: String, aliases: [String] = [], locale: String,
                match: Match = .wholePhrase, boost: Double = 1, confirmed: Bool = true,
                enabled: Bool = true) {
        self.id = id
        self.canonical = canonical
        self.aliases = aliases
        self.locale = locale
        self.match = match
        self.boost = boost
        self.confirmed = confirmed
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, canonical, aliases, locale, match, boost, confirmed, enabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        canonical = try values.decode(String.self, forKey: .canonical)
        aliases = try values.decodeIfPresent([String].self, forKey: .aliases) ?? []
        locale = try values.decode(String.self, forKey: .locale)
        match = try values.decodeIfPresent(Match.self, forKey: .match) ?? .wholePhrase
        boost = try values.decodeIfPresent(Double.self, forKey: .boost) ?? 1
        confirmed = try values.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

public struct SpeechPreferences: Codable, Sendable, Equatable {
    public enum CorrectionMode: String, Codable, Sendable { case verbatim, off }
    public var correctionMode: CorrectionMode

    public init(correctionMode: CorrectionMode = .verbatim) {
        self.correctionMode = correctionMode
    }
}

public enum SpeechProfileError: Error, Sendable {
    case unsupportedFormat
    case invalidLocale
    case invalidTerm
}
