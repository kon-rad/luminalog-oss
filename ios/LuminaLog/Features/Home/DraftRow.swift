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

/// The same navigation path stays open as the repository publishes the saved entry.
struct LocalSavedEntryRow: View {
    let draft: DraftEntry
    var showsTime = false

    var body: some View {
        if let entry = draft.savedEntry {
            NavigationLink(value: JournalDetailRoute(entryId: entry.id)) {
                EntryRow(entry: entry, showsTime: showsTime)
            }
            .buttonStyle(.plain)
        }
    }
}

struct PendingEntryMedia: View {
    let draft: DraftEntry
    let store: DraftStore

    var body: some View {
        ForEach(draft.attachments.filter { $0.kind != .audio }, id: \.id) { attachment in
            if let url = store.mediaURL(draftId: draft.draftId, fileName: attachment.fileName) {
                if attachment.kind == .document {
                    Label(attachment.displayName ?? "Document", systemImage: "doc")
                } else if attachment.kind == .photo {
                    if let image = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: image).resizable().scaledToFit()
                    }
                } else if attachment.kind == .video {
                    LocalRecordingPlayer(url: url)
                }
            }
        }
    }
}

private struct LocalRecordingPlayer: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .frame(height: 240)
            .task { if player == nil { player = AVPlayer(url: url) } }
            .onDisappear { player?.pause() }
    }
}
