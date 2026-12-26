import Foundation
import OSLog

/// Headers a signed upload URL must be sent with, beyond the content type.
///
/// A portable-vault object is created with `If-None-Match: *`, which is part
/// of what the API signed, so the PUT must carry it. Media-route URLs register
/// nothing here, and their requests are sent exactly as before.
final class SignedUploadHeaders: @unchecked Sendable {
    static let shared = SignedUploadHeaders()
    private let lock = NSLock()
    private var stored: [URL: [String: String]] = [:]

    func set(_ headers: [String: String], for url: URL) {
        lock.lock(); defer { lock.unlock() }
        if stored.count > 256 { stored.removeAll() }
        stored[url] = headers
    }

    func headers(for url: URL) -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        return stored[url] ?? [:]
    }

    /// Add the registered headers to a PUT of `url`.
    func apply(to request: inout URLRequest) {
        guard let url = request.url else { return }
        for (name, value) in headers(for: url) { request.setValue(value, forHTTPHeaderField: name) }
    }

    /// The status to act on. An object created with `If-None-Match: *` that
    /// answers 412 is already stored by an earlier attempt of the same upload.
    func outcome(_ status: Int, for url: URL) -> Int {
        let created = headers(for: url).contains { $0.key.lowercased() == "if-none-match" && $0.value == "*" }
        return created && status == 412 ? 200 : status
    }
}

protocol UploadTransport {
    /// PUT `file` to `url`, returns the HTTP status code (or 0 for a transport error).
    func put(file: URL, to url: URL) async -> Int
}

/// Live transport over a background URLSession. Bridges each task to an async
/// result; the journal remains the durable source of truth so a relaunch can finalize.
final class BackgroundUploadTransport: NSObject, UploadTransport, URLSessionDataDelegate {
    static let identifier = "com.konradgnat.luminalog.uploads"
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()
    private var continuations: [Int: CheckedContinuation<Int, Never>] = [:]
    private let lock = NSLock()
    var backgroundCompletionHandler: (() -> Void)?
    func activate() { _ = session }

    func put(file: URL, to url: URL) async -> Int {
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        SignedUploadHeaders.shared.apply(to: &req)
        let task = session.uploadTask(with: req, fromFile: file)
        let status = await withCheckedContinuation { cont in
            lock.lock(); continuations[task.taskIdentifier] = cont; lock.unlock()
            task.resume()
        }
        return SignedUploadHeaders.shared.outcome(status, for: url)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? (error == nil ? 200 : 0)
        lock.lock(); let cont = continuations.removeValue(forKey: task.taskIdentifier); lock.unlock()
        cont?.resume(returning: status)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { self.backgroundCompletionHandler?(); self.backgroundCompletionHandler = nil }
    }
}

