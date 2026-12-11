import Foundation
import FirebaseFirestore

// Explicit Firestore document ↔ pure-model mapping (spec §3) with field-level
// encryption (spec §4–5). Firebase + crypto stay inside Core/Persistence; the
// domain models remain pure. In-scope text fields are stored as EncryptedField
// envelopes; query keys, flags, and PII stay plaintext.

// MARK: - Helpers

private func timestamp(_ value: Any?) -> Date? {
    (value as? Timestamp)?.dateValue()
}

/// Errors thrown when a document cannot be decrypted (fail closed, never show
/// ciphertext as if it were text).
enum MappingDecryptionError: Error { case missingField(String) }

extension FieldCipher {
    /// Encrypt to the Firestore envelope dict.
    func sealed(_ plaintext: String, _ context: String) throws -> [String: Any] {
        try encrypt(plaintext, context: context).firestoreData
    }
    /// Decrypt a required field from its Firestore value (throws if absent/garbled).
    func opened(_ value: Any?, _ context: String) throws -> String {
        guard let field = EncryptedField(data: value) else {
            throw MappingDecryptionError.missingField(context)
        }
        return try decrypt(field, context: context)
    }
    /// Decrypt an optional field: nil stays nil; present-but-garbled throws.
    func openedIfPresent(_ value: Any?, _ context: String) throws -> String? {
        guard value != nil else { return nil }
        return try opened(value, context)
    }
}

// MARK: - JournalEntry

extension JournalEntry {

    init?(documentId: String, data: [String: Any], cipher: FieldCipher) {
        guard
            let userId = data["userId"] as? String,
            let typeRaw = data["type"] as? String,
            let type = JournalType(rawValue: typeRaw)
        else { return nil }

        let media = (data["media"] as? [[String: Any]] ?? []).compactMap(MediaItem.init(data:))
        let editHistory = (data["editHistory"] as? [[String: Any]] ?? []).compactMap(EditRecord.init(data:))

        do {
            self.init(
                id: documentId,
                userId: userId,
                type: type,
                title: try cipher.opened(data["title"], "journals.title"),
                createdAt: timestamp(data["createdAt"]) ?? Date(),
                updatedAt: timestamp(data["updatedAt"]) ?? Date(),
                content: try cipher.opened(data["content"], "journals.content"),
                contentEditedAt: timestamp(data["contentEditedAt"]),
                editHistory: editHistory,
                media: media,
                transcriptStatus: (data["transcriptStatus"] as? String).flatMap(TranscriptStatus.init(rawValue:)),
                processingStatus: (data["processingStatus"] as? String).flatMap(ProcessingStatus.init(rawValue:)),
                processingError: try cipher.openedIfPresent(data["processingError"], "journals.processingError"),
                summary: try AIGeneration(data: data["summary"] as? [String: Any], cipher: cipher, context: "journals.summary"),
                insights: try AIGeneration(data: data["insights"] as? [String: Any], cipher: cipher, context: "journals.insights"),
                prompts: try AIPrompts(data: data["prompts"] as? [String: Any], cipher: cipher),
                cognitiveMap: CognitiveMapGeneration(
                    data: data["cognitiveMap"] as? [String: Any], cipher: cipher
                ),
                vector: VectorState(data: data["vector"] as? [String: Any]) ?? VectorState(),
                wordCount: data["wordCount"] as? Int ?? 0,
                emotion: EmotionScore(firestore: data["emotion"] as? [String: Any]),
                excludeFromShare: data["excludeFromShare"] as? Bool ?? false,
                promptText: try (data["promptText"] as? String) ?? cipher.openedIfPresent(data["promptText"], "journals.promptText"),
                handwritingTranscription: (data["handwritingTranscription"] as? [String: String]).flatMap {
                    guard let modelId = $0["modelId"], let promptId = $0["promptId"] else { return nil }
                    return HandwritingTranscription(modelId: modelId, promptId: promptId)
                }
            )
        } catch {
            return nil
        }
    }

    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [
            "userId": userId,
            "type": type.rawValue,
            "title": try cipher.sealed(title, "journals.title"),
            "createdAt": Timestamp(date: createdAt),
            "updatedAt": Timestamp(date: updatedAt),
            "content": try cipher.sealed(content, "journals.content"),
            "media": media.map(\.firestoreData),
            "vector": vector.firestoreData,
            "wordCount": wordCount,
        ]
        if let contentEditedAt { data["contentEditedAt"] = Timestamp(date: contentEditedAt) }
        if !editHistory.isEmpty {
            // Metadata only (timestamps + field names), not field-encrypted.
            data["editHistory"] = editHistory.map(\.firestoreData)
        }
        if let transcriptStatus { data["transcriptStatus"] = transcriptStatus.rawValue }
        if let processingStatus { data["processingStatus"] = processingStatus.rawValue }
        if let processingError { data["processingError"] = try cipher.sealed(processingError, "journals.processingError") }
        if let summary { data["summary"] = try summary.firestoreData(cipher: cipher, context: "journals.summary") }
        if let insights { data["insights"] = try insights.firestoreData(cipher: cipher, context: "journals.insights") }
        if let prompts { data["prompts"] = try prompts.firestoreData(cipher: cipher) }
        if let cognitiveMap { data["cognitiveMap"] = try cognitiveMap.firestoreData(cipher: cipher) }
        data["excludeFromShare"] = excludeFromShare
        if let emotion { data["emotion"] = emotion.firestoreData() }
        if let promptText { data["promptText"] = try cipher.sealed(promptText, "journals.promptText") }
        if let handwritingTranscription {
            data["handwritingTranscription"] = ["modelId": handwritingTranscription.modelId,
                                               "promptId": handwritingTranscription.promptId]
        }
        return data
    }
}

