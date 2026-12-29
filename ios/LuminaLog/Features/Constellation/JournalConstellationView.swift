import SwiftUI

/// Full-screen global constellation map of every entry. Presented from the
/// Journal list. Owns its own NavigationStack so it can push entry detail.
struct JournalConstellationView: View {

    @StateObject private var viewModel: JournalConstellationViewModel

    private let journals: JournalRepository
    private let profiles: ProfileRepository
    private let ai: AIService
    private let media: MediaUploader
    private let onPrompt: (CreateEntryRequest) -> Void
    private let onRetryProcessing: ((String) -> Void)?

    enum Layout: String, CaseIterable {
        case map = "Connections", timeline = "Timeline", list = "Entries"
        #if os(visionOS)
        case spheres = "Spheres"
        #endif
    }
    @State private var layout = Layout.map
    @State private var path: [JournalDetailRoute] = []
    @State private var selectedEntryId: String?
    @Environment(\.dismiss) private var dismiss

    init(
        journals: JournalRepository,
        profiles: ProfileRepository,
        ai: AIService,
        media: MediaUploader,
        onPrompt: @escaping (CreateEntryRequest) -> Void,
        onRetryProcessing: ((String) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: JournalConstellationViewModel(ai: ai))
        self.journals = journals
        self.profiles = profiles
        self.ai = ai
        self.media = media
        self.onPrompt = onPrompt
        self.onRetryProcessing = onRetryProcessing
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle("Constellation")
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(Color.appBackground, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Done") { dismiss() }.foregroundStyle(Color.accentText)
                    }
                }
                .navigationDestination(for: JournalDetailRoute.self) { route in
                    JournalDetailView(
                        entryId: route.entryId,
                        journals: journals,
                        profiles: profiles,
                        ai: ai,
                        media: media,
                        onPrompt: onPrompt,
                        onRetryProcessing: onRetryProcessing
                    )
                }
        }
        .task { await viewModel.load() }
        .sheet(item: Binding(
            get: { selectedEntryId.map(IdentifiedString.init) },
            set: { selectedEntryId = $0?.value }
        )) { wrapper in
            ConstellationInspectorSheet(
                entryId: wrapper.value,
                journals: journals,
                graph: viewModel.graph,
                onOpenEntry: { id in path.append(JournalDetailRoute(entryId: id)) }
            )
        }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case .idle, .loading:
            ProgressView("Mapping your journal…")
                .tint(Color.accentWarm)
                .foregroundStyle(Color.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.appBackground.ignoresSafeArea())
        case .loaded(let graph):
            VStack(spacing: 0) {
                UnderlineTabs(options: Layout.allCases, selection: $layout, title: \.rawValue)
                if graph.incomplete == true || graph.localOnly == true {
                    HStack {
                        Text(graph.incomplete == true ? "Some entries may be missing." : "Showing local subject links only.")
                            .font(.caption)
                        Button("Retry") { Task { await viewModel.retry() } }
                    }
                }
                #if os(visionOS)
                if layout == .spheres {
                    SphereLaunch(graph: graph, journals: journals, media: media) { selectedEntryId = $0 }
                } else {
                    standardLayout(graph)
                }
                #else
                standardLayout(graph)
                #endif
            }
        case .empty:
            EmptyStateView(
                systemImage: "sparkles",
                title: "Your map is forming",
                message: "Write a few more entries and your journal will connect into a constellation you can explore."
            )
        case .failed:
            EmptyStateView(
                systemImage: "wifi.exclamationmark",
                title: "Couldn't build your map",
                message: "Something went wrong. Check your connection and try again.",
                actionTitle: "Retry",
                action: { Task { await viewModel.retry() } }
            )
        }
    }

    @ViewBuilder
    private func standardLayout(_ graph: JournalGraph) -> some View {
        if layout == .list {
            List(graph.nodes) { node in
                Button {
                    selectedEntryId = node.id
                } label: {
                    VStack(alignment: .leading) {
                        Text(node.title.isEmpty ? node.type.capitalized : node.title)
                        Text("\(node.date) · \(node.degree) connections").font(.caption)
                    }
                }
            }
        } else {
            GraphWebView(graph: JournalGraph(nodes: graph.nodes, links: graph.links, timeline: layout == .timeline)) {
                selectedEntryId = $0
            }.id(layout)
            if layout == .timeline {
                HStack {
                    Text(graph.nodes.first?.date ?? "")
                    Image(systemName: "arrow.right").frame(maxWidth: .infinity)
                    Text(graph.nodes.last?.date ?? "")
                }.font(.caption.monospacedDigit()).padding(.horizontal)
            }
            Text("\(graph.nodes.count) entries · Gold: shared subject · Blue: similar theme")
                .font(.caption).padding(8)
            #if os(visionOS)
            JournalSpaceButton(graph: graph, timeline: layout == .timeline) { selectedEntryId = $0 }
            #endif
        }
    }
}

/// Tiny Identifiable wrapper so a `String?` can drive `.sheet(item:)`.
private struct IdentifiedString: Identifiable {
    let value: String
    var id: String { value }
}
