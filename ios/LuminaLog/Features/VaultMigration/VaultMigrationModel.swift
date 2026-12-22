import Foundation

/// Offers the move of a Firestore account to its vault, starts it and follows
/// its progress. The move itself runs on the server; nothing is copied here.
@MainActor
final class VaultMigrationModel: ObservableObject {

    enum State: Equatable {
        /// Not offered: signed out, already on the vault, or not allowed.
        case hidden
        case offer
        case running(VaultMigrationRun)
        case done
        case failed(String)
    }

    struct Environment {
        /// The API of the signed-in account, or nil when nobody is signed in.
        var api: () async -> VaultMigrationAPI?
        /// The account data key, or nil while the journal is locked.
        var dataKey: () -> Data?
        /// The account is on its vault now: ask the API again and show the vault.
        var switched: () async -> Void
    }

    static let pollSeconds: UInt64 = 2
    static let snoozeSeconds: TimeInterval = 24 * 3600
    private static let snoozeKey = "vaultMigration.snoozedUntil"
    static let noConnection = "Argo could not be reached. Nothing was moved. Check your connection and try again."
    static let refused = "The move could not start. Nothing was moved. Try again later."
    static let locked = "Your journal is locked on this device. Unlock it and try again."
    static let stopped = "The move stopped before it finished. Your journal is unchanged. Try again."

    @Published private(set) var state: State
    /// The sheet offered after launch.
    @Published var presented = false
    /// Counts the switches, so the journal screens can be rebuilt on the vault.
    @Published private(set) var switches = 0

    private let environment: Environment?
    private let defaults: UserDefaults

    nonisolated init(environment: Environment? = nil, state: State = .hidden, defaults: UserDefaults = .standard) {
        self.environment = environment
        _state = Published(initialValue: state)
        self.defaults = defaults
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    func prepareRequiredMove() async {
        state = .hidden
        await refresh()
        presented = false
        if state == .hidden { state = .failed(Self.noConnection) }
    }

    /// Ask the API whether to offer the move, and pick up a run that is under way.
    func refresh() async {
        guard let api = await environment?.api() else {
            state = .hidden
            return
        }
        guard let account = try? await api.getAccount() else { return }
        guard account.backend == "firestore", account.migrationAllowed else {
            if state != .done { state = .hidden }
            return
        }
        if let run = try? await api.migrationRun(), !run.dryRun, run.state == "running" || run.state == "interrupted" {
            await apply(run)
            presented = true
        } else if state == .hidden {
            state = .offer
            presented = defaults.double(forKey: Self.snoozeKey) < Date().timeIntervalSince1970
        }
    }

    /// "Not now": the offer stays in Settings and comes back on its own a day later.
    func snooze() {
        defaults.set(Date().timeIntervalSince1970 + Self.snoozeSeconds, forKey: Self.snoozeKey)
        presented = false
    }

    /// Start the run, or hand the key to a run the server interrupted.
    func start() async {
        guard let api = await environment?.api() else { return }
        guard let key = environment?.dataKey() else {
            state = .failed(Self.locked)
            return
        }
        if !isRunning { state = .running(VaultMigrationRun(state: "running")) }
        do {
            await apply(try await api.startMigrationRun(dataKey: key), sent: true)
        } catch VaultCatalogError.http(409, "already_on_vault") {
            await finish()
        } catch VaultCatalogError.http(503, _) {
            state = .failed(Self.noConnection)
        } catch VaultCatalogError.http(let status, _) where status == 403 {
            state = .hidden
            presented = false
        } catch VaultCatalogError.http {
            // Any other refusal (wrong key, too many runs): nothing was moved.
            state = .failed(Self.refused)
        } catch {
            state = .failed(Self.noConnection)
        }
    }

    /// Read the progress once. A failed read changes nothing: the next one may succeed.
    func poll() async {
        guard isRunning, let api = await environment?.api(), let run = try? await api.migrationRun() else { return }
        await apply(run)
    }

    /// Read the progress every two seconds until the run ends or the task is cancelled.
    func follow() async {
        while isRunning, !Task.isCancelled {
            await poll()
            guard isRunning else { return }
            try? await Task.sleep(nanoseconds: Self.pollSeconds * 1_000_000_000)
        }
    }

    private func apply(_ run: VaultMigrationRun, sent: Bool = false) async {
        switch run.state {
        case "running": state = .running(run)
        case "done": await finish()
        case "failed": state = .failed(run.error ?? Self.stopped)
        // The server restarted and no longer holds the key: send it again. When
        // the answer to that is still "interrupted", the next poll tries again.
        case "interrupted": if !sent { await start() }
        default: state = .failed(Self.stopped)
        }
    }

    private func finish() async {
        await environment?.switched()
        switches += 1
        state = .done
    }
}

extension VaultMigrationRun {

    private static let stages = [
        "starting", "copying_entries", "copying_conversations", "copying_messages", "copying_profile",
        "copying_reports", "copying_memories", "verifying", "fencing", "copying_changes", "switching",
    ]

    /// The stage in plain words, with its counts when the server reports them.
    var label: String {
        let name: String
        switch stage {
        case "copying_entries": name = "Entries"
        case "copying_conversations": name = "Conversations"
        case "copying_messages": name = "Messages"
        case "copying_profile": name = "Profile"
        case "copying_reports": name = "Reports and reflections"
        case "copying_memories": name = "Memories"
        case "verifying": name = "Checking the copy"
        case "fencing": name = "Pausing changes"
        case "copying_changes": name = "Copying recent changes"
        case "switching": name = "Finishing"
        default: name = "Getting ready"
        }
        return total > 0 ? "\(name) \(min(done, total)) of \(total)" : name
    }

    /// Progress of the whole move, 0 to 1: finished stages plus the share of the current one.
    var fraction: Double {
        let index = Double(Self.stages.firstIndex(of: stage) ?? 0)
        let inner = total > 0 ? Double(min(max(done, 0), total)) / Double(total) : 0
        return (index + inner) / Double(Self.stages.count)
    }
}