extension EditRecord {

    init?(data: [String: Any]) {
        guard let editedAt = timestamp(data["editedAt"]) else { return nil }
        self.init(
            editedAt: editedAt,
            fields: data["fields"] as? [String] ?? []
        )
    }

    var firestoreData: [String: Any] {
        ["editedAt": Timestamp(date: editedAt), "fields": fields]
    }
}

extension MediaItem {

    init?(data: [String: Any]) {
        guard
            let s3Key = data["s3Key"] as? String,
            let kindRaw = data["kind"] as? String,
            let kind = MediaKind(rawValue: kindRaw)
        else { return nil }
        self.init(
            s3Key: s3Key,
            kind: kind,
            durationSec: data["durationSec"] as? Double,
            width: data["width"] as? Int,
            height: data["height"] as? Int,
            thumbnailS3Key: data["thumbnailS3Key"] as? String
        )
    }

    var firestoreData: [String: Any] {
        var data: [String: Any] = ["s3Key": s3Key, "kind": kind.rawValue]
        if let durationSec { data["durationSec"] = durationSec }
        if let width { data["width"] = width }
        if let height { data["height"] = height }
        if let thumbnailS3Key { data["thumbnailS3Key"] = thumbnailS3Key }
        return data
    }
}

extension AIGeneration {

    init?(data: [String: Any]?, cipher: FieldCipher, context: String) throws {
        guard let data else { return nil }
        guard let text = try cipher.openedIfPresent(data["text"], "\(context).text") else { return nil }
        self.init(
            text: text,
            generatedAt: timestamp(data["generatedAt"]) ?? Date(),
            model: data["model"] as? String ?? ""
        )
    }

    func firestoreData(cipher: FieldCipher, context: String) throws -> [String: Any] {
        [
            "text": try cipher.sealed(text, "\(context).text"),
            "generatedAt": Timestamp(date: generatedAt),
            "model": model,
        ]
    }
}

extension AIPrompts {

    init?(data: [String: Any]?, cipher: FieldCipher) throws {
        guard let data, let raw = data["items"] as? [[String: Any]] else { return nil }
        let items = try raw.enumerated().map { index, value in
            try cipher.opened(value, "journals.prompts.items.\(index)")
        }
        self.init(
            items: items,
            generatedAt: timestamp(data["generatedAt"]) ?? Date(),
            model: data["model"] as? String ?? ""
        )
    }

    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        let sealedItems = try items.enumerated().map { index, value in
            try cipher.sealed(value, "journals.prompts.items.\(index)")
        }
        return ["items": sealedItems, "generatedAt": Timestamp(date: generatedAt), "model": model]
    }
}

extension VectorState {

    init?(data: [String: Any]?) {
        guard
            let data,
            let statusRaw = data["status"] as? String,
            let status = Status(rawValue: statusRaw)
        else { return nil }
        self.init(
            status: status,
            chunkCount: data["chunkCount"] as? Int ?? 0,
            indexedAt: timestamp(data["indexedAt"])
        )
    }

    var firestoreData: [String: Any] {
        var data: [String: Any] = ["status": status.rawValue, "chunkCount": chunkCount]
        if let indexedAt { data["indexedAt"] = Timestamp(date: indexedAt) }
        return data
    }
}

// MARK: - UserProfile

extension UserProfile {

