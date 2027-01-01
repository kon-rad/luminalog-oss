import SwiftUI
import UIKit

/// Generates (or shows the cached) daily insights report and renders the
/// shareable card. Sharing rasterizes the card to an image.
struct DailyInsightsReportView: View {
    let ai: AIService
    let reports: DailyReportRepository
    let date: String?            // nil = today
    let failedReports: FailedReportStore
    /// Called after the report is deleted; caller should remove it from its list.
    var onDeleted: (() -> Void)? = nil
    /// When set, the view renders this exact report and skips the load/generate
    /// path. Used by the DEBUG-only dev tool to preview an in-memory card that
    /// isn't (uniquely) persisted by date.
    var preloadedReport: DailyInsightsReport? = nil
    /// When true, the initial load forces a brand-new generation instead of
    /// returning the day's cached report — used by the "Generate new" card.
    var initialForce: Bool = false

    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .loading
    @State private var failureKind: FailureKind = .generic
    @State private var shareImage: ShareableImage?
    /// Pre-loaded background photo — required so ImageRenderer captures it synchronously.
    @State private var backgroundImage: UIImage?
    @State private var showArtGallery = false
    @State private var showDeleteConfirmation = false
    @State private var showCancelConfirmation = false
    @State private var loadTask: Task<Void, Never>?
    @State private var showFirstFailure = false

    enum Phase { case loading, loaded(DailyInsightsReport), failed }
    /// Distinguishes a genuine generation failure from "there's simply nothing to
    /// reflect on today" (server returns 409 when the day has no shareable entries).
    enum FailureKind { case generic, noEntries }

