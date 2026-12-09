import XCTest
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
@testable import LuminaLog

/// For reconnect and rules checks, run the Auth and Firestore emulators for
/// demo-argo-local on loopback ports 19399 and 19380 using the repository rules,
/// and pass TEST_RUNNER_ARGO_LOCAL_EMULATORS=1 to xcodebuild.
@MainActor
final class LocalConversationFirestoreTests: XCTestCase {
    func testEncryptedOfflineQueueAndCachedReads() async throws {
        try await exerciseQueue(reconnect: false)
    }

    func testReconnectUploadsEncryptedChangesAndSurfacesDeniedWrite() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1",
                          "Requires the local Auth and Firestore emulators")
        try await exerciseQueue(reconnect: true)
    }

    func testRecreatedFirestoreClientReplaysAndReconcilesDurableOwnerReceipts() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1",
                          "Requires the local Auth and Firestore emulators")
        let name = "ReceiptRestart-" + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        let email = UUID().uuidString + "@example.test"
        let password = "synthetic-only-password"
        let firstApp = try emulatorApp(named: name)
        let firstAuth = Auth.auth(app: firstApp)
        firstAuth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let db = try await offlineFirestore(for: firstApp)
        let other = try await firstAuth.signInAnonymously().user.uid
        try await db.enableNetwork()
        let occupied = UUID().uuidString
        let occupiedIncarnation = GraphSourceRegistry.newIncarnation()
        let occupiedBatch = db.batch()
        occupiedBatch.setData([
            "userId": other,
            "kind": "text",
            "graphSourceIncarnation": occupiedIncarnation,
            "graphSourceGeneration": Int64(1),
        ], forDocument: db.collection("chats").document(occupied))
        occupiedBatch.setData(GraphSourceRegistry.createFields(incarnation: occupiedIncarnation),
                              forDocument: GraphSourceRegistry.chatDocument(db: db, uid: other, chatId: occupied))
        try await occupiedBatch.commit()
        try firstAuth.signOut()
        let uid = try await firstAuth.createUser(withEmail: email, password: password).user.uid
        let owner = EmulatorIdentity()
        owner.currentUserId = uid
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        _ = try await keys.loadCipher(userId: uid)
        try await db.disableNetwork()
        var original: FirestoreChatRepository? = FirestoreChatRepository(
            auth: owner, keys: keys, media: MockMediaUploader(), db: db, syncStatus: LocalChatSyncStatus(directory: directory)
        )
        let accepted = Chat(userId: uid, title: "Restart fixture", localModelID: "fixture-model")
        let denied = Chat(id: occupied, userId: uid, title: "Rollback fixture", localModelID: "fixture-model")
        let message = ChatMessage(role: .user, text: "Private restart fixture")
        try await original!.createLocalChat(accepted)
        try await original!.appendLocalMessage(message, to: accepted)
        try await original!.createLocalChat(denied)
        XCTAssertEqual(original!.syncStatus.pendingCount(accountID: uid), 3)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files {
            let data = try Data(contentsOf: file)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertTrue(Set(fields.keys).isSubset(of: ["accountID", "chatID", "messageID", "fingerprint", "revision", "state"]))
            XCTAssertEqual((fields["fingerprint"] as? String)?.count, 64)
            let metadata = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(metadata.contains("Restart fixture"))
            XCTAssertFalse(metadata.contains(message.text))
            XCTAssertFalse(metadata.contains("Rollback fixture"))
            XCTAssertFalse(metadata.contains("ciphertext"))
        }
        weak var oldRepository = original
        original = nil
        XCTAssertNil(oldRepository, "The original process's completion handlers must no longer own the repository")
        try await db.terminate()
        _ = await firstApp.delete()

        // Reuse the same named Firebase app and SQLite persistence directory,
        // with new SDK/repository/status objects and no original write callbacks.
        let reopenedApp = try emulatorApp(named: name)
        let auth = Auth.auth(app: reopenedApp)
        auth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let reopened = try await offlineFirestore(for: reopenedApp)
        _ = try await auth.signIn(withEmail: email, password: password)
        let status = LocalChatSyncStatus(directory: directory)
        let repo = FirestoreChatRepository(auth: owner, keys: keys, media: MockMediaUploader(), db: reopened, syncStatus: status)
        XCTAssertEqual(status.pendingCount(accountID: uid), 3)
        XCTAssertEqual(status.pendingCount(accountID: other), 0)

        // Even if the transport finishes Alice's old writes, her receipts cannot
        // be looked up or reconciled while the active app session belongs to Bob.
        owner.currentUserId = other
        try await reopened.enableNetwork()
        try await reopened.waitForPendingWrites()
        XCTAssertEqual(status.pendingCount(accountID: uid), 3)
        XCTAssertEqual(status.issueCount(accountID: other), 0)
        owner.currentUserId = uid
        for _ in 0..<600 where status.pendingCount(accountID: uid) != 0 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(status.pendingCount(accountID: uid), 0)
        XCTAssertEqual(status.issueCount(accountID: uid), 1)
        XCTAssertEqual(status.issueCount(accountID: other), 0)
        XCTAssertNotNil(status.issue(accountID: uid, chatID: denied.id))
        XCTAssertNil(status.issue(accountID: uid, chatID: accepted.id))
        let stored = try await repo.cachedMessages(for: accepted)
        XCTAssertEqual(stored.first?.text, message.text)
        let again = LocalChatSyncStatus(directory: directory)
        XCTAssertEqual(again.issueCount(accountID: uid), 1)
        try again.acknowledgeIssues(accountID: other)
        XCTAssertEqual(again.issueCount(accountID: uid), 1)
        try again.acknowledgeIssues(accountID: uid)
        XCTAssertEqual(LocalChatSyncStatus(directory: directory).issueCount(accountID: uid), 0)
        try await reopened.terminate()
        try await reopened.clearPersistence()
        _ = await reopenedApp.delete()
    }

    func testHostedHistoryRequiresConfirmedParentMetadata() {
        let owner = "fixture-owner"
        let hosted: [String: Any] = ["userId": owner]
        XCTAssertTrue(FirestoreChatRepository.permitsHostedHistory(parent: hosted, owner: owner, hasPendingWrites: false))
        XCTAssertFalse(FirestoreChatRepository.permitsHostedHistory(parent: hosted, owner: owner, hasPendingWrites: true))
        XCTAssertFalse(FirestoreChatRepository.permitsHostedHistory(parent: hosted, owner: "other-owner", hasPendingWrites: false))
        for marker: Any in [NSNull(), false, "", "fixture-model"] as [Any] {
            let marked: [String: Any] = ["userId": owner, "localModelID": marker]
            XCTAssertFalse(FirestoreChatRepository.permitsHostedHistory(parent: marked, owner: owner, hasPendingWrites: false))
        }
    }

    func testHostedInterviewHistoryAndStoryExcludeLocallyMarkedSittings() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1", "Requires Auth and Firestore emulators")
        let app = try emulatorApp(named: "StoryHistory-" + UUID().uuidString)
        let auth = Auth.auth(app: app)
        auth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let uid = try await auth.signInAnonymously().user.uid
        let owner = EmulatorIdentity()
        owner.currentUserId = uid
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        let cipher = try await keys.loadCipher(userId: uid)
        let db = try await offlineFirestore(for: app)
        try await db.enableNetwork()
        let repo = FirestoreChatRepository(auth: owner, keys: keys, media: MockMediaUploader(), db: db)
        let interviewID = UUID().uuidString
        let hosted = Chat(userId: uid, kind: .voice, title: "Hosted sitting", interviewId: interviewID,
                          interviewSection: "A", interviewSectionDone: true)
        let mixed = Chat(userId: uid, kind: .voice, title: "Local sitting", interviewId: interviewID,
                         interviewSection: "A", interviewSectionDone: true)
        let answer = ChatMessage(role: .user, text: "Hosted story fixture")
        let local = ChatMessage(role: .user, text: "Local-only fixture")
        for (chat, message) in [(hosted, answer), (mixed, local)] {
            let parent = db.collection("chats").document(chat.id)
            let registry = GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chat.id)
            let incarnation = GraphSourceRegistry.newIncarnation()
            var metadata = try chat.firestoreData(cipher: cipher)
            if chat.id == mixed.id { metadata["localModelID"] = NSNull() }
            metadata["graphSourceIncarnation"] = incarnation
            metadata["graphSourceGeneration"] = Int64(1)
            let createBatch = db.batch()
            createBatch.setData(metadata, forDocument: parent)
            createBatch.setData(GraphSourceRegistry.createFields(incarnation: incarnation), forDocument: registry)
            try await createBatch.commit()
            let msgBatch = db.batch()
            msgBatch.setData(try message.firestoreData(cipher: cipher), forDocument: parent.collection("messages").document(message.id))
            msgBatch.updateData(["graphSourceGeneration": FieldValue.increment(Int64(1))], forDocument: parent)
            msgBatch.updateData(GraphSourceRegistry.updateFields(deleted: false), forDocument: registry)
            try await msgBatch.commit()
        }
        let snapshot = try await repo.fetchAllChatsWithSource()
        XCTAssertTrue(snapshot.isFromServer)
        let interview = try XCTUnwrap(LifeInterviewGrouping.interviews(from: snapshot.chats).first)
        XCTAssertEqual(interview.sittings.map(\.id), [hosted.id])
        let story = try XCTUnwrap(LifeStoryPassage.make(interview: interview, sectionKey: "A", title: "A",
                                                     messagesBySitting: [hosted.id: [answer], mixed.id: [local]]))
        XCTAssertEqual(story.sources.map(\.messageId), [answer.id])
        for scope in [nil, interviewID] {
            let history = try await repo.conversationHistory(chatId: hosted.id, interviewId: scope)
            XCTAssertEqual(history.map(\.id), [answer.id])
            do {
                _ = try await repo.conversationHistory(chatId: mixed.id, interviewId: scope)
                XCTFail("Hosted history accepted a locally marked sitting")
            } catch ConversationHistoryError.incomplete {}
        }
        try await db.terminate()
        try await db.clearPersistence()
        _ = await app.delete()
    }

    func testJournalAndHostedChatSourceGenerationsRotateWithWrites() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1", "Requires Auth and Firestore emulators")
        let app = try emulatorApp(named: "SourceGeneration-" + UUID().uuidString)
        let firebaseAuth = Auth.auth(app: app)
        firebaseAuth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let uid = try await firebaseAuth.signInAnonymously().user.uid
        let owner = EmulatorIdentity(); owner.currentUserId = uid
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        _ = try await keys.loadCipher(userId: uid)
        let db = try await offlineFirestore(for: app)
        try await db.enableNetwork()
        let journal = FirestoreJournalRepository(auth: owner, keys: keys, db: db)
        let entry = JournalEntry(userId: uid, type: .text, title: "Fixture", content: "Before")
        try await journal.save(entry)
        let journalRef = db.collection("journals").document(entry.id)
        let journalRegistryRef = GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: entry.id)
        let firstSnapshot = try await journalRef.getDocument(source: .server)
        let first = try XCTUnwrap(firstSnapshot.data()?["graphSourceGeneration"] as? Int64)
        let journalIncarnation = try XCTUnwrap(firstSnapshot.data()?["graphSourceIncarnation"] as? String)
        XCTAssertTrue(GraphSourceRegistry.isValidIncarnation(journalIncarnation))
        XCTAssertEqual(first, 1)
        let firstRegistry = try await journalRegistryRef.getDocument(source: .server)
        XCTAssertEqual(firstRegistry.data()?["incarnation"] as? String, journalIncarnation)
        XCTAssertEqual(firstRegistry.data()?["generation"] as? Int64, 1)
        XCTAssertEqual(firstRegistry.data()?["deleted"] as? Bool, false)
        try await journal.updateContent(id: entry.id, content: "After", wordCount: 1, contentEditedAt: Date(), appendedMedia: [])
        let secondSnapshot = try await journalRef.getDocument(source: .server)
        let second = try XCTUnwrap(secondSnapshot.data()?["graphSourceGeneration"] as? Int64)
        XCTAssertEqual(secondSnapshot.data()?["graphSourceIncarnation"] as? String, journalIncarnation)
        XCTAssertEqual(second, first + 1)
        let secondRegistry = try await journalRegistryRef.getDocument(source: .server)
        XCTAssertEqual(secondRegistry.data()?["incarnation"] as? String, journalIncarnation)
        XCTAssertEqual(secondRegistry.data()?["generation"] as? Int64, second)
        XCTAssertEqual(secondRegistry.data()?["deleted"] as? Bool, false)
        try await journal.delete(id: entry.id)
        let deletedJournalRegistry = try await journalRegistryRef.getDocument(source: .server)
        XCTAssertEqual(deletedJournalRegistry.data()?["incarnation"] as? String, journalIncarnation)
        XCTAssertEqual(deletedJournalRegistry.data()?["generation"] as? Int64, second + 1)
        XCTAssertEqual(deletedJournalRegistry.data()?["deleted"] as? Bool, true)
        let chats = FirestoreChatRepository(auth: owner, keys: keys, media: MockMediaUploader(), db: db)
        let chat = try await chats.createChat(kind: .text, title: "Fixture", journalId: nil, journalTitle: nil, mirrorId: nil)
        let parent = db.collection("chats").document(chat.id)
        let chatRegistryRef = GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chat.id)
        let beforeSnapshot = try await parent.getDocument(source: .server)
        let before = try XCTUnwrap(beforeSnapshot.data()?["graphSourceGeneration"] as? Int64)
        let chatIncarnation = try XCTUnwrap(beforeSnapshot.data()?["graphSourceIncarnation"] as? String)
        XCTAssertTrue(GraphSourceRegistry.isValidIncarnation(chatIncarnation))
        let message = ChatMessage(role: .user, text: "First")
        try await chats.appendMessage(message, to: chat.id)
        let afterSnapshot = try await parent.getDocument(source: .server)
        let after = try XCTUnwrap(afterSnapshot.data()?["graphSourceGeneration"] as? Int64)
        XCTAssertEqual(before, 1)
        XCTAssertEqual(after, before + 1)
        let afterChatRegistry = try await chatRegistryRef.getDocument(source: .server)
        XCTAssertEqual(afterChatRegistry.data()?["incarnation"] as? String, chatIncarnation)
        XCTAssertEqual(afterChatRegistry.data()?["generation"] as? Int64, after)
        XCTAssertEqual(afterChatRegistry.data()?["deleted"] as? Bool, false)
        let concurrentOne = ChatMessage(role: .user, text: "Concurrent one")
        let concurrentTwo = ChatMessage(role: .user, text: "Concurrent two")
        async let writeOne: Void = chats.appendMessage(concurrentOne, to: chat.id)
        async let writeTwo: Void = chats.appendMessage(concurrentTwo, to: chat.id)
        _ = try await (writeOne, writeTwo)
        let concurrentSnapshot = try await parent.getDocument(source: .server)
        XCTAssertEqual(concurrentSnapshot.data()?["graphSourceGeneration"] as? Int64, after + 2)
        let messageRef = parent.collection("messages").document(message.id)
        let storedMessage = try await messageRef.getDocument(source: .server)
        XCTAssertTrue(storedMessage.exists)
        let secondMessage = ChatMessage(role: .assistant, text: "Second")
        try await chats.appendMessage(secondMessage, to: chat.id)
        let secondRef = parent.collection("messages").document(secondMessage.id)
        let beforePage = try await parent.getDocument(source: .server)
        let beforePageGeneration = try XCTUnwrap(beforePage.data()?["graphSourceGeneration"] as? Int64)
        try await chats.deleteMessagePage(parent: parent, references: [messageRef])
        let afterPage = try await parent.getDocument(source: .server)
        XCTAssertNotEqual(beforePageGeneration, afterPage.data()?["graphSourceGeneration"] as? Int64)
        let deleted = try await messageRef.getDocument(source: .server)
        let retained = try await secondRef.getDocument(source: .server)
        XCTAssertFalse(deleted.exists)
        XCTAssertTrue(retained.exists)
        let unrelated = db.collection("chats").document(UUID().uuidString).collection("messages").document("other")
        do {
            try await chats.deleteMessagePage(parent: parent, references: [secondRef, unrelated])
            XCTFail("A mixed-parent page must be rejected atomically")
        } catch { }
        let afterRejected = try await parent.getDocument(source: .server)
        let stillRetained = try await secondRef.getDocument(source: .server)
        XCTAssertEqual(afterPage.data()?["graphSourceGeneration"] as? Int64, afterRejected.data()?["graphSourceGeneration"] as? Int64)
        XCTAssertTrue(stillRetained.exists)
        try await chats.deleteMessagePage(parent: parent, references: [secondRef])
        let finalPage = try await parent.getDocument(source: .server)
        let finalPageGeneration = try XCTUnwrap(finalPage.data()?["graphSourceGeneration"] as? Int64)
        XCTAssertNotEqual(afterRejected.data()?["graphSourceGeneration"] as? Int64, finalPageGeneration)
        let finalPageRegistry = try await chatRegistryRef.getDocument(source: .server)
        XCTAssertEqual(finalPageRegistry.data()?["generation"] as? Int64, finalPageGeneration)
        XCTAssertEqual(finalPageRegistry.data()?["deleted"] as? Bool, false)
        try await chats.deleteChat(id: chat.id)
        let deletedChatRegistry = try await chatRegistryRef.getDocument(source: .server)
        XCTAssertEqual(deletedChatRegistry.data()?["incarnation"] as? String, chatIncarnation)
        let deletedChatGeneration = try XCTUnwrap(deletedChatRegistry.data()?["generation"] as? Int64)
        XCTAssertEqual(deletedChatGeneration, finalPageGeneration + 2)
        XCTAssertEqual(deletedChatRegistry.data()?["deleted"] as? Bool, true)
        try await db.terminate()
        try await db.clearPersistence()
        _ = await app.delete()
    }

    func testGraphJournalOfflineFailureUsesReconnectPath() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1", "Requires Auth and Firestore emulators")
        let app = try emulatorApp(named: "OfflineGraph-" + UUID().uuidString)
        let firebaseAuth = Auth.auth(app: app)
        firebaseAuth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let uid = try await firebaseAuth.signInAnonymously().user.uid
        let owner = EmulatorIdentity(); owner.currentUserId = uid
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        _ = try await keys.loadCipher(userId: uid)
        let db = try await offlineFirestore(for: app)
        let journal = FirestoreJournalRepository(auth: owner, keys: keys, db: db)
        let entry = JournalEntry(userId: uid, type: .voice, title: "Fixture", content: "")
        var completed = false
        do {
            try await journal.save(entry)
            completed = true
        } catch {
            XCTAssertTrue(ConnectivityMonitor.isOffline(error), "Offline transaction must enter the retry path")
        }
        try await db.enableNetwork()
        if !completed { try await journal.save(entry) }
        let saved = try await db.collection("journals").document(entry.id).getDocument(source: .server)
        XCTAssertTrue(saved.exists)
        try await db.terminate()
        _ = await app.delete()
    }

    func testPersonaChatDoesNotRequireGraphRegistry() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1", "Requires Auth and Firestore emulators")
        let app = try emulatorApp(named: "PersonaGraph-" + UUID().uuidString)
        let firebaseAuth = Auth.auth(app: app)
        firebaseAuth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let uid = try await firebaseAuth.signInAnonymously().user.uid
        let owner = EmulatorIdentity()
        owner.currentUserId = uid
        let db = try await offlineFirestore(for: app)
        try await db.enableNetwork()
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        _ = try await keys.loadCipher(userId: uid)
        let repository = FirestoreChatRepository(auth: owner, keys: keys, media: MockMediaUploader(), db: db,
            collectionName: FirestoreChatRepository.personaCollectionName)
        let chat = try await repository.createPersonaChat(kind: .voice, title: "Fixture", persona: ChatPersona(personaId: "mentor", name: "Fixture"))
        try await repository.appendMessage(ChatMessage(role: .user, text: "Synthetic fixture"), to: chat.id)
        try await repository.updateChatTitle(id: chat.id, title: "Updated")
        try await repository.updateRecording(chatId: chat.id, recordingPath: "fixture", durationSeconds: 1)
        let registry = try await GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chat.id).getDocument(source: .server)
        XCTAssertFalse(registry.exists)
        let messages = try await repository.fetchMessages(chatId: chat.id)
        XCTAssertEqual(messages.map(\.text), ["Synthetic fixture"])
        try await repository.deleteChat(id: chat.id)
        let remaining = try await db.collection(FirestoreChatRepository.personaCollectionName)
            .whereField("userId", isEqualTo: uid).getDocuments(source: .server)
        XCTAssertFalse(remaining.documents.contains { $0.documentID == chat.id })
        try await db.terminate()
        _ = await app.delete()
    }

    private func emulatorApp(named name: String) throws -> FirebaseApp {
        let options = FirebaseOptions(googleAppID: "1:1234567890:ios:1234567890abcdef", gcmSenderID: "1234567890")
        options.projectID = "demo-argo-local"
        options.apiKey = "test-only-emulator-api-key"
        FirebaseApp.configure(name: name, options: options)
        return try XCTUnwrap(FirebaseApp.app(name: name))
    }

    private func offlineFirestore(for app: FirebaseApp) async throws -> Firestore {
        let db = Firestore.firestore(app: app)
        let settings = db.settings
        settings.host = "127.0.0.1:19380"
        settings.isSSLEnabled = false
        db.settings = settings
        try await db.disableNetwork()
        return db
    }

    func testOfflineTextAndVoiceControllersSyncEncryptedTurnsOnReconnect() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1", "Requires Auth and Firestore emulators")
        let app = try emulatorApp(named: "ControllerQueue-" + UUID().uuidString)
        let auth = Auth.auth(app: app)
        auth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let uid = try await auth.signInAnonymously().user.uid
        let owner = EmulatorIdentity()
        owner.currentUserId = uid
        let db = try await offlineFirestore(for: app)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        let cipher = try await keys.loadCipher(userId: uid)
        let status = LocalChatSyncStatus(directory: directory)
        let repo = FirestoreChatRepository(auth: owner, keys: keys, media: MockMediaUploader(), db: db, syncStatus: status)
        let journals = FirestoreJournalRepository(auth: owner, keys: keys, db: db)
        let models = IntegrationConversationModels(uid: uid)
        let broker = LocalConversationService(manager: models, chats: repo, journals: journals, currentAccountID: { owner.currentUserId })
        let entry = JournalEntry(userId: uid, type: .text, title: "Practice", content: "Piano on Tuesday")
        var entryData = try entry.firestoreData(cipher: cipher)
        let entryIncarnation = GraphSourceRegistry.newIncarnation()
        entryData["graphSourceIncarnation"] = entryIncarnation
        entryData["graphSourceGeneration"] = Int64(1)
        let entryBatch = db.batch()
        entryBatch.setData(entryData, forDocument: db.collection("journals").document(entry.id))
        entryBatch.setData(GraphSourceRegistry.createFields(incarnation: entryIncarnation),
                           forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: entry.id))
        entryBatch.commit(completion: { _ in })

        let ai = StubChatAIService()
        let textChat = try await broker.createChat(kind: .text, title: "New", journalId: entry.id)
        let text = ChatViewModel(chatId: textChat.id, kind: .text, title: textChat.title, chats: repo, ai: ai, speech: MockSpeechTranscriber())
        await text.start(localConversations: broker)
        text.draft = "Text controller fixture"
        await text.send()
        XCTAssertNil(text.failedSend)
        let textMessages = try await repo.cachedMessages(for: textChat)
        XCTAssertEqual(textMessages.map(\.role), [.user, .assistant])

        let audio = SyntheticCallAudio()
        let service = syntheticVoiceService(chats: repo, ai: ai, audio: audio)
        let voice = VoiceCallViewModel(voice: service, chats: repo, credits: MockCreditService(), journalId: entry.id)
        await voice.start(localConversations: broker)
        try await waitUntil { voice.transcript.count == 1 && voice.speakingState == .listening }
        audio.utterance()
        try await waitUntil { voice.transcript.count == 3 && voice.speakingState == .listening }
        let voiceChat = try XCTUnwrap(voice.chat)
        let voiceMessages = voice.transcript
        await voice.endCall()
        await LocalVoiceCallService.waitForRecordingSave(chatId: voiceChat.id)
        // Both parents and all five messages have receipts while fully offline.
        try await waitUntil { status.pendingCount(accountID: uid) == 7 }
        XCTAssertFalse(models.prompts.isEmpty)
        XCTAssertTrue(models.prompts.allSatisfy { prompt in
            prompt.contains { $0.content.contains("Piano on Tuesday") }
        })
        XCTAssertEqual(ai.streamCalls + ai.voiceContextCalls + ai.voiceTurnContextCalls, 0)

        try await db.enableNetwork()
        try await db.waitForPendingWrites()
        for (chat, expected) in [(textChat, textMessages), (voiceChat, voiceMessages)] {
            let parent = db.collection("chats").document(chat.id)
            let metadata = try await parent.getDocument(source: .server)
            XCTAssertEqual(metadata.data()?["localModelID"] as? String, "fixture")
            XCTAssertNotNil(metadata.data()?["title"] as? [String: Any])
            let snapshot = try await parent.collection("messages").getDocuments(source: .server)
            XCTAssertEqual(Set(snapshot.documents.map(\.documentID)), Set(expected.map(\.id)))
            for doc in snapshot.documents {
                XCTAssertNotNil(doc.data()["text"] as? [String: Any])
                let decoded = try XCTUnwrap(ChatMessage(documentId: doc.documentID, data: doc.data(), cipher: cipher))
                XCTAssertEqual(decoded.text, expected.first { $0.id == decoded.id }?.text)
            }
        }
        try await waitUntil { status.pendingCount(accountID: uid) == 0 }
        XCTAssertEqual(status.issueCount(accountID: uid), 0)
        try await db.terminate()
        try await db.clearPersistence()
        _ = await app.delete()
    }

    private func exerciseQueue(reconnect: Bool) async throws {
        let app = try emulatorApp(named: "LocalQueue-" + UUID().uuidString)
        let auth = Auth.auth(app: app)
        auth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let owner = EmulatorIdentity()
        if reconnect { owner.currentUserId = try await auth.signInAnonymously().user.uid }
        let uid = try XCTUnwrap(owner.currentUserId)
        let db = try await offlineFirestore(for: app)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        let cipher = try await keys.loadCipher(userId: uid)
        let repo = FirestoreChatRepository(auth: owner, keys: keys, media: MockMediaUploader(), db: db, syncStatus: LocalChatSyncStatus(directory: directory))
        let journals = FirestoreJournalRepository(auth: owner, keys: keys, db: db)
        let entry = JournalEntry(userId: uid, type: .text, title: "Focal title", content: "Focal excerpt")
        var entryData = try entry.firestoreData(cipher: cipher)
        let entryIncarnation = GraphSourceRegistry.newIncarnation()
        entryData["graphSourceIncarnation"] = entryIncarnation
        entryData["graphSourceGeneration"] = Int64(1)
        let entryBatch = db.batch()
        entryBatch.setData(entryData, forDocument: db.collection("journals").document(entry.id))
        entryBatch.setData(GraphSourceRegistry.createFields(incarnation: entryIncarnation),
                           forDocument: GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: entry.id))
        entryBatch.commit(completion: { _ in })
        let cached = try await journals.cachedEntries(accountID: uid, focalID: entry.id)
        XCTAssertEqual(cached.map(\.content), ["Focal excerpt"])

        let profiles = FirestoreProfileRepository(auth: owner, keys: keys, db: db)
        let profile = UserProfile(id: uid, biography: "I build violins.")
        db.collection("users").document(uid).setData(try profile.firestoreData(cipher: cipher), completion: { _ in })
        let cachedProfile = try await profiles.cachedProfile(accountID: uid)
        XCTAssertEqual(cachedProfile?.biography, profile.biography)
        do {
            _ = try await profiles.cachedProfile(accountID: "different-account")
            XCTFail("Read another account's profile")
        } catch { XCTAssertEqual(error as? LocalModelError, .signedOut) }

        let encouragements = FirestoreEncouragementRepository(auth: owner, keys: keys, db: db)
        let echo = EncouragementMessage(id: "2026-12-03_morning", timeOfDay: .morning, text: "Local reflection",
                                        createdAt: Date(), deliveredAt: nil)
        let echoRef = db.collection("dailyEncouragements").document(uid).collection("messages").document(echo.id)
        echoRef.setData(try echo.firestoreData(cipher: cipher), completion: { _ in })
        let focal = try await encouragements.cachedMirrorFocalText(accountID: uid, id: echo.id)
        XCTAssertTrue(focal?.contains("Local reflection") == true)
        let missing = try await encouragements.cachedMirrorFocalText(accountID: uid, id: "2025-01-01_morning")
        XCTAssertNil(missing)

        let chat = Chat(userId: uid, kind: .text, title: "Local title", journalId: entry.id,
                        journalTitle: "Focal title", localModelID: "fixture-model")
        try await repo.createLocalChat(chat)
        let sourceRef = db.collection("chats").document(chat.id)
        let createdGenerationSnapshot = try await sourceRef.getDocument(source: .cache)
        let createdGeneration = try XCTUnwrap(createdGenerationSnapshot.data()?["graphSourceGeneration"] as? Int64)
        let message = ChatMessage(role: .user, text: "Private turn")
        try await repo.appendLocalMessage(message, to: chat)
        let firstGenerationSnapshot = try await sourceRef.getDocument(source: .cache)
        let firstGeneration = try XCTUnwrap(firstGenerationSnapshot.data()?["graphSourceGeneration"] as? Int64)
        XCTAssertEqual(createdGeneration, 1)
        XCTAssertEqual(firstGeneration, createdGeneration + 1)
        try await repo.appendLocalMessage(message, to: chat)
        let secondGenerationSnapshot = try await sourceRef.getDocument(source: .cache)
        let secondGeneration = try XCTUnwrap(secondGenerationSnapshot.data()?["graphSourceGeneration"] as? Int64)
        XCTAssertEqual(secondGeneration, firstGeneration + 1)
        try await repo.updateLocalTitle("Updated title", for: chat)
        let parent = db.collection("chats").document(chat.id)
        let child = parent.collection("messages").document(message.id)
        let queued = try await parent.getDocument(source: .cache)
        XCTAssertTrue(queued.metadata.hasPendingWrites)
        XCTAssertNil(queued.data()?["journalTitle"])
        XCTAssertNotNil(queued.data()?["title"] as? [String: Any])
        let restored = try await repo.cachedChat(id: chat.id)
        XCTAssertEqual(restored.title, "Updated title")
        XCTAssertEqual(restored.localModelID, chat.localModelID)
        let messages = try await repo.cachedMessages(for: restored)
        XCTAssertEqual(messages.map(\.id), [message.id])
        XCTAssertEqual(messages.first?.text, message.text)

        if !reconnect {
            let voiceChat = Chat(userId: uid, kind: .voice, title: "Prior call", localModelID: "fixture-model")
            try await repo.createLocalChat(voiceChat)
            try await repo.appendLocalMessage(ChatMessage(role: .user, text: "Practice at noon"), to: voiceChat)
            try await repo.appendLocalMessage(ChatMessage(role: .assistant, text: "Assistant suggestion"), to: voiceChat)
            let nextChat = Chat(userId: uid, title: "New chat", localModelID: "fixture-model")
            let excerpts = try await repo.cachedSessionExcerpts(for: nextChat)
            XCTAssertEqual(Set(excerpts), Set(["Text chat: Private turn", "Voice call: Practice at noon"]))
            let ownExcerpts = try await repo.cachedSessionExcerpts(for: voiceChat)
            XCTAssertEqual(ownExcerpts, ["Text chat: Private turn"])

            var fact = UserFactFixtures.fact("concert", statement: "Preparing for a concert.")
            fact.importance = 8
            let facts = FirestoreUserFactRepository(auth: owner, keys: keys, db: db)
            db.collection("userFacts").document(uid).collection("facts").document(fact.id)
                .setData(try fact.firestoreData(cipher: cipher), completion: { _ in })
            let cachedFacts = try await facts.cached(accountID: uid)
            XCTAssertEqual(cachedFacts.map(\.statement), [fact.statement])
        }

        if reconnect {
            var hostedCompleted = false
            let hosted = Task {
                _ = try await repo.createChat(kind: .text, title: "Hosted control")
                hostedCompleted = true
            }
            var hostedQueued = false
            for _ in 0..<100 {
                let snapshot = try await db.collection("chats").whereField("userId", isEqualTo: uid).getDocuments(source: .cache)
                hostedQueued = snapshot.documents.contains { $0.data()["localModelID"] == nil && $0.metadata.hasPendingWrites }
                if hostedQueued { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(hostedQueued)
            XCTAssertFalse(hostedCompleted)
            try await db.enableNetwork()
            try await hosted.value
            XCTAssertTrue(hostedCompleted)
            try await db.waitForPendingWrites()
            let remote = try await parent.getDocument(source: .server)
            let remoteMessage = try await child.getDocument(source: .server)
            XCTAssertFalse(remote.metadata.hasPendingWrites)
            XCTAssertEqual(remote.data()?["localModelID"] as? String, chat.localModelID)
            XCTAssertEqual(Chat(documentId: chat.id, data: remote.data() ?? [:], cipher: cipher)?.title, "Updated title")
            XCTAssertNotNil(remoteMessage.data()?["text"] as? [String: Any])
            XCTAssertEqual(ChatMessage(documentId: message.id, data: remoteMessage.data() ?? [:], cipher: cipher)?.text, message.text)
            do {
                try await parent.updateData(["localModelID": FieldValue.delete()])
                XCTFail("Rewriting a local conversation as hosted succeeded")
            } catch {
                XCTAssertEqual((error as NSError).code, FirestoreErrorCode.permissionDenied.rawValue)
            }

            // Rules reject this optimistic parent after reconnect. Its failure
            // must remain visible to the originating UI even after local acceptance.
            try await db.disableNetwork()
            let wrongUID = "fixture-other-user"
            owner.currentUserId = wrongUID
            _ = try await keys.loadCipher(userId: wrongUID)
            let denied = Chat(userId: wrongUID, localModelID: "fixture-model")
            try await repo.createLocalChat(denied)
            try await db.enableNetwork()
            try await db.waitForPendingWrites()
            for _ in 0..<100 where repo.syncStatus.issueCount(accountID: wrongUID) == 0 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(repo.syncStatus.issueCount(accountID: wrongUID), 1)
            XCTAssertEqual(repo.syncStatus.pendingCount(accountID: wrongUID), 0)
            XCTAssertNotNil(repo.syncStatus.issue(accountID: wrongUID, chatID: denied.id))
            XCTAssertNil(repo.syncStatus.issue(accountID: uid, chatID: denied.id))
        }
        try await db.terminate()
        try await db.clearPersistence()
        _ = await app.delete()
    }
}

