import XCTest
@testable import LuminaLog

final class HandwritingEntryTests: XCTestCase {
    func testHandSelectionProducesDistinctTypeAndSurvivesDraftRecovery() throws {
        var attachments = AttachmentSet()
        attachments.handwritten = true
        attachments.addPhotos([PhotoAttachment(imageData: Data([1, 2, 3]))])
        XCTAssertEqual(attachments.entryType, .hand)

        let draft = DraftEntry(draftId: "draft", text: "", promptText: nil,
                               createdAtEpoch: 1, updatedAtEpoch: 1, attachments: [], handwritten: true)
        let restored = try JSONDecoder().decode(DraftEntry.self, from: JSONEncoder().encode(draft))
        XCTAssertTrue(restored.handwritten)
        XCTAssertEqual(restored.draftId, "draft")
    }

    func testLegacyDraftDefaultsToPhotoMode() throws {
        let data = Data(#"{"draftId":"legacy","text":"","createdAtEpoch":1,"updatedAtEpoch":1,"attachments":[]}"#.utf8)
        let restored = try JSONDecoder().decode(DraftEntry.self, from: data)
        XCTAssertFalse(restored.handwritten)
    }
}
