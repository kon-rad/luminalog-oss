import SwiftUI

/// The "More" tab on a journal entry: links to Facts and Memories extracted from this
/// entry, plus compact entry metadata in a flat table layout.
struct EntryMoreTabView: View {

    let entry: JournalEntry
    let onPrompt: (CreateEntryRequest) -> Void

    @EnvironmentObject private var services: AppServices
    @State private var factsViewModel: UserFactsViewModel?

    private var extractedFacts: [UserFact] {
        factsViewModel?.activeItems(forEntryId: entry.id, kind: .semantic) ?? []
    }

    private var extractedMemories: [UserFact] {
        factsViewModel?.activeItems(forEntryId: entry.id, kind: .episodic) ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            VStack(alignment: .leading, spacing: 0) {
                sectionHeader("EXTRACTED FROM THIS ENTRY")
                Rectangle().fill(Color.line).frame(height: 1)

                linkRow(
                    title: "Facts",
                    subtitle: "Durable facts learned from this entry",
                    systemImage: "doc.text",
                    count: extractedFacts.count
                ) {
                    if let vm = factsViewModel {
                        EntryMemoriesListView(
                            title: "Facts",
                            entryTitle: entry.title.isEmpty ? "Untitled" : entry.title,
                            items: extractedFacts,
                            viewModel: vm,
                            onPrompt: onPrompt
                        )
                    }
                }
                Rectangle().fill(Color.line).frame(height: 1)

                linkRow(
                    title: "Memories",
                    subtitle: "Key moments and events from this entry",
                    systemImage: "sparkles",
                    count: extractedMemories.count
                ) {
                    if let vm = factsViewModel {
                        EntryMemoriesListView(
                            title: "Memories",
                            entryTitle: entry.title.isEmpty ? "Untitled" : entry.title,
                            items: extractedMemories,
                            viewModel: vm,
                            onPrompt: onPrompt
                        )
                    }
                }
                Rectangle().fill(Color.line).frame(height: 1)
            }

            VStack(alignment: .leading, spacing: 0) {
                sectionHeader("ENTRY DETAILS")
                Rectangle().fill(Color.line).frame(height: 1)
                metadataRow("Created", value: formattedDateTime(entry.createdAt))
                Rectangle().fill(Color.line).frame(height: 1)
                metadataRow("Type", value: entry.type.rawValue.capitalized)
                Rectangle().fill(Color.line).frame(height: 1)
                if let transcription = entry.handwritingTranscription {
                    metadataRow("Transcription model", value: transcription.modelId)
                    Rectangle().fill(Color.line).frame(height: 1)
                    metadataRow("Prompt version", value: transcription.promptId)
                    Rectangle().fill(Color.line).frame(height: 1)
                }
                metadataRow("Words", value: "\(entry.wordCount)")
                Rectangle().fill(Color.line).frame(height: 1)
                if let edited = entry.contentEditedAt {
                    metadataRow("Last edited", value: formattedDateTime(edited))
                    Rectangle().fill(Color.line).frame(height: 1)
                }
                let beatCount = entry.cognitiveMap?.map.drawnBeats.count ?? 0
                metadataRow("Concept map", value: beatCount > 0 ? "\(beatCount) beats" : "Not mapped yet")
                Rectangle().fill(Color.line).frame(height: 1)
            }
        }
        .task(id: entry.id) {
            if factsViewModel == nil {
                factsViewModel = UserFactsViewModel(services: services)
            }
            await factsViewModel?.load()
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.textSecondary)
            .padding(.bottom, Spacing.xs)
    }

    private func linkRow<Destination: View>(
        title: String,
        subtitle: String,
        systemImage: String,
        count: Int,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: systemImage)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.accentWarm)
                    .frame(width: 22, alignment: .center)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.textPrimary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(Color.textSecondary)
                }
                Spacer(minLength: 4)
                Text("\(count)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(count > 0 ? Color.accentWarm : Color.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(Color.textSecondary)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(factsViewModel == nil)
    }

    private func metadataRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.footnote)
                .foregroundStyle(Color.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.footnote)
                .foregroundStyle(Color.textPrimary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 9)
    }

    private func formattedDateTime(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Dedicated page pushed from an entry's More tab showing all Facts or Memories
/// extracted from that specific journal entry, in the flat table layout.
struct EntryMemoriesListView: View {

    let title: String
    let entryTitle: String
    let items: [UserFact]
    @ObservedObject var viewModel: UserFactsViewModel
    let onPrompt: (CreateEntryRequest) -> Void

    @EnvironmentObject private var services: AppServices

    var body: some View {
        ZStack {
            Color.appBackground
                .ignoresSafeArea()

            if items.isEmpty {
                EmptyStateView(
                    systemImage: title == "Facts" ? "doc.text" : "sparkles",
                    title: "No \(title.lowercased()) yet",
                    message: "No \(title.lowercased()) have been extracted from \"\(entryTitle)\" yet."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ThemedScroll {
                    ThemedSection {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, fact in
                                if index > 0 { ThemedDivider() }
                                NavigationLink {
                                    UserFactDetailView(factId: fact.id, viewModel: viewModel)
                                } label: {
                                    ThemedRow {
                                        HStack(spacing: Spacing.s) {
                                            UserFactRow(fact: fact)
                                            Image(systemName: "chevron.right")
                                                .font(.captionText.weight(.semibold))
                                                .foregroundStyle(Color.textTertiary)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.bottom, AppTabBar.scrollBottomPadding)
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: UserFactsRoute.self) { route in
            UserFactsDestinationView(route: route, viewModel: viewModel, services: services, onPrompt: onPrompt)
        }
    }
}
