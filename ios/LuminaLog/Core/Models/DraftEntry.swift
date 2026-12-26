import Foundation

/// One attachment of a draft. Stores a *relative* filename (not an absolute
/// URL): the app's sandbox container path can change across launches/restores,
/// so the absolute path is recomputed at runtime from the draft's media dir.
struct DraftAttachment: Codable, Equatable {
    enum Kind: String, Codable { case photo, video, audio, document }

    let id: UUID
    let kind: Kind
    /// Filename within the draft's media directory, e.g. "<uuid>.jpg".
    let fileName: String
    var displayName: String? = nil
    var durationSec: Double?
    var pixelWidth: Int?
    var pixelHeight: Int?
    /// Display/persist order (photos keep their selection order).
    var order: Int
}

/// Manifest of an in-progress multi-segment voice recording attached to a draft.
/// While `isFinalized == false`, the segments have not yet been merged into a
/// single clip. The launch recovery sweep repairs these into a normal audio
/// attachment. Cleared (set to `nil` on the draft) once the recording is merged.
struct DraftRecording: Codable, Equatable {
    /// Ordered segment filenames within the draft's media dir (each a `.caf`,
    /// possibly a merged `.m4a` as segment 0 after a resume-from-recovery).
    var segmentFileNames: [String]
    /// False while capturing or after a crash; true only once merged.
    var isFinalized: Bool
    var displayName: String? = nil
}

/// A locally-persisted in-progress journal entry. Lives only between the start
/// of composition and the moment the user taps Save (after which the entry is
/// durable via Firestore + the upload journal). Recovered onto the Home screen.
struct DraftEntry: Codable, Equatable {
    let draftId: String
    var text: String
    var promptText: String?
    var createdAtEpoch: Double
    var updatedAtEpoch: Double
    var attachments: [DraftAttachment]
    var handwritten: Bool = false
    /// In-progress voice recording manifest (nil for text/photo/finished drafts).
    var recording: DraftRecording?
    /// True once the draft has been handed off to the background save pipeline.
    /// A handed-off draft is RETAINED (not deleted) as the durable cross-launch
    /// retry source for its entry, but is hidden from the Home list (the saved
    /// entry represents it there) and deleted once that entry settles `.ready`.
    var handedOff: Bool = false
    /// Account that saved the queued entry. Never resume it for another account.
    var ownerUserId: String? = nil

    var createdAt: Date { Date(timeIntervalSince1970: createdAtEpoch) }
    var updatedAt: Date { Date(timeIntervalSince1970: updatedAtEpoch) }

    /// Local representation of a saved entry while its durable upload is outstanding.
    @MainActor
    var savedEntry: JournalEntry? {
        guard handedOff, let ownerUserId else { return nil }
        let type: JournalType
        if attachments.contains(where: { $0.kind == .audio }) { type = .voice }
        else if attachments.contains(where: { $0.kind == .video }) { type = .video }
        else if attachments.contains(where: { $0.kind == .photo }) { type = handwritten ? .hand : .image }
        else { type = .text }
        return JournalEntry(id: draftId, userId: ownerUserId, type: type,
                            title: promptText.map { BackgroundEntryProcessor.promptTitle($0) }
                                ?? createdAt.formatted(date: .long, time: .omitted),
                            createdAt: createdAt, updatedAt: updatedAt, content: text,
                            wordCount: WordCount.of(text), promptText: promptText)
    }

    /// True when the draft has nothing worth keeping (used to prune empties).
    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
    }

    /// True when the draft holds irreplaceable capture: a merged audio or video
    /// attachment, or an in-progress recording manifest. Such a draft is never
    /// auto-pruned (see `DraftStore.pruneIfDisposable`). A recording exists in
    /// exactly one place until it reaches the cloud, so only an explicit,
    /// confirmed user delete or a successful upload may remove it.
    var holdsRecording: Bool {
        recording != nil || attachments.contains { $0.kind == .audio || $0.kind == .video }
    }
}

// Custom `init(from:)` (in an extension so the memberwise init is preserved) so
// that drafts written before `handedOff` existed still decode: synthesized
// `Codable` would throw on the missing key and `DraftStore`'s `try?` would then
// silently drop the draft. `decodeIfPresent ?? false` migrates them cleanly.
extension DraftEntry {
    private enum CodingKeys: String, CodingKey {
        case draftId, text, promptText, createdAtEpoch, updatedAtEpoch, attachments, handwritten, recording, handedOff, ownerUserId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        draftId = try c.decode(String.self, forKey: .draftId)
        text = try c.decode(String.self, forKey: .text)
        promptText = try c.decodeIfPresent(String.self, forKey: .promptText)
        createdAtEpoch = try c.decode(Double.self, forKey: .createdAtEpoch)
        updatedAtEpoch = try c.decode(Double.self, forKey: .updatedAtEpoch)
        attachments = try c.decode([DraftAttachment].self, forKey: .attachments)
        handwritten = try c.decodeIfPresent(Bool.self, forKey: .handwritten) ?? false
        recording = try c.decodeIfPresent(DraftRecording.self, forKey: .recording)
        handedOff = try c.decodeIfPresent(Bool.self, forKey: .handedOff) ?? false
        ownerUserId = try c.decodeIfPresent(String.self, forKey: .ownerUserId)
    }
}
