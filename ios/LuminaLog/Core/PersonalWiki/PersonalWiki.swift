import CryptoKit
import Darwin
import Foundation

/// Immutable, already-authorized input from the graph repository. IDs are
/// stable graph/source IDs, not display names. A producer must not include
/// sources whose current account no longer has permission to read them.
struct PersonalWikiSnapshot: Sendable {
    struct Identity: Equatable, Sendable {
        let accountID: String
        let keyGeneration: UUID
        let revision: String
    }

    struct Source: Sendable {
        let id: String
        let revision: String
        let title: String
        let excerpt: String
        /// Included only when the owner explicitly requests full sources.
        let fullText: String?
    }

    struct Fact: Sendable {
        enum Status: Sendable { case current, historical, rejected }
        let id: String
        let statement: String
        let status: Status
        let validFrom: Date?
        let validTo: Date?
        let sourceIDs: [String]
    }

    struct Page: Sendable {
        let entityID: String
        let title: String
        let facts: [Fact]
        let relatedEntityIDs: [String]
        /// The owner's own Markdown. Generation never mutates this value.
        let ownerNotes: String
    }

    let identity: Identity
    let pages: [Page]
    let sources: [Source]
    /// Set only by a provider that includes notes in its observed revision.
    let verifiedNotesRevision: String?

    init(identity: Identity, pages: [Page], sources: [Source], verifiedNotesRevision: String? = nil) {
        self.identity = identity
        self.pages = pages
        self.sources = sources
        self.verifiedNotesRevision = verifiedNotesRevision
    }
}

enum PersonalWikiError: Error, Equatable {
    case invalidIdentity
    case duplicateID
    case missingSource
    case missingPage
    case unverifiedOwnerNotes
    case missingFullSource
    case destinationExists
    case unsupportedDestination
    case cleanupRequired
    case tooLarge
}

/// Deterministic Markdown generated solely from one coherent graph snapshot.
/// The repository is responsible for capturing current, permission-checked
/// facts and revisions; incomplete evidence fails closed instead of rendering
/// a fact without its source.
struct PersonalWikiCompiler {
    struct Document: Equatable, Sendable {
        let relativePath: String
        let markdown: String
    }

    enum SourceScope { case excerpts, fullSources }

    /// Self-contained Markdown for sharing one page. The owner's notes and
    /// every eligible citation remain in the document, while links to other
    /// wiki pages are omitted because those pages are not part of the share.
    func compileSinglePage(_ snapshot: PersonalWikiSnapshot, entityID: String,
                           sourceScope: SourceScope = .excerpts) throws -> String {
        let pages = try unique(snapshot.pages, id: { $0.entityID })
        guard let page = pages[entityID] else {
            throw PersonalWikiError.missingPage
        }
        let standalone = PersonalWikiSnapshot(identity: snapshot.identity,
            pages: [.init(entityID: page.entityID, title: page.title, facts: page.facts,
                          relatedEntityIDs: [], ownerNotes: page.ownerNotes)],
            sources: snapshot.sources, verifiedNotesRevision: snapshot.verifiedNotesRevision)
        let documents = try compile(standalone, sourceScope: sourceScope)
        guard var markdown = documents.first(where: { $0.relativePath.hasPrefix("pages/") })?.markdown else {
            throw PersonalWikiError.missingPage
        }
        for source in documents.filter({ $0.relativePath.hasPrefix("sources/") }) {
            let name = URL(fileURLWithPath: source.relativePath).lastPathComponent
            let base = String(name.dropLast(".md".count))
            markdown = markdown.replacingOccurrences(of: "](../sources/\(name))", with: "](#source-\(base))")
            markdown += "\n## Source \(base)\n\n\(source.markdown)\n"
        }
        return markdown
    }

