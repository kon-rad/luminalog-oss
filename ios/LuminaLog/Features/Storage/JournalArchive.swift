import Foundation
import SwiftUI
import CryptoKit

struct JournalArchiveSection: View {
    let router: VaultBackendRouter
    @State private var job: Task<Void, Never>?
    @State private var detail = ""
    @State private var result: URL?
    @State private var lockedDuringExport = false
    @State private var confirm = false

    @State private var prepare = false
    var body: some View {
        ThemedSection(header: "Export journal") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Save entries, conversations and available media as a readable ZIP. Anyone with the file can read it.")
                    .font(.footnote)
                if let job {
                    ProgressView().frame(maxWidth: .infinity)
                    Text("Argo keeps the screen awake. Stay here and leave your iPhone unlocked.").font(.footnote)
                    Button("Cancel") { job.cancel() }
                } else if let result {
                    ShareLink(item: result) { Label("Share or Save to Files", systemImage: "square.and.arrow.up") }
                    Button("Remove temporary ZIP") { clear() }
                } else {
                    Button { confirm = true } label: {
                        Label("Export Markdown and media", systemImage: "archivebox")
                    }
                }
                if job == nil && result == nil {
                    Button { prepare = true } label: {
                        Label("Prepare Markdown migration", systemImage: "icloud.and.arrow.up")
                    }
                    .confirmationDialog("Prepare an encrypted copy for this account?", isPresented: $prepare) {
                        Button("Prepare encrypted copy") {
                            job = Task {
                                let idle = UIApplication.shared.isIdleTimerDisabled
                                UIApplication.shared.isIdleTimerDisabled = true
                                defer { UIApplication.shared.isIdleTimerDisabled = idle; job = nil }
                                do {
                                    detail = "Checking sync…"
                                    let summary = try await JournalArchive.prepareCopy(router: router) { detail = $0 }
                                    detail = summary
                                } catch {
                                    detail = Task.isCancelled ? "Stopped. Current storage unchanged." :
                                        "Copy unconfirmed. Current storage unchanged. Unlock, finish syncing and retry. Last step: " + detail
                                }
                            }
                        }
                    } message: {
                        Text("Keep Argo open. Copies entries, chats and available media to encrypted cloud storage. Missing legacy files are counted. Your journal keeps using current storage.")
                    }
                }
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            .padding()
        }
        .confirmationDialog("Create an unencrypted copy?", isPresented: $confirm) {
            Button("Create ZIP") {
                lockedDuringExport = false
                job = Task {
                    defer { job = nil }
                    do {
                        detail = "Checking sync…"
                        let archive = try await JournalArchive.withScreenAwake {
                            try await JournalArchive.create(router: router) { detail = $0 }
                        }
                        result = archive.url
                        detail = archive.summary
                    } catch {
                        if lockedDuringExport {
                            detail = "Export stopped when iPhone locked. Unlock and start again. Keep Storage open."
                        } else {
                            detail = Task.isCancelled ? "Export cancelled." :
                                "Export stopped. Check storage and sync, then retry. Last step: " + detail
                        }
                    }
                }
            }
        } message: {
            Text("Argo will keep the screen awake. Leave Storage open and do not lock your iPhone until the ZIP is ready. Missing legacy media will be listed separately. Save the ZIP somewhere private.")
        }
        .onDisappear { job?.cancel(); clear() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            lockedDuringExport = job != nil
            job?.cancel()
            clear()
        }
    }
    private func clear() {
        if let result { try? FileManager.default.removeItem(at: result.deletingLastPathComponent()) }
        result = nil
        detail = ""
    }
}

