import SwiftUI

/// Settings → Config: customize the AI summary length and system prompt.
struct ConfigSettingsView: View {

    @StateObject private var viewModel: ConfigSettingsViewModel
    @Environment(\.dismiss) private var dismiss

    init(profile: UserProfile, profiles: ProfileRepository) {
        _viewModel = StateObject(
            wrappedValue: ConfigSettingsViewModel(profile: profile, profiles: profiles)
        )
    }

    var body: some View {
        ThemedScroll {
            ThemedSection(header: "Summary length") {
                ThemedRow {
                    Stepper("Approx. \(viewModel.wordLength) words",
                            value: $viewModel.wordLength, in: 10...300, step: 5)
                        .font(.uiBody)
                        .foregroundStyle(Color.textPrimary)
                }
            }

            ThemedSection(header: "Summary system prompt") {
                ThemedRow {
                    TextEditor(text: $viewModel.systemPrompt)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 160)
                        .font(.uiBody)
                        .foregroundStyle(Color.textPrimary)
                }
                ThemedDivider()
                ThemedRow {
                    Text("Use {type} where the entry type (text, voice, ...) should appear.")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                }
                ThemedDivider()
                ThemedRow {
                    Button("Reset to default") { viewModel.resetToDefaults() }
                        .font(.uiBody)
                        .foregroundStyle(Color.accentText)
                }
            }

            if viewModel.saveFailed {
                Text("Couldn't save. Try again.")
                    .foregroundStyle(Color.danger)
                    .font(.captionText)
            }
        }
        .navigationTitle("Config")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task { await viewModel.save(); if !viewModel.saveFailed { dismiss() } }
                }
                .disabled(viewModel.isSaving)
            }
        }
    }
}