@MainActor
final class UploadManager {
    private let journal: UploadJournal
    private let transport: UploadTransport
    private let presign: (PendingUpload) async throws -> URL
    private let onFinalize: (PendingEntry) async -> Bool
    private let onPermanentFailure: (String) async -> Void
    private var inFlight: Set<String> = []
    private let maxAttempts: Int
    private let backoff: (Int) -> Double
    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "upload")

    init(journal: UploadJournal,
         transport: UploadTransport,
         presign: @escaping (PendingUpload) async throws -> URL,
         onFinalize: @escaping (PendingEntry) async -> Bool,
         onPermanentFailure: @escaping (String) async -> Void = { _ in },
         maxAttempts: Int = 5,
         backoff: @escaping (Int) -> Double = { attempt in min(60, pow(2.0, Double(attempt))) }) {
        self.journal = journal; self.transport = transport; self.presign = presign
        self.onFinalize = onFinalize; self.onPermanentFailure = onPermanentFailure
        self.maxAttempts = maxAttempts; self.backoff = backoff
    }

    /// Uploads every not-yet-uploaded attachment for `entry`.
    ///
    /// Contract: `onFinalize` is called exactly once, only when EVERY upload
    /// succeeds; if any upload permanently fails, `onPermanentFailure` has
    /// already fired (inside `bumpOrFail` when the attempt cap was hit) and the
    /// journal record is RETAINED for caller-driven retry — it is not finalized,
    /// cleaned up, or removed.
    func startAll(for entry: PendingEntry) async {
        guard inFlight.insert(entry.draftId).inserted else { return }
        let progress = EntryProcessingProgress.shared
        defer {
            inFlight.remove(entry.draftId)
            progress.clear(entry.draftId)
        }
        for (index, upload) in entry.uploads.enumerated() where upload.state != .uploaded {
            progress.set("Uploading file \(index + 1) of \(entry.uploads.count)…", for: entry.draftId)
            await uploadOne(draftId: entry.draftId, attachmentId: upload.attachmentId)
        }
        guard let refreshed = journal.entry(draftId: entry.draftId) else { return }
        if refreshed.allUploaded {
            // Await finalize BEFORE cleanup/remove so the record is the durable
            // source of truth until finalization actually completes (and so a
            // caller awaiting startAll knows finalize ran).
            progress.set("Saving entry…", for: entry.draftId)
            guard await onFinalize(refreshed) else { return }
            cleanup(refreshed)
            journal.remove(draftId: refreshed.draftId)
            return
        }
        // Not all uploaded. If any upload permanently failed, RETAIN the journal
        // record so the caller can retry the failed upload later. onPermanentFailure
        // already fired inside bumpOrFail when the cap was hit, so the caller is
        // already notified. Do NOT finalize, cleanup, or remove on this path.
        if refreshed.uploads.contains(where: { $0.state == .failed }) {
            return
        }
    }

    private func uploadOne(draftId: String, attachmentId: UUID) async {
        // Bounds the 403 re-presign loop: only an EXPIRED presign should trigger
        // a re-presign, and that needs at most one or two. A PERSISTENT 403 (bad
        // signature, content-type mismatch, IAM/bucket denial) must NOT loop
        // forever hammering presign + S3 — after the bound it falls through to
        // bumpOrFail so it backs off and eventually caps. Counter persists across
        // loop iterations (do NOT reset it each pass).
        var represigns = 0
        while true {
            guard let entry = journal.entry(draftId: draftId),
                  let upload = entry.uploads.first(where: { $0.attachmentId == attachmentId }) else { return }
            if upload.state == .uploaded || !ConnectivityMonitor.shared.isOnline { return }
            do {
                let url = try await presign(upload)
                let status = await transport.put(file: upload.encryptedURL, to: url)
                if (200..<300).contains(status) {
                    try journal.markUploaded(draftId: draftId, attachmentId: attachmentId, s3Key: upload.s3Key)
                    return
                }
                if status == 403 && represigns < 2 {
                    represigns += 1
                    continue                     // expired presign → re-presign SAME key (no attempt bump)
                }
                // Persistent 403 (or any other failure): back off + eventually cap.
                if !ConnectivityMonitor.shared.isOnline { return }
                if status == 0 || [408, 429, 502, 503, 504].contains(status) {
                    deferTransient(draftId: draftId, attachmentId: attachmentId)
                    return
                }
                if await bumpOrFail(draftId: draftId, attachmentId: attachmentId) { return }
            } catch {
                if !ConnectivityMonitor.shared.isOnline { return }
                if ConnectivityMonitor.isOffline(error) {
                    deferTransient(draftId: draftId, attachmentId: attachmentId)
                    return
                }
                Self.logger.error("upload error \(draftId): \(error.localizedDescription)")
                if await bumpOrFail(draftId: draftId, attachmentId: attachmentId) { return }
            }
        }
    }

    private func deferTransient(draftId: String, attachmentId: UUID) {
        try? journal.mutate(draftId: draftId) { entry in
            guard let i = entry.uploads.firstIndex(where: { $0.attachmentId == attachmentId }) else { return }
            entry.uploads[i].state = .pending
            entry.uploads[i].nextEarliestAttemptEpoch = Date().timeIntervalSince1970 + 30
        }
    }

    /// Increment attempt count; sleep for backoff; return true if the cap was hit
    /// (record marked .failed, permanent failure surfaced) — caller should stop.
    private func bumpOrFail(draftId: String, attachmentId: UUID) async -> Bool {
        var hitCap = false
        var delay = 0.0
        try? journal.mutate(draftId: draftId) { e in
            guard let i = e.uploads.firstIndex(where: { $0.attachmentId == attachmentId }) else { return }
            e.uploads[i].attemptCount += 1
            if e.uploads[i].attemptCount >= maxAttempts {
                e.uploads[i].state = .failed; hitCap = true
            } else {
                delay = backoff(e.uploads[i].attemptCount)
                // Persisted so Task 5's resumePendingJobs() can honor backoff across app relaunches.
                e.uploads[i].nextEarliestAttemptEpoch = Date().timeIntervalSince1970 + delay
            }
        }
        if hitCap { await onPermanentFailure(draftId); return true }
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        return false
    }

    private func cleanup(_ entry: PendingEntry) {
        for u in entry.uploads { try? FileManager.default.removeItem(at: u.encryptedURL) }
    }
}
