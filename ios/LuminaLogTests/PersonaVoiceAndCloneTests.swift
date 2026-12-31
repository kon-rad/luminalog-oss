import XCTest
@testable import LuminaLog

@MainActor
final class PersonaVoiceAndCloneTests: XCTestCase {

    func testFictionalPersonaUsesPredefinedVoiceAndNeverAllowsDeviceOrPersonal() {
        let male = JournalCompanion(
            id: "sherlock-holmes",
            name: "Sherlock Holmes",
            tagline: "Detective",
            description: "Deduction specialist.",
            openingLine: "Observe closely.",
            kind: "public_domain",
            tags: ["detective"],
            avatarURL: nil,
            thumbnail: nil,
            images: [],
            gender: "male",
            voiceId: "bm_george",
            voiceProvider: "kokoro"
        )
        XCTAssertEqual(male.resolvedCallVoice, .george)

        let female = JournalCompanion(
            id: "wengf-aiko",
            name: "Aiko",
            tagline: "Companion",
            description: "Warm friend.",
            openingLine: "Hello.",
            kind: "original",
            tags: [],
            avatarURL: nil,
            thumbnail: nil,
            images: [],
            gender: "female",
            voiceId: "af_nicole",
            voiceProvider: "kokoro"
        )
        XCTAssertEqual(female.resolvedCallVoice, .nicole)

        // Unsupported or personal/device voice IDs fall back strictly by gender.
        let badMale = JournalCompanion(
            id: "test-male",
            name: "Test Male",
            tagline: "Test",
            description: "Test persona description.",
            openingLine: "Hi",
            kind: "original",
            tags: [],
            avatarURL: nil,
            thumbnail: nil,
            images: [],
            gender: "male",
            voiceId: "device",
            voiceProvider: "kokoro"
        )
        XCTAssertEqual(badMale.resolvedCallVoice, .adam)

        let badFemale = JournalCompanion(
            id: "test-female",
            name: "Test Female",
            tagline: "Test",
            description: "Test persona description.",
            openingLine: "Hi",
            kind: "original",
            tags: [],
            avatarURL: nil,
            thumbnail: nil,
            images: [],
            gender: "female",
            voiceId: "pocket-personal",
            voiceProvider: "kokoro"
        )
        XCTAssertEqual(badFemale.resolvedCallVoice, .bella)
    }

    func testPortraitGalleryPreservesPrimaryAndFallback() {
        let urls = (1...7).map { URL(fileURLWithPath: "/portraits/\($0).jpg") }
        func gallery(_ kind: String, avatar: URL?, thumb: URL?, images: [URL]) -> [URL] {
            JournalCompanion(id: "sample", name: "Sample", tagline: "", description: "",
                             openingLine: "", kind: kind, tags: [], avatarURL: avatar,
                             thumbnail: thumb, images: images).gallery
        }
        for kind in ["historical", "public_domain", "original"] {
            XCTAssertEqual(gallery(kind, avatar: nil, thumb: nil, images: []), [])
            XCTAssertEqual(gallery(kind, avatar: nil, thumb: urls[0], images: []), [urls[0]])
            XCTAssertEqual(gallery(kind, avatar: urls[0], thumb: urls[6], images: urls),
                           Array(urls.prefix(5)))
        }
        XCTAssertEqual(gallery("public_figure", avatar: urls[0], thumb: nil, images: urls), urls)
    }

    func testAiCloneUsesProfileNameAvatarAndBiography() {
        let avatar = URL(string: "https://example.com/me.jpg")!
        let profile = UserProfile(
            id: "u1",
            displayName: "Konrad",
            email: "k@example.com",
            photoURL: avatar,
            biography: "Builder and endurance swimmer.",
            details: .init(gender: "male")
        )
        let clone = JournalCompanion.aiClone(
            profile: profile,
            avatarURL: avatar,
            portraitSummary: "Lives near the water."
        )
        XCTAssertTrue(clone.isUserClone)
        XCTAssertEqual(clone.id, JournalCompanion.aiCloneId)
        XCTAssertEqual(clone.name, "Konrad (AI Clone)")
        XCTAssertEqual(clone.avatarURL, avatar)
        XCTAssertEqual(clone.gallery, [avatar])
        XCTAssertEqual(clone.description, "Builder and endurance swimmer.")
        XCTAssertEqual(clone.group, "Your Clone")
    }

