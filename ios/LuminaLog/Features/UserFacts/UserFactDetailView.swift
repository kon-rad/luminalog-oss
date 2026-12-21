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
            ThemedScroll {
                ThemedSection {
                    ThemedRow {
                        VStack(alignment: .leading, spacing: Spacing.s) {
                            if !fact.subject.isEmpty {
                                Text(fact.subject)
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(Color.textPrimary)
                            }
                            Text(fact.statement)
                                .font(.body)
                                .foregroundStyle(Color.textPrimary)
                            HStack(spacing: Spacing.s) {
                                Text(fact.subject.isEmpty ? fact.category.singular : "\(fact.category.singular) \u{00B7} \(fact.subject)")
                                    .font(.captionText)
                                    .foregroundStyle(Color.textSecondary)
                                Spacer(minLength: 4)
                                Text(fact.memoryKind.label)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, Spacing.s)
                                    .padding(.vertical, Spacing.xs)
                                    .background(Color.accentTint, in: RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous))
                                    .foregroundStyle(Color.accentText)
                            }
                        }
                    }
                }
                ThemedSection(header: "Details") {
                    detailRow("Importance", "\(fact.importance) / 10")
                    ThemedDivider()
                    detailRow("True since", fact.validFrom.map { UserFactFormat.day($0) } ?? "Not known")
                    if let end = fact.validTo {
                        ThemedDivider()
                        detailRow("Ended", UserFactFormat.day(end))
                    }
                    if !fact.evidence.isEmpty {
                        ThemedDivider()
                        detailRow("First mentioned", UserFactFormat.day(fact.firstObservedAt))
                        ThemedDivider()
                        detailRow("Last mentioned", UserFactFormat.day(fact.lastConfirmedAt))
                    }
                }
                if !fact.evidence.isEmpty {
                    ThemedSection(header: "Where it was mentioned") {
                        let sources = viewModel.sources(for: fact)
                        ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                            if index > 0 { ThemedDivider() }
                            sourceRows(source)
                        }
                    }
                }
                ThemedSection {
                    actionRow("Edit", color: Color.accentText) { editing = fact }
                    ThemedDivider()
                    if fact.status == .active {
                        actionRow("Not true anymore", color: Color.accentText) { ending = fact }
                    } else {
                        actionRow("Still true", color: Color.accentText) { Task { await viewModel.restore(fact) } }
                    }
                    ThemedDivider()
                    actionRow("Delete", color: Color.danger) { confirmDelete = true }
                }
            }
            .tint(Color.accentWarm)
            .navigationTitle(fact.category.singular)
            .navigationBarTitleDisplayMode(.inline)
            #if os(iOS)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            #endif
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
            ZStack {
                Color.appBackground
                    .ignoresSafeArea()
                EmptyStateView(
                    systemImage: "questionmark.circle",
                    title: "Not found",
                    message: "This fact may have been deleted."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        ThemedRow {
            HStack {
                Text(label).font(.uiBody).foregroundStyle(Color.textPrimary)
                Spacer(minLength: Spacing.s)
                Text(value).font(.uiBody).foregroundStyle(Color.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func actionRow(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ThemedRow {
                Text(title).font(.uiBody).foregroundStyle(color)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func sourceRows(_ source: UserFactsViewModel.Source) -> some View {
        if let date = source.date {
            NavigationLink(value: route(for: source)) {
                ThemedRow {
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
                        Spacer(minLength: Spacing.s)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.textTertiary)
                    }
                }
            }
            .buttonStyle(.plain)
            if source.ref.kind == .journal && source.hasCognitiveMap {
                ThemedDivider()
                NavigationLink(value: UserFactsRoute.entry(id: source.ref.id, initialTab: .map)) {
                    ThemedRow {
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
                            Spacer(minLength: Spacing.s)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.textTertiary)
                        }
                        .padding(.leading, 30)
                    }
                }
                .buttonStyle(.plain)
            }
        } else {
            ThemedRow {
                HStack(spacing: Spacing.s) {
                    Image(systemName: source.ref.kind.systemImage)
                        .font(.system(size: 15))
                        .foregroundStyle(Color.textSecondary)
                        .frame(width: 22, alignment: .center)
                    Text(source.title).font(.uiBody).foregroundStyle(Color.textSecondary)
                }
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
