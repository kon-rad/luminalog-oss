// Synthetic wire interoperability driver. No network or account access.
import Foundation

// Only the protocol signatures are needed on macOS.
enum AIServiceError: Error { case unavailable }
struct VoiceCallRecording { let fileURL: URL; let durationSeconds: Double }

@main struct Peer {
    @MainActor static func main() async throws {
        let input = try VaultJSON.parse(FileHandle.standardInput.readDataToEndOfFile())
        let key = try VaultKey(rawBytes: VaultEnvelope.decodeBase64(input["key"])!)
        let vault = input["vault"]!.stringValue!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var store = input["store"]!.objectValue!
        var offline = false
        func make() throws -> MarkdownRepository {
            try MarkdownRepository(owner: "fixture", vault: vault, generation: 3, directory: dir, unlocked: { key }) { req in
                guard req["vaultId"] == .string(vault), req["storageGeneration"] == 3,
                      req["format"] == "argo-md/1", !offline else { throw MarkdownFile.invalid }
                if req["op"] == "list" {
                    return ["keys": .array(store.keys.filter { $0.contains("/documents/") }.map(VaultJSON.string))]
                }
                let path = req["key"]!.stringValue!
                if req["op"] == "get" { return store[path]! }
                if let old = store[path] {
                    guard old["etag"] == req["ifMatch"] else { throw VaultError.preconditionFailed(key: path, status: 409) }
                } else { precondition(req["ifNoneMatch"] == "*") }
                let etag = VaultJSON.string("\"\(UUID().uuidString)\"")
                store[path] = ["bytes": req["bytes"]!, "etag": etag]
                return ["etag": etag]
            }
        }
        let repo = try make()
        if let doc = input["expectedDoc"] {
            let chats = MarkdownChats(MarkdownJournalRepository(files: repo, uid: "fixture"))
            let base = try await repo.refresh().values.first { $0.file.header["id"] == doc["id"] }!
            let rows = try MarkdownTurn.read(base.file.body)
            let expected = doc["messages"]!.arrayValue!
            precondition(base.file.assets == doc["assets"]!.arrayValue! && base.file.header["meta"] == doc["meta"])
            precondition(rows.count == expected.count)
            for (row, value) in zip(rows, expected) {
                var marker = value.objectValue!
                marker["text"] = nil
                precondition(row.marker == marker && row.text.utf8.elementsEqual(value["text"]!.stringValue!.utf8))
            }
            let id = doc["id"]!.stringValue!
            let chat = try await chats.fetchChat(id: id)
            precondition(chat?.personaId == "sage" && chat?.recordingPath == "users/fixture/audio")
            let turns = try await chats.fetchMessages(chatId: id)
            precondition(turns.count == expected.count)
            if input["append"] == true {
                offline = true
                let turn = ChatMessage(id: "swift", role: .user, text: "Swift\r\n<!--argo-message:\n",
                                       createdAt: Date(timeIntervalSince1970: 5))
                do { try await chats.appendMessage(turn, to: id); fatalError("offline append") } catch {}
                let ops = try make().pending()
                precondition(ops.count == 1)
                offline = false
                let reopened = MarkdownChats(MarkdownJournalRepository(files: try make(), uid: "fixture"))
                let restored = try await reopened.fetchMessages(chatId: id)
                precondition(restored.last == turn)
                let voice = try await reopened.createCompanionChat(kind: .voice, name: "voice", personaId: "p2",
                                                                   sharing: false, save: true)
                for i in (0..<113).reversed() {
                    try reopened.stageVoiceTurn(ChatMessage(id: "t\(i)", role: i % 2 == 0 ? .user : .assistant,
                        text: "voice \(i)\n\\<!--argo-message:📝", createdAt: Date(timeIntervalSince1970: Double(200-i)),
                        voiceSequence: i), chatId: voice.id)
                }
                let audio = dir.appendingPathComponent("synthetic.m4a")
                try Data([3, 9, 255]).write(to: audio)
                try await reopened.finishLiveCall(voice, recording: VoiceCallRecording(fileURL: audio, durationSeconds: 2))
            } else {
                let voice = try await chats.fetchAllChatsWithSource().chats.first { $0.personaId == "p2" }!
                let messages = try await chats.fetchMessages(chatId: voice.id)
                precondition(messages.count == 114 && messages.last?.id == "web-voice")
                for (i, m) in messages.prefix(113).enumerated() {
                    precondition(m.id == "t\(i)" && m.voiceSequence == i && m.text == "voice \(i)\n\\<!--argo-message:📝")
                }
                let bytes = try await repo.media(String(voice.recordingPath!.dropFirst("users/fixture/".count)))
                precondition(bytes == Data([3, 9, 255]))
                try await chats.deleteChat(id: voice.id)
                let removed = try await chats.fetchChat(id: voice.id)
                precondition(removed == nil)
            }
            FileHandle.standardOutput.write(Data(VaultJSON.object(store).encodedString().utf8))
            return
        }
        let base = try await repo.refresh().values.first!
        precondition(base.file.body.utf8.elementsEqual(input["body"]!.stringValue!.utf8))
        precondition(base.file.assets.count == 4)
        var edit = base.file
        edit.body += "Swift 📝\n"
        edit.header["updatedAtMs"] = 3
        let id = try repo.stage(edit, base: base)
        let stale = try repo.stage(nil, base: base)
        offline = true
        do { _ = try await repo.retry(id); fatalError("offline write") } catch {}
        offline = false
        let again = try make()
        let drafts = try again.pending()
        precondition(drafts.contains(id))
        _ = try await again.retry(id)
        do { _ = try await again.retry(stale); fatalError("stale write") }
        catch let conflict as MarkdownRepository.Conflict {
            precondition(conflict.current?.revision == 2 && conflict.draft.file.deleted)
        }
        let retained = try again.draft(stale)
        precondition(retained.file.deleted)
        let media = try again.attachment(Data([0, 255, 12]), name: "swift.pdf", mime: "application/pdf")
        let new = MarkdownFile(header: ["format": "argo-md/1", "kind": "entry", "id": "swift",
            "title": "Swift", "createdAtMs": 1, "updatedAtMs": 1, "assets": .array([media.asset]),
            "meta": ["custom": [1, "two"]]], body: "[web](../entries/web.md)\r\n")
        _ = try await again.retry(again.stage(new, uploads: [media.upload]))
        let journals = MarkdownJournalRepository(files: try make(), uid: "fixture")
        let models = try await journals.fetchAllEntries()
        precondition(models.count == 2)
        let ref = try journals.files.prepareMedia(Data([9, 8, 7]), name: "voice.wav", mime: "audio/wav")
        let audio = MediaItem(s3Key: "users/fixture/" + ref, kind: .audio)
        try await journals.updateContent(id: "swift", content: new.body + "native", wordCount: 2,
                                         contentEditedAt: Date(), appendedMedia: [audio])
        let data = try await make().media(ref)
        precondition(data == Data([9, 8, 7]))
        let reopened = try make().reopen()
        precondition(reopened.count == 2)
        FileHandle.standardOutput.write(Data(VaultJSON.object(store).encodedString().utf8))
    }
}