    init(documentId: String, data: [String: Any], cipher: FieldCipher) {
        self.init(
            id: documentId,
            displayName: data["displayName"] as? String ?? "",
            email: data["email"] as? String ?? "",
            photoURL: (data["photoURL"] as? String).flatMap(URL.init(string:)),
            biography: (try? cipher.openedIfPresent(data["biography"], "users.biography")) ?? "",
            createdAt: timestamp(data["createdAt"]) ?? Date(),
            timezone: data["timezone"] as? String ?? TimeZone.current.identifier,
            stats: Stats(data: data["stats"] as? [String: Any] ?? [:]),
            storageStats: StorageStats(data: data["storage"] as? [String: Any] ?? [:]),
            totalMinutesInApp: data["totalMinutesInApp"] as? Int ?? 0,
            dailyPrompt: UserProfile.DailyPrompt(data: data["dailyPrompt"] as? [String: Any], cipher: cipher),
            summaryConfig: {
                guard let c = data["summaryConfig"] as? [String: Any],
                      let wordLength = c["wordLength"] as? Int,
                      let systemPrompt = c["systemPrompt"] as? String else { return nil }
                return UserProfile.SummaryConfig(wordLength: wordLength, systemPrompt: systemPrompt)
            }(),
            details: UserProfile.ProfileDetails(data: data["profileDetails"] as? [String: Any] ?? [:], cipher: cipher),
            walletAddress: data["walletAddress"] as? String,
            username: data["username"] as? String,
            usernameChangedAt: timestamp(data["usernameChangedAt"])
        )
    }

    /// Auth-provider identity fields that are absent (or blank) on an existing
    /// `users/{uid}` document. All plaintext, none of these are encrypted.
    struct IdentityBackfill: Equatable {
        var displayName: String?
        var email: String?
        var photoURL: String?

        var isEmpty: Bool { displayName == nil && email == nil && photoURL == nil }

        var firestoreData: [String: Any] {
            var data: [String: Any] = [:]
            if let displayName { data["displayName"] = displayName }
            if let email { data["email"] = email }
            if let photoURL { data["photoURL"] = photoURL }
            return data
        }
    }

    /// Which identity fields the signed-in provider can fill in on an EXISTING
    /// document. Fills only what is missing or blank: a name or photo the user
    /// changed in-app always wins over the provider's copy.
    static func identityBackfill(
        existing: [String: Any],
        displayName: String?,
        email: String?,
        photoURL: URL?
    ) -> IdentityBackfill {
        func filled(_ key: String, with candidate: String?) -> String? {
            let stored = (existing[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard stored?.isEmpty ?? true else { return nil }
            let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let candidate, !candidate.isEmpty else { return nil }
            return candidate
        }
        return IdentityBackfill(
            displayName: filled("displayName", with: displayName),
            email: filled("email", with: email),
            photoURL: filled("photoURL", with: photoURL?.absoluteString)
        )
    }

    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [
            "displayName": displayName,
            "email": email,
            "biography": try cipher.sealed(biography, "users.biography"),
            "createdAt": Timestamp(date: createdAt),
            "timezone": timezone,
            "stats": stats.firestoreData,
            "storage": storageStats.firestoreData,
            "totalMinutesInApp": totalMinutesInApp,
        ]
        if let photoURL { data["photoURL"] = photoURL.absoluteString }
        if let dailyPrompt { data["dailyPrompt"] = try dailyPrompt.firestoreData(cipher: cipher) }
        if let summaryConfig {
            data["summaryConfig"] = [
                "wordLength": summaryConfig.wordLength,
                "systemPrompt": summaryConfig.systemPrompt,
            ]
        }
        let detailsData = try details.firestoreData(cipher: cipher)
        if !detailsData.isEmpty { data["profileDetails"] = detailsData }
        return data
    }
}

extension UserProfile.ProfileDetails {

    /// (Firestore key, keypath) for every encrypted detail field: the single
    /// place the wire format is enumerated, so a field is added in one spot.
    private static let fields: [(String, WritableKeyPath<UserProfile.ProfileDetails, String?>)] = [
        ("goals", \.goals), ("hobbies", \.hobbies), ("age", \.age),
        ("gender", \.gender), ("challenges", \.challenges), ("dailyHabits", \.dailyHabits),
        ("starSign", \.starSign), ("maritalStatus", \.maritalStatus), ("location", \.location),
        ("education", \.education), ("work", \.work), ("favoriteMovies", \.favoriteMovies),
        ("favoriteArtists", \.favoriteArtists), ("favoriteBooks", \.favoriteBooks),
        ("languages", \.languages), ("friendsDescribe", \.friendsDescribe),
    ]

    init(data: [String: Any], cipher: FieldCipher) {
        var details = UserProfile.ProfileDetails()
        for (key, keyPath) in Self.fields {
            details[keyPath: keyPath] =
                try? cipher.openedIfPresent(data[key], "users.profileDetails.\(key)")
        }
        self = details
    }

