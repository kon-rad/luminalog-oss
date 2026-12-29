import SwiftUI

/// The entry "…" options sheet (spec §iOS components 2): read-only metadata
/// (created date + edit history) and the Edit / Delete actions.
struct EntryOptionsView: View {

    let entry: JournalEntry
    /// Called when the user chooses Edit (the parent presents the edit sheet).
    let onEdit: () -> Void
    /// Called when the user confirms deletion.
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var services: AppServices
    @State private var path = NavigationPath()
    @State private var isConfirmingDelete = false

    private func discussionLink(_ kind: ChatKind) -> some View {
        NavigationLink(value: kind) {
            ThemedRow {
                Label(kind == .text ? "Text chat" : "Call",
                      systemImage: kind == .text ? "bubble.left" : "phone.fill")
                    .font(.uiBody)
                    .foregroundStyle(Color.accentText)
            }
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ThemedScroll {
                if services.api != nil {
                    ThemedSection(header: "Discuss this entry") {
                        discussionLink(.text)
                        ThemedDivider()
                        discussionLink(.voice)
                    }
                }
                ThemedSection(header: "Details") {
                    ThemedRow {
                        HStack {
                            Text("Created")
                                .font(.uiBody)
                                .foregroundStyle(Color.textPrimary)
                            Spacer()
                            Text(Self.format(entry.createdAt))
                                .font(.uiBody)
                                .foregroundStyle(Color.textSecondary)
                        }
                    }
                }

                ThemedSection(header: "Edits") {
                    if entry.editHistory.isEmpty {
                        ThemedRow {
                            Text("No edits yet.")
                                .font(.uiBody)
                                .foregroundStyle(Color.textSecondary)
                        }
                    } else {
                        let records = Array(entry.editHistory.reversed().enumerated())
                        ForEach(records, id: \.offset) { index, record in
                            if index > 0 { ThemedDivider() }
                            ThemedRow {
                                VStack(alignment: .leading, spacing: Spacing.xs) {
                                    Text(Self.format(record.editedAt))
                                        .font(.uiBody)
                                        .foregroundStyle(Color.textPrimary)
                                    Text(Self.fieldsLabel(record.fields))
                                        .font(.captionText)
                                        .foregroundStyle(Color.textSecondary)
                                }
                            }
                        }
                    }
                }

                ThemedSection {
                    Button {
                        dismiss()
                        onEdit()
                    } label: {
                        ThemedRow {
                            Label("Edit", systemImage: "pencil")
                                .font(.uiBody)
                                .foregroundStyle(Color.accentText)
                        }
                    }
                    .buttonStyle(.plain)

                    ThemedDivider()

                    Button(role: .destructive) {
                        isConfirmingDelete = true
                    } label: {
                        ThemedRow {
                            Label("Delete", systemImage: "trash")
                                .font(.uiBody)
                                .foregroundStyle(Color.danger)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationDestination(for: ChatKind.self) { kind in
                if let api = services.api {
                    MenuPersonas(api: api, path: $path, journal: JournalChatRequest(
                        journalId: entry.id, journalTitle: entry.displayTitle, kind: kind
                    ))
                }
            }
            .navigationTitle("Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Delete this entry?",
                isPresented: $isConfirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    dismiss()
                    onDelete()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This can't be undone. The entry, its media, and all related data will be permanently removed.")
            }
        }
        .presentationCornerRadius(CornerRadius.xLarge)
        .presentationBackground(Color.appBackground)
    }

    private static func format(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func fieldsLabel(_ fields: [String]) -> String {
        let set = Set(fields)
        if set.contains("title") && set.contains("content") { return "Title & content" }
        if set.contains("title") { return "Title" }
        if set.contains("content") { return "Content" }
        return "Edited"
    }
}

#Preview("With history") {
    EntryOptionsView(
        entry: JournalEntry(
            id: "e1", userId: "u", type: .text, title: "A day",
            content: "Body",
            editHistory: [
                EditRecord(editedAt: Date().addingTimeInterval(-3600), fields: ["title"]),
                EditRecord(editedAt: Date(), fields: ["title", "content"]),
            ]
        ),
        onEdit: {}, onDelete: {}
    )
}

#Preview("No history") {
    EntryOptionsView(
        entry: JournalEntry(id: "e1", userId: "u", type: .text, title: "A day", content: "Body"),
        onEdit: {}, onDelete: {}
    )
}
