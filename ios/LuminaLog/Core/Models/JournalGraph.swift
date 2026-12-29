import Foundation

/// One entry node in the constellation graph. `id` is the journal entry id.
struct GraphNode: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let date: String
    let type: String
    let degree: Int
    var timestamp: TimeInterval? = nil
}

/// An undirected similarity edge between two entries (`value` = cosine score).
struct GraphLink: Codable, Equatable, Sendable {
    let source: String
    let target: String
    let value: Double
    var subject: String? = nil
}

/// The whole-corpus similarity graph returned by `POST /v1/rag/graph`.
struct JournalGraph: Codable, Equatable, Sendable {
    let nodes: [GraphNode]
    let links: [GraphLink]
    var timeline = false
    var incomplete: Bool? = nil
    var localOnly: Bool? = nil
}

import NaturalLanguage

enum JournalSubjects {
    nonisolated static func index(_ entries: [JournalEntry]) async -> [[String]] {
        var result: [[String]] = []
        for entry in entries {
            if Task.isCancelled { break }
            result.append(extract(entry))
        }
        return result
    }

    nonisolated static func extract(_ entry: JournalEntry) -> [String] {
        let tagger = NLTagger(tagSchemes: [.nameTypeOrLexicalClass])
        let text = entry.title + "\n" + entry.content
        tagger.string = text
        var weights: [String: Int] = [:]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word,
                             scheme: .nameTypeOrLexicalClass,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            let named = tag == .personalName || tag == .placeName || tag == .organizationName
            guard named || tag == .noun else { return true }
            let key = text[range].lowercased()
            if named || (key.count >= 4 && !["today", "time", "thing", "things", "journal", "entry", "yesterday", "tomorrow"].contains(key)) {
                weights[key, default: 0] += named ? 10 : 1
            }
            return true
        }
        return weights.keys.sorted {
            (weights[$0, default: 0], $1) > (weights[$1, default: 0], $0)
        }.prefix(6).map { $0 }
    }
}