    /// A concrete saved report (opened from a feed card) can be deleted; the
    /// generate/retry flow (date only, no preloaded report) cannot.
    private var canDelete: Bool { preloadedReport != nil }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.appBackground.ignoresSafeArea()
            switch phase {
            case .loading: loading
            case .failed: failure
            case .loaded(let report):
                ScrollView {
                    VStack(spacing: Spacing.m) {
                        InsightsCardView(report: report, backgroundImage: backgroundImage)
                            .frame(maxWidth: .infinity, alignment: .center)
                        ReportCardShareBar(
                            makeImage: {
                                InsightsCardView(report: report, backgroundImage: backgroundImage)
                                    .renderAsUIImage()
                            },
                            caption: ShareCopy.reportCardCaption,
                            onShareSheet: { shareImage = ShareableImage(image: $0) }
                        )
                        // Reset the bar (and its cached render) once the background
                        // photo loads, so a card shared early isn't missing its image.
                        .id(backgroundImage != nil)
                        .padding(.horizontal, Spacing.m)
                        if canDelete {
                            Button(role: .destructive) {
                                showDeleteConfirmation = true
                            } label: {
                                Label("Delete Reflection", systemImage: "trash")
                                    .font(.uiBody.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 48)
                            }
                            .buttonStyle(HomeActionButtonStyle(kind: .danger))
                            .padding(.horizontal, Spacing.m)
                        }
                    }
                    .padding(.vertical, Spacing.m)
                }
                .task(id: report.imageUrl?.absoluteString) {
                    await loadBackgroundImage(from: report.imageUrl)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Button { showArtGallery = true } label: {
                    Label("View art gallery", systemImage: "paintpalette")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.accentText)
                        .frame(minHeight: 44)
                }
                .padding(.leading, Spacing.m)
                Spacer()
                closeButton
            }
            .background(Color.appBackground)
        }
        .fullScreenCover(isPresented: $showArtGallery) {
            ArtFeedView(repository: reports) { showArtGallery = false }
        }
        .sheet(item: $shareImage) { item in
            ActivityView(items: [item.image, ShareCopy.reportCardCaption])
        }
        .alert("Delete Reflection", isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                Task {
                    if let id = preloadedReport?.id { try? await reports.deleteReport(id: id) }
                    onDeleted?()
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This daily reflection will be permanently deleted and cannot be recovered.")
        }
        .confirmationDialog("Cancel this reflection?", isPresented: $showCancelConfirmation) {
            Button("Cancel and delete generation", role: .destructive) {
                guard case .loading = phase else { return }
                loadTask?.cancel()
                failedReports.clear(date ?? Self.todayKey())
                dismiss()
            }
            Button("Keep generating", role: .cancel) {}
        } message: {
            Text("This unfinished reflection will be removed. You can generate it again later.")
        }
        // Presenting history can hide this view. Keep the original request alive
        // and never force a second generation when returning from the gallery.
        .onAppear { if loadTask == nil { startLoad(force: initialForce) } }
        .onDisappear { if !showArtGallery { loadTask?.cancel() } }
    }

    private var closeButton: some View {
        Button {
            if case .loading = phase { showCancelConfirmation = true }
            else { dismiss() }
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.title2)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.textSecondary)
                .padding(Spacing.m)
        }
        .accessibilityLabel("Close")
    }

    private var loading: some View {
        VStack(spacing: Spacing.m) {
            ProgressView().tint(Color.accentWarm)
            Text("Generating today's insights…").font(.uiBody).foregroundStyle(Color.textSecondary)
            Button("Cancel generation") { showCancelConfirmation = true }
                .buttonStyle(HomeActionButtonStyle(kind: .outline))
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    @ViewBuilder private var failure: some View {
        VStack(spacing: Spacing.m) {
            switch failureKind {
            case .generic:
                if showFirstFailure {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle).foregroundStyle(Color.accentWarm)
                    Text("Couldn't generate your report.")
                        .font(.uiBody).foregroundStyle(Color.textPrimary)
                } else {
                    Text("Your reflection isn't ready yet.")
                        .font(.uiBody).foregroundStyle(Color.textPrimary)
                }
                Button("Try again") { startLoad(force: true) }
                    .buttonStyle(HomeActionButtonStyle(kind: .filled))
            case .noEntries:
                Image(systemName: "square.and.pencil")
                    .font(.largeTitle).foregroundStyle(Color.accentWarm)
                Text("Nothing to reflect on yet today.")
                    .font(.uiBody.weight(.semibold)).foregroundStyle(Color.textPrimary)
                Text("Write a journal entry first, then generate your insights.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func startLoad(force: Bool = false) {
        loadTask?.cancel()
        loadTask = Task { await load(force: force) }
    }

    private func load(force: Bool = false) async {
        if let preloadedReport {
            phase = .loaded(preloadedReport); return
        }
        phase = .loading
        let key = date ?? Self.todayKey()
        if !force, let cached = try? await reports.report(for: key) {
            guard !Task.isCancelled else { return }
            failedReports.clear(key)
            phase = .loaded(cached); return
        }
        guard !Task.isCancelled else { return }
        // Keep the date before starting the request so an interrupted app launch
        // can reconstruct the same report without storing journal plaintext.
        failedReports.record(key)
        do {
            let report = try await ai.generateDailyReport(date: date, force: force)
            try Task.checkCancellation()
            failedReports.clear(key)
            phase = .loaded(report)
            // A new report was saved — tell Home's feed to reload so it shows.
            NotificationCenter.default.post(name: .dailyReportGenerated, object: nil)
        } catch {
            guard !Task.isCancelled else { return }
            // 409 = the day has no shareable entries yet. That isn't a failed
            // generation, so don't leave an error card on the home feed for it —
            // just show the friendly "nothing to reflect on" state.
            if case ProxyAPIError.httpError(409, _) = error {
                failedReports.clear(key)
                failureKind = .noEntries
            } else {
                showFirstFailure = !failedReports.hasSeen(key)
                failedReports.record(key)
                failedReports.markSeen(key)
                failureKind = .generic
            }
            phase = .failed
        }
    }

    private func loadBackgroundImage(from url: URL?) async {
        if let img = await CardImageLoader.load(url) { backgroundImage = img }
    }

    static func todayKey() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }
}

/// Wrapper so a UIImage can drive `.sheet(item:)`.
private struct ShareableImage: Identifiable { let id = UUID(); let image: UIImage }

/// The visual card: darkened themed photo behind the content, everything
/// centered vertically and horizontally. Footer sits directly below the stats row.
struct InsightsCardView: View {
    let report: DailyInsightsReport
    /// Pre-loaded UIImage for the background; required for ImageRenderer to capture it synchronously.
    var backgroundImage: UIImage? = nil
    /// Only the gallery supplies insets. The standalone image keeps its fixed canvas.
    var viewportInsets: EdgeInsets? = nil

    var body: some View {
        // Exports use a 320×692 canvas. The header sits at the top-left, the gem/haiku is
        // the centered hero, and the stats sit de-emphasized near the bottom. The
        // background photo + gradient are applied via `.background` so scaledToFill
        // cannot push layout.
        VStack(alignment: .leading, spacing: 0) {
            // Header — top-left, compact.
            VStack(alignment: .leading, spacing: 3) {
                Text("DAILY INSIGHTS").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(label).kerning(2)
                Text(formattedDate).font(.captionText.weight(.semibold))
                    .foregroundStyle(ink.opacity(0.9))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: Spacing.l)

            // Hero — the gem/haiku, centered and prominent.
            gemHero

            Spacer(minLength: Spacing.l)

            emotionBars
                .padding(.bottom, Spacing.m)

            statsRow
            footer
                .padding(.top, Spacing.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.l)
        .padding(viewportInsets ?? EdgeInsets())
        .frame(width: viewportInsets == nil ? 320 : nil, height: viewportInsets == nil ? 692 : nil)
        .foregroundStyle(ink)
        .background {
            ZStack {
                background
                if hasPhoto {
                    // Photo: Color.plate scrim keeps white text legible on any image.
                    LinearGradient(colors: [Color.plate.opacity(0.55), Color.plate.opacity(0.9)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: viewportInsets == nil ? CornerRadius.xLarge : 0, style: .continuous))
        .overlay {
            if viewportInsets == nil {
                RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous)
                    .stroke(Color.line, lineWidth: 1)
            }
        }
        // ImageRenderer sits outside the app's themed root, so pin the scheme.
        .environment(\.colorScheme, AppearanceStore.shared.activeTheme.isDark ? .dark : .light)
    }

    /// A photo behind the card needs the dark plate scrim and white text; with no
    /// photo the card is a plain themed surface.
    private var hasPhoto: Bool { backgroundImage != nil || report.imageUrl != nil }
    private var label: Color { hasPhoto ? .accentWarm : .accentText }
    private var ink: Color { hasPhoto ? .white : .textPrimary } // fixed: text over a photo
    private var inkSecondary: Color { hasPhoto ? .white.opacity(0.75) : .textSecondary } // fixed: text over a photo

    @ViewBuilder private var background: some View {
        if let img = backgroundImage {
            // Use the synchronously-available UIImage so ImageRenderer captures it.
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        } else if let url = report.imageUrl {
            AsyncImage(url: url) { img in
                img.resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } placeholder: {
                gradient
            }
        } else {
            gradient
        }
    }
    private var gradient: some View {
        LinearGradient(colors: [Color.appBackground, Color.cardBackground],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// "Thursday, June 25, 2026" from the report's `yyyy-MM-dd` date; falls back
    /// to the raw stored value if it ever fails to parse.
    private var formattedDate: String {
        let parser = DateFormatter()
        parser.calendar = Calendar(identifier: .gregorian)
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let day = parser.date(from: report.date) else { return report.date }
        let out = DateFormatter()
        out.dateFormat = "EEEE, MMMM d, yyyy"
        return out.string(from: day)
    }

    /// The gem/haiku hero — centered, in the larger serif face used for
    /// reflective content, with generous line spacing so it reads like a poem.
    private var gemHero: some View {
        VStack(alignment: .center, spacing: Spacing.s) {
            Text("A GEM").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(label).kerning(3)
            Text(report.gem)
                .lineLimit(report.gem.split(separator: "\n").count == 3 ? 3 : nil)
                .minimumScaleFactor(0.65)
                .font(.system(.title2, design: .serif))
                .foregroundStyle(ink)
                .lineSpacing(6)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var statsRow: some View {
        HStack(spacing: Spacing.m) {
            stat("\(report.wordsToday.formatted())", "words today")
            stat("\(report.totalWords.formatted())", "total words")
        }
        .frame(maxWidth: .infinity)
    }
    /// De-emphasized stat: no filled box, smaller value, faint label.
    private func stat(_ v: String, _ l: String, systemImage: String? = nil) -> some View {
        VStack(spacing: 1) {
            HStack(spacing: 3) {
                if let systemImage {
                    Image(systemName: systemImage).font(.captionText.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(v).font(.captionText.weight(.semibold))
            }
            .foregroundStyle(ink.opacity(0.9))
            .accessibilityElement(children: .combine)
            Text(l.uppercased()).font(.system(size: 8)).kerning(0.5)
                .foregroundStyle(inkSecondary)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var emotionBars: some View {
        if DevFlags.emotionDetection && !report.emotions.isEmpty {
            VStack(alignment: .center, spacing: 6) {
                ForEach(report.emotions, id: \.name) { e in
                    HStack(spacing: 8) {
                        Text(e.name).font(.captionText).frame(width: 90, alignment: .leading)
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous).fill(hasPhoto ? Color.white.opacity(0.18) : Color.textSecondary.opacity(0.22)) // fixed: bar track over a photo
                                .overlay(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous).fill(Color.accentWarm)
                                        .frame(width: geo.size.width * min(1, max(0, e.score)))
                                }
                        }.frame(height: 7)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// Footer sits directly below the stats row in the content flow.
    private var footer: some View {
        HStack(alignment: .center, spacing: Spacing.s) {
            Image("LogoIcon")
                .resizable()
                .scaledToFill()
                .frame(width: 34, height: 34)
                .clipShape(Circle())
                .overlay(Circle().stroke(hasPhoto ? Color.white.opacity(0.25) : Color.line, lineWidth: 1)) // fixed: stroke over a photo
            VStack(alignment: .leading, spacing: 1) {
                Text("myargoquest.com").font(.captionText.weight(.semibold)).kerning(1)
                Text("journaling companion").font(.system(size: 9))
                    .foregroundStyle(inkSecondary)
            }
        }
    }
}

extension View {
    /// Rasterize a view to a UIImage at 3x for sharing.
    @MainActor func renderAsUIImage() -> UIImage {
        let renderer = ImageRenderer(content: self)
        renderer.scale = 3
        return renderer.uiImage ?? UIImage()
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