private final class EphemeralSecrets: SecretStore {
    private var values: [String: Data] = [:]
    func data(for account: String) -> Data? { values[account] }
    func set(_ data: Data, for account: String) { values[account] = data }
    func remove(for account: String) { values[account] = nil }
}

@MainActor private final class EmulatorIdentity: AuthService {
    private var observers: [UUID: AsyncStream<String?>.Continuation] = [:]
    var currentUserId: String? = "offline-fixture" {
        didSet { for continuation in observers.values { continuation.yield(currentUserId) } }
    }
    var currentUserInfo: AuthUserInfo? { nil }
    func authStateStream() -> AsyncStream<String?> {
        AsyncStream { continuation in
            let id = UUID()
            observers[id] = continuation
            continuation.yield(currentUserId)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.observers.removeValue(forKey: id) }
            }
        }
    }
    func signInWithApple() async throws { throw AuthServiceError.notImplemented("test") }
    func signInWithGoogle() async throws { throw AuthServiceError.notImplemented("test") }
    func signInWithWallet() async throws { throw AuthServiceError.notImplemented("test") }
    func signIn(email: String, password: String) async throws { throw AuthServiceError.notImplemented("test") }
    func createAccount(email: String, password: String) async throws { throw AuthServiceError.notImplemented("test") }
    func sendPasswordReset(email: String) async throws { throw AuthServiceError.notImplemented("test") }
    func linkWallet() async throws -> String { throw AuthServiceError.notImplemented("test") }
    func signOut() throws { currentUserId = nil }
    func deleteAccount() async throws { currentUserId = nil }
}
