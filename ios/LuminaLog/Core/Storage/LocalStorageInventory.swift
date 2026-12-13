import Foundation

/// What Argo keeps on this device outside the journal itself, measured and
/// deletable by kind. Everything here is either a copy of something stored in
/// the cloud, a leftover, or a model that downloads again when needed.
struct LocalStorageInventory: Sendable {

    enum Category: String, CaseIterable, Identifiable, Sendable {
        case speechHistoryAudio
        case pendingUploads
        case mediaCache
        case temporaryFiles
        case localChatModel
        case speechModels

        var id: String { rawValue }

        var title: String {
            switch self {
            case .speechHistoryAudio: return "Speech history"
            case .pendingUploads: return "Finished upload files"
            case .mediaCache: return "Downloaded media"
            case .temporaryFiles: return "Temporary files"
            case .localChatModel: return "On-device chat model"
            case .speechModels: return "Call speech models"
            }
        }

        var detail: String {
            switch self {
            case .speechHistoryAudio:
                return "Saved transcripts and audio copies from the speech pilot. No longer kept."
            case .pendingUploads:
                return "Encrypted copies left after uploading. Uploads still in progress are kept."
            case .mediaCache:
                return "Photos, audio and video opened recently. They download again when you open them."
            case .temporaryFiles:
                return "Working files from recording and downloads."
            case .localChatModel:
                return "A chat model from an earlier version. This version does not use it."
            case .speechModels:
                return "Speech recognition and voices for calls. They download again on your next call."
            }
        }

        /// Models are needed for calls, so "delete all" leaves them alone.
        var isNeeded: Bool { self == .speechModels }
    }

    struct Item: Identifiable, Equatable, Sendable {
        let category: Category
        let bytes: Int64
        let fileCount: Int
        var id: String { category.id }
    }

    /// Files touched this recently may belong to a recording or upload in progress.
    static let temporaryFileGraceSeconds: TimeInterval = 15 * 60

    let applicationSupport: URL
    let caches: URL
    let temporary: URL
    /// Staged upload files that an unfinished upload still needs.
    let protectedUploads: @Sendable () -> Set<String>
    let now: @Sendable () -> Date

    static func live() -> LocalStorageInventory {
        let fm = FileManager.default
        return LocalStorageInventory(
            applicationSupport: fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
            caches: fm.urls(for: .cachesDirectory, in: .userDomainMask)[0],
            temporary: fm.temporaryDirectory,
            protectedUploads: {
                Set(UploadJournal(directory: UploadJournal.defaultDirectory()).allPending().flatMap(\.uploads)
                    .filter { $0.state != .uploaded }
                    .map { URL(fileURLWithPath: $0.encryptedPath).lastPathComponent })
            },
            now: Date.init
        )
    }

    // MARK: - Measuring

    func items() -> [Item] {
        Category.allCases.map { category in
            let files = self.files(in: category)
            return Item(category: category, bytes: files.reduce(0) { $0 + $1.bytes }, fileCount: files.count)
        }
    }

    // MARK: - Deleting

    /// Deletes one kind. Returns the bytes freed.
    @discardableResult
    func delete(_ category: Category) -> Int64 {
        var freed: Int64 = 0
        for file in files(in: category) where (try? FileManager.default.removeItem(at: file.url)) != nil {
            freed += file.bytes
        }
        return freed
    }

    /// Deletes every kind the app does not need to work.
    @discardableResult
    func deleteAllUnneeded() -> Int64 {
        Category.allCases.filter { !$0.isNeeded }.reduce(0) { $0 + delete($1) }
    }

    /// Removes data this version no longer writes: speech history
    /// and the chat model from builds that ran models on the phone.
    @discardableResult
    func purgeRetired() -> Int64 {
        delete(.speechHistoryAudio) + delete(.localChatModel)
    }

    // MARK: - Files

    private struct File {
        let url: URL
        let bytes: Int64
    }

    private func roots(for category: Category) -> [URL] {
        switch category {
        case .speechHistoryAudio:
            let profiles = applicationSupport.appendingPathComponent("ArgoSpeech/Profiles", isDirectory: true)
            let accounts = (try? FileManager.default.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil)) ?? []
            return accounts.map { $0.appendingPathComponent("history", isDirectory: true) }
        case .pendingUploads:
            return [applicationSupport.appendingPathComponent("PendingUploads", isDirectory: true)]
        case .mediaCache:
            return [caches.appendingPathComponent("media", isDirectory: true)]
        case .temporaryFiles:
            return [temporary]
        case .localChatModel:
            return [applicationSupport.appendingPathComponent("LocalModels", isDirectory: true)]
        case .speechModels:
            return ["FluidAudio", "fluidaudio"].map { applicationSupport.appendingPathComponent($0, isDirectory: true) }
        }
    }

    private func files(in category: Category) -> [File] {
        let keep = category == .pendingUploads ? protectedUploads() : []
        let cutoff = now().addingTimeInterval(-Self.temporaryFileGraceSeconds)
        var seen = Set<String>()
        var result: [File] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        for root in roots(for: category) {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { continue }
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                // A case-insensitive volume lists the two model folders as one.
                guard seen.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
                if keep.contains(url.lastPathComponent) { continue }
                if category == .temporaryFiles, let modified = values.contentModificationDate, modified > cutoff { continue }
                result.append(File(url: url, bytes: Int64(values.fileSize ?? 0)))
            }
        }
        return result
    }
}
