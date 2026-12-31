import Foundation
import OSLog
import SwiftUI
import UserNotifications

/// Runs Mirror's daily cycle: generate today's three time-of-day Echoes, store
/// them encrypted, and arm whichever of the day's notification slots are still
/// ahead of now.
///
/// The cycle is idempotent. It runs from two places: the 5 AM `BGAppRefreshTask`
/// and every scene-active transition (the catch-up path, since iOS may run the
/// background task late or not at all). Running it twice in one day performs no
/// second AI call and re-arms the same slot identifiers rather than duplicating
/// notifications.
@MainActor
final class EncouragementCoordinator: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "encouragement")

    private let ai: AIService
    private let repository: EncouragementRepository
    private let scheduler: ReminderScheduling
    private let defaults: UserDefaults
    private let now: () -> Date

    init(
        ai: AIService,
        repository: EncouragementRepository,
        scheduler: ReminderScheduling = ReminderScheduler(),
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init
    ) {
        self.ai = ai
        self.repository = repository
        self.scheduler = scheduler
        self.defaults = defaults
        self.now = now
    }

    var isEnabled: Bool {
        EncouragementPrefs.isEnabled(in: defaults)
    }

    private func usesWidget(_ profile: UserProfile?) -> Bool {
        guard let uid = profile?.id, !uid.isEmpty else { return false }
        return defaults.string(forKey: MirrorWidgetSync.preference) == uid
    }

    private var preferenceRevision = 0

    /// Turn the feature on or off. Enabling requests OS permission and runs the
    /// cycle; disabling persists the flag and cancels every pending slot without
    /// touching stored messages. Returns whether it is enabled afterward.
    @discardableResult
    func setEnabled(_ enabled: Bool, profile: UserProfile?) async -> Bool {
        preferenceRevision += 1
        let revision = preferenceRevision
        guard enabled else {
            defaults.set(false, forKey: EncouragementPrefs.enabledKey)
            await cancelAllSlots()
            return false
        }
        let granted = await scheduler.requestAuthorization()
        guard revision == preferenceRevision else { return isEnabled }
        let active = granted || usesWidget(profile)
        defaults.set(active, forKey: EncouragementPrefs.enabledKey)
        if active { await runCycle(profile: profile) }
        return isEnabled
    }

    // Foreground, background refresh and profile observers can race across
    // the first await. Claim the account/day before any of them read storage.
    private static var activeDays = Set<String>()

    /// The full daily cycle. Safe to call on every foreground.
    func runCycle(profile: UserProfile?) async {
        guard isEnabled else {
            await cancelAllSlots()
            return
        }
        let reference = now()
        let timezone = TimeZone(identifier: profile?.timezone ?? "") ?? .current
        let key = Self.dateKey(reference, timezone: timezone)
        let claim = (profile?.id ?? "") + ":" + key
        guard Self.activeDays.insert(claim).inserted else { return }
        defer { Self.activeDays.remove(claim) }
        let canNotify = await hasNotificationPermission()
        guard isEnabled, canNotify || usesWidget(profile) else { return }

        do {
            let today = try await dailyMessages(dateKey: key, reference: reference, profileId: profile?.id,
                                                timezone: timezone, canNotify: canNotify)
            guard canNotify, isEnabled, !Task.isCancelled, ai.canGenerateMirror(owner: profile?.id) else { return }
            let plan = EncouragementPlanner.plan(
                now: reference, today: today, slots: EncouragementSlot.all, timezone: timezone
            )
            try await arm(plan)
        } catch {
            Self.logger.error("cycle failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Private

    // Only a deliberate Settings action may show the system permission prompt.
    private func hasNotificationPermission() async -> Bool {
        switch await scheduler.authorizationStatus() {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    /// Calls the AI at most once per local day when there is journal context.
    /// A day with no entries can retry after the user writes an entry.
    private func dailyMessages(dateKey: String, reference: Date, profileId: String?, timezone: TimeZone, canNotify: Bool) async throws -> [EncouragementMessage] {
        guard ai.canGenerateMirror(owner: profileId) else { return [] }
        let existing = try await repository.messages(forDateKey: dateKey)
        guard ai.canGenerateMirror(owner: profileId) else { return [] }
        if !existing.isEmpty { return existing }
        let emptyKey = profileId.map { "ll-mirror.emptyBatch.\($0)" }
        if let emptyKey, defaults.string(forKey: emptyKey) == dateKey { return [] }

        // History is encrypted at rest and decrypted only on device. If it is
        // unavailable, generation still proceeds with the week's entries.
        let previous = (try? await repository.recentDelivered(limit: 12, before: reference, after: nil)) ?? []
        guard isEnabled, !Task.isCancelled, ai.canGenerateMirror(owner: profileId) else { return [] }
        // Daily content is automatic work.
        let echoes = try await AIRequestContext.$origin.withValue(.background) {
            try await ai.generateMirrorEchoes(previousMirrors: previous.map(\.text))
        }
        var messages = EncouragementSlot.all.compactMap { slot -> EncouragementMessage? in
            guard let text = echoes.text(for: slot.timeOfDay)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return EncouragementMessage(
                id: EncouragementIds.documentId(dateKey: dateKey, timeOfDay: slot.timeOfDay),
                timeOfDay: slot.timeOfDay,
                text: text,
                createdAt: reference,
                deliveredAt: nil
            )
        }
        guard !messages.isEmpty else {
            // A grounded request with no fresh observation should stay quiet
            // for the day, rather than repeat the AI call on every foreground.
            if !echoes.sources.isEmpty, let emptyKey { defaults.set(dateKey, forKey: emptyKey) }
            return []
        }
        let inputs: MirrorInputs? = echoes.sources.isEmpty ? nil : MirrorInputs(
            dateKey: dateKey,
            sources: echoes.sources,
            system: echoes.prompt?.system,
            user: echoes.prompt?.user,
            model: echoes.prompt?.model,
            attempts: echoes.prompt?.attempts,
            fallbackSlots: (echoes.prompt?.fallbackSlots ?? []).compactMap(TimeOfDay.init(rawValue:)),
            createdAt: reference, carousel: echoes.carousel
        )
        guard isEnabled, !Task.isCancelled else { return [] }
        // Include the scheduled dates in the same encrypted batch.
        if canNotify {
            for slot in EncouragementPlanner.plan(now: reference, today: messages, slots: EncouragementSlot.all, timezone: timezone) {
                if let i = messages.firstIndex(where: { $0.id == slot.message.id }) { messages[i].deliveredAt = slot.fireDate }
            }
        }
        guard ai.canGenerateMirror(owner: profileId) else { return [] }
        try await repository.save(messages, inputs: inputs)
        return messages
    }

    /// Arms each planned slot and cancels any slot the plan did not fill, so a
    /// missed or ungrounded slot never leaves a stale notification pending from
    /// an earlier run. The notification has no title, so the whole collapsed
    /// notification height goes to the body; the message id rides along in
    /// `userInfo` for the tap.
    private func arm(_ plan: [EncouragementAssignment]) async throws {
        let assigned = Dictionary(uniqueKeysWithValues: plan.map { ($0.slotId, $0) })
        for slot in EncouragementSlot.all {
            guard isEnabled else { await cancelAllSlots(); return }
            guard let assignment = assigned[slot.id] else {
                await scheduler.reschedule(identifier: slot.id, title: "", body: "", to: nil)
                continue
            }
            await scheduler.reschedule(
                identifier: slot.id,
                title: "",
                body: assignment.message.text,
                userInfo: [EncouragementPrefs.messageIdUserInfoKey: assignment.message.id],
                to: assignment.fireDate
            )
            guard isEnabled else { await cancelAllSlots(); return }
            if assignment.message.deliveredAt != assignment.fireDate {
                try await repository.markDelivered(id: assignment.message.id, at: assignment.fireDate)
            }
        }
    }

    private func cancelAllSlots() async {
        for slot in EncouragementSlot.all {
            await scheduler.reschedule(identifier: slot.id, title: "", body: "", to: nil)
        }
    }

    /// "yyyy-MM-dd" in the user's timezone, matching the server's date keys.
    static func dateKey(_ date: Date, timezone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timezone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