    /// Wire format per field, written with `setData(merge: true)`:
    /// - `nil` (never set) → omitted, leaving any existing value untouched;
    /// - empty/whitespace (explicitly cleared on the edit screen) →
    ///   `FieldValue.delete()` so the stored value is removed;
    /// - non-empty → AES-256-GCM envelope.
    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [:]
        for (key, keyPath) in Self.fields {
            guard let value = self[keyPath: keyPath] else { continue }
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                data[key] = FieldValue.delete()
            } else {
                data[key] = try cipher.sealed(value, "users.profileDetails.\(key)")
            }
        }
        return data
    }
}

extension UserProfile.Stats {

    init(data: [String: Any]) {
        self.init(
            streakCount: data["streakCount"] as? Int ?? 0,
            maxStreakCount: data["maxStreakCount"] as? Int ?? 0,
            lastEntryDate: timestamp(data["lastEntryDate"]),
            totalWords: data["totalWords"] as? Int ?? 0,
            goalDayDate: timestamp(data["goalDayDate"]),
            goalDayWords: data["goalDayWords"] as? Int ?? 0,
            promptsAnswered: data["promptsAnswered"] as? Int ?? 0
        )
    }

    var firestoreData: [String: Any] {
        var data: [String: Any] = [
            "streakCount": streakCount,
            "maxStreakCount": maxStreakCount,
            "totalWords": totalWords,
            "goalDayWords": goalDayWords,
            "promptsAnswered": promptsAnswered,
        ]
        if let lastEntryDate { data["lastEntryDate"] = Timestamp(date: lastEntryDate) }
        if let goalDayDate { data["goalDayDate"] = Timestamp(date: goalDayDate) }
        return data
    }
}

extension UserProfile.StorageStats {

    init(data: [String: Any]) {
        self.init(
            audioBytes: data["audioBytes"] as? Int ?? 0,
            audioCount: data["audioCount"] as? Int ?? 0,
            imageBytes: data["imageBytes"] as? Int ?? 0,
            imageCount: data["imageCount"] as? Int ?? 0,
            videoBytes: data["videoBytes"] as? Int ?? 0,
            videoCount: data["videoCount"] as? Int ?? 0
        )
    }

    var firestoreData: [String: Any] {
        [
            "audioBytes": audioBytes,
            "audioCount": audioCount,
            "imageBytes": imageBytes,
            "imageCount": imageCount,
            "videoBytes": videoBytes,
            "videoCount": videoCount,
        ]
    }
}

extension UserProfile.DailyPrompt {

