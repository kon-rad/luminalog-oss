import ArgoSpeech
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Account-scoped controls for the local speech package. Existing journal
/// recordings are managed by Journal and the separate Recordings recovery page.
struct ArgoSpeechSettingsView: View {
    let auth: AuthService

    @Environment(\.dismiss) private var dismiss
    @AppStorage("argospeech.localFilePilot") private var localTranscription = false
    @State private var accountID: String?
    @State private var store: ArgoSpeechAccountStore?
    @State private var profile = SpeechContextProfile(locales: ["en-US"])
    @State private var retention = SpeechRetentionPolicy()
    @State private var records: [SpeechHistoryRecord] = []
    @State private var editingTerm: SpeechTerm?
    @State private var deletingTerm: SpeechTerm?
    @State private var deletingRecord: SpeechHistoryRecord?
    @State private var showDeleteHistory = false
    @State private var showPlainExportWarning = false
    @State private var showProfileImporter = false
    @State private var showArchiveImporter = false
    @State private var showBackup = false
    @State private var showRestore = false
    @State private var includeAudio = false
    @State private var backupKey = ""
    @State private var restoreKey = ""
    @State private var sharedFile: SpeechShareFile?
    @State private var sharedFileURL: URL?
    @State private var message: String?
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                Text("Your terms and optional speech history stay on this iPhone. Argo does not send them to speech telemetry.")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)

                localCard
                termsCard
                historyCard
                transferCard

                if let message {
                    Text(message).font(.captionText).foregroundStyle(Color.accentWarm)
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.top, Spacing.s)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Speech personalization")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onDisappear { backupKey = ""; restoreKey = "" }
        .sheet(item: $editingTerm) { term in
            SpeechTermEditor(term: term) { updated in saveTerm(updated) }
                .presentationCornerRadius(CornerRadius.xLarge)
                .presentationBackground(Color.appBackground)
        }
        .sheet(item: $sharedFile, onDismiss: cleanupSharedFile) { file in
            SpeechFileShareSheet(url: file.url)
        }
        .sheet(isPresented: $showBackup, onDismiss: { backupKey = "" }) {
            backupSheet
                .presentationCornerRadius(CornerRadius.xLarge)
                .presentationBackground(Color.appBackground)
        }
        .sheet(isPresented: $showRestore, onDismiss: { restoreKey = "" }) {
            restoreSheet
                .presentationCornerRadius(CornerRadius.xLarge)
                .presentationBackground(Color.appBackground)
        }
        .fileImporter(isPresented: $showProfileImporter, allowedContentTypes: [.json]) { result in
            Task { await importProfile(result) }
        }
        .fileImporter(isPresented: $showArchiveImporter, allowedContentTypes: [.data]) { result in
            Task { await importArchive(result) }
        }
        .confirmationDialog("Readable speech profile", isPresented: $showPlainExportWarning) {
            Button("Export readable JSON") { Task { await exportProfile() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This file contains your personal terms and aliases. Anyone with the file can read them.")
        }
        .confirmationDialog("Delete all local speech history?", isPresented: $showDeleteHistory) {
            Button("Delete history and audio", role: .destructive) { Task { await deleteHistory() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes ArgoSpeech history stored on this device. Journal entries are not affected.")
        }
        .alert(item: $deletingTerm) { term in
            Alert(title: Text("Delete \(term.canonical)?"),
                  message: Text("This removes the speech term from this account's local profile."),
                  primaryButton: .destructive(Text("Delete")) { deleteTerm(term) },
                  secondaryButton: .cancel(Text("Cancel")))
        }
        .alert(item: $deletingRecord) { record in
            Alert(title: Text("Delete this speech record?"),
                  message: Text("Its transcript and retained audio copy will be removed from this device. The journal entry is not affected."),
                  primaryButton: .destructive(Text("Delete")) { Task { await deleteRecord(record) } },
                  secondaryButton: .cancel(Text("Cancel")))
        }
        .alert("Speech settings", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var localCard: some View {
        section("On this iPhone") {
            Toggle("On-device voice transcription", isOn: $localTranscription)
                .disabled(!supportsLocalTranscription)
            Text(supportsLocalTranscription
                 ? "New voice entries use Apple's local speech model when this is on."
                 : "Requires iOS 26 or later.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        }
    }

    private var supportsLocalTranscription: Bool {
        if #available(iOS 26, *) { return true }
        return false
    }

    private var termsCard: some View {
        section("Your terms") {
            if profile.terms.isEmpty {
                Text("No personal terms yet. Add names or words Argo should recognize consistently.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            ForEach(profile.terms) { term in
                HStack {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text(term.canonical).font(.uiBody)
                        Text(term.aliases.isEmpty ? term.locale : term.aliases.joined(separator: ", "))
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                    }
                    Spacer()
                    Button("Edit") { editingTerm = term }
                        .font(.captionText)
                    Button(role: .destructive) { deletingTerm = term } label: {
                        Image(systemName: "trash").foregroundStyle(Color.danger)
                    }
                    .accessibilityLabel("Delete \(term.canonical)")
                }
                .padding(.vertical, Spacing.xs)
            }
            Button {
                editingTerm = SpeechTerm(id: UUID().uuidString, canonical: "", locale: "en-US")
            } label: {
                Label("Add a term", systemImage: "plus.circle")
            }
        }
    }

    private var historyCard: some View {
        section("Speech history") {
            Toggle("Save transcripts on this iPhone", isOn: Binding(
                get: { retention.transcripts },
                set: { value in
                    retention.transcripts = value
                    if !value { retention.audio = false }
                    let choice = retention
                    Task { await saveRetention(choice) }
                }
            ))
            Toggle("Keep separate audio copies", isOn: Binding(
                get: { retention.audio },
                set: { value in
                    retention.audio = value
                    let choice = retention
                    Task { await saveRetention(choice) }
                }
            ))
            .disabled(!retention.transcripts)
            Text("Both options are off by default. Existing journal recordings are not copied into this history.")
                .font(.captionText).foregroundStyle(Color.textSecondary)

            ForEach(records) { record in
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                    Text(record.correctedText).font(.uiBody).lineLimit(3)
                    HStack {
                        if record.audio != nil {
                            Button("Export audio copy") { Task { await exportAudio(record) } }
                        }
                        Spacer()
                        Button("Delete", role: .destructive) { deletingRecord = record }
                    }
                    .font(.captionText)
                }
                .padding(.vertical, Spacing.xs)
            }
            if !records.isEmpty {
                Button("Delete all speech history", role: .destructive) { showDeleteHistory = true }
            }
        }
    }

    private var transferCard: some View {
        section("Move your speech data") {
            Button("Export speech terms as JSON") { showPlainExportWarning = true }
            Button("Import speech terms from JSON") { showProfileImporter = true }
            Button("Create encrypted speech backup") {
                let key = SymmetricKey(size: .bits256)
                backupKey = key.withUnsafeBytes { Data($0).base64EncodedString() }
                includeAudio = false
                showBackup = true
            }
            Button("Restore encrypted speech backup") { showRestore = true }
            Text("Backups contain this account's ArgoSpeech profile and optional local speech history. They do not contain your journal entries or older journal recordings.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        }
    }

    private var backupSheet: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(header: "Recovery key", footer: "Save this key somewhere private. Argo cannot recover an archive without it.") {
                    ThemedRow {
                        Text(backupKey).font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(Color.textPrimary)
                            .textSelection(.enabled)
                    }
                    ThemedDivider()
                    ThemedRow {
                        Button("Copy recovery key") { UIPasteboard.general.string = backupKey }
                            .foregroundStyle(Color.accentText)
                    }
                }
                ThemedSection {
                    ThemedRow {
                        Toggle("Include retained audio copies", isOn: $includeAudio)
                            .tint(Color.accentWarm)
                            .disabled(!retention.audio)
                    }
                    ThemedDivider()
                    ThemedRow {
                        Button("Export encrypted backup") { Task { await exportArchive() } }
                            .foregroundStyle(Color.accentText)
                    }
                }
            }
            .font(.uiBody)
            .navigationTitle("Encrypted backup")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showBackup = false } } }
        }
    }

    private var restoreSheet: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(footer: "Import requires empty local speech history and replaces your local terms. Journal entries are unchanged.") {
                    ThemedRow {
                        SecureField("Paste 44-character recovery key", text: $restoreKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    ThemedDivider()
                    ThemedRow {
                        Button("Choose encrypted backup") {
                            guard decodedKey(restoreKey) != nil else {
                                errorMessage = "Paste the 32-byte recovery key as Base64 first."
                                return
                            }
                            showArchiveImporter = true
                        }
                        .foregroundStyle(Color.accentText)
                    }
                }
            }
            .font(.uiBody)
            .navigationTitle("Restore backup")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showRestore = false } } }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(title).font(.sectionHeader).foregroundStyle(Color.textPrimary)
            VStack(alignment: .leading, spacing: Spacing.m) { content() }
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
                .tint(Color.accentWarm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.cardPaddingH)
                .padding(.vertical, Spacing.cardPaddingV)
                .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).strokeBorder(Color.line, lineWidth: 1))
        }
    }

    private func currentStore() throws -> ArgoSpeechAccountStore {
        guard let accountID, auth.currentUserId == accountID, let store else {
            throw SpeechSettingsError.accountChanged
        }
        return store
    }

    private func load() async {
        do {
            guard let id = auth.currentUserId else { throw SpeechSettingsError.accountChanged }
            if accountID != id || store == nil {
                accountID = id
                store = try ArgoSpeechAccountStore(accountID: id)
            }
            try await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    private func refresh() async throws {
        let store = try currentStore()
        let loadedProfile = try await store.loadProfile() ?? SpeechContextProfile(locales: ["en-US"])
        let loadedRetention = try await store.retention()
        let loadedRecords = try await store.records()
        _ = try currentStore()
        profile = loadedProfile
        retention = loadedRetention
        records = loadedRecords
    }

    private func saveTerm(_ term: SpeechTerm) {
        Task {
            do {
                let store = try currentStore()
                var updated = profile
                if let index = updated.terms.firstIndex(where: { $0.id == term.id }) {
                    updated.terms[index] = term
                } else { updated.terms.append(term) }
                if !updated.locales.contains(term.locale) { updated.locales.append(term.locale) }
                try await store.saveProfile(updated)
                profile = updated
                message = "Speech term saved on this iPhone."
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func deleteTerm(_ term: SpeechTerm) {
        Task {
            do {
                let store = try currentStore()
                var updated = profile
                updated.terms.removeAll { $0.id == term.id }
                try await store.saveProfile(updated)
                profile = updated
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func saveRetention(_ choice: SpeechRetentionPolicy) async {
        do {
            try await currentStore().setRetention(choice)
            _ = try currentStore()
        }
        catch { errorMessage = error.localizedDescription }
    }

    private func deleteRecord(_ record: SpeechHistoryRecord) async {
        do {
            try await currentStore().deleteRecord(id: record.id)
            try await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    private func deleteHistory() async {
        do {
            try await currentStore().deleteHistory()
            try await refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportProfile() async {
        do {
            let store = try currentStore()
            try await store.saveProfile(profile)
            let url = exportURL(extension: "json")
            try await store.exportProfile(to: url)
            _ = try currentStore()
            share(url)
        } catch { errorMessage = error.localizedDescription }
    }

    private func importProfile(_ result: Result<URL, Error>) async {
        do {
            let url = try result.get()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try await currentStore().importProfile(from: url)
            _ = try currentStore()
            try await refresh()
            message = "Speech terms imported."
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportArchive() async {
        do {
            guard let key = decodedKey(backupKey) else { throw SpeechSettingsError.invalidKey }
            let url = exportURL(extension: "argospeech")
            let store = try currentStore()
            try await store.saveProfile(profile)
            try await store.exportArchive(to: url, key: key, includeAudio: includeAudio)
            _ = try currentStore()
            showBackup = false
            share(url)
        } catch { errorMessage = error.localizedDescription }
    }

    private func importArchive(_ result: Result<URL, Error>) async {
        do {
            guard let key = decodedKey(restoreKey) else { throw SpeechSettingsError.invalidKey }
            let url = try result.get()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try await currentStore().importArchive(from: url, key: key)
            _ = try currentStore()
            try await refresh()
            showRestore = false
            message = "Encrypted speech backup restored."
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportAudio(_ record: SpeechHistoryRecord) async {
        do {
            guard let reference = record.audio else { return }
            let data = try await currentStore().readAudio(reference)
            _ = try currentStore()
            let suffix = reference.format.filter { $0.isLetter || $0.isNumber }.prefix(8)
            let url = exportURL(extension: suffix.isEmpty ? "m4a" : String(suffix))
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                  ofItemAtPath: url.path)
            share(url)
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportURL(extension suffix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("argo-speech-\(UUID().uuidString)")
            .appendingPathExtension(suffix)
    }

    private func decodedKey(_ string: String) -> Data? {
        guard let key = Data(base64Encoded: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              key.count == 32 else { return nil }
        return key
    }

    private func cleanupSharedFile() {
        if let url = sharedFileURL { try? FileManager.default.removeItem(at: url) }
        sharedFileURL = nil
        sharedFile = nil
    }

    private func share(_ url: URL) {
        sharedFileURL = url
        sharedFile = SpeechShareFile(url: url)
    }
}

private enum SpeechSettingsError: LocalizedError {
    case accountChanged
    case invalidKey

    var errorDescription: String? {
        switch self {
        case .accountChanged: return "Sign in again to use this account's speech settings."
        case .invalidKey: return "The recovery key must be a 32-byte Base64 value."
        }
    }
}

private struct SpeechShareFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

private struct SpeechFileShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct SpeechTermEditor: View {
    @Environment(\.dismiss) private var dismiss
    let term: SpeechTerm
    let onSave: (SpeechTerm) -> Void
    @State private var canonical: String
    @State private var aliases: String
    @State private var locale: String
    @State private var enabled: Bool

    init(term: SpeechTerm, onSave: @escaping (SpeechTerm) -> Void) {
        self.term = term
        self.onSave = onSave
        _canonical = State(initialValue: term.canonical)
        _aliases = State(initialValue: term.aliases.joined(separator: ", "))
        _locale = State(initialValue: term.locale)
        _enabled = State(initialValue: term.enabled)
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(footer: "Aliases are corrected only when they match a complete word or phrase. Approximate matches are suggestions, not automatic edits.") {
                    ThemedRow { TextField("Term, for example Argo", text: $canonical) }
                    ThemedDivider()
                    ThemedRow { TextField("Heard alternatives, separated by commas", text: $aliases) }
                    ThemedDivider()
                    ThemedRow {
                        TextField("Locale", text: $locale)
                            .textInputAutocapitalization(.never)
                    }
                    ThemedDivider()
                    ThemedRow { Toggle("Enabled", isOn: $enabled).tint(Color.accentWarm) }
                }
            }
            .font(.uiBody)
            .foregroundStyle(Color.textPrimary)
            .navigationTitle(term.canonical.isEmpty ? "Add speech term" : "Edit speech term")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        let updated = SpeechTerm(
                            id: term.id,
                            canonical: canonical.trimmingCharacters(in: .whitespacesAndNewlines),
                            aliases: aliases.split(separator: ",").map {
                                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                            }.filter { !$0.isEmpty },
                            locale: locale.trimmingCharacters(in: .whitespacesAndNewlines),
                            match: term.match, boost: term.boost,
                            confirmed: true, enabled: enabled
                        )
                        onSave(updated)
                        dismiss()
                    }
                    .disabled(canonical.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || locale.isEmpty)
                }
            }
        }
    }
}
