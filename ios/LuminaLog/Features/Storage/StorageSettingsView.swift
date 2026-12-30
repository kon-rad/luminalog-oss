import SwiftUI

/// Menu > Storage: what Argo keeps on this device besides the journal, with a
/// delete button per kind and one for everything the app does not need.
struct StorageSettingsView: View {

    private let router: VaultBackendRouter?
    private let inventory: LocalStorageInventory
    private let sync: VaultSyncStatusModel?
    private let migration: VaultMigrationModel?
    private let account: (() async -> VaultAccount?)?

    @State private var items: [LocalStorageInventory.Item] = []
    @State private var loading = true
    @State private var confirming: LocalStorageInventory.Category?
    @State private var confirmingAll = false
    @State private var lastFreed: Int64?

    /// `sync` shows a row only for a portable-vault account; the default shows none.
    /// `migration` shows a row only for an account that may move to its vault.
    /// `account` shows where the journal is kept; the default shows no such row.
    init(inventory: LocalStorageInventory = .live(), sync: VaultSyncStatusModel? = nil,
         migration: VaultMigrationModel? = nil, account: (() async -> VaultAccount?)? = nil, router: VaultBackendRouter? = nil) {
        self.router = router
        self.inventory = inventory
        self.sync = sync
        self.migration = migration
        self.account = account
    }

    private var unneeded: [LocalStorageInventory.Item] { items.filter { !$0.category.isNeeded && $0.bytes > 0 } }
    private var needed: [LocalStorageInventory.Item] { items.filter { $0.category.isNeeded } }
    private var unneededBytes: Int64 { unneeded.reduce(0) { $0 + $1.bytes } }

    var body: some View {
        ThemedScroll {
            if let account {
                if let migration {
                    StorageLocationRow(load: account, migration: migration)
                } else {
                    JournalStorageLocationSection(load: account)
                }
            }
            if let sync { VaultSyncStatusSection(model: sync) }
            if let router { JournalArchiveSection(router: router) }
            if let migration { VaultMigrationStorageSection(model: migration) }

            ThemedSection(header: "Not needed") {
                if loading {
                    ThemedRow { HStack { ProgressView(); Text("Measuring…").font(.uiBody).foregroundStyle(Color.textSecondary) } }
                } else if unneeded.isEmpty {
                    ThemedRow {
                        Text("Nothing to clear.").font(.uiBody).foregroundStyle(Color.textSecondary)
                    }
                } else {
                    ForEach(Array(unneeded.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { ThemedDivider() }
                        row(item)
                    }
                }
            }

            if !unneeded.isEmpty {
                Button(role: .destructive) {
                    confirmingAll = true
                } label: {
                    Text("Delete all (\(Self.size(unneededBytes)))")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.danger)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .argoPlainButton()
                .padding(.horizontal, Spacing.m)
            }

            ThemedSection(header: "Used by calls") {
                ForEach(needed) { item in row(item) }
            }

            if let lastFreed {
                Text("Freed \(Self.size(lastFreed)).")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            Text("Your journal entries, photos and recordings are stored encrypted in the cloud and are not affected.")
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
                .padding(.horizontal, Spacing.m)
                .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .confirmationDialog(
            confirming.map { "Delete \($0.title.lowercased())?" } ?? "",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let category = confirming { Task { await delete(category) } }
            }
        } message: {
            Text(confirming?.detail ?? "")
        }
        .confirmationDialog("Delete all files Argo does not need?", isPresented: $confirmingAll, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) { Task { await deleteAll() } }
        } message: {
            Text("Call speech models are kept. Uploads still in progress are kept.")
        }
    }

    private func row(_ item: LocalStorageInventory.Item) -> some View {
        ThemedRow {
            HStack(alignment: .top, spacing: Spacing.s) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.category.title).font(.uiBody).foregroundStyle(Color.textPrimary)
                    Text(item.category.detail).font(.captionText).foregroundStyle(Color.textSecondary)
                }
                Spacer(minLength: Spacing.s)
                VStack(alignment: .trailing, spacing: Spacing.xs) {
                    Text(Self.size(item.bytes))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.textPrimary)
                    if item.bytes > 0 {
                        Button {
                            confirming = item.category
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(Color.danger)
                                .frame(width: 44, height: 32)
                        }
                        .argoPlainButton()
                        .accessibilityLabel("Delete \(item.category.title)")
                    }
                }
            }
        }
    }

    private func refresh() async {
        let inventory = self.inventory
        items = await Task.detached(priority: .userInitiated) { inventory.items() }.value
        loading = false
    }

    private func delete(_ category: LocalStorageInventory.Category) async {
        let inventory = self.inventory
        lastFreed = await Task.detached(priority: .userInitiated) { inventory.delete(category) }.value
        await refresh()
    }

    private func deleteAll() async {
        let inventory = self.inventory
        lastFreed = await Task.detached(priority: .userInitiated) { inventory.deleteAllUnneeded() }.value
        await refresh()
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
