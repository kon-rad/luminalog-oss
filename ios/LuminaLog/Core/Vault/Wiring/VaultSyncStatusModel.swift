import Foundation
import Combine

/// What the Storage screen says about a vault account's sync.
enum VaultSyncDisplay: Equatable {
    /// Every change is saved to the account's storage.
    case synced
    case saving
    /// Changes are kept on this iPhone and will be saved when possible.
    case waiting(count: Int)
    /// Saving is on hold. `reason` is a plain sentence; changes stay on this iPhone.
    case paused(reason: String, count: Int)
    /// The account moved to another storage location and this session has not caught up yet.
    case storageChanged(count: Int)
    /// The journal's storage cannot be reached. Nothing is read or changed.
    case unavailable

    var title: String {
        switch self {
        case .saving: return "Saving…"
        case .synced: return "Synced"
        case .waiting(let count): return count == 1 ? "1 change waiting" : "\(count) changes waiting"
        case .paused: return "Sync paused"
        case .storageChanged: return "Storage changed"
        case .unavailable: return "Journal unavailable"
        }
    }

    var detail: String {
        switch self {
        case .saving: return "Saving changes to your journal storage."
        case .synced:
            return "Everything is saved to your journal storage."
        case .waiting:
            return "Kept on this iPhone and saved when a connection is available."
        case .paused(let reason, let count):
            return count > 0 ? reason + " " + Self.kept(count) : reason
        case .storageChanged(let count):
            let base = "Your journal moved to a new storage location. Argo is switching over."
            return count > 0 ? base + " " + Self.kept(count) : base
        case .unavailable:
            return "Your journal storage cannot be reached right now. Nothing was read or changed."
        }
    }

    var symbol: String {
        switch self {
        case .synced: return "checkmark.circle"
        case .saving, .waiting: return "arrow.triangle.2.circlepath"
        case .paused: return "pause.circle"
        case .storageChanged: return "externaldrive.badge.exclamationmark"
        case .unavailable: return "exclamationmark.triangle"
        }
    }

    private static func kept(_ count: Int) -> String {
        count == 1 ? "1 change is kept on this iPhone." : "\(count) changes are kept on this iPhone."
    }

    /// The display for an engine status. A refusal that stops writing is shown as paused with its reason.
    static func from(_ status: VaultSyncStatus) -> VaultSyncDisplay {
        if status.phase == .blocked, let block = status.block {
            switch block {
            case .staleGeneration:
                return .storageChanged(count: status.pending)
            case .writesPaused:
                return .paused(reason: "Saving is on hold while your journal storage is being updated.", count: status.pending)
            case .clientUpdateRequired:
                return .paused(reason: "Your journal storage uses a newer format than this version of Argo can save to.", count: status.pending)
            case .readOnlyFormat:
                return .paused(reason: "This journal was saved in a newer format. It can be read here, but not changed.", count: status.pending)
            case .rollbackDetected:
                return .paused(reason: "Storage returned an older copy than this iPhone has seen, so saving is on hold to protect your journal.", count: status.pending)
            case .locked:
                return .paused(reason: "Unlock your journal to continue saving.", count: status.pending)
            }
        }
        guard status.pending > 0 else { return .synced }
        switch status.phase {
        case .idle, .syncing: return .saving
        case .offline: return .waiting(count: status.pending)
        case .blocked, .error: return .paused(reason: "Your journal could not be saved.", count: status.pending)
        }
    }
}

/// Published sync state of the signed-in account. `display` is nil for a
/// Firestore account, which shows nothing: its screens are unchanged.
@MainActor
final class VaultSyncStatusModel: ObservableObject {

    @Published private(set) var display: VaultSyncDisplay?
    /// Changes staged on this device that are not committed yet.
    @Published private(set) var pending = 0

    init(display: VaultSyncDisplay? = nil) {
        self.display = display
        if case .waiting(let count) = display { pending = count }
        if case .paused(_, let count) = display { pending = count }
        if case .storageChanged(let count) = display { pending = count }
    }

    func apply(_ status: VaultSyncStatus) {
        pending = status.pending
        display = VaultSyncDisplay.from(status)
    }

    func showUnavailable() { display = .unavailable }

    func clear() {
        display = nil
        pending = 0
    }
}
