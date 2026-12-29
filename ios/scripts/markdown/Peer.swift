// Synthetic wire interoperability driver. No network or account access.
import Foundation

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