    func compile(_ snapshot: PersonalWikiSnapshot, sourceScope: SourceScope = .excerpts) throws -> [Document] {
        try checkInputBudget(snapshot, sourceScope: sourceScope)
        // Notes are independently synced owner content. Until a current
        // server-confirmed note observation is part of the snapshot contract,
        // refuse to publish or export them rather than render stale text.
        guard snapshot.pages.allSatisfy({ $0.ownerNotes.isEmpty }) || snapshot.verifiedNotesRevision == snapshot.identity.revision else {
            throw PersonalWikiError.unverifiedOwnerNotes
        }
        guard !snapshot.identity.accountID.isEmpty, !snapshot.identity.revision.isEmpty else {
            throw PersonalWikiError.invalidIdentity
        }
        let pages = try unique(snapshot.pages, id: { $0.entityID })
        let sources = try unique(snapshot.sources, id: { $0.id })
        guard snapshot.sources.allSatisfy({ !$0.revision.isEmpty }) else { throw PersonalWikiError.invalidIdentity }

        // Rejected assertions and unrelated sources never enter generated files.
        var cited = Set<String>()
        for page in snapshot.pages {
            _ = try unique(page.facts, id: { $0.id })
            for fact in page.facts where fact.status != .rejected {
                for sourceID in fact.sourceIDs {
                    guard sources[sourceID] != nil else { throw PersonalWikiError.missingSource }
                    cited.insert(sourceID)
                }
            }
        }

        let orderedPages = snapshot.pages.sorted { $0.entityID < $1.entityID }
        var index = "# Wiki\n\n"
        for page in orderedPages {
            index += "- [\(label(page.title))](pages/\(filename(prefix: "p", id: page.entityID)))\n"
        }
        var documents = [Document(relativePath: "index.md", markdown: index)]
        for page in orderedPages {
            var body = "# \(text(page.title))\n"
            let accepted = page.facts.filter { $0.status != .rejected }.sorted { $0.id < $1.id }
            for status in [PersonalWikiSnapshot.Fact.Status.current, .historical] {
                let section = accepted.filter { $0.status == status }
                guard !section.isEmpty else { continue }
                body += status == .current ? "\n## Current\n\n" : "\n## History\n\n"
                for fact in section {
                    body += "- \(text(fact.statement))\(dateRange(fact))"
                    let references = Array(Set(fact.sourceIDs)).sorted()
                    if !references.isEmpty {
                        let links = references.map { id in
                            "[\(label(sources[id]!.title))](../sources/\(filename(prefix: "s", id: id)))"
                        }
                        body += " (\(links.joined(separator: ", ")))"
                    }
                    body += "\n"
                }
            }
            let related = Array(Set(page.relatedEntityIDs)).filter { $0 != page.entityID && pages[$0] != nil }.sorted()
            if !related.isEmpty {
                body += "\n## Related\n\n"
                for id in related {
                    body += "- [\(label(pages[id]!.title))](\(filename(prefix: "p", id: id)))\n"
                }
            }
            if !page.ownerNotes.isEmpty { body += "\n## Your notes\n\n\(page.ownerNotes)\n" }
            documents.append(Document(relativePath: "pages/\(filename(prefix: "p", id: page.entityID))", markdown: body))
        }
        for id in cited.sorted() {
            guard let source = sources[id] else { throw PersonalWikiError.missingSource }
            let content: String
            switch sourceScope {
            case .excerpts: content = source.excerpt
            case .fullSources:
                guard let fullText = source.fullText else { throw PersonalWikiError.missingFullSource }
                content = fullText
            }
            documents.append(Document(relativePath: "sources/\(filename(prefix: "s", id: id))",
                                      markdown: "# \(text(source.title))\n\n\(content)\n"))
        }
        return documents
    }

    /// Bound untrusted graph input before constructing or sorting Markdown.
    private func checkInputBudget(_ snapshot: PersonalWikiSnapshot, sourceScope: SourceScope) throws {
        let maxInputBytes = 8 * 1_024 * 1_024
        let maxItems = 20_000
        var bytes = 0
        var items = 0
        func count(_ value: String) throws {
            guard value.utf8.count <= maxInputBytes - bytes else { throw PersonalWikiError.tooLarge }
            bytes += value.utf8.count
        }
        func item() throws {
            items += 1
            guard items <= maxItems else { throw PersonalWikiError.tooLarge }
        }
        for page in snapshot.pages {
            try item()
            guard page.title.utf8.count <= 512 else { throw PersonalWikiError.tooLarge }
            try count(page.entityID); try count(page.title); try count(page.ownerNotes)
            for id in page.relatedEntityIDs { try item(); try count(id) }
            for fact in page.facts {
                try item(); try count(fact.id); try count(fact.statement)
                for id in fact.sourceIDs { try item(); try count(id) }
            }
        }
        for source in snapshot.sources {
            try item()
            guard source.title.utf8.count <= 512 else { throw PersonalWikiError.tooLarge }
            try count(source.id); try count(source.revision); try count(source.title)
            switch sourceScope {
            case .excerpts: try count(source.excerpt)
            case .fullSources: if let text = source.fullText { try count(text) }
            }
        }
    }

    private func unique<T>(_ values: [T], id: (T) -> String) throws -> [String: T] {
        var result: [String: T] = [:]
        for value in values {
            let key = id(value)
            guard !key.isEmpty, result.updateValue(value, forKey: key) == nil else { throw PersonalWikiError.duplicateID }
        }
        return result
    }

    private func filename(prefix: String, id: String) -> String {
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(hash).md"
    }

    private func text(_ value: String) -> String {
        let singleLine = value.components(separatedBy: .newlines).joined(separator: " ")
        return singleLine.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private func label(_ value: String) -> String { text(value) }

    private func dateRange(_ fact: PersonalWikiSnapshot.Fact) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        let from = fact.validFrom.map(formatter.string(from:))
        let to = fact.validTo.map(formatter.string(from:))
        switch (from, to) {
        case let (from?, to?): return " (\(from) to \(to))"
        case let (from?, nil): return " (from \(from))"
        case let (nil, to?): return " (until \(to))"
        case (nil, nil): return ""
        }
    }
}

