import SwiftUI
import PhotosUI

struct ChatImageBubble: View {
    @EnvironmentObject private var services: AppServices
    let ref: String
    let owner: String
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("Generated image")
            } else if failed {
                Text("Image unavailable").foregroundStyle(Color.textSecondary)
            } else { ProgressView().frame(maxWidth: .infinity) }
        }.task(id: ref) {
            image = nil
            failed = false
            if let media = services.media as? ProxyMediaUploader,
               let data = try? await media.chatImage(ref, owner: owner), !Task.isCancelled {
                image = UIImage(data: data)
            }
            failed = image == nil
        }
    }
}

struct ChatImageSheet: View {
    private struct Portrait: Codable { let index: Int; let digest: String }
    private struct Preview: Decodable { let image: Data; let digest: String; let count: Int }
    private struct Request: Encodable {
        let tool: String
        let chatId: String
        let personaId: String
        var inputs: Int?
        var index: Int?
        var confirmed: Bool?
        var operation: String?
        var prompt: String?
        var credits: Double?
        var portrait: Portrait?
        var photo: Data?
    }
    private struct ResultImage: Decodable { let image: Data; let model: String }
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: ChatViewModel
    let chat: Chat
    @State var prompt: String
    @State private var picker: PhotosPickerItem?
    @State private var photo: Data?
    @State private var preview: Preview?
    @State private var index = 0
    @State private var busy = false
    @State private var picking = false
    @State private var error: String?
    @State private var result: ResultImage?
    @State private var message: ChatMessage?
    @State private var checkingStatus = false
    @State private var operation = UUID().uuidString
    private struct Quote: Decodable { let credits: Double }
    @State private var quote: Quote?
    @State private var quotedCount = -1
    private var inputs: Int { (photo == nil ? 0 : 1) + (preview == nil ? 0 : 1) }
    private var action: String {
        if checkingStatus { return "Check previous request" }
        if result != nil { return "Retry saving without charge" }
        guard let quote, quotedCount == inputs else { return "Check availability" }
        return "Generate for " + quote.credits.formatted() + " AI credits"
    }
    private let path = "/v1/ai/chat/image"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Describe the scene", text: $prompt, axis: .vertical)
                            .lineLimit(3...8).textFieldStyle(.roundedBorder)
                        if let preview {
                            thumbnail(preview.image)
                            Button("Remove portrait") { self.preview = nil; index = 0 }
                            if preview.count > 1 {
                                Button("Next portrait (\(index + 1) of \(preview.count))") {
                                    loadPortrait((index + 1) % preview.count)
                                }
                            }
                        } else {
                            Button("Choose companion portrait") { loadPortrait(0) }
                        }
                        if let photo {
                            thumbnail(photo)
                            Button("Remove my photo") { self.photo = nil; picker = nil }
                        } else {
                            PhotosPicker("Choose my photo", selection: $picker, matching: .images)
                        }
                    }.disabled(busy || picking || result != nil || checkingStatus)
                    Text("Argo sends this prompt and only the references shown here to Venice AI for processing. Venice lists these models as private with zero data retention. The result is encrypted in your journal. Only use photos you have permission to share.")
                        .font(.footnote).foregroundStyle(Color.textSecondary)
                    if let error { Text(error).foregroundStyle(.red) }
                    if busy || picking { ProgressView().frame(maxWidth: .infinity) }
                    Button(action) {
                        guard quotedCount == inputs, quote != nil else {
                            Task { await updateQuote() }
                            return
                        }
                        busy = true
                        Task { await generate() }
                    }.buttonStyle(.borderedProminent)
                        .disabled(busy || picking || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || prompt.utf16.count > 1200)
                }.frame(maxWidth: 560).padding().padding(.bottom, AppTabBar.scrollBottomPadding)
            }.background(Color.appBackground)
                .navigationTitle("Create image").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) } }
                .interactiveDismissDisabled(busy)
                .task(id: inputs) { await updateQuote() }
                .task(id: picker) {
                    guard let picker else { return }
                    picking = true
                    defer { picking = false }
                    guard let data = try? await picker.loadTransferable(type: Data.self),
                          !Task.isCancelled, data.count <= 25_000_000,
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: 1280
                          ] as CFDictionary),
                          let clean = UIImage(cgImage: small).jpegData(compressionQuality: 0.85), clean.count <= 2_000_000
                    else { error = "Choose a smaller photo."; self.picker = nil; return }
                    photo = clean
                    error = nil
                }
        }
    }

    @ViewBuilder private func thumbnail(_ data: Data) -> some View {
        if let image = UIImage(data: data) {
            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 185)
        }
    }

    private func updateQuote() async {
        let count = inputs
        quote = nil
        do {
            let api = try await checkedAPI()
            let price: Quote = try await api.post(path: path, body: Request(tool: "quote",
                chatId: chat.id, personaId: chat.personaId ?? "", inputs: count))
            guard !Task.isCancelled, inputs == count else { return }
            quote = price
            quotedCount = count
            error = nil
        } catch {
            if !Task.isCancelled { self.error = "Private image generation is unavailable for this selection." }
        }
    }

    private func loadPortrait(_ next: Int) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let api = try await checkedAPI()
                let item: Preview = try await api.post(path: path, body: Request(tool: "preview",
                    chatId: chat.id, personaId: chat.personaId ?? "", index: next))
                guard UIImage(data: item.image) != nil else { throw CancellationError() }
                preview = item
                index = next
                error = nil
            } catch { self.error = "This portrait is unavailable." }
        }
    }

    private func checkedAPI() async throws -> ProxyAPIClient {
        try await model.prepareImage()
        guard let api = services.api, services.auth.currentUserId == chat.userId,
              services.keys.ownerID == chat.userId, services.keys.currentDataKey != nil,
              services.consentStore.hasConsentedAI else { throw CancellationError() }
        return api
    }

    // Never repeat an ambiguous paid call or upload the references to check its status.
    private func reconcile() async {
        struct Status: Decodable { let state: String }
        checkingStatus = true
        do {
            let api = try await checkedAPI()
            let status: Status = try await api.post(path: path, body: Request(tool: "status",
                chatId: chat.id, personaId: chat.personaId ?? "", operation: operation))
            switch status.state {
            case "paid": error = "Generation completed and was charged, but the image didn’t reach this device. The server keeps no copy."
            case "pending": error = "Generation is still pending. Check again in two minutes."
            case "failed":
                error = "Generation failed. Your credits were released."
                operation = UUID().uuidString
                checkingStatus = false
            default:
                error = "No reservation found. Retrying will reuse the same request ID."
                checkingStatus = false
            }
        } catch { self.error = "Couldn’t verify the charge. Check again when connected." }
    }

    private func generate() async {
        defer { busy = false }
        if checkingStatus { await reconcile(); return }
        do {
            let api = try await checkedAPI()
            guard let media = services.media as? ProxyMediaUploader else { throw CancellationError() }
            if result == nil {
                let body = Request(tool: "generate_image", chatId: chat.id, personaId: chat.personaId ?? "",
                    confirmed: true, operation: operation, prompt: prompt, credits: quote?.credits,
                    portrait: preview.map { Portrait(index: index, digest: $0.digest) }, photo: photo)
                result = try await api.post(path: path, body: body)
            }
            guard let result else { throw CancellationError() }
            if message == nil {
                var reply = ChatMessage(id: operation, role: .assistant, text: prompt)
                reply.imageRef = try await media.storeChatImage(result.image, owner: chat.userId)
                message = reply
            }
            if let message { try await model.saveImage(message, owner: chat.userId) }
        } catch ProxyAPIError.httpError(402, _) {
            error = "You don’t have enough AI credits."
        } catch ProxyAPIError.httpError(409, _) {
            await reconcile()
        } catch {
            if result == nil { await reconcile() }
            else { self.error = "Couldn’t save the image. Retry saving here." }
        }
    }
}
