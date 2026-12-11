import Foundation

/// Developer-only flags for bypassing paywalls, credits, and onboarding during
/// local development. Values are persisted in UserDefaults so they survive
/// restarts and can be toggled without rebuilding.
///
/// Debug builds default to the real paywall and credit gates. A developer can
/// opt in to bypassing them locally; Release builds always ignore that flag.
enum DevFlags {

    static let devModeKey = "ll-dev-mode"
    static let forceOnboardingKey = "ll-force-onboarding"
    static let aiModel1Key = "ll-ai-model1"
    static let zkMigrationKey = "ll-zk-migration"
    static let userFactsKey = "ll-user-facts"
    static let lifeInterviewKey = "ll-life-interview"
    static let graphConversationContextKey = "ll-graph-conversation-context"

    /// Model selection is available only when developer mode is enabled.
    static var aiSettings: Bool { devMode }

    /// Selects the zero-knowledge AI path. When ON the client decrypts context
    /// locally and sends it as PLAINTEXT to the AI endpoints, and — because the
    /// server no longer persists chat messages — persists + re-encrypts chat
    /// messages CLIENT-SIDE via the existing encrypting repository.
    ///
    /// Registered ON for EVERY build (see LuminaLogApp.init). Post-cutover this is
    /// the ONLY path: the legacy server-decrypt architecture (MASTER_KEY, server
    /// DEK, the non-ZK route bodies) was deleted server-side (ADR-0073), so turning
    /// this OFF would break AI features. It is no longer a dev toggle — kept as a
    /// flag only until the client-side legacy-path cleanup lands.
    static var aiModel1: Bool {
        get { UserDefaults.standard.bool(forKey: aiModel1Key) }
        set { UserDefaults.standard.set(newValue, forKey: aiModel1Key) }
    }

    /// Gates the one-time in-app zero-knowledge migration prompt (phase 1d).
    /// OFF by default → the prompt never appears and no key handoff runs. Flip ON
    /// per build to migrate the founder accounts; the whole path is deleted after
    /// the one-time cutover.
    static var zkMigration: Bool {
        get { UserDefaults.standard.bool(forKey: zkMigrationKey) }
        set { UserDefaults.standard.set(newValue, forKey: zkMigrationKey) }
    }

    /// When true the paywall, credit balance check, and credit deduction are
    /// skipped in Debug. Release builds always enforce the real gates, even if
    /// a prior Debug install persisted this key on the same device.
    static var devMode: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: devModeKey)
        #else
        false
        #endif
    }

    /// When true onboarding is always shown on sign-out; when false it is
    /// never shown. Overrides the normal `ll-onboarding-completed` flag.
    static var forceOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: forceOnboardingKey) }
        set { UserDefaults.standard.set(newValue, forKey: forceOnboardingKey) }
    }

    /// Shows the Life Story Interview (the Menu row and its screens). Registered ON
    /// in DEBUG builds only (see LuminaLogApp.init) until it has been run on a
    /// device; release builds never show it unless the key is set.
    static var lifeInterview: Bool {
        get { UserDefaults.standard.bool(forKey: lifeInterviewKey) }
        set { UserDefaults.standard.set(newValue, forKey: lifeInterviewKey) }
    }

    /// Candidate extraction applies only to journals created after this rollout.
    static let graphCandidateReleaseReady = true
    static let graphCandidateStartDate = Date(timeIntervalSince1970: 1796828286)
    static let graphCandidateExtractionKey = "ll-graph-candidate-extraction-opt-in"
    static var graphCandidateExtraction: Bool {
        get {
            guard graphCandidateReleaseReady else { return false }
            return UserDefaults.standard.object(forKey: graphCandidateExtractionKey) == nil
                ? true
                : UserDefaults.standard.bool(forKey: graphCandidateExtractionKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: graphCandidateExtractionKey) }
    }

    /// Reader rollback switch for local knowledge-graph context in Chat & Voice.
    /// Defaults to `true` when unset; flip to `false` in UserDefaults to
    /// immediately roll back Chat & Voice to legacy `UserFactsMemory`.
    static var graphConversationContext: Bool {
        get {
            UserDefaults.standard.object(forKey: graphConversationContextKey) == nil
                ? true
                : UserDefaults.standard.bool(forKey: graphConversationContextKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: graphConversationContextKey) }
    }

    /// Gates "Memory": the extraction reconciler, the Settings row, and the
    /// facts block in voice memory. Registered ON for every build (see
    /// LuminaLogApp.init); set false in UserDefaults to turn it off on one device.
    static var userFacts: Bool {
        get { UserDefaults.standard.bool(forKey: userFactsKey) }
        set { UserDefaults.standard.set(newValue, forKey: userFactsKey) }
    }
}

extension Notification.Name {
    /// Posted after a daily report is successfully generated and saved (by the
    /// milestone flow or the DEBUG-only developer tool), so Home's Daily
    /// Reflections feed reloads and the new card appears. Reports persist to
    /// Firestore the same way regardless of how generation was triggered.
    static let dailyReportGenerated = Notification.Name("ll-daily-report-generated")
}
