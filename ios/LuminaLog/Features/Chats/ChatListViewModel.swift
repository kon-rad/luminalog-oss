import Foundation
import OSLog

/// Drives the Chats list (design §6): live chat history sorted by most
/// recent activity, new-chat creation, and swipe-to-delete.
@MainActor
final class ChatListViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "chat-list")

    // MARK: - Published state

    /// Loaded chats, most recent activity first.
    @Published private(set) var chats: [Chat] = []
    /// True once the first stream emission has landed (loading → settled).
    @Published private(set) var hasLoaded = false

    private let repository: ChatRepository
    private var liveTask: Task<Void, Never>?
    private var hasStarted = false

    init(chats: ChatRepository) {
        self.repository = chats
    }

    deinit {
        liveTask?.cancel()
    }

    // MARK: - Lifecycle

    private var next: String?
    private var firstIDs = Set<String>()
    private var loading = false
    private var generation = 0

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        let epoch = generation
        var iterator = repository.window(.page(before: nil)).makeAsyncIterator()
        guard let first = await iterator.next(), !Task.isCancelled, epoch == generation else { return }
        applyFirst(first)
        hasLoaded = true
        liveTask = Task { @MainActor [weak self] in
            while let page = await iterator.next() {
                guard let self, !Task.isCancelled, self.generation == epoch else { return }
                self.applyFirst(page)
            }
        }
    }

    func stop() {
        generation += 1
        liveTask?.cancel()
        hasStarted = false
        loading = false
    }

    private func applyFirst(_ page: ChatPage) {
        var older = chats.filter { !firstIDs.contains($0.id) }
        // If a new chat pushes the last row off page one, keep it when
        // page two is already visible. A deleted row inside the window drops out.
        if !older.isEmpty, let boundary = page.chats.last, page.next != nil {
            older += chats.filter {
                firstIDs.contains($0.id) && ($0.lastMessageAt, $0.id) < (boundary.lastMessageAt, boundary.id)
            }
        } else if page.next == nil {
            older = []
        }
        firstIDs = Set(page.chats.map(\.id))
        if older.isEmpty { next = page.next }
        apply(page.chats + older.filter { !firstIDs.contains($0.id) })
    }

    func loadMore(after id: String) async {
        guard hasStarted, !loading, chats.last?.id == id else { return }
        let epoch = generation
        loading = true
        defer { if generation == epoch { loading = false } }
        while let cursor = next {
            var iterator = repository.window(.page(before: cursor)).makeAsyncIterator()
            guard let page = await iterator.next(), !Task.isCancelled, epoch == generation else { return }
            next = page.next == cursor ? nil : page.next
            let ids = Set(chats.map(\.id))
            let added = page.chats.filter { !ids.contains($0.id) }
            if !added.isEmpty { apply(chats + added); return }
        }
    }

    /// Defensive sort: repositories already order by `lastMessageAt`
    /// descending, but the list owns its display invariant.
    private func apply(_ chats: [Chat]) {
        self.chats = chats.sorted { ($0.lastMessageAt, $0.id) > ($1.lastMessageAt, $1.id) }
    }

    nonisolated static func displayTitle(for chat: Chat) -> String {
        chat.title.isEmpty ? "New chat" : chat.title
    }

    // MARK: - Intents

    /// Creates a fresh text chat; the caller navigates into it. The chat is
    /// titled from its first user message later (`ChatViewModel`).
    @Published var creationError: String?

    func startTextChat(journalId: String? = nil, journalTitle: String? = nil) async -> Chat? {
        do {
            return try await repository.createChat(kind: .text, title: "New chat", journalId: journalId, journalTitle: journalTitle)
        } catch {
            creationError = error.localizedDescription
            return nil
        }
    }

    func delete(_ chat: Chat) async {
        do {
            try await repository.deleteChat(id: chat.id)
            chats.removeAll { $0.id == chat.id }
        } catch {
            Self.logger.error("delete chat failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
