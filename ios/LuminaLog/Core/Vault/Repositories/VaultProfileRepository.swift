import Foundation

/// Writes the identity fields of `users/{uid}` (name, email, photo) and nothing
/// else. On a vault account the personal text must not be written back there.
@MainActor
protocol ProfileIdentityWriting: AnyObject {
    func updateIdentity(_ profile: UserProfile) async throws
}

/// `ProfileRepository` on a vault account.
///
/// `users/{uid}` stays where it is on both backends: identity, entitlement,
/// consent and counters are read from and written to `base`. What the vault
/// holds is the personal text: the biography and the profile details (record
/// `profile`), and the timezone, summary settings and daily prompt (record
/// `preferences`). Reading lays those over the profile `base` provides, as the
/// web client does; writing sends each part to its own store. Both records are
/// read by ID in one catalog lookup.
@MainActor
final class VaultProfileRepository: ProfileRepository {

    typealias Base = ProfileRepository & ProfileIdentityWriting

    private static let detailPrefix = "profileDetails."
    private static let promptText = "dailyPrompt.text"
    private static let promptList = "dailyPrompt.prompts"

    let session: VaultSession
    private let base: Base

    init(session: VaultSession, base: Base) {
        self.session = session
        self.base = base
    }

    // MARK: - Personal fields

    /// The personal fields the vault holds. A nil member means the vault does not hold it.
    struct Personal: Equatable {
        var biography: String?
        var details: UserProfile.ProfileDetails?
        var timezone: String?
        var summaryConfig: UserProfile.SummaryConfig?
        var dailyPrompt: UserProfile.DailyPrompt?

        func applied(to profile: UserProfile) -> UserProfile {
            var merged = profile
            if let biography { merged.biography = biography }
            if let details { merged.details = details }
            if let timezone { merged.timezone = timezone }
            if let summaryConfig { merged.summaryConfig = summaryConfig }
            if let dailyPrompt { merged.dailyPrompt = dailyPrompt }
            return merged
        }
    }

    private struct Stored {
        var profile: VaultJSONObject?
        var preferences: VaultJSONObject?
    }

    private func stored() async throws -> Stored {
        let records = try await session.records(ids: [VaultRecordIds.profile, VaultRecordIds.preferences])
        func typed(_ id: String) -> VaultJSONObject? {
            records[id].flatMap { $0["t"]?.stringValue == id ? $0 : nil }
        }
        return Stored(profile: typed(VaultRecordIds.profile), preferences: typed(VaultRecordIds.preferences))
    }

    /// The daily prompt in the shape `users/{uid}.dailyPrompt` has, rebuilt from the three places the record keeps it.
    private static func promptDocument(_ preferences: VaultJSONObject) -> [String: Any]? {
        let meta = preferences["meta"]?["dailyPrompt"]?.objectValue
        let text = VaultSealedField(json: preferences["fields"]?[promptText])
        guard meta != nil || text != nil else { return nil }
        var data: [String: Any] = [:]
        for pair in meta?.pairs ?? [] where pair.key != "prompts" && !pair.value.isNull {
            if pair.key == "dateMs", let ms = pair.value.safeInt {
                data["date"] = VaultDocumentMapping.timestamp(ms: ms)
            } else {
                data[pair.key] = VaultDocumentMapping.foundation(pair.value)
            }
        }
        if let text { data["text"] = text.envelope.firestoreData }
        let sealed = (preferences["lists"]?[promptList]?.arrayValue ?? []).map { VaultSealedField(json: $0) }
        let plain = meta?["prompts"]?.arrayValue ?? []
        if !sealed.isEmpty {
            data["prompts"] = sealed.enumerated().map { index, field -> [String: Any] in
                var item = (index < plain.count ? VaultDocumentMapping.foundation(plain[index]) as? [String: Any] : nil) ?? [:]
                if let field { item["text"] = field.envelope.firestoreData }
                return item
            }
        }
        return data
    }

