import SwiftUI

@MainActor
final class ArtFeed: ObservableObject {
    @Published private(set) var reports: [DailyInsightsReport] = []
    @Published private(set) var failed = false
    @Published private(set) var exhausted = false
    @Published private(set) var photos: [String: UIImage] = [:]
    @Published private(set) var pending = Set<String>()
    private var requests: [String: Task<Void, Never>] = [:]
    private var loading = false
    private var seen = Set<String>()
    private let loadPhoto: (URL) async -> UIImage?

    init(loadPhoto: @escaping (URL) async -> UIImage? = { await CardImageLoader.load($0) }) {
        self.loadPhoto = loadPhoto
    }

    func loadMore(from repository: DailyReportRepository) async {
        guard !loading, !exhausted else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            let batch = try await repository.recentReports(limit: 12, after: reports.last?.id)
            guard !Task.isCancelled else { return }
            // Vault decoding can skip individual records. A short page can
            // still have older cards, so only stop when the cursor stalls.
            let new = batch.filter { seen.insert($0.id).inserted }
            exhausted = new.isEmpty
            reports.append(contentsOf: new)
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    func prepare(at index: Int) {
        let window = reports.dropFirst(max(0, index - 1)).prefix(index == 0 ? 4 : 5)
        let ids = Set(window.map(\.id))
        for id in requests.keys where !ids.contains(id) {
            requests.removeValue(forKey: id)?.cancel()
        }
        pending.formIntersection(ids)
        photos = photos.filter { ids.contains($0.key) }
        for report in window {
            let id = report.id
            guard photos[id] == nil, requests[id] == nil,
                  let url = report.imageUrl ?? report.imageThumbUrl else { continue }
            pending.insert(id)
            requests[id] = Task { [weak self, loadPhoto] in
                let image = await loadPhoto(url)
                let decoded = await image?.byPreparingForDisplay()
                guard !Task.isCancelled else { return }
                self?.photos[id] = decoded ?? image
                self?.pending.remove(id)
                self?.requests[id] = nil
            }
        }
    }

    func cancel() {
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
        pending.removeAll()
    }
}

struct ArtFeedView: View {
    let repository: DailyReportRepository
    @StateObject private var feed = ArtFeed()
    @State private var index = 0
    @State private var share: Share?
    private struct Share: Identifiable {
        let id: String
        let image: UIImage
    }

    var body: some View {
        Group {
            if feed.reports.isEmpty {
                if feed.failed {
                    retry
                } else if feed.exhausted {
                    ContentUnavailableView("No art yet", systemImage: "paintpalette",
                        description: Text("Generate a Daily Reflection on Home to see your first card here."))
                } else {
                    ProgressView()
                }
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(feed.reports.indices, id: \.self) { row in
                            page(feed.reports[row])
                                .containerRelativeFrame([.horizontal, .vertical])
                                .onGeometryChange(for: Bool.self) { proxy in
                                    let frame = proxy.frame(in: .named("artViewport"))
                                    return abs(frame.minY) < frame.height / 2
                                } action: { visible in
                                    if visible { index = row }
                                }
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.paging)
                .coordinateSpace(name: "artViewport")
                .overlay(alignment: .top) {
                    if feed.failed { retry.background(.regularMaterial, in: Capsule()) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: feed.reports.count - index <= 5 ? feed.reports.count : -1) {
            if feed.reports.count - index <= 5 && !feed.failed {
                await feed.loadMore(from: repository)
            }
        }
        .onChange(of: index) { _, i in feed.prepare(at: i) }
        .onChange(of: feed.reports.count) { feed.prepare(at: index) }
        .onDisappear { feed.cancel() }
        .sheet(item: $share) { item in ActivityView(items: [item.image]) }
    }

    private var retry: some View {
        Button("Retry loading cards") {
            Task { await feed.loadMore(from: repository) }
        }
        .padding()
    }

    private func page(_ report: DailyInsightsReport) -> some View {
        // Only the window loader fetches photos. Avoid a second AsyncImage
        // request and use the same themed fallback in the preview and export.
        var preview = report
        preview.imageUrl = nil
        let card = InsightsCardView(report: preview, backgroundImage: feed.photos[report.id])
        return VStack(spacing: 8) {
            GeometryReader { bounds in
                card.scaleEffect(min(bounds.size.width / 320, bounds.size.height / 692))
                    .frame(width: bounds.size.width, height: bounds.size.height)
            }
            Button {
                share = Share(id: report.id, image: card.renderAsUIImage())
            } label: {
                Label("Share card", systemImage: "square.and.arrow.up")
                    .font(.uiBody.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .foregroundStyle(Color.accentText)
            .disabled(feed.pending.contains(report.id))
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}
