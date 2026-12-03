import Foundation
import CryptoKit

/// Cached editions are encrypted with the signed-in journal key and bound to the
/// exact set of source turns. The transcript projection is always available.
@MainActor
final class LifeStoryEdition {
    struct Section: Codable, Equatable {
        let title: String
        let paragraphs: [String]
    }
    struct Result: Codable { let sections: [Section] }
    private struct Turn: Encodable { let role: String; let text: String }
    private struct Source: Encodable {
        let title: String
        let answers: [String]
        let transcript: [Turn]
    }
    private struct Input: Encodable { let sections: [Source] }
    private struct Cached: Codable { let revision: String; let result: Result }

    private let services: AppServices
    private let owner: String
    private let file: URL

    init?(services: AppServices) {
        guard let owner = services.auth.currentUserId, services.api != nil else { return nil }
        self.services = services
        self.owner = owner
        let name = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("life-story-" + name)
    }

    static func revision(_ passages: [LifeStoryPassage]) -> String {
        let fields = passages.flatMap { passage in
            [passage.id, passage.title] + passage.sources.flatMap { [$0.sittingId, $0.messageId, $0.text] }
        }
        let data = (try? JSONEncoder().encode(fields)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func discard() { try? FileManager.default.removeItem(at: file) }

    private struct InterviewStoryCache: Codable {
        let revision: String
        let story: Section
    }
    private struct InterviewSectionTranscript: Encodable {
        let title: String
        let transcript: [Turn]
    }
    private struct CompletedInput: Encodable { let sections: [InterviewSectionTranscript] }

    // Include interviewer turns and turn IDs, so a correction to either speaker
    // invalidates this interview alone. Use stable field order for cache hits.
    static func revision(of interview: LifeInterview, messages: [String: [ChatMessage]]) -> String? {
        var fields = [interview.id]
        for sitting in interview.sittings {
            guard let section = sitting.interviewSection, let turns = messages[sitting.id] else { return nil }
            fields += [section, sitting.id, sitting.interviewSectionDone == true ? "done" : "open"]
            for turn in turns { fields += [turn.id, turn.role.rawValue, turn.text] }
        }
        return SHA256.hash(data: (try? JSONEncoder().encode(fields)) ?? Data())
            .map { String(format: "%02x", $0) }.joined()
    }

    private func storyFile(_ id: String) -> URL {
        let name = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(file.lastPathComponent + "-" + name)
    }

    func discardStory(_ id: String) { try? FileManager.default.removeItem(at: storyFile(id)) }

    func savedStory(_ id: String, revision: String) -> Section? {
        guard services.auth.currentUserId == owner, let key = services.keys.currentDataKey,
              let bytes = try? Data(contentsOf: storyFile(id)),
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(id.utf8)),
              let record = try? JSONDecoder().decode(InterviewStoryCache.self, from: plain),
              record.revision == revision else { return nil }
        return record.story
    }

    func completedStory(_ interview: LifeInterview, messages: [String: [ChatMessage]]) async throws -> Section {
        guard services.auth.currentUserId == owner, let key = services.keys.currentDataKey,
              services.consentStore.hasConsentedAI, let api = services.api else {
            throw URLError(.userAuthenticationRequired)
        }
        let snapshot = try await services.chats.fetchAllChatsWithSource()
        let current = LifeInterviewGrouping.interviews(from: snapshot.chats.filter { $0.userId == owner })
            .first { $0.id == interview.id }
        guard snapshot.isFromServer, let current,
              let revision = Self.revision(of: interview, messages: messages),
              Self.revision(of: current, messages: messages) == revision else {
            throw ConversationHistoryError.incomplete
        }
        var sections: [InterviewSectionTranscript] = []
        for sitting in current.sittings {
            try Task.checkCancellation()
            let turns = try await services.chats.conversationHistory(chatId: sitting.id, interviewId: nil)
            guard let observed = messages[sitting.id], turns.count == observed.count,
                  zip(turns, observed).allSatisfy({ $0.id == $1.id && $0.role == $1.role && $0.text == $1.text }) else {
                throw ConversationHistoryError.incomplete
            }
            sections.append(InterviewSectionTranscript(title: sitting.title,
                                                       transcript: turns.map { Turn(role: $0.role.rawValue, text: $0.text) }))
        }
        try Task.checkCancellation()
        guard owner == services.auth.currentUserId else { throw URLError(.userAuthenticationRequired) }
        let story: Section = try await api.post(path: "/v1/ai/life-story-edition/completed-interview",
                                                body: CompletedInput(sections: sections))
        try Task.checkCancellation()
        guard owner == services.auth.currentUserId, (2...3).contains(story.paragraphs.count),
              !story.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              story.paragraphs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw URLError(.badServerResponse)
        }
        let data = try JSONEncoder().encode(InterviewStoryCache(revision: revision, story: story))
        guard let encrypted = try AES.GCM.seal(data, using: key, authenticating: Data(interview.id.utf8)).combined else {
            throw URLError(.cannotCreateFile)
        }
        var destination = storyFile(interview.id)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encrypted.write(to: destination, options: [.atomic, .completeFileProtection])
        var protection = URLResourceValues()
        protection.isExcludedFromBackup = true
        try destination.setResourceValues(protection)
        return story
    }

