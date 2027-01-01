import SwiftUI

struct VideoBudget {
    let rate: Int
    private(set) var spent = 0

    // Round each successful phrase up to one thousandth of a credit.
    mutating func reserve(samples: Int) -> Int? {
        guard (1...1000).contains(rate), (1...288000).contains(samples) else { return nil }
        let units = (samples * rate + 1439) / 1440
        guard spent + units <= rate * 1000 else { return nil }
        spent += units
        return units
    }
}

@MainActor final class PersonaVideo: ObservableObject {
    private struct Quote: Decodable { let creditsPerMinute: Int }
    private struct Render: Encodable {
        let personaId: String
        let creditsPerMinute: Int
        let pcm: Data
        let operation = UUID().uuidString
        let confirmed = true
        let action = "render"
    }
    private struct Result: Decodable { let frames: [Data]; let credits: Double }
    private let path = "/v1/ai/persona-video"
    private var budget: VideoBudget?
    private var epoch = 0
    private var playback: Task<Void, Never>?
    private var pending: Task<Result, Error>?
    @Published var frame: UIImage?
    @Published var status = ""
    @Published var quote: Int?
    @Published var enabled = false
    @Published var checking = false

    func requestPrice(api: ProxyAPIClient, chat: Chat) async {
        guard let id = chat.personaId, !checking else { return }
        checking = true
        defer { checking = false }
        let ticket = epoch
        do {
            let result: Quote = try await ProxyAPIClient.$retrievalAccount.withValue(chat.userId) {
                try await api.post(path: path, body: ["action":"quote", "personaId":id])
            }
            guard ticket == epoch, !Task.isCancelled else { return }
            guard (1...1000).contains(result.creditsPerMinute) else { throw URLError(.badServerResponse) }
            quote = result.creditsPerMinute
            status = ""
        } catch {
            if epoch == ticket { status = "Premium unavailable. Standard is active." }
        }
    }

    func confirm(rate: Int) {
        budget = VideoBudget(rate: rate)
        enabled = true
        quote = nil
        status = ""
    }

    func interrupt() {
        epoch += 1
        pending?.cancel()
        playback?.cancel()
        frame = nil
    }

    func disable(_ message: String = "") {
        interrupt()
        budget = nil
        quote = nil
        enabled = false
        status = message
    }

    func prepare(samples: [Float], api: ProxyAPIClient, chat: Chat) async -> [Data] {
        guard enabled, let id = chat.personaId, let rate = budget?.rate else { return [] }
        guard let units = budget?.reserve(samples: samples.count) else {
            disable("Limit reached or phrase too long. Using Standard.")
            return []
        }
        let ticket = epoch
        let words = samples.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
        let request = Render(personaId: id, creditsPerMinute: rate, pcm: words.withUnsafeBytes { Data($0) })
        let task = Task<Result, Error> {
            try await ProxyAPIClient.$retrievalAccount.withValue(chat.userId) {
                try await api.post(path: path, body: request)
            }
        }
        pending = task
        defer { if epoch == ticket { pending = nil } }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard ticket == epoch, !Task.isCancelled else { return [] }
            guard result.credits == Double(units) / 1000, !result.frames.isEmpty,
                  result.frames.count <= 320 else { throw URLError(.badServerResponse) }
            return result.frames
        } catch {
            if epoch == ticket {
                if case ProxyAPIError.httpError(402, _) = error {
                    disable("Insufficient credits. Using Standard.")
                } else { disable("Premium unavailable. Using Standard.") }
            }
            return []
        }
    }

    func show(_ frames: [Data], samples: Int) {
        playback?.cancel()
        guard enabled, !frames.isEmpty, samples > 0 else { frame = nil; return }
        let start = CACurrentMediaTime()
        let duration = Double(samples) / 24000
        playback = Task { [weak self] in
            while !Task.isCancelled {
                let index = Int((CACurrentMediaTime() - start) * Double(frames.count) / duration)
                guard frames.indices.contains(index) else { break }
                self?.frame = UIImage(data: frames[index])
                let deadline = start + duration * Double(index + 1) / Double(frames.count)
                try? await Task.sleep(for: .seconds(max(0.001, deadline - CACurrentMediaTime())))
            }
            if !Task.isCancelled { self?.frame = nil }
        }
    }
}

struct VideoTierControl: View {
    @ObservedObject var video: PersonaVideo
    let check: () async -> Void
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(spacing: 2) {
            Button {
                if video.enabled { video.disable() } else { Task { await check() } }
            } label: {
                Label(video.enabled ? "Premium · Switch to Standard" : "Standard · Check Premium price",
                      systemImage: "video").font(.subheadline).frame(minHeight: 44)
            }.disabled(video.checking || reduce)
            if !video.status.isEmpty { Text(video.status).font(.caption).foregroundStyle(Color.textSecondary) }
        }
        .alert("Enable Premium video?", isPresented: Binding(get: { video.quote != nil },
            set: { if !$0 { video.quote = nil } }), presenting: video.quote) { rate in
            Button("Use Premium") { video.confirm(rate: rate) }
            Button("Cancel", role: .cancel) {}
        } message: { rate in
            Text("The video renderer receives the portrait and spoken AI replies, which can include journal details. \(rate) credits per rendered minute, rounded up to 0.001 per phrase. Maximum \(rate) credits this activation. AI and speech usage are separate.")
        }
        .onDisappear { video.disable() }
        .onChange(of: scene) { _, phase in if phase != .active { video.disable() } }
        .onChange(of: reduce) { _, value in if value { video.disable() } }
    }
}