    private func personal(_ stored: Stored) throws -> Personal {
        let cipher = try session.key().fieldCipher
        var out = Personal()
        if let fields = stored.profile?["fields"]?.objectValue {
            if let biography = VaultSealedField(json: fields["biography"]) {
                out.biography = (try? cipher.decrypt(biography.envelope, context: "users.biography")) ?? ""
            }
            var details: [String: Any] = [:]
            for pair in fields.pairs where pair.key.hasPrefix(Self.detailPrefix) {
                if let field = VaultSealedField(json: pair.value) {
                    details[String(pair.key.dropFirst(Self.detailPrefix.count))] = field.envelope.firestoreData
                }
            }
            if !details.isEmpty { out.details = UserProfile.ProfileDetails(data: details, cipher: cipher) }
        }
        if let preferences = stored.preferences {
            let meta = preferences["meta"]?.objectValue
            if let timezone = meta?["timezone"]?.stringValue, !timezone.isEmpty { out.timezone = timezone }
            if let config = meta?["summaryConfig"], let wordLength = config["wordLength"]?.safeInt,
               let systemPrompt = config["systemPrompt"]?.stringValue {
                out.summaryConfig = UserProfile.SummaryConfig(wordLength: wordLength, systemPrompt: systemPrompt)
            }
            out.dailyPrompt = UserProfile.DailyPrompt(data: Self.promptDocument(preferences), cipher: cipher)
        }
        return out
    }

    private func loadPersonal() async throws -> Personal {
        try personal(try await stored())
    }

    // MARK: - Reading

    @MainActor
    private final class Merge {
        /// Outer nil: `base` has not answered yet. Inner nil: there is no profile.
        var base: UserProfile??
        var personal: Personal?
    }

    func profile() -> AsyncStream<UserProfile?> {
        AsyncStream { continuation in
            let state = Merge()
            let emit: @MainActor () -> Void = {
                guard let base = state.base else { return }
                guard let base else {
                    continuation.yield(nil)
                    return
                }
                // The personal text must come from the vault. Until it has been
                // read, the profile is withheld instead of showing a frozen copy.
                guard let personal = state.personal else { return }
                continuation.yield(personal.applied(to: base))
            }
            let identity = Task { @MainActor [base] in
                for await profile in base.profile() {
                    state.base = .some(profile)
                    emit()
                }
            }
            let ids = [VaultRecordIds.profile, VaultRecordIds.preferences]
            let personal = Task { @MainActor [weak self] in
                guard let self else { return }
                let stream = self.session.live(isRelevant: { $0.contains(where: ids.contains) }) { [weak self] () -> Personal? in
                    try await self?.loadPersonal()
                }
                for await value in stream {
                    guard let value else { continue }
                    state.personal = value
                    emit()
                }
            }
            continuation.onTermination = { _ in
                identity.cancel()
                personal.cancel()
            }
        }
    }

    /// The merged profile as it is now, or nil when `users/{uid}` does not exist.
    private func current() async throws -> UserProfile? {
        var identity: UserProfile?
        for await profile in base.profile() {
            identity = profile
            break
        }
        guard let identity else { return nil }
        return try await loadPersonal().applied(to: identity)
    }

    // MARK: - Writing