    func testArgoUsesRegularJournalConversationAndPreferredVoice() async throws {
        let chats = MockChatRepository()
        XCTAssertEqual(JournalCompanion.argo.resolvedCallVoice, CallVoicePreference.shared.selected)
        for kind in [ChatKind.text, .voice] {
            let chat = try await chats.startConversation(kind: kind, companion: .argo,
                                                         journalId: "river", journalTitle: "River walk")
            XCTAssertNil(chat.personaId)
            XCTAssertEqual(chat.journalId, "river")
            XCTAssertEqual(chat.kind, kind)
        }
    }

    func testOnlyArgoCanChangeCallVoice() {
        let chats = MockChatRepository()
        let argoVM = VoiceCallViewModel(
            voice: MockVoiceCallService(chats: chats),
            chats: chats,
            credits: MockCreditService(),
            companion: nil
        )
        XCTAssertTrue(argoVM.canChangeVoice)

        let companion = JournalCompanion(
            id: "companion-0002",
            name: "He Jun",
            tagline: "Shenzhen",
            description: "Repair cafes.",
            openingLine: "Hi",
            kind: "original",
            tags: [],
            avatarURL: nil,
            thumbnail: nil,
            images: [],
            gender: "male",
            voiceId: "am_michael",
            voiceProvider: "kokoro"
        )
        let personaVM = VoiceCallViewModel(
            voice: MockVoiceCallService(chats: chats),
            chats: chats,
            credits: MockCreditService(),
            companion: companion
        )
        XCTAssertFalse(personaVM.canChangeVoice)

        let cloneVM = VoiceCallViewModel(
            voice: MockVoiceCallService(chats: chats),
            chats: chats,
            credits: MockCreditService(),
            companion: JournalCompanion.aiClone(profile: nil, avatarURL: nil, portraitSummary: nil)
        )
        XCTAssertFalse(cloneVM.canChangeVoice)
    }

    func testAiCloneVoiceTurnAlwaysIncludesProfileEvenWithoutJournalSharing() {
        let context = VoiceCallContext(
            name: "Konrad",
            bio: "Builder.",
            profile: ["work": "Argo"],
            todayContext: "TODAY_PRIVATE",
            ragContext: "RAG_PRIVATE",
            focalEntry: nil,
            memoryContext: "Loves morning runs.",
            recentThreads: "THREAD_PRIVATE",
            personaId: JournalCompanion.aiCloneId,
            companionSharing: false
        )
        let req = VoiceTurnRequest(
            chatId: "companion-1",
            message: "Hello",
            history: [],
            context: context,
            now: "2026-12-22 22:00"
        )
        XCTAssertEqual(req.personaId, JournalCompanion.aiCloneId)
        XCTAssertEqual(req.shareBiography, true)
        XCTAssertEqual(req.shareMemories, true)
        XCTAssertEqual(req.shareJournal, false)
        XCTAssertEqual(req.name, "Konrad")
        XCTAssertEqual(req.bio, "Builder.")
        XCTAssertEqual(req.profile, ["work": "Argo"])
        XCTAssertEqual(req.memoryContext, "Loves morning runs.")
        XCTAssertNil(req.todayContext)
        XCTAssertNil(req.ragContext)
    }

    func testSmartTurnFastEndTriggersAtSeventyPercentConfidence() {
        var detector = VoiceTurnDetector()
        _ = detector.ingest(probability: 0.9)
        _ = detector.ingest(probability: 0.9) // confirmed
        let firstQuiet = detector.ingest(probability: 0.1, completion: nil)
        XCTAssertTrue(firstQuiet.isEmpty)
        let secondQuiet = detector.ingest(probability: 0.1, completion: 0.72)
        XCTAssertEqual(secondQuiet, [.ended(voicedFrames: 2, trailingSilenceFrames: 2)])
    }
}
