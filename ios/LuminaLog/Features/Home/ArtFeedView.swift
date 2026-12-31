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
    let onClose: () -> Void
    @State private var saving = false
    @State private var denied = false
    @State private var message: String?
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
                GeometryReader { viewport in
                    // Measure the full scroll viewport separately from the
                    // safe insets reserved for text and controls.
                    GeometryReader { screen in
                        pages(size: screen.size, insets: viewport.safeAreaInsets)
                    }
                    .ignoresSafeArea()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark").font(.headline)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }
            .foregroundStyle(.primary)
            .accessibilityLabel("Close Art")
            .padding(12)
        }
        .accessibilityAction(.escape, onClose)
        .toast(message: $message)
        .alert("Photo Access Needed", isPresented: $denied) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow Argo to add photos to save this card.")
        }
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

    private func pages(size: CGSize, insets: EdgeInsets) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(feed.reports.indices, id: \.self) { row in
                    page(feed.reports[row], insets: insets)
                        .frame(width: size.width, height: size.height)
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
            if feed.failed { retry.background(.regularMaterial, in: Capsule()).padding(.top, insets.top + 60) }
        }
    }

    private var retry: some View {
        Button("Retry loading cards") {
            Task { await feed.loadMore(from: repository) }
        }
        .padding()
    }

    private func page(_ report: DailyInsightsReport, insets: EdgeInsets) -> some View {
        let card = ArtCard(report: report, photo: feed.photos[report.id])
        var content = insets
        content.bottom += 68
        return card.view(insets: content)
            .overlay(alignment: .bottom) {
                HStack(spacing: 12) {
                    Button {
                        export(card) { image in
                            share = Share(id: report.id, image: image)
                        }
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .padding(.horizontal, 20).frame(minHeight: 48)
                            .foregroundStyle(Color.onAccent)
                            .background(Color.accentWarm, in: Capsule())
                    }
                    Button {
                        export(card, action: download)
                    } label: {
                        Label("Download", systemImage: "arrow.down.to.line")
                            .padding(.horizontal, 16).frame(minHeight: 48)
                            .foregroundStyle(.primary)
                            .background(.regularMaterial, in: Capsule())
                    }
                }
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .disabled(feed.pending.contains(report.id) || saving)
                .padding(.horizontal, 10)
                .padding(.bottom, insets.bottom + 12)
            }
    }

    private func export(_ card: ArtCard, action: (UIImage) -> Void) {
        let image = card.view().renderAsUIImage()
        guard image.cgImage != nil else {
            message = "Couldn’t prepare card"
            return
        }
        action(image)
    }

    private func download(_ image: UIImage) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            switch await PhotoSaver.save(image) {
            case .saved: message = "Saved to Photos"
            case .denied: denied = true
            case .failed: message = "Couldn’t save card"
            }
        }
    }
}

/// The preview and both export actions share the exact same photo snapshot.
struct ArtCard {
    let report: DailyInsightsReport
    let photo: UIImage?

    func view(insets: EdgeInsets? = nil) -> InsightsCardView {
        var snapshot = report
        snapshot.imageUrl = nil
        return InsightsCardView(report: snapshot, backgroundImage: photo, viewportInsets: insets)
    }
}