enum JournalArchive {
    @MainActor static func withScreenAwake<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        let app = UIApplication.shared
        let previous = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
        defer { app.isIdleTimerDisabled = previous }
        return try await operation()
    }

    struct Result { let url: URL; let summary: String }

    static func extract(_ url: URL, ref: VaultMediaRef, key: VaultKey, directory: URL,
                        document: Bool) async throws -> VaultJSON {
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let n = ref.bytes, size != n { throw MarkdownFile.invalid }
        if let sha = ref.sha256, try MarkdownMediaIO.hash(url) != sha { throw MarkdownFile.invalid }
        let plain = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: plain) }
        try MediaCipher(key: key.symmetricKey).decryptFile(at: url, to: plain)
        let data = document ? try DocumentFile.unpack(plain) : plain
        defer { if document { try? FileManager.default.removeItem(at: data.deletingLastPathComponent()) } }
        let digest = try MarkdownMediaIO.hash(data)
        let dest = directory.appendingPathComponent(digest)
        let bytes = try data.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let bytes else { throw MarkdownFile.invalid }
        if !FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.moveItem(at: data, to: dest) }
        return ["digest": .string(digest), "bytes": .int(bytes), "name": .string(document ? data.lastPathComponent : digest),
                "mime": "application/octet-stream"]
    }

    static func project(_ record: VaultRecord, state: VaultState, key: VaultKey,
                        assets: [String: VaultJSON], skipped: Set<String>) throws -> MarkdownFile {
        let entry = record.type == VaultRecordType.entry
        var source = record.json
        source["fields"] = nil
        source["prompts"] = nil
        var fields = VaultJSONObject()
        for (name, value) in record.fields { fields[name] = .string(try key.open(value)) }
        let title = fields["title"] ?? ""
        fields["title"] = nil
        var body = ""
        var meta = VaultJSONObject()
        var media = VaultJSONObject()
        var linked = [VaultJSON]()
        var omitted = [VaultJSON]()
        func collect(_ row: VaultRecord) throws {
            for ref in VaultState.mediaRefs(of: row) where media[ref.ref] == nil {
                if skipped.contains(ref.ref) { omitted.append(.string(ref.ref)); continue }
                guard let asset = assets[ref.ref] else { throw MarkdownFile.invalid }
                linked.append(asset)
                media[ref.ref] = asset["digest"]
            }
        }
        try collect(record)
        if entry {
            body = fields["content"]?.stringValue ?? ""
            fields["content"] = nil
            meta["prompts"] = .array(try record.prompts.map { .string(try key.open($0)) })
        } else {
            guard let count = record.batchCount, count >= 0, count <= state.latest.count else { throw MarkdownFile.invalid }
            var batches = [VaultJSON]()
            for i in 0..<count {
                let id = VaultRecord.messagesBatchId(conversationId: record.id, batch: i)
                guard let row = state.liveRecord(id: id), row.type == VaultRecordType.messages,
                      row.conversationId == record.id, row.batch == i,
                      let turns = row.json["messages"]?.arrayValue else { throw MarkdownFile.invalid }
                try collect(row)
                var batch = row.json
                batch["messages"] = nil
                batches.append(["fields": .object(batch), "count": .int(turns.count)])
                for turn in turns {
                    guard var info = turn.objectValue, let sealed = VaultSealedField(json: info["text"]) else { throw MarkdownFile.invalid }
                    var marker = VaultJSONObject()
                    for name in ["id", "atMs", "author"] { marker[name] = info[name]; info[name] = nil }
                    info["text"] = nil
                    func open(_ value: VaultJSON) throws -> VaultJSON {
                        if value.isNull { return value }
                        guard let field = VaultSealedField(json: value) else { throw MarkdownFile.invalid }
                        return .string(try key.open(field))
                    }
                    for name in ["modelUsage", "promptDetails"] {
                        if let value = info[name] { info[name] = try open(value) }
                    }
                    info["sources"] = .array(try (info["sources"]?.arrayValue ?? []).map { value in
                        guard var item = value.objectValue else { throw MarkdownFile.invalid }
                        for name in ["snippet", "title"] {
                            if let field = item[name] { item[name] = try open(field) }
                        }
                        return .object(item)
                    })
                    marker["meta"] = .object(info)
                    body += MarkdownTurn(marker: marker, text: try key.open(sealed)).block()
                }
            }
            meta["batches"] = .array(batches)
            _ = try MarkdownTurn.read(body)
        }
        let links = linked.compactMap { $0["digest"]?.stringValue }.map { "[Attachment](../assets/\($0))" }
        if entry && !links.isEmpty {
            let suffix = "\n\n## Attachments\n\n" + links.joined(separator: "\n\n")
            meta["generatedSuffix"] = .string(suffix)
            body += suffix
        } else if !entry { meta["assetLinks"] = .array(links.map { .string($0) }) }
        meta["source"] = .object(source)
        meta["extra"] = .object(fields)
        meta["media"] = .object(media)
        if !omitted.isEmpty { meta["missingMedia"] = .array(omitted) }
        return MarkdownFile(header: ["format":"argo-md/1", "kind": entry ? "entry" : "conversation",
            "id": .string(record.id), "title": title, "assets": .array(linked), "meta": .object(meta),
            "createdAtMs": .int(record.createdAtMs ?? 0), "updatedAtMs": .int(record.updatedAtMs ?? record.createdAtMs ?? 0)], body: body)
    }

    static func archive(_ folder: URL, to zip: URL) async throws {
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordination) { url in
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                guard try file.read(upToCount: 4) == Data([80,75,3,4]) else { throw MarkdownFile.invalid }
                try FileManager.default.copyItem(at: url, to: zip)
            } catch { failure = error }
        }
        if let error = coordination ?? (failure as NSError?) { throw error }
    }

    @MainActor static func prepareCopy(router: VaultBackendRouter, progress: (String) -> Void) async throws -> String {
        let stack = try await router.vault()
        let session = stack.session
        let account = try await session.exportAccount()
        let snapshot = try await stack.engine.head(fresh: true)
        guard !snapshot.readOnly, snapshot.header.vaultId == account.vaultId,
              snapshot.revision == account.headRevision, let manifest = account.headManifestSha256,
              snapshot.pointer?.manifestSha256 == manifest else { throw MarkdownFile.invalid }
        let state = snapshot.state
        let vault = account.vaultId
        func send(_ fields: VaultJSONObject) async throws -> VaultJSON {
            try Task.checkCancellation()
            var request = fields
            request["format"] = "argo-md/1"
            request["vaultId"] = .string(vault)
            request["storageGeneration"] = .int(account.storageGeneration)
            request["revision"] = .int(snapshot.revision)
            request["manifest"] = .string(manifest)
            return try await session.sendMarkdownCopy(.object(request))
        }
        func upload(_ text: String, address: String?) async throws -> String {
            let context = address ?? "index|" + manifest
            let envelope = try session.key().sealEnvelope(text, aad: "argo-md/1|\(vault)|\(context)|1")
            let wire: VaultJSON = ["revision": 1, "envelope": VaultEnvelope.json(envelope)]
            let bytes = Data(wire.encodedString().utf8)
            var request: VaultJSONObject = ["op": address == nil ? "stageIndex" : "stageDocument",
                                           "bytes": .string(bytes.base64EncodedString())]
            if let address { request["address"] = .string(address) }
            let response = try await send(request)
            let hash = VaultHash.sha256Hex(bytes)
            guard response["digest"] == .string(hash) else { throw MarkdownFile.invalid }
            return hash
        }
        var skipped = Set<String>()
        var assets = [String: VaultJSON]()
        let refs = state.mediaRefs
        for (i, media) in refs.enumerated() {
            progress("Checking media \(i + 1) of \(refs.count)…")
            let result = try await send(["op": "copyMedia", "ref": .string(media.ref), "sha": VaultJSON(optional: media.sha256)])
            if result["missing"] == .bool(true), media.ref.hasPrefix("journals/") || media.ref.hasPrefix("voice/") {
                skipped.insert(media.ref)
                continue
            }
            guard let hash = result["digest"]?.stringValue, VaultHash.isHex64(result["digest"]),
                  media.sha256 == nil || media.sha256 == hash, let bytes = result["bytes"]?.safeInt else { throw MarkdownFile.invalid }
            assets[media.ref] = ["digest": .string(hash), "bytes": .int(bytes), "name": .string(hash),
                                 "mime": "application/octet-stream"]
        }
        for row in state.liveRecords {
            for ref in VaultState.mediaRefs(of: row) where !skipped.contains(ref.ref) {
                guard let asset = assets[ref.ref], ref.sha256 == nil || asset["digest"]?.stringValue == ref.sha256 else {
                    throw MarkdownFile.invalid
                }
            }
        }
        let rows = state.entries + state.conversations
        var heads = VaultJSONObject()
        var messages = 0
        for (i, row) in rows.enumerated() {
            progress("Saving Markdown \(i + 1) of \(rows.count)…")
            let file = try project(row, state: state, key: session.key(), assets: assets, skipped: skipped)
            if row.type == VaultRecordType.conversation { messages += try MarkdownTurn.read(file.body).count }
            let address = try file.address()
            guard heads[address] == nil else { throw MarkdownFile.invalid }
            heads[address] = .string(try await upload(file.encoded(), address: address))
        }
        guard messages == state.liveRecords.filter({ $0.type == VaultRecordType.messages }).reduce(0, { $0 + $1.messages.count }) else {
            throw MarkdownFile.invalid
        }
        progress("Verifying source revision…")
        func verify() async throws {
            let end = try await session.exportAccount()
            guard end.storageGeneration == account.storageGeneration, end.headRevision == snapshot.revision,
                  end.headManifestSha256 == manifest else { throw MarkdownFile.invalid }
        }
        try await verify()
        var mediaIndex = VaultJSONObject()
        for (ref, value) in assets { mediaIndex[ref] = value }
        let index: VaultJSON = ["manifest": .string(manifest), "revision": .int(snapshot.revision),
            "documents": .object(heads), "media": .object(mediaIndex), "missing": .array(skipped.sorted().map { .string($0) })]
        _ = try await upload(index.encodedString(), address: nil)
        try await verify()
        return "Encrypted copy prepared. \(state.entries.count) entries, \(state.conversations.count) chats, \(assets.count) media files. Skipped \(skipped.count) missing legacy files. Current storage unchanged."
    }

    @MainActor static func create(router: VaultBackendRouter, progress: (String) -> Void) async throws -> Result {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = temp.appendingPathComponent("Argo", isDirectory: true)
        let zip = temp.appendingPathComponent("Argo-\(UUID().uuidString.prefix(8)).zip")
        let assetDir = folder.appendingPathComponent("assets", isDirectory: true)
        var success = false
        defer { try? fm.removeItem(at: success ? folder : temp) }
        for dir in [assetDir, folder.appendingPathComponent("entries"), folder.appendingPathComponent("conversations")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        }
        var entries = 0, conversations = 0, messages = 0
        var skipped = Set<String>()
        var written = Set<String>()
        var records: VaultJSONObject = [:]
        func save(_ doc: MarkdownFile) throws {
            let text = try doc.encoded()
            guard let id = doc.header["id"]?.stringValue else { throw MarkdownFile.invalid }
            let entry = doc.header["kind"] == "entry"
            let name = (entry ? "entries/" : "conversations/") + id + ".md"
            guard written.insert(name.lowercased()).inserted else { throw MarkdownFile.invalid }
            try Data(text.utf8).write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
            if entry { entries += 1 }
            else { conversations += 1; messages += try MarkdownTurn.read(doc.body).count }
        }
        let repo = try await router.journals()
        let validate: () async throws -> Void
        if let journal = repo as? MarkdownJournalRepository {
            let files = journal.files
            guard try files.pending().isEmpty else { throw MarkdownFile.invalid }
            let heads = try await files.refresh()
            let etags = heads.mapValues(\.etag)
            var remapped: [String: String] = [:]
            for head in heads.values where !head.file.deleted {
                try Task.checkCancellation()
                progress("Saving document \(entries + conversations + 1) of \(heads.count)…")
                var file = head.file
                var descriptors = [VaultJSON]()
                var meta = file.header["meta"]?.objectValue ?? [:]
                var references = meta["media"]?.objectValue ?? [:]
                for asset in head.file.assets {
                    guard var descriptor = asset.objectValue, let hash = asset["digest"]?.stringValue else { throw MarkdownFile.invalid }
                    if remapped[hash] == nil {
                        let tmp = temp.appendingPathComponent(UUID().uuidString)
                        defer { try? fm.removeItem(at: tmp) }
                        try await files.downloadFile(asset, to: tmp)
                        let digest = try MarkdownMediaIO.hash(tmp)
                        let dest = assetDir.appendingPathComponent(digest)
                        if !fm.fileExists(atPath: dest.path) { try fm.moveItem(at: tmp, to: dest) }
                        remapped[hash] = digest
                    }
                    guard let digest = remapped[hash] else { throw MarkdownFile.invalid }
                    descriptor["digest"] = .string(digest)
                    descriptors.append(.object(descriptor))
                    for (ref,value) in references.pairs where value.stringValue == hash { references[ref] = .string(digest) }
                    func rewrite(_ text: String) -> String {
                        text.replacingOccurrences(of: "../assets/" + hash + ")", with: "../assets/" + digest + ")")
                    }
                    if file.header["kind"] == "entry" { file.body = rewrite(file.body) }
                    else {
                        file.body = try MarkdownTurn.read(file.body).map {
                            MarkdownTurn(marker: $0.marker, text: rewrite($0.text)).block()
                        }.joined()
                    }
                    if let suffix = meta["generatedSuffix"]?.stringValue { meta["generatedSuffix"] = .string(rewrite(suffix)) }
                    if let links = meta["assetLinks"]?.arrayValue {
                        meta["assetLinks"] = .array(links.map { value in
                            if let text = value.stringValue { return .string(rewrite(text)) }
                            return value
                        })
                    }
                }
                meta["media"] = .object(references)
                file.header["meta"] = .object(meta)
                file.header["assets"] = .array(descriptors)
                try save(file)
            }
            validate = {
                guard try files.pending().isEmpty, try await files.refresh().mapValues(\.etag) == etags else { throw MarkdownFile.invalid }
                _ = try files.key()
            }
        } else {
            let stack = try await router.vault()
            let session = stack.session
            let account = try await session.exportAccount()
            let snapshot = try await stack.engine.head(fresh: true)
            guard !snapshot.readOnly, let route = stack.opened.media,
                  snapshot.header.vaultId == account.vaultId, snapshot.revision == account.headRevision,
                  snapshot.pointer?.manifestSha256 == account.headManifestSha256 else { throw MarkdownFile.invalid }
            let state = snapshot.state
            let docs = Set(state.entries.flatMap(\.attachments).filter { $0.kind == "document" }.map(\.ref))
            var assets = [String: VaultJSON]()
            let refs = state.mediaRefs
            let lookup = Dictionary(uniqueKeysWithValues: refs.map { ($0.ref, $0) })
            for row in state.liveRecords {
                for ref in VaultState.mediaRefs(of: row) {
                    guard let known = lookup[ref.ref],
                          ref.sha256 == nil || ref.sha256 == known.sha256,
                          ref.bytes == nil || known.bytes == nil || ref.bytes == known.bytes else { throw MarkdownFile.invalid }
                }
            }
            let downloads = URLSession(configuration: .ephemeral)
            defer { downloads.invalidateAndCancel() }
            for (index, media) in refs.enumerated() {
                try Task.checkCancellation()
                progress("Downloading media \(index + 1) of \(refs.count)…")
                let key = try session.key()
                let signed = try await route.downloadURL(media.ref)
                let (file, response) = try await MarkdownMediaIO.fetch(signed, downloads: downloads)
                defer { try? fm.removeItem(at: file) }
                let status = (response as? HTTPURLResponse)?.statusCode
                if status == 404 && (media.ref.hasPrefix("journals/") || media.ref.hasPrefix("voice/")) {
                    skipped.insert(media.ref)
                    continue
                }
                guard status == 200 else { throw MarkdownFile.invalid }
                assets[media.ref] = try await extract(file, ref: media, key: key, directory: assetDir, document: docs.contains(media.ref))
            }
            progress("Writing entries and conversations…")
            let key = try session.key()
            for record in state.entries + state.conversations {
                try Task.checkCancellation()
                try save(project(record, state: state, key: key, assets: assets, skipped: skipped))
            }
            guard messages == state.liveRecords.filter({ $0.type == VaultRecordType.messages }).reduce(0, { $0 + $1.messages.count }) else {
                throw MarkdownFile.invalid
            }
            records["revision"] = .int(snapshot.revision)
            records["sourceRecords"] = .array(state.latest.values.map { .object($0.json) })
            records["records"] = .array(try state.liveRecords.compactMap { row -> VaultJSON? in
                guard ![VaultRecordType.messages, VaultRecordType.entry, VaultRecordType.conversation].contains(row.type) else { return nil }
                var fields = VaultJSONObject(), lists = VaultJSONObject()
                for (name, field) in row.fields { fields[name] = .string(try key.open(field)) }
                for (name, values) in row.lists { lists[name] = .array(try values.map { .string(try key.open($0)) }) }
                return ["source": .object(row.json), "fields": .object(fields), "lists": .object(lists)]
            })
            validate = {
                let end = try await session.exportAccount()
                guard end.storageGeneration == account.storageGeneration, end.headRevision == account.headRevision,
                      end.headManifestSha256 == account.headManifestSha256 else { throw MarkdownFile.invalid }
                _ = try session.key()
            }
        }
        try await validate()
        let count = try fm.contentsOfDirectory(atPath: assetDir.path).count
        let counts: VaultJSON = ["entries": .int(entries), "conversations": .int(conversations), "messages": .int(messages),
                                 "media": .int(count), "missingLegacyMedia": .int(skipped.count)]
        records["counts"] = counts
        try VaultJSON.object(records).encodedPrettyData().write(to: folder.appendingPathComponent("records.json"))
        if !skipped.isEmpty {
            try VaultJSON.array(skipped.sorted().map { .string($0) }).encodedPrettyData().write(to: folder.appendingPathComponent("missing-media.json"))
        }
        let receipt: VaultJSON = ["format": "argo-md/1", "counts": counts, "revision": records["revision"] ?? .null]
        try receipt.encodedPrettyData().write(to: folder.appendingPathComponent(skipped.isEmpty ? "COMPLETE.json" : "PARTIAL.json"))
        progress("Creating ZIP…")
        try await archive(folder, to: zip)
        try Task.checkCancellation()
        try await validate()
        success = true
        return Result(url: zip, summary: "\(entries) entries, \(conversations) conversations, \(count) assets." +
                      (skipped.isEmpty ? "" : " Skipped \(skipped.count) missing legacy files. See missing-media.json."))
    }
}