    func update(_ profile: UserProfile) async throws {
        let key = try session.key()
        let cipher = key.fieldCipher
        let stored = try await stored()
        let now = try personal(stored)
        var mutations: [VaultMutation] = []

        // Record `profile`: biography and details.
        var fields: [(name: String, value: VaultSealedField?)] = []
        if (now.biography ?? "") != profile.biography || (stored.profile == nil && !profile.biography.isEmpty) {
            fields.append(("biography", try key.seal(profile.biography, aad: "users.biography")))
        }
        let held = stored.profile?["fields"]?.objectValue
        let details = try profile.details.firestoreData(cipher: cipher)
        for name in details.keys.sorted() {
            let fieldName = Self.detailPrefix + name
            let aad = "users.profileDetails.\(name)"
            let before = VaultSealedField(json: held?[fieldName])
            guard let envelope = EncryptedField(data: details[name]) else {
                // Cleared on the edit screen: the stored value is removed.
                if before != nil { fields.append((fieldName, nil)) }
                continue
            }
            let was = before.flatMap { try? cipher.decrypt($0.envelope, context: aad) }
            if was != (try cipher.decrypt(envelope, context: aad)) {
                fields.append((fieldName, VaultSealedField(aad: aad, envelope: envelope)))
            }
        }
        if !fields.isEmpty {
            mutations.append(try upsert(
                stored.profile, id: VaultRecordIds.profile, createdAt: profile.createdAt,
                change: { $0.fields = fields }))
        }

        // Record `preferences`: timezone, summary settings, daily prompt.
        var preferences = VaultRecordPatch()
        if now.timezone != profile.timezone { preferences.meta["timezone"] = .string(profile.timezone) }
        if let config = profile.summaryConfig, now.summaryConfig != config {
            preferences.meta["summaryConfig"] = [
                "systemPrompt": .string(config.systemPrompt), "wordLength": .int(config.wordLength),
            ]
        }
        if let prompt = profile.dailyPrompt, now.dailyPrompt != prompt {
            var data = try prompt.firestoreData(cipher: cipher)
            if let text = EncryptedField(data: data.removeValue(forKey: "text")) {
                preferences.fields.append((Self.promptText, VaultSealedField(aad: "users.dailyPrompt.text", envelope: text)))
            }
            var sealed: [VaultSealedField] = []
            var plain: [VaultJSON] = []
            for var item in data.removeValue(forKey: "prompts") as? [[String: Any]] ?? [] {
                guard let text = EncryptedField(data: item.removeValue(forKey: "text")) else {
                    throw VaultError.format("A daily prompt has no sealed text")
                }
                sealed.append(VaultSealedField(aad: "users.dailyPrompt.prompts.text", envelope: text))
                plain.append(try VaultDocumentMapping.plainJSON(item))
            }
            preferences.lists = [(Self.promptList, sealed)]
            var meta = try VaultDocumentMapping.plainJSON(data).objectValue ?? VaultJSONObject()
            meta["prompts"] = .array(plain)
            preferences.meta["dailyPrompt"] = .object(meta)
        }
        if preferences != VaultRecordPatch() {
            mutations.append(try upsert(
                stored.preferences, id: VaultRecordIds.preferences, createdAt: profile.createdAt,
                change: { patch in
                    patch.fields = preferences.fields
                    patch.lists = preferences.lists
                    patch.meta = preferences.meta
                }))
        }

        if !mutations.isEmpty { try await session.stage(mutations) }
        try await base.updateIdentity(profile)
    }

    /// A patch of the record when it exists, the whole record when it does not.
    private func upsert(_ existing: VaultJSONObject?, id: String, createdAt: Date,
                        change: (inout VaultRecordPatch) -> Void) throws -> VaultMutation {
        var patch = VaultRecordPatch()
        change(&patch)
        patch.set["updatedAtMs"] = .int(session.now())
        if let existing {
            return .upsert(VaultUpsert(
                id: id, itemType: id, baseRev: existing["rev"]?.safeInt, result: patch.applied(to: existing), patch: patch,
                onDivergence: .overwrite))
        }
        let created = VaultRecordMapping.ms(createdAt)
        let empty = VaultRecordDraft.generic(type: id, id: id, createdAtMs: created, updatedAtMs: created, fields: [])
        return .upsert(VaultUpsert(
            id: id, itemType: id, baseRev: nil, result: patch.applied(to: empty.json), patch: patch,
            onDivergence: .overwrite))
    }

    func mergeOnboardingDraft(_ draft: [String: String], overwriteExisting: Bool) async throws {
        guard let profile = try await current(),
              let updated = applyingOnboardingDraft(draft, to: profile, overwriteExisting: overwriteExisting) else { return }
        try await update(updated)
    }

    // MARK: - Identity, consent and counters: `users/{uid}` on both backends

    func ensureUserDocument(displayName: String?, email: String?, photoURL: URL?) async throws -> Bool {
        try await base.ensureUserDocument(displayName: displayName, email: email, photoURL: photoURL)
    }

    func addTotalWords(delta: Int) async throws { try await base.addTotalWords(delta: delta) }

    func reconcileDailyGoal(todayTotal: Int, now: Date) async throws {
        try await base.reconcileDailyGoal(todayTotal: todayTotal, now: now)
    }

    func recordMediaUploaded(kind: MediaKind, bytes: Int) async throws {
        try await base.recordMediaUploaded(kind: kind, bytes: bytes)
    }

    func recordTimeSpent(minutes: Int) async throws { try await base.recordTimeSpent(minutes: minutes) }

    func recordPromptAnswered() async throws { try await base.recordPromptAnswered() }

    func recordSoulConsent(_ granted: Bool) async throws { try await base.recordSoulConsent(granted) }
}