    init?(data: [String: Any]?, cipher: FieldCipher) {
        guard let data,
              let text = try? cipher.openedIfPresent(data["text"], "users.dailyPrompt.text")
        else { return nil }
        // Each prompt's question is field-encrypted; the area label is plaintext.
        let prompts: [DailyPromptItem]? = (data["prompts"] as? [[String: Any]])?.compactMap { item in
            guard let area = item["area"] as? String,
                  let text = try? cipher.openedIfPresent(item["text"], "users.dailyPrompt.prompts.text")
            else { return nil }
            return DailyPromptItem(area: area, text: text, storyType: (item["storyType"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
        self.init(
            text: text,
            date: timestamp(data["date"]) ?? Date(),
            sourceEntryIds: data["sourceEntryIds"] as? [String],
            prompts: (prompts?.isEmpty ?? true) ? nil : prompts
        )
    }

    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [
            "text": try cipher.sealed(text, "users.dailyPrompt.text"),
            "date": Timestamp(date: date),
        ]
        if let sourceEntryIds { data["sourceEntryIds"] = sourceEntryIds }
        if let prompts, !prompts.isEmpty {
            data["prompts"] = try prompts.map { item in
                [
                    "area": item.area,
                    "text": try cipher.sealed(item.text, "users.dailyPrompt.prompts.text"),
                    "storyType": item.storyType ?? "",
                ]
            }
        }
        return data
    }
}

// MARK: - Chat

extension Chat {

    init?(documentId: String, data: [String: Any], cipher: FieldCipher) {
        guard
            let userId = data["userId"] as? String,
            let kindRaw = data["kind"] as? String,
            let kind = ChatKind(rawValue: kindRaw)
        else { return nil }
        let title = (try? cipher.openedIfPresent(data["title"], "chats.title")) ?? ""
        self.init(
            id: documentId,
            userId: userId,
            kind: kind,
            title: title,
            createdAt: timestamp(data["createdAt"]) ?? Date(),
            lastMessageAt: timestamp(data["lastMessageAt"]) ?? Date(),
            vapiCallId: data["vapiCallId"] as? String,
            voiceStatus: data["voiceStatus"] as? String,
            endedReason: data["endedReason"] as? String,
            recordingPath: data["recordingPath"] as? String,
            recordingDurationSeconds: (data["recordingDurationSeconds"] as? NSNumber)?.doubleValue,
            pendingRecordingKey: data["pendingRecordingKey"] as? String,
            rawTranscript: (try? cipher.openedIfPresent(data["rawTranscript"], "chats.rawTranscript")) ?? nil,
            journalId: data["journalId"] as? String,
            journalTitle: data["journalTitle"] as? String,
            mirrorId: data["mirrorId"] as? String,
            interviewId: data["interviewId"] as? String,
            interviewSection: data["interviewSection"] as? String,
            interviewItem: data["interviewItem"] as? String,
            interviewSectionDone: data["interviewSectionDone"] as? Bool,
            localModelID: data["localModelID"].map { $0 as? String ?? "" },
            persona: (data["personaId"] as? String).map {
                ChatPersona(personaId: $0, name: data["personaName"] as? String ?? "",
                            avatarURL: data["personaAvatarURL"] as? String, voiceId: data["personaVoiceId"] as? String,
                            shareMemories: data["shareMemories"] as? Bool ?? true,
                            shareJournal: data["shareJournal"] as? Bool ?? true,
                            shareBiography: data["shareBiography"] as? Bool ?? true,
                            sharePersonaMemories: data["sharePersonaMemories"] as? Bool ?? false)
            }
        )
    }

    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [
            "userId": userId,
            "kind": kind.rawValue,
            "title": try cipher.sealed(title, "chats.title"),
            "createdAt": Timestamp(date: createdAt),
            "lastMessageAt": Timestamp(date: lastMessageAt),
        ]
        if let vapiCallId { data["vapiCallId"] = vapiCallId }
        if let journalId { data["journalId"] = journalId }
        if let localModelID { data["localModelID"] = localModelID }
        if localModelID == nil, let journalTitle { data["journalTitle"] = journalTitle }
        if let mirrorId { data["mirrorId"] = mirrorId }
        // Structure only (ids and question keys): nothing the user said.
        if let interviewId { data["interviewId"] = interviewId }
        if let interviewSection { data["interviewSection"] = interviewSection }
        if let interviewItem { data["interviewItem"] = interviewItem }
        if let interviewSectionDone { data["interviewSectionDone"] = interviewSectionDone }
        // Persona conversations only; a normal chat document gains no key.
        if let persona {
            data["personaId"] = persona.personaId
            data["personaName"] = persona.name
            if let avatarURL = persona.avatarURL { data["personaAvatarURL"] = avatarURL }
            if let voiceId = persona.voiceId { data["personaVoiceId"] = voiceId }
            data["shareMemories"] = persona.shareMemories
            data["shareJournal"] = persona.shareJournal
            data["shareBiography"] = persona.shareBiography
            data["sharePersonaMemories"] = persona.sharePersonaMemories ?? false
        }
        return data
    }
}

extension ChatMessage {

    init?(documentId: String, data: [String: Any], cipher: FieldCipher) {
        guard
            let roleRaw = data["role"] as? String,
            let role = MessageRole(rawValue: roleRaw)
        else { return nil }
        do {
            let text = try cipher.opened(data["text"], "messages.text")
            let sources = try (data["sources"] as? [[String: Any]])?
                .enumerated()
                .compactMap { index, value in try MessageSource(data: value, cipher: cipher, index: index) }
            self.init(
                id: documentId,
                role: role,
                text: text,
                createdAt: timestamp(data["createdAt"]) ?? Date(),
                sources: sources,
                voiceSequence: data["voiceSequence"] as? Int,
                modelUsage: Self.openModelUsage(data["modelUsage"], cipher: cipher)
            )
            if let field = EncryptedField(data: data["promptDetails"]),
               let text = try? cipher.decrypt(field, context: "messages.promptDetails") {
                promptDetails = try? JSONDecoder().decode(PromptDetails.self, from: Data(text.utf8))
            }
            promptDetailsExceededStorageLimit = data["promptDetailsExceededStorageLimit"] as? Bool
        } catch {
            return nil
        }
    }

    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [
            "role": role.rawValue,
            "text": try cipher.sealed(text, "messages.text"),
            "createdAt": Timestamp(date: createdAt),
        ]
        if let voiceSequence { data["voiceSequence"] = voiceSequence }
        if let modelUsage {
            let encoded = try JSONEncoder().encode(modelUsage)
            data["modelUsage"] = try cipher.sealed(String(decoding: encoded, as: UTF8.self), "messages.modelUsage")
        }
        if let sources {
            data["sources"] = try sources.enumerated().map { index, source in
                try source.firestoreData(cipher: cipher, index: index)
            }
        }
        if let promptDetails {
            let bytes = try JSONEncoder().encode(promptDetails)
            // Firestore allows 1 MiB per document. Account for the ciphertext's
            // base64 expansion and the existing encrypted reply and citations.
            // Reserve space for document name, field names and envelope metadata.
            var existing = data
            existing.removeValue(forKey: "createdAt")
            let existingBytes = try? JSONSerialization.data(withJSONObject: existing).count
            let ciphertextLength = ((bytes.count + 2) / 3) * 4
            if let existingBytes, existingBytes + ciphertextLength < 1_000_000 {
                data["promptDetails"] = try cipher.sealed(String(decoding: bytes, as: UTF8.self), "messages.promptDetails")
            } else {
                data["promptDetailsExceededStorageLimit"] = true
            }
        } else if promptDetailsExceededStorageLimit == true {
            data["promptDetailsExceededStorageLimit"] = true
        }
        return data
    }
    /// Metadata is additive: a missing, unreadable or malformed optional field
    /// must not hide the user's otherwise valid transcript text.
    private static func openModelUsage(_ value: Any?, cipher: FieldCipher) -> ConversationModelUsage? {
        guard let encrypted = value as? [String: Any],
              let plaintext = try? cipher.opened(encrypted, "messages.modelUsage"),
              plaintext.utf8.count <= 8_192,
              let usage = try? JSONDecoder().decode(ConversationModelUsage.self, from: Data(plaintext.utf8)),
              usage.textToSpeechVoiceIDs.count <= 32,
              [usage.textModelID, usage.speechToTextModelID].compactMap({ $0 }).allSatisfy({ !$0.isEmpty && $0.count <= 256 }),
              usage.textToSpeechVoiceIDs.allSatisfy({ !$0.isEmpty && $0.count <= 256 }) else { return nil }
        return usage
    }
}

extension MessageSource {

