import SwiftUI
import UniformTypeIdentifiers
import UIKit

private struct WikiSharePayload: Identifiable {
    let id = UUID()
    let markdown: String
}

private struct WikiShareSheet: UIViewControllerRepresentable {
    let markdown: String
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [markdown], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Displays only a permission-checked snapshot supplied by the graph layer.
/// This view must not be exposed until a real snapshot provider is installed.
struct PersonalWikiView: View {
    @StateObject private var model: PersonalWikiViewModel
    private let onOpenSource: ((PersonalWikiSnapshot.Source) -> Void)?
    private let onOpenGraph: ((String) -> Void)?
    @State private var selectedPageID: String?
    @State private var selectedSourceID: String?
    @State private var showExportChoices = false
    @State private var showFolderPicker = false
    @State private var exportChoice: PersonalWikiExportChoice = .excerpts
    @State private var exportIdentity: PersonalWikiSnapshot.Identity?
    @State private var sharePayload: WikiSharePayload?
    @State private var shareFailed = false

    init(provider: any PersonalWikiSnapshotProvider,
         onOpenSource: ((PersonalWikiSnapshot.Source) -> Void)? = nil,
         onOpenGraph: ((String) -> Void)? = nil) {
        _model = StateObject(wrappedValue: PersonalWikiViewModel(provider: provider))
        self.onOpenSource = onOpenSource
        self.onOpenGraph = onOpenGraph
    }

    var body: some View {
        ThemedScroll {
            VStack(alignment: .leading, spacing: Spacing.m) {
                switch model.state {
                case .loading:
                    ProgressView("Loading your wiki").frame(maxWidth: .infinity, minHeight: 200)
                case .locked:
                    state("Wiki locked", "Unlock your journal to view your wiki.")
                case .unavailable:
                    state("Couldn't load your wiki", "Please try again.")
                case .ready:
                    if let snapshot = model.snapshot {
                        if let sourceID = selectedSourceID,
                           let source = snapshot.sources.first(where: { $0.id == sourceID }) {
                            sourceContent(source, identity: snapshot.identity)
                        } else if let pageID = selectedPageID,
                                  let page = snapshot.pages.first(where: { $0.entityID == pageID }) {
                            pageContent(page, snapshot: snapshot)
                        } else {
                            indexContent(snapshot)
                        }
                    }
                }
            }
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .navigationTitle("Personal Wiki")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.reload() }
        .onChange(of: model.state) { _, state in
            if state != .ready {
                selectedPageID = nil; selectedSourceID = nil; sharePayload = nil
                showExportChoices = false; showFolderPicker = false; exportIdentity = nil
            }
        }
        .onDisappear { sharePayload = nil; exportIdentity = nil; model.stop() }
        .sheet(item: $sharePayload) { payload in WikiShareSheet(markdown: payload.markdown) }
        .alert("Couldn't share this page", isPresented: $shareFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The page or its sources may have changed. Reload your wiki and try again.")
        }
        .confirmationDialog("Export wiki", isPresented: $showExportChoices, titleVisibility: .visible) {
            Button("Export cited excerpts") { exportChoice = .excerpts; showFolderPicker = true }
            if model.supportsFullSources {
                Button("Export full text journal entries") { exportChoice = .fullSources; showFolderPicker = true }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let snapshot = model.snapshot {
                Text("\(snapshot.pages.count) pages and \(citedSourceCount(snapshot)) cited sources. Full text export requires every cited source to be a text journal entry.")
            }
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let directory) = result, let identity = exportIdentity {
                model.export(to: directory, choice: exportChoice, expectedIdentity: identity)
            }
            exportIdentity = nil
        }
    }