    private func verifiedInput(for sources: [LifeStoryPassage]) async throws -> Input {
        let snapshot = try await services.chats.fetchAllChatsWithSource()
        guard snapshot.isFromServer else { throw ConversationHistoryError.incomplete }
        let interviews = LifeInterviewGrouping.interviews(from: snapshot.chats.filter { $0.userId == owner })
        var sections: [Source] = []
        for source in sources {
            try Task.checkCancellation()
            guard let interview = interviews.first(where: { $0.id == source.interviewId }) else {
                throw ConversationHistoryError.incomplete
            }
            var messages: [String: [ChatMessage]] = [:]
            var transcript: [Turn] = []
            for sitting in interview.sittings(for: source.sectionKey) {
                let turns = try await services.chats.conversationHistory(chatId: sitting.id, interviewId: nil)
                messages[sitting.id] = turns
                transcript += turns.map { Turn(role: $0.role.rawValue, text: $0.text) }
            }
            let verified = LifeStoryPassage.make(interview: interview, sectionKey: source.sectionKey,
                                                 title: source.title, messagesBySitting: messages)
            guard verified?.sources == source.sources else { throw ConversationHistoryError.incomplete }
            sections.append(Source(title: source.title, answers: source.paragraphs, transcript: transcript))
        }
        try Task.checkCancellation()
        guard owner == services.auth.currentUserId else { throw ConversationHistoryError.incomplete }
        return Input(sections: sections)
    }

    func edit(_ sources: [LifeStoryPassage], revision: String) async throws -> [LifeStoryPassage] {
        guard services.auth.currentUserId == owner, let key = services.keys.currentDataKey,
              let api = services.api else { throw URLError(.userAuthenticationRequired) }
        var result: Result?
        if let data = try? Data(contentsOf: file),
           let box = try? AES.GCM.SealedBox(combined: data),
           let plain = try? AES.GCM.open(box, using: key),
           let cached = try? JSONDecoder().decode(Cached.self, from: plain),
           cached.revision == revision { result = cached.result }
        if result == nil {
            guard services.consentStore.hasConsentedAI else { throw URLError(.userAuthenticationRequired) }
            let input = try await verifiedInput(for: sources)
            let response: Result = try await api.post(path: "/v1/ai/life-story-edition", body: input)
            try Task.checkCancellation()
            guard owner == services.auth.currentUserId, response.sections.count == sources.count
            else { throw URLError(.badServerResponse) }
            let data = try JSONEncoder().encode(Cached(revision: revision, result: response))
            if let encrypted = try AES.GCM.seal(data, using: key).combined {
                try? encrypted.write(to: file, options: [.atomic, .completeFileProtection])
            }
            result = response
        }
        guard let result, result.sections.count == sources.count else { throw URLError(.cannotDecodeContentData) }
        return zip(sources, result.sections).map { source, section in
            var passage = source
            passage.title = section.title
            passage.editedParagraphs = section.paragraphs
            return passage
        }
    }
}
