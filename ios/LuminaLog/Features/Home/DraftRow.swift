import SwiftUI
import AVKit

/// A Home-list row for a local, unsaved draft. Mirrors `EntryRow`'s metrics with
/// a "Draft" badge and a text/media preview.
struct DraftRow: View {
    let draft: DraftEntry

    private var preview: String {
        let trimmed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if draft.attachments.contains(where: { $0.kind == .audio }) { return "Voice draft" }
        if draft.attachments.contains(where: { $0.kind == .video }) { return "Video draft" }
        if draft.attachments.contains(where: { $0.kind == .photo }) { return "Photo draft" }
        if draft.attachments.contains(where: { $0.kind == .document }) { return "Document draft" }
        return "Empty draft"
    }

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: "pencil.and.outline")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.accentWarm)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.accentWarm.opacity(0.12)))

            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Draft")
                    .font(.captionText.weight(.semibold))
                    .foregroundStyle(Color.accentWarm)
                    .textCase(.uppercase)
                    .kerning(0.8)
                Text(preview)
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.textSecondary)
        }
        .padding(.vertical, Spacing.s)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Draft. \(preview). Tap to resume.")
    }
}

/// A saved local entry uses the same row as an uploaded entry. Its original
/// attachments are available directly from the durable draft until sync finishes.
struct LocalSavedEntryRow: View {
    let draft: DraftEntry
    let store: DraftStore
    var showsTime = false
    @State private var showingEntry = false

    var body: some View {
        if let entry = draft.savedEntry {
            Button { showingEntry = true } label: {
                EntryRow(entry: entry, showsTime: showsTime)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showingEntry) {
                LocalSavedEntryDetail(entry: entry, draft: draft, store: store)
            }
        }
    }
}

private struct LocalSavedEntryDetail: View {
    @ObservedObject private var progress = EntryProcessingProgress.shared
    @ObservedObject private var connectivity = ConnectivityMonitor.shared
    let entry: JournalEntry
    let draft: DraftEntry
    let store: DraftStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    Text(entry.title).font(.entryTitle)
                    Text(entry.createdAt.formatted(date: .long, time: .shortened))
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                    if draft.attachments.contains(where: { $0.kind == .audio }) {
                        if connectivity.isOnline {
                            if let stage = progress.labels[draft.draftId] {
                                ProgressView { Text(stage) }
                                    .tint(Color.accentWarm)
                                    .accessibilityElement(children: .combine)
                            } else {
                                Label("Saved on this device. Waiting to sync.", systemImage: "icloud.and.arrow.up")
                            }
                        } else {
                            Label("Saved on this device. Sync resumes when you’re back online.", systemImage: "icloud.slash")
                        }
                    }
                    if !entry.content.isEmpty { Text(entry.content).font(.uiBody) }
                    ForEach(draft.attachments, id: \.id) { attachment in
                        if let url = store.mediaURL(draftId: draft.draftId, fileName: attachment.fileName) {
                            if attachment.kind == .document {
                                Label(attachment.displayName ?? "Document", systemImage: "doc")
                            } else if attachment.kind == .photo {
                                if let image = UIImage(contentsOfFile: url.path) {
                                    Image(uiImage: image).resizable().scaledToFit()
                                }
                            } else {
                                if attachment.kind == .audio {
                                    Label(attachment.displayName ?? "Audio recording", systemImage: "waveform")
                                        .font(.uiBody)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                LocalRecordingPlayer(url: url, isVideo: attachment.kind == .video)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.screenMargin)
            }
            .background(Color.appBackground)
            .navigationTitle("Journal entry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct LocalRecordingPlayer: View {
    let url: URL
    let isVideo: Bool
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .frame(height: isVideo ? 240 : 90)
            .task { if player == nil { player = AVPlayer(url: url) } }
            .onDisappear { player?.pause() }
    }
}
