import SwiftUI

/// Text-only entry edit sheet (spec §iOS components 3). Edits title + canonical
/// content. Media, assets, and entry type are immutable here.
struct EntryEditView: View {

    @StateObject private var viewModel: EntryEditViewModel
    @Environment(\.dismiss) private var dismiss

    init(entry: JournalEntry, journals: JournalRepository, profiles: ProfileRepository, ai: AIService) {
        _viewModel = StateObject(
            wrappedValue: EntryEditViewModel(entry: entry, journals: journals, profiles: profiles, ai: ai)
        )
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(header: "Title") {
                    ThemedRow {
                        TextField("Title", text: $viewModel.title, axis: .vertical)
                            .font(.uiBody)
                            .foregroundStyle(Color.textPrimary)
                    }
                }

                ThemedSection(header: viewModel.contentLabel) {
                    ThemedRow {
                        TextEditor(text: $viewModel.content)
                            .font(.uiBody)
                            .foregroundStyle(Color.textPrimary)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 200)
                    }
                }

                if viewModel.hasMedia {
                    ThemedSection {
                        ThemedRow {
                            Label(
                                "Photos, audio, and video can't be changed after creation.",
                                systemImage: "lock"
                            )
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                        }
                    }
                }

                if let errorMessage = viewModel.errorMessage {
                    ThemedSection {
                        ThemedRow {
                            Text(errorMessage)
                                .font(.uiBody)
                                .foregroundStyle(Color.danger)
                        }
                    }
                }
            }
            #if !os(visionOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .navigationTitle("Edit Entry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        Task { await viewModel.save() }
                    }
                    .disabled(viewModel.saveState == .loading)
                }
            }
            .onChange(of: viewModel.didSave) { _, didSave in
                if didSave { dismiss() }
            }
        }
        .presentationCornerRadius(CornerRadius.xLarge)
        .presentationBackground(Color.appBackground)
    }
}

#Preview {
    EntryEditView(
        entry: JournalEntry(id: "e1", userId: "u", type: .text, title: "A day", content: "Body text here."),
        journals: MockJournalRepository(),
        profiles: MockProfileRepository(),
        ai: MockAIService()
    )
}