    private func indexContent(_ snapshot: PersonalWikiSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            if snapshot.pages.isEmpty {
                Text("No wiki pages yet").font(.headline).foregroundStyle(Color.textPrimary)
                Text("Pages will appear as your journal connections are prepared.")
                    .foregroundStyle(Color.textSecondary)
            } else {
                ThemedSection(header: "Pages") {
                    ForEach(snapshot.pages.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }, id: \.entityID) { page in
                        Button {
                            guard model.validatedPage(id: page.entityID, identity: snapshot.identity) != nil else { return }
                            selectedPageID = page.entityID
                        } label: {
                            ThemedRow {
                                HStack {
                                    Text(page.title).foregroundStyle(Color.textPrimary)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(Color.textSecondary)
                                }
                            }
                        }.buttonStyle(.plain)
                    }
                }
                Button("Export wiki") {
                    guard model.validSnapshot()?.identity == snapshot.identity else { return }
                    exportIdentity = snapshot.identity
                    showExportChoices = true
                }
                .frame(minHeight: 44)
                .disabled(model.isExporting)
                .accessibilityIdentifier("personalWiki.export")
                if model.isExporting { ProgressView("Preparing export") }
                exportMessage
            }
        }
    }

    @ViewBuilder
    private var exportMessage: some View {
        switch model.exportResult {
        case .none: EmptyView()
        case .completed: Text("Wiki exported to the selected folder.").foregroundStyle(Color.textSecondary)
        case .unsupportedDestination:
            Text("This folder cannot receive a protected atomic export. Choose a folder on this device.")
                .foregroundStyle(Color.textSecondary)
        case .failed: Text("Export could not be completed. Please try again.").foregroundStyle(Color.textSecondary)
        }
    }

    private func pageContent(_ page: PersonalWikiSnapshot.Page, snapshot: PersonalWikiSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Button("All pages") { selectedPageID = nil }.frame(minHeight: 44)
            Text(page.title).font(.entryTitle).foregroundStyle(Color.textPrimary)
            if let onOpenGraph {
                Button("Explore in 3D") {
                    guard model.validatedPage(id: page.entityID, identity: snapshot.identity) != nil else { return }
                    onOpenGraph(page.entityID)
                }.frame(minHeight: 44)
            }
            Button("Share page") {
                do {
                    try model.publishStandaloneMarkdown(pageID: page.entityID, identity: snapshot.identity) { markdown in
                        sharePayload = WikiSharePayload(markdown: markdown)
                    }
                } catch { shareFailed = true }
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("personalWiki.sharePage")
            ForEach([PersonalWikiSnapshot.Fact.Status.current, .historical], id: \.self) { status in
                let facts = page.facts.filter { $0.status == status }
                if !facts.isEmpty {
                    ThemedSection(header: status == .current ? "Current" : "History") {
                        ForEach(facts, id: \.id) { fact in
                            ThemedRow {
                                VStack(alignment: .leading, spacing: Spacing.s) {
                                    Text(fact.statement).foregroundStyle(Color.textPrimary)
                                    factDates(fact)
                                    ForEach(Array(Set(fact.sourceIDs)).sorted(), id: \.self) { id in
                                        if let source = snapshot.sources.first(where: { $0.id == id }) {
                                            Button(source.title) {
                                                guard model.validatedSource(id: source.id, revision: source.revision,
                                                                            identity: snapshot.identity) != nil else { return }
                                                selectedSourceID = id
                                            }.frame(minHeight: 44)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let related = snapshot.pages.filter { page.relatedEntityIDs.contains($0.entityID) && $0.entityID != page.entityID }
            if !related.isEmpty {
                ThemedSection(header: "Related") {
                    ForEach(related, id: \.entityID) { other in
                        Button {
                            guard model.validatedPage(id: other.entityID, identity: snapshot.identity) != nil else { return }
                            selectedPageID = other.entityID
                        } label: { ThemedRow { Text(other.title) } }
                            .buttonStyle(.plain)
                    }
                }
            }
            let backlinks = snapshot.pages.filter {
                $0.entityID != page.entityID && $0.relatedEntityIDs.contains(page.entityID)
            }
            if !backlinks.isEmpty {
                ThemedSection(header: "Backlinks") {
                    ForEach(backlinks, id: \.entityID) { other in
                        Button {
                            guard model.validatedPage(id: other.entityID, identity: snapshot.identity) != nil else { return }
                            selectedPageID = other.entityID
                        } label: { ThemedRow { Text(other.title) } }
                            .buttonStyle(.plain)
                    }
                }
            }
            if !page.ownerNotes.isEmpty {
                ThemedSection(header: "Your notes") {
                    ThemedRow { MarkdownText(page.ownerNotes, style: .handwritten) }
                }
            }
        }
    }

    @ViewBuilder
    private func factDates(_ fact: PersonalWikiSnapshot.Fact) -> some View {
        if let from = fact.validFrom, let until = fact.validTo {
            Text("\(from.formatted(date: .abbreviated, time: .omitted)) to \(until.formatted(date: .abbreviated, time: .omitted))")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        } else if let from = fact.validFrom {
            Text("From \(from.formatted(date: .abbreviated, time: .omitted))")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        } else if let until = fact.validTo {
            Text("Until \(until.formatted(date: .abbreviated, time: .omitted))")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        }
    }

    private func sourceContent(_ source: PersonalWikiSnapshot.Source,
                               identity: PersonalWikiSnapshot.Identity) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Button("Back to page") { selectedSourceID = nil }.frame(minHeight: 44)
            Text(source.title).font(.entryTitle).foregroundStyle(Color.textPrimary)
            Text(source.excerpt).foregroundStyle(Color.textPrimary).textSelection(.enabled)
            if let onOpenSource {
                Button("Open source") {
                    guard let current = model.validatedSource(id: source.id, revision: source.revision,
                                                              identity: identity) else { return }
                    onOpenSource(current)
                }.frame(minHeight: 44)
            }
        }
    }

    private func state(_ title: String, _ message: String) -> some View {
        VStack(spacing: Spacing.m) {
            Text(title).font(.headline).foregroundStyle(Color.textPrimary)
            Text(message).foregroundStyle(Color.textSecondary)
            Button("Retry") { Task { await model.reload() } }.frame(minHeight: 44)
        }.frame(maxWidth: .infinity, minHeight: 200)
    }

    private func citedSourceCount(_ snapshot: PersonalWikiSnapshot) -> Int {
        Set(snapshot.pages.flatMap { $0.facts.filter { $0.status != .rejected }.flatMap(\.sourceIDs) }).count
    }
}