    init?(data: [String: Any], cipher: FieldCipher, index: Int) throws {
        guard let journalId = data["journalId"] as? String else { return nil }
        let snippet = try cipher.opened(data["snippet"], "messages.sources.\(index).snippet")
        let title = (try? cipher.openedIfPresent(data["title"], "messages.sources.\(index).title")) ?? ""
        self.init(
            journalId: journalId,
            snippet: snippet,
            title: title,
            type: data["type"] as? String ?? "",
            date: data["date"] as? String ?? "",
            score: (data["score"] as? NSNumber)?.doubleValue ?? (data["score"] as? Double ?? 0)
        )
    }

    func firestoreData(cipher: FieldCipher, index: Int) throws -> [String: Any] {
        [
            "journalId": journalId,
            "snippet": try cipher.sealed(snippet, "messages.sources.\(index).snippet"),
            "title": try cipher.sealed(title, "messages.sources.\(index).title"),
            "type": type,
            "date": date,
            "score": score,
        ]
    }
}

// MARK: - EmotionScore

extension EmotionScore {

    /// Plaintext map (derived numeric, not field-encrypted).
    init?(firestore data: [String: Any]?) {
        guard let data, let source = data["source"] as? String else { return nil }
        let scores = (data["scores"] as? [String: Any] ?? [:]).compactMapValues {
            ($0 as? NSNumber)?.doubleValue
        }
        let top = (data["top"] as? [[String: Any]] ?? []).compactMap { d -> EmotionScore.Pick? in
            guard let n = d["name"] as? String,
                  let s = (d["score"] as? NSNumber)?.doubleValue else { return nil }
            return .init(name: n, score: s)
        }
        self.init(
            source: source,
            scores: scores,
            top: top,
            model: data["model"] as? String ?? "",
            scoredAt: timestamp(data["scoredAt"])
        )
    }

    func firestoreData() -> [String: Any] {
        var data: [String: Any] = [
            "source": source,
            "scores": scores,
            "model": model,
            "top": top.map { ["name": $0.name, "score": $0.score] },
        ]
        if let scoredAt { data["scoredAt"] = Timestamp(date: scoredAt) }
        return data
    }
}

// MARK: - DailyInsightsReport

extension DailyInsightsReport {

