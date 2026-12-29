import XCTest
@testable import LuminaLog

@MainActor
final class DraftMediaHydratorTests: XCTestCase {

    private func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func testHydrateTextOnlyDraftHasNoAttachments() {
        let store = DraftStore(directory: tempDir())
        let draft = DraftEntry(draftId: "d1", text: "hi", promptText: nil,
                               createdAtEpoch: 1, updatedAtEpoch: 1, attachments: [])
        store.upsert(draft)
        let result = DraftMediaHydrator.hydrate(draft: draft, store: store)
        XCTAssertTrue(result.attachments.isEmpty)
        XCTAssertTrue(result.hydratedDescriptorIds.isEmpty)
    }

    func testMixedDraftRestoresAllKindsAsVoice() throws {
        let store = DraftStore(directory: tempDir())
        let id = UUID().uuidString
        let src = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try Data([1, 2]).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        let kinds: [DraftAttachment.Kind] = [.photo, .audio, .video, .document]
        let descriptors = try kinds.enumerated().map { index, kind in
            let name = "\(UUID()).\(kind.rawValue)"
            _ = try store.importMedia(draftId: id, fileName: name, from: src)
            return DraftAttachment(id: UUID(), kind: kind, fileName: name, order: index)
        }
        var draft = DraftEntry(draftId: id, text: "", promptText: nil, createdAtEpoch: 0,
                               updatedAtEpoch: 0, attachments: descriptors)
        draft.handedOff = true
        draft.ownerUserId = "user"
        XCTAssertEqual(draft.savedEntry?.type, .voice)
        let restored = DraftMediaHydrator.hydrate(draft: draft, store: store).attachments
        XCTAssertEqual(restored.entryType, .voice)
        XCTAssertEqual(restored.documents.count, 1)
        XCTAssertEqual(restored.photos.count, 1)
        XCTAssertNotNil(restored.video)
        XCTAssertEqual(restored.audios.count, 1)
    }

    func testHydrateAudioDraftProducesAudioAttachmentFromTempCopy() throws {
        let store = DraftStore(directory: tempDir())
        let draftId = "d2"
        // Stage a fake audio file into the draft media dir.
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data([0, 1, 2, 3]).write(to: src)
        let audioId = UUID()
        let fileName = "\(audioId.uuidString).m4a"
        _ = try store.importMedia(draftId: draftId, fileName: fileName, from: src)
        let desc = DraftAttachment(id: audioId, kind: .audio, fileName: fileName,
                                   durationSec: 5, pixelWidth: nil, pixelHeight: nil, order: 0)
        let draft = DraftEntry(draftId: draftId, text: "", promptText: nil,
                               createdAtEpoch: 1, updatedAtEpoch: 1, attachments: [desc])
        store.upsert(draft)

        let result = DraftMediaHydrator.hydrate(draft: draft, store: store)

        XCTAssertEqual(result.attachments.audios.count, 1, "audio attachment must be materialized")
        XCTAssertTrue(result.hydratedDescriptorIds.contains(audioId))
        // Must point at a temp copy, NOT the durable draft media (so pipeline
        // cleanup never deletes the retry source).
        let audioURL = try XCTUnwrap(result.attachments.audios.first?.url)
        XCTAssertFalse(audioURL.path.contains("/Drafts/"), "hydrated audio must be a temp copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        // The durable draft media still exists after hydration.
        XCTAssertNotNil(store.mediaURL(draftId: draftId, fileName: fileName))
    }

    /// A draft with several recordings (the compose flow appends, and the launch
    /// recovery sweep appends a merged clip) must hydrate every one of them.
    func testHydrateKeepsEveryRecordingInOrder() throws {
        let store = DraftStore(directory: tempDir())
        let draftId = "d3"
        var descs: [DraftAttachment] = []
        for (order, seconds) in [4.0, 7.0, 11.0].enumerated() {
            let src = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
            try Data([UInt8(order)]).write(to: src)
            let id = UUID()
            let fileName = "\(id.uuidString).m4a"
            _ = try store.importMedia(draftId: draftId, fileName: fileName, from: src)
            descs.append(DraftAttachment(id: id, kind: .audio, fileName: fileName,
                                         durationSec: seconds, pixelWidth: nil, pixelHeight: nil, order: order))
        }
        let draft = DraftEntry(draftId: draftId, text: "", promptText: nil,
                               createdAtEpoch: 1, updatedAtEpoch: 1, attachments: descs)
        store.upsert(draft)

        let result = DraftMediaHydrator.hydrate(draft: draft, store: store)

        XCTAssertEqual(result.attachments.audios.map(\.durationSec), [4, 7, 11])
        XCTAssertEqual(result.hydratedDescriptorIds, Set(descs.map(\.id)))
    }
}
