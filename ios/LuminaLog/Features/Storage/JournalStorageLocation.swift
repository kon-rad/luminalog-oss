import SwiftUI

/// Where the account's journal is kept, as the account route reports it.
enum JournalStorageLocation: Equatable {
    /// File storage that Argo runs.
    case argo
    /// File storage the owner connected.
    case own
    /// The Firebase database, before the move to a vault.
    case firebase

    init(account: VaultAccount) {
        if account.backend != "vault" {
            self = .firebase
        } else {
            self = account.storageKind == "user_s3" ? .own : .argo
        }
    }

    var title: String {
        switch self {
        case .argo: return "Argo file storage"
        case .own: return "Your own file storage"
        case .firebase: return "Firebase"
        }
    }

    var detail: String {
        switch self {
        case .argo: return "Your encrypted journal is kept as files in storage that Argo manages."
        case .own: return "Your encrypted journal is kept as files in storage you connected."
        case .firebase: return "Your encrypted journal is kept in Argo's Firebase database."
        }
    }

    var symbol: String {
        switch self {
        case .argo: return "externaldrive.badge.icloud"
        case .own: return "externaldrive.badge.person.crop"
        case .firebase: return "cylinder.split.1x2"
        }
    }
}

/// The first row of Menu > Storage. Renders nothing until the account route has answered.
struct JournalStorageLocationSection: View {

    /// `GET /v1/vault/account` for the signed-in account, or nil when it cannot be reached.
    let load: () async -> VaultAccount?
    /// Changes when the journal moves, so the row is read again.
    var reloadToken = 0

    @State private var location: JournalStorageLocation?

    init(load: @escaping () async -> VaultAccount?, reloadToken: Int = 0, location: JournalStorageLocation? = nil) {
        self.load = load
        self.reloadToken = reloadToken
        _location = State(initialValue: location)
    }

    var body: some View {
        Group {
            if let location {
                ThemedSection(header: "Stored in") {
                    ThemedRow {
                        HStack(alignment: .top, spacing: Spacing.s) {
                            Image(systemName: location.symbol)
                                .font(.uiBody)
                                .foregroundStyle(Color.textSecondary)
                                .frame(width: 24)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(location.title).font(.uiBody).foregroundStyle(Color.textPrimary)
                                Text(location.detail)
                                    .font(.captionText)
                                    .foregroundStyle(Color.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .task(id: reloadToken) {
            if let account = await load() { location = JournalStorageLocation(account: account) }
        }
    }
}

/// The location row, read again after a move to the vault finishes.
struct StorageLocationRow: View {

    let load: () async -> VaultAccount?
    @ObservedObject var migration: VaultMigrationModel

    var body: some View { JournalStorageLocationSection(load: load, reloadToken: migration.switches) }
}
