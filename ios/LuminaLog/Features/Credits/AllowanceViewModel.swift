import Foundation

/// State for Menu > AI credits: the usage list with paging and its filter, and
/// the Max purchase. The allowance itself is published by
/// `AllowanceService`, which the view observes directly.
@MainActor
final class AllowanceViewModel: ObservableObject {

    enum UsageState: Equatable { case idle, loading, loaded, failed }

    /// Which calls the usage list shows.
    enum UsageFilter: String, CaseIterable, Identifiable {
        case all, asked, automatic

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "All"
            case .asked: return "You asked"
            case .automatic: return "Automatic"
            }
        }
    }

    @Published private(set) var measuredPeriod: MeasuredCreditPeriod?
    @Published private(set) var items: [AllowanceUsageItem] = []
    @Published private(set) var usageState: UsageState = .idle
    @Published private(set) var isLoadingMore = false
    @Published var filter: UsageFilter = .all
    /// Id of the product being bought, for the button's progress state.
    @Published private(set) var purchasingProductId: String?
    @Published var purchaseError: String?

    let service: AllowanceService
    private var nextBefore: Int64?

    init(service: AllowanceService) {
        self.service = service
    }

    var visibleItems: [AllowanceUsageItem] {
        switch filter {
        case .all: return items
        case .asked: return items.filter { !$0.isAutomatic }
        case .automatic: return items.filter(\.isAutomatic)
        }
    }

    var canLoadMore: Bool { nextBefore != nil && usageState == .loaded }

    /// A measured period is the complete usage-only response. These accounts
    /// have no wallet endpoint. Only fetch the wallet for other responses.
    func load() async {
        guard usageState != .loading else { return }
        await loadUsage()
        guard !Task.isCancelled, measuredPeriod == nil else { return }
        await service.refresh()
        if service.allowance != nil { await service.loadProducts() }
    }

    func loadUsage() async {
        guard usageState != .loading else { return }
        usageState = .loading
        do {
            let page = try await service.usage(before: nil)
            measuredPeriod = page.measuredPeriod
            items = page.items
            nextBefore = page.nextBefore
            usageState = .loaded
        } catch {
            measuredPeriod = nil
            usageState = .failed
        }
    }

    func loadMore() async {
        guard let before = nextBefore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await service.usage(before: before)
            let known = Set(items.map(\.id))
            items.append(contentsOf: page.items.filter { !known.contains($0.id) })
            nextBefore = page.nextBefore
        } catch {
            // Keep what is already listed; the button stays for another try.
        }
    }

    func purchase(_ product: SubscriptionProduct) async {
        guard purchasingProductId == nil else { return }
        purchasingProductId = product.id
        purchaseError = nil
        defer { purchasingProductId = nil }
        do {
            try await service.purchase(product)
        } catch {
            purchaseError = "The purchase did not complete. Please try again."
        }
    }

    /// Human-readable label for a server feature key; unknown keys are tidied
    /// so new credit usage items (image, music, video, etc.) show cleanly without
    /// waiting for an app update.
    static func featureTitle(_ feature: String) -> String {
        switch feature {
        case "chat": return "Journal chat"
        case "companion_chat": return "Companion chat"
        case "companion_voice": return "Companion voice call"
        case "companion_video": return "Premium persona video"
        case "companion_image": return "Companion image"
        case "voice_turn", "voice": return "Voice call"
        case "voice_speech", "speech": return "Hosted voice"
        case "rag_index", "index": return "Search indexing"
        case "rag_search", "search", "search_plan": return "Search"
        case "transcription": return "Audio transcription"
        case "handwriting": return "Handwriting transcription"
        case "summary": return "Entry summary"
        case "info_answer": return "Information request"
        case "entry_ai": return "Entry insights"
        case "entry_map": return "Entry map"
        case "user_facts", "facts": return "Memory"
        case "daily_prompt": return "Daily prompts"
        case "daily_report": return "Daily report"
        case "daily_encouragements": return "Daily encouragements"
        case "daily_mirror": return "Mirror echoes"
        case "life_story": return "Life story"
        case "image_generation": return "Image generation"
        case "music_generation": return "Music generation"
        case "video_generation": return "Video generation"
        default:
            let words = feature.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            guard let first = words.first else { return "AI" }
            return first.uppercased() + words.dropFirst()
        }
    }
}