    /// Decrypt the four text fields; the rest are plaintext. `id` is the Firestore
    /// document id (`{date}_{millis}`), which uniquely identifies one generation.
    init(firestore data: [String: Any], id: String, cipher: FieldCipher) throws {
        func dec(_ key: String) throws -> String {
            try cipher.opened(data[key], "dailyReports.\(key)")
        }
        self.init(
            id: id,
            date: data["date"] as? String ?? "",
            findings: try dec("findings"),
            gem: try dec("question"),   // legacy field name; AAD stays dailyReports.question
            emotionSummary: try dec("emotionSummary"),
            totalWords: data["totalWords"] as? Int ?? 0,
            wordsToday: data["wordsToday"] as? Int ?? 0,
            streakCount: data["streakCount"] as? Int ?? 0,
            emotions: (data["emotions"] as? [[String: Any]] ?? []).compactMap {
                guard let n = $0["name"] as? String,
                      let s = ($0["score"] as? NSNumber)?.doubleValue else { return nil }
                return .init(name: n, score: s)
            },
            imageUrl: (data["imageUrl"] as? String).flatMap(URL.init),
            imageThumbUrl: (data["imageThumbUrl"] as? String).flatMap(URL.init),
            imageQuery: data["imageQuery"] as? String,
            photographerName: data["photographerName"] as? String,
            photographerUrl: (data["photographerUrl"] as? String).flatMap(URL.init),
            sourceEntryIds: data["sourceEntryIds"] as? [String] ?? [],
            model: data["model"] as? String ?? "",
            generatedAt: timestamp(data["generatedAt"])
        )
    }

    /// Encrypt the text fields (AAD `dailyReports.<key>`) and pass the rest
    /// through as plaintext, producing the Firestore document body written under
    /// `dailyReports/{uid}/days/{id}`. Mirrors `init(firestore:)`. `gem` is sealed
    /// under the legacy key `question` (AAD `dailyReports.question`) so it decodes
    /// with the read path above.
    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        var data: [String: Any] = [
            "date": date,
            "findings": try cipher.sealed(findings, "dailyReports.findings"),
            "question": try cipher.sealed(gem, "dailyReports.question"),
            "emotionSummary": try cipher.sealed(emotionSummary, "dailyReports.emotionSummary"),
            "totalWords": totalWords,
            "wordsToday": wordsToday,
            "streakCount": streakCount,
            "emotions": emotions.map { ["name": $0.name, "score": $0.score] },
            "sourceEntryIds": sourceEntryIds,
            "model": model,
        ]
        if let imageUrl { data["imageUrl"] = imageUrl.absoluteString }
        if let imageThumbUrl { data["imageThumbUrl"] = imageThumbUrl.absoluteString }
        if let imageQuery { data["imageQuery"] = imageQuery }
        if let photographerName { data["photographerName"] = photographerName }
        if let photographerUrl { data["photographerUrl"] = photographerUrl.absoluteString }
        if let generatedAt { data["generatedAt"] = Timestamp(date: generatedAt) }
        return data
    }
}

// MARK: - CognitiveMapGeneration

extension CognitiveMapGeneration {

    /// AAD context for the encrypted map blob. MUST match web/src/lib/crypto/aad.ts
    /// (`journalsCognitiveMapData`) byte for byte, or a map written on one platform
    /// cannot be opened on the other.
    static let context = "journals.cognitiveMap.data"

    /// Opens the encrypted blob. Returns nil (rather than throwing) on any failure,
    /// so a map written by a newer schema, or one that cannot be decrypted, degrades
    /// to "no map yet" and regenerates. The entry itself must never fail to load
    /// because of an optional field.
    init?(data: [String: Any]?, cipher: FieldCipher) {
        guard let data,
              let json = try? cipher.opened(data["data"], Self.context),
              let map = try? JSONDecoder().decode(CognitiveMap.self, from: Data(json.utf8))
        else { return nil }
        self.init(
            map: map,
            generatedAt: timestamp(data["generatedAt"]) ?? Date(),
            model: data["model"] as? String ?? "",
            version: data["version"] as? Int ?? 0
        )
    }

    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        let json = String(decoding: try JSONEncoder().encode(map), as: UTF8.self)
        return [
            "data": try cipher.sealed(json, Self.context),
            "generatedAt": Timestamp(date: generatedAt),
            "model": model,
            "version": version,
        ]
    }
}

// MARK: - UserFact

extension UserFact {

    /// AAD contexts. Must match any future web reader byte for byte (ADR-0002).
    static let categoryContext = "userFacts.category"
    static let subjectContext = "userFacts.subject"
    static let statementContext = "userFacts.statement"
    static let proposalContext = "userFacts.proposal"
    static let metaContext = "userFacts.meta"

    /// Proposal JSON uses epoch milliseconds so a non-Swift reader can parse it.
    private static let proposalEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()

    private static let proposalDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()

