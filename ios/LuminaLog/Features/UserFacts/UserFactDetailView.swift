import SwiftUI

/// One memory or fact: when it was true, importance, every source where it was mentioned,
/// direct Concept Map jumps, and every action on it.
struct UserFactDetailView: View {

    let factId: String
    @ObservedObject var viewModel: UserFactsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var editing: UserFact?
    @State private var ending: UserFact?
    @State private var confirmDelete = false

    var body: some View {
        if let fact = viewModel.fact(id: factId), fact.status != .rejected {
            List {
                Section {
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        Text(fact.statement).font(.journalDetailTitle).foregroundStyle(Color.textPrimary)
                        HStack(spacing: Spacing.s) {
                            Text(fact.subject.isEmpty ? fact.category.singular : "\(fact.category.singular) \u{00B7} \(fact.subject)")
                                .font(.captionText)
                                .foregroundStyle(Color.textSecondary)
                            Spacer(minLength: 4)
                            Text(fact.memoryKind.label)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, Spacing.s)
                                .padding(.vertical, 3)
                                .background(Color.accentTint, in: RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous))
                                .foregroundStyle(Color.accentText)
                        }
                    }
                    .padding(.vertical, Spacing.xs)
                }
                .listRowBackground(Color.cardBackground)
                .listRowSeparatorTint(Color.line)
                Section {
                    LabeledContent("Importance", value: "\(fact.importance) / 10")
                    LabeledContent("True since", value: fact.validFrom.map { UserFactFormat.day($0) } ?? "Not known")
                    if let end = fact.validTo { LabeledContent("Ended", value: UserFactFormat.day(end)) }
                    if !fact.evidence.isEmpty {
                        LabeledContent("First mentioned", value: UserFactFormat.day(fact.firstObservedAt))
                        LabeledContent("Last mentioned", value: UserFactFormat.day(fact.lastConfirmedAt))
                    }
                } header: {
                    sectionHeader("Details")
                }
                .listRowBackground(Color.cardBackground)
                .listRowSeparatorTint(Color.line)
                .foregroundStyle(Color.textPrimary)
                if !fact.evidence.isEmpty {
                    Section {
                        ForEach(viewModel.sources(for: fact)) { source in
                            sourceRows(source)
                        }
                    } header: {
                        sectionHeader("Where it was mentioned")
                    }
                    .listRowBackground(Color.cardBackground)
                    .listRowSeparatorTint(Color.line)
                }
                Section {
                    Button("Edit") { editing = fact }
                        .foregroundStyle(Color.accentText)
                    if fact.status == .active {
                        Button("Not true anymore") { ending = fact }
                            .foregroundStyle(Color.accentText)
                    } else {
                        Button("Still true") { Task { await viewModel.restore(fact) } }
                            .foregroundStyle(Color.accentText)
                    }
                    Button("Delete", role: .destructive) { confirmDelete = true }
                        .foregroundStyle(Color.danger)
                }
                .listRowBackground(Color.cardBackground)
                .listRowSeparatorTint(Color.line)
            }
            .tint(Color.accentWarm)
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle(fact.category.singular)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $editing) { fact in
                UserFactEditorView(title: "Edit", draft: UserFactDraft(fact: fact)) { draft in
                    Task {
                        await viewModel.edit(
                            fact,
                            category: draft.category,
                            subject: draft.subject,
                            statement: draft.statement,
                            validFrom: draft.validFrom,
                            importance: draft.importance,
                            memoryKind: draft.memoryKind
                        )
                    }
                }
            }
            .sheet(item: $ending) { fact in
                NotTrueAnymoreSheet(fact: fact) { date in Task { await viewModel.markNotTrue(fact, endedOn: date) } }
            }
            .confirmationDialog("Delete this fact?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    Task {
                        await viewModel.delete(fact)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Argo won't suggest it again.")
            }
        } else {
            EmptyStateView(systemImage: "questionmark.circle", title: "Not found",
                           message: "This fact may have been deleted.")
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.textSecondary)
    }

    @ViewBuilder
    private func sourceRows(_ source: UserFactsViewModel.Source) -> some View {
        if let date = source.date {
            NavigationLink(value: route(for: source)) {
                HStack(alignment: .top, spacing: Spacing.s) {
                    Image(systemName: source.ref.kind.systemImage)
                        .font(.system(size: 16))
                        .foregroundStyle(Color.accentWarm)
                        .frame(width: 22, alignment: .center)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.title).font(.uiBody).foregroundStyle(Color.textPrimary)
                        Text("\(source.ref.kind.label) \u{00B7} \(UserFactFormat.day(date))")
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
            }
            if source.ref.kind == .journal && source.hasCognitiveMap {
                NavigationLink(value: UserFactsRoute.entry(id: source.ref.id, initialTab: .map)) {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.caption)
                            .foregroundStyle(Color.accentWarm)
                        Text("Concept map")
                            .font(.captionText.weight(.medium))
                            .foregroundStyle(Color.accentText)
                        if let beatText = source.linkedBeatText {
                            Text("\u{00B7} \(beatText)")
                                .font(.captionText)
                                .foregroundStyle(Color.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, 30)
                }
            }
        } else {
            HStack(spacing: Spacing.s) {
                Image(systemName: source.ref.kind.systemImage)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.textSecondary)
                    .frame(width: 22, alignment: .center)
                Text(source.title).font(.uiBody).foregroundStyle(Color.textSecondary)
            }
        }
    }

    private func route(for source: UserFactsViewModel.Source) -> UserFactsRoute {
        switch source.ref.kind {
        case .journal:
            return .entry(id: source.ref.id, initialTab: .main)
        case .voiceCall, .lifeStory:
            return .voiceCall(chatId: source.ref.id)
        case .textChat:
            return .textChat(chatId: source.ref.id, title: source.title, journalTitle: source.journalTitle)
        }
    }
}