/// Writes a new, consistent snapshot. `validate` must fail when the account,
/// key, source permissions or snapshot revision changes. It runs on the main
/// actor before and after compilation, throughout staging and immediately
/// before the final move, with no suspension between validation and that move.
/// The destination is never overwritten. The caller owns the returned folder.
@MainActor
final class PersonalWikiExporter {
    private let compiler = PersonalWikiCompiler()
    private let maxBytes = 16 * 1_024 * 1_024
    private let maxDocuments = 10_000
    private let stagingRoot: URL
    private let removeItem: (URL) throws -> Void
    private static var activeStaging: Set<URL> = []
    private static var cleanupRegistry: Set<URL> = []
    var pendingCleanup: Set<URL> { Self.cleanupRegistry }

    init(temporaryRoot: URL = FileManager.default.temporaryDirectory,
         removeItem: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        self.stagingRoot = temporaryRoot.appendingPathComponent("argo-wiki-staging", isDirectory: true).standardizedFileURL
        self.removeItem = removeItem
    }

    /// Call on app launch/unlock to retry cleanup after interruption or a
    /// failed removal. The reserved directory contains only exporter staging;
    /// active exports are never removed. Returns paths still needing cleanup.
    @discardableResult
    func recoverAbandonedStaging() throws -> [URL] {
        let manager = FileManager.default
        for item in Self.cleanupRegistry {
            guard manager.fileExists(atPath: item.path) else { Self.cleanupRegistry.remove(item); continue }
            do { try removeItem(item); Self.cleanupRegistry.remove(item) } catch { }
        }
        guard manager.fileExists(atPath: stagingRoot.path) else { return pendingCleanup.sorted { $0.path < $1.path } }
        let entries = try manager.contentsOfDirectory(at: stagingRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        for entry in entries {
            let item = entry.standardizedFileURL
            guard UUID(uuidString: item.lastPathComponent) != nil,
                  !Self.activeStaging.contains(item) else { continue }
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            do { try removeItem(item); Self.cleanupRegistry.remove(item) }
            catch { Self.cleanupRegistry.insert(item) }
        }
        return pendingCleanup.sorted { $0.path < $1.path }
    }

    func export(_ snapshot: PersonalWikiSnapshot, to destination: URL,
                sourceScope: PersonalWikiCompiler.SourceScope = .excerpts,
                withCurrent: (PersonalWikiSnapshot.Identity, () throws -> Void) throws -> Void,
                validate: (PersonalWikiSnapshot.Identity) throws -> Void) async throws -> URL {
        try validate(snapshot.identity)
        let documents = try compiler.compile(snapshot, sourceScope: sourceScope)
        try validate(snapshot.identity)
        guard documents.count <= maxDocuments else { throw PersonalWikiError.tooLarge }
        var total = 0
        for document in documents {
            total += document.markdown.utf8.count
            guard total <= maxBytes else { throw PersonalWikiError.tooLarge }
        }
        let manager = FileManager.default
        guard destination.isFileURL else { throw PersonalWikiError.unsupportedDestination }
        let finalPath = destination.standardizedFileURL.path
        guard finalPath != stagingRoot.path, !finalPath.hasPrefix(stagingRoot.path + "/") else {
            throw PersonalWikiError.unsupportedDestination
        }
        guard !manager.fileExists(atPath: destination.path) else { throw PersonalWikiError.destinationExists }
        try manager.createDirectory(at: stagingRoot, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.complete])
        try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: stagingRoot.path)
        var staging = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true).standardizedFileURL
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.protectionKey: FileProtectionType.complete])
        Self.activeStaging.insert(staging)
        var committed = false
        do {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try staging.setResourceValues(values)
            for document in documents {
            await Task.yield()
            try Task.checkCancellation()
            try validate(snapshot.identity)
            let file = staging.appendingPathComponent(document.relativePath)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.protectionKey: FileProtectionType.complete])
            try Data(document.markdown.utf8).write(to: file, options: [.atomic, .completeFileProtection])
            }
            await Task.yield()
        try Task.checkCancellation()
        try validate(snapshot.identity)
            // Keep the owner/source gates held across the irreversible visibility
            // boundary. A reentrant invalidation can still arrive during apply;
            // if the gate rejects afterward, remove the committed directory.
            try withCurrent(snapshot.identity) {
                let result = staging.path.withCString { source in
                    destination.path.withCString { target in renamex_np(source, target, UInt32(RENAME_EXCL)) }
                }
                if result != 0 {
                    let code = errno
                    if code == EEXIST { throw PersonalWikiError.destinationExists }
                    if code == EXDEV || code == ENOTSUP { throw PersonalWikiError.unsupportedDestination }
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                committed = true
            }
            Self.activeStaging.remove(staging)
            return destination
        } catch {
            Self.activeStaging.remove(staging)
            let cleanup = committed ? destination : staging
            do { try removeItem(cleanup); Self.cleanupRegistry.remove(cleanup) }
            catch { Self.cleanupRegistry.insert(cleanup); throw PersonalWikiError.cleanupRequired }
            throw error
        }
    }
}