    /// Decrypts `category`, `subject` and `statement` (required), plus optional `proposal`
    /// and `meta` (if absent or undecodable, clean v1 defaults are used).
    init(firestore data: [String: Any], id: String, cipher: FieldCipher) throws {
        guard let category = UserFactCategory.decodeMigrating(try cipher.opened(data["category"], Self.categoryContext)) else {
            throw MappingDecryptionError.missingField("userFacts.category")
        }
        guard let status = (data["status"] as? String).flatMap(UserFactStatus.init(rawValue:)) else {
            throw MappingDecryptionError.missingField("userFacts.status")
        }
        let userAuthored = data["userAuthored"] as? Bool ?? false
        let proposal = (try? cipher.openedIfPresent(data["proposal"], Self.proposalContext))
            .flatMap { json in try? Self.proposalDecoder.decode(UserFactProposal.self, from: Data(json.utf8)) }
        let meta = (try? cipher.openedIfPresent(data["meta"], Self.metaContext))
            .flatMap { json in try? JSONDecoder().decode(UserFactMeta.self, from: Data(json.utf8)) }
        self.init(
            id: id,
            category: category,
            subject: try cipher.opened(data["subject"], Self.subjectContext),
            statement: try cipher.opened(data["statement"], Self.statementContext),
            status: status,
            origin: (data["origin"] as? String).flatMap(UserFactOrigin.init(rawValue:)) ?? .extracted,
            userAuthored: userAuthored,
            evidence: data["evidence"] as? [String] ?? [],
            firstObservedAt: timestamp(data["firstObservedAt"]) ?? .distantPast,
            lastConfirmedAt: timestamp(data["lastConfirmedAt"]) ?? .distantPast,
            validFrom: timestamp(data["validFrom"]),
            validTo: timestamp(data["validTo"]),
            supersededBy: data["supersededBy"] as? String,
            proposal: proposal,
            createdAt: timestamp(data["createdAt"]) ?? .distantPast,
            updatedAt: timestamp(data["updatedAt"]) ?? .distantPast,
            model: data["model"] as? String ?? "",
            promptVersion: data["promptVersion"] as? Int ?? 0,
            memoryKind: meta?.memoryKind ?? .semantic,
            importance: meta?.importance ?? (userAuthored ? 8 : 5),
            beatLinks: meta?.beatLinks ?? []
        )
    }

    /// The document body for `userFacts/{uid}/facts/{id}`, written with `setData` (a
    /// full replace, so a cleared proposal or end date really disappears).
    func firestoreData(cipher: FieldCipher) throws -> [String: Any] {
        let meta = UserFactMeta(v: 1, memoryKind: memoryKind, importance: importance, beatLinks: beatLinks)
        let metaJson = String(decoding: try JSONEncoder().encode(meta), as: UTF8.self)
        var data: [String: Any] = [
            "category": try cipher.sealed(category.rawValue, Self.categoryContext),
            "subject": try cipher.sealed(subject, Self.subjectContext),
            "statement": try cipher.sealed(statement, Self.statementContext),
            "meta": try cipher.sealed(metaJson, Self.metaContext),
            "status": status.rawValue,
            "origin": origin.rawValue,
            "userAuthored": userAuthored,
            "evidence": evidence,
            "firstObservedAt": Timestamp(date: firstObservedAt),
            "lastConfirmedAt": Timestamp(date: lastConfirmedAt),
            "createdAt": Timestamp(date: createdAt),
            "updatedAt": Timestamp(date: updatedAt),
            "model": model,
            "promptVersion": promptVersion,
        ]
        if let validFrom { data["validFrom"] = Timestamp(date: validFrom) }
        if let validTo { data["validTo"] = Timestamp(date: validTo) }
        if let supersededBy { data["supersededBy"] = supersededBy }
        if let proposal {
            let json = String(decoding: try Self.proposalEncoder.encode(proposal), as: UTF8.self)
            data["proposal"] = try cipher.sealed(json, Self.proposalContext)
        }
        return data
    }
}

extension UserFactExtractionState {

    /// The fields `UserFactRepository.saveExtractionProgress` writes. Not `learning`.
    static let progressFields = ["processed", "failures", "skipped", "promptVersion"]

    /// Plaintext only. Firestore returns map values as NSNumber.
    init(firestore data: [String: Any]) {
        func int64Map(_ key: String) -> [String: Int64] {
            (data[key] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.int64Value }
        }
        self.init(
            processed: int64Map("processed"),
            failures: (data["failures"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.intValue },
            skipped: int64Map("skipped"),
            learning: data["learning"] as? Bool ?? true,
            promptVersion: data["promptVersion"] as? Int ?? 0
        )
    }

    func firestoreData() -> [String: Any] {
        [
            "processed": processed,
            "failures": failures,
            "skipped": skipped,
            "learning": learning,
            "promptVersion": promptVersion,
        ]
    }
}
