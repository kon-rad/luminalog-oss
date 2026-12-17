import XCTest
@testable import LuminaLog

/// The rules that decide where an account's journal is read from.
@MainActor
final class VaultBackendResolverTests: XCTestCase {

    private var lastKnown = MemoryLastKnownStore()
    private var clock = Date(timeIntervalSince1970: 1_765_800_000)
    private var answers: [Result<VaultAccount, Error>] = []

    private func makeResolver() -> VaultBackendResolver {
        VaultBackendResolver(
            currentUid: { "alice" },
            fetchAccount: { [unowned self] _ in
                let next = self.answers.count > 1 ? self.answers.removeFirst() : self.answers[0]
                return try next.get()
            },
            lastKnown: lastKnown, now: { [unowned self] in self.clock })
    }

    private let firestore = VaultAccount(backend: "firestore", migrationState: "none")
    private let vault = VaultAccount(
        backend: "vault", migrationState: "switched", storageGeneration: 1, vaultId: "v1", root: "users/alice/")

    func testVaultLaunchSkipsLegacyHistoryScans() async {
        answers = [.success(vault)]
        let resolver = makeResolver()
        let allowed = await resolver.allowsLegacyScan(uid: "alice")
        let repeatCheck = await resolver.allowsLegacyScan(uid: "alice")
        XCTAssertFalse(allowed)
        XCTAssertFalse(repeatCheck)
        XCTAssertEqual(resolver.lookups, 1)
        let differentAccount = await resolver.allowsLegacyScan(uid: "bob")
        XCTAssertFalse(differentAccount)
    }

    func testAFirestoreAnswerMeansFirestoreAndIsAskedOnce() async {
        answers = [.success(firestore)]
        let resolver = makeResolver()
        XCTAssertNil(resolver.peek())
        let first = await resolver.resolve()
        let second = await resolver.resolve()
        XCTAssertEqual(first, .firestore)
        XCTAssertEqual(second, .firestore)
        XCTAssertEqual(resolver.peek(), .firestore)
        clock.addTimeInterval(3600)
        _ = await resolver.resolve()
        XCTAssertEqual(resolver.lookups, 1, "asked once per account and session")
        XCTAssertNil(lastKnown.stored["alice"])
    }

    func testAnOlderAPIAnswering404MeansFirestoreForGood() async {
        answers = [.failure(VaultCatalogError.http(status: 404, code: "not_found"))]
        let resolver = makeResolver()
        let backend = await resolver.resolve()
        XCTAssertEqual(backend, .firestore)
        clock.addTimeInterval(3600)
        _ = await resolver.resolve()
        XCTAssertEqual(resolver.lookups, 1, "a 404 is an answer, not an outage")
    }

    func testAnAccountNeverSeenOnTheVaultUsesFirestoreWhenTheRouteFails() async {
        answers = [.failure(VaultCatalogError.unavailable(status: 503)), .failure(VaultCatalogError.network("offline")), .success(firestore)]
        let resolver = makeResolver()
        let first = await resolver.resolve()
        XCTAssertEqual(first, .firestore)
        // The failure is not final: the route is asked again after 30 seconds.
        _ = await resolver.resolve()
        XCTAssertEqual(resolver.lookups, 1)
        clock.addTimeInterval(31)
        let second = await resolver.resolve()
        XCTAssertEqual(second, .firestore)
        XCTAssertEqual(resolver.lookups, 2)
    }

    func testAVaultAnswerIsRememberedOnTheDevice() async {
        answers = [.success(vault)]
        let resolver = makeResolver()
        let backend = await resolver.resolve()
        XCTAssertEqual(backend, .vault(vault))
        XCTAssertEqual(lastKnown.stored["alice"], "vault")
        XCTAssertTrue(resolver.isKnownVault("alice"))
    }

    func testAKnownVaultAccountNeverFallsBackToFirestore() async {
        lastKnown.stored["alice"] = "vault"
        answers = [
            .failure(VaultCatalogError.unavailable(status: 503)),
            .failure(VaultCatalogError.network("offline")),
            .failure(VaultCatalogError.http(status: 404, code: "not_found")),
            .success(firestore),
            .success(vault),
        ]
        let resolver = makeResolver()
        let expected: [JournalBackend] = [
            .unavailable(.vaultUnavailable), .unavailable(.unreachable), .unavailable(.unreachable),
            .unavailable(.accountMissing), .vault(vault),
        ]
        for want in expected {
            let got = await resolver.resolve()
            XCTAssertEqual(got, want)
            XCTAssertEqual(lastKnown.stored["alice"], "vault")
            clock.addTimeInterval(31)
        }
        XCTAssertEqual(resolver.lookups, 5, "an unavailable answer is retried")
    }

    func testOnlyAnExplicitRollbackReturnsAVaultAccountToFirestore() async {
        lastKnown.stored["alice"] = "vault"
        answers = [.success(VaultAccount(backend: "firestore", migrationState: "rolled_back"))]
        let resolver = makeResolver()
        let backend = await resolver.resolve()
        XCTAssertEqual(backend, .firestore)
        XCTAssertEqual(lastKnown.stored["alice"], "firestore")
        XCTAssertFalse(resolver.isKnownVault("alice"))
    }

    func testListenersHearTheDecision() async {
        answers = [.success(vault)]
        let resolver = makeResolver()
        var heard: [JournalBackend] = []
        _ = resolver.onChange { _, backend in heard.append(backend) }
        _ = await resolver.resolve()
        XCTAssertEqual(heard, [.vault(vault)])
    }
}

/// The app's repositories with the backend chosen per account.
@MainActor
final class VaultWiringTests: XCTestCase {

    private func entry(_ id: String, _ content: String, at date: Date = Date(timeIntervalSince1970: 1_765_700_000)) -> JournalEntry {
        var entry = MockData.journalEntries[0]
        entry.id = id
        entry.userId = MockData.userId
        entry.content = content
        entry.createdAt = date
        entry.updatedAt = date
        entry.media = []
        return entry
    }

    private func message(_ id: String, _ role: MessageRole, _ text: String, _ second: TimeInterval) -> ChatMessage {
        ChatMessage(id: id, role: role, text: text, createdAt: Date(timeIntervalSince1970: 1_765_700_000 + second))
    }

    // MARK: Firestore accounts

    func testAFirestoreAccountRunsNoVaultCode() async throws {
        let fixture = try await WiringFixture()
        await fixture.router.accountChanged(to: fixture.uid)

        // Launch, timeline, entry open, a write and a chat turn.
        _ = await firstValue(fixture.journals.recentEntries(limit: 20))
        _ = await firstValue(fixture.chats.chats())
        _ = await firstValue(fixture.profiles.profile())
        try await fixture.journals.save(entry("e1", "On Firestore."))
        _ = try await fixture.journals.entries(after: nil, limit: 20)
        _ = await firstValue(fixture.journals.entry(id: "e1"))
        let chat = try await fixture.chats.createChat(kind: .text, title: "Talk", journalId: nil, journalTitle: nil, mirrorId: nil)
        try await fixture.chats.appendMessage(message("m1", .user, "Hello", 1), to: chat.id)
        try fixture.chats.stageVoiceTurn(message("m2", .user, "Spoken", 2), chatId: chat.id)
        _ = try await fixture.reports.recentReports(limit: 5, after: nil)
        _ = try await fixture.facts.all()
        _ = try await fixture.encouragements.hasBatch(forDateKey: "2026-12-15")

        XCTAssertEqual(fixture.factory.opens, 0, "no vault session is opened for a Firestore account")
        XCTAssertEqual(fixture.runtime.sessionsOpened, 0)
        XCTAssertNil(fixture.status.display, "the Storage screen shows no sync row")
        let pending = await fixture.runtime.pendingCount(uid: fixture.uid)
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(fixture.resolver.lookups, 1, "the account route is asked once")
        for call in ["journal.recentEntries", "journal.save", "journal.entries", "journal.entry", "chat.chats",
                     "chat.createChat", "chat.appendMessage", "chat.stageVoiceTurn", "report.recent", "fact.all",
                     "encouragement.hasBatch"] {
            XCTAssertEqual(fixture.log.count(call), 1, "\(call) reaches Firestore exactly once")
        }
        let saved = try await fixture.firestoreJournals.inner.fetchEntries(ids: ["e1"])
        XCTAssertEqual(saved.first?.content, "On Firestore.")
    }

    func testAFirstLaunchStartsOnFirestoreWithoutWaitingForTheRoute() async throws {
        let gate = TestBox<CheckedContinuation<Void, Never>?>(nil)
        let fixture = try await WiringFixture()
        fixture.answer = {
            await withCheckedContinuation { gate.value = $0 }
            return VaultAccount(backend: "firestore", migrationState: "none")
        }
        try await fixture.firestoreJournals.inner.save(entry("e1", "Already here."))

        // The route has not answered, and both kinds of read are served from Firestore.
        let timeline = try await fixture.journals.entries(after: nil, limit: 20)
        XCTAssertEqual(timeline.map(\.id), ["e1"])
        let live = await firstValue(fixture.journals.recentEntries(limit: 20))
        XCTAssertEqual(live?.map(\.id), ["e1"])
        XCTAssertNil(fixture.resolver.peek(), "still unanswered")
        XCTAssertEqual(fixture.factory.opens, 0)

        let asked = await eventually { gate.value != nil }
        XCTAssertTrue(asked)
        gate.value?.resume()
        let settled = await eventually { fixture.resolver.peek() == .firestore }
        XCTAssertTrue(settled)
        XCTAssertEqual(fixture.resolver.lookups, 1)
    }

    func testAnAccountFoundToBeOnTheVaultMovesItsLiveStreamThere() async throws {
        let fixture = try await WiringFixture()
        let account = fixture.vaultAccount()
        let gate = TestBox<CheckedContinuation<Void, Never>?>(nil)
        fixture.answer = {
            await withCheckedContinuation { gate.value = $0 }
            return account
        }
        try await fixture.firestoreJournals.inner.save(entry("old", "Firestore copy."))

        var seen: [[String]] = []
        let reader = Task { @MainActor in
            for await entries in fixture.journals.recentEntries(limit: 20) {
                seen.append(entries.map(\.id))
                if entries.isEmpty { break }
            }
        }
        let first = await eventually { !seen.isEmpty }
        XCTAssertTrue(first)
        XCTAssertEqual(seen.first, ["old"], "Firestore is shown until the route answers")
        let asked = await eventually { gate.value != nil }
        XCTAssertTrue(asked)
        gate.value?.resume()
        // The vault of this account is empty: the stream now reports the vault's contents.
        let moved = await eventually { seen.last == [] }
        XCTAssertTrue(moved)
        reader.cancel()
        XCTAssertEqual(fixture.factory.opens, 1)
        XCTAssertEqual(fixture.lastKnown.stored[fixture.uid], "vault")
    }

    // MARK: Vault accounts

    func testAVaultAccountReadsNoJournalContentFromFirestore() async throws {
        let fixture = try await WiringFixture()
        fixture.switchToVault()
        await fixture.router.accountChanged(to: fixture.uid)

        // Launch.
        let launch = await firstValue(fixture.journals.recentEntries(limit: 20))
        XCTAssertEqual(launch, [])
        _ = await firstValue(fixture.chats.chats())
        let profile = await firstValue(fixture.profiles.profile())
        XCTAssertNotNil(profile.flatMap { $0 })

        // A write, the timeline, an entry opened.
        try await fixture.journals.save(entry("e1", "In the vault."))
        try await fixture.journals.save(entry("e2", "Second.", at: Date(timeIntervalSince1970: 1_765_710_000)))
        let timeline = try await fixture.journals.entries(after: nil, limit: 20)
        XCTAssertEqual(timeline.map(\.id), ["e2", "e1"])
        let opened = await firstValue(fixture.journals.entry(id: "e1"))
        XCTAssertEqual(opened.flatMap { $0 }?.content, "In the vault.")
        let fetched = try await fixture.journals.fetchEntries(ids: ["e1"])
        XCTAssertEqual(fetched.first?.content, "In the vault.")

        // A chat turn.
        let chat = try await fixture.chats.createChat(kind: .text, title: "Talk", journalId: "e1", journalTitle: "One", mirrorId: nil)
        try await fixture.chats.appendMessage(message("m1", .user, "Hello", 1), to: chat.id)
        let history = try await fixture.chats.conversationHistory(chatId: chat.id, interviewId: nil)
        XCTAssertEqual(history.map(\.text), ["Hello"])
        try await fixture.chats.appendMessage(message("m2", .assistant, "Hi there", 2), to: chat.id)
        let live = await firstValue(fixture.chats.messages(chatId: chat.id))
        XCTAssertEqual(live?.map(\.text), ["Hello", "Hi there"])

        // The same after the changes are committed to storage.
        let device = try XCTUnwrap(fixture.factory.lastDevice)
        await device.engine.drain()
        let committed = try await fixture.journals.entries(after: nil, limit: 20)
        XCTAssertEqual(committed.map(\.id), ["e2", "e1"])
        let vault = try await fixture.harness.vault()
        XCTAssertNotNil(vault.state.latest["e1"])

        XCTAssertEqual(fixture.log.calls, [], "no journal, chat, report or memory call reached Firestore")
        let stack = try XCTUnwrap(fixture.runtime.existing(fixture.uid))
        XCTAssertEqual(stack.session.stats.wholeLibraryReads, 0, "no read of every entry")
        XCTAssertEqual(fixture.factory.opens, 1, "one session per account")
        XCTAssertEqual(fixture.resolver.lookups, 1)
        XCTAssertEqual(fixture.status.display, .synced)
    }

    func testAKnownVaultAccountIsUnavailableAndNeverReadsFirestoreWhenTheRouteFails() async throws {
        let fixture = try await WiringFixture()
        fixture.lastKnown.stored[fixture.uid] = "vault"
        fixture.answer = { throw VaultCatalogError.unavailable(status: 503) }
        try await fixture.firestoreJournals.inner.save(entry("old", "Stale Firestore copy."))
        await fixture.router.accountChanged(to: fixture.uid)

        do {
            _ = try await fixture.journals.entries(after: nil, limit: 20)
            XCTFail("a known vault account must not be served from Firestore")
        } catch {
            XCTAssertEqual((error as? JournalUnavailableError)?.reason, .vaultUnavailable)
        }
        do {
            try await fixture.journals.save(entry("e9", "Must not land in Firestore."))
            XCTFail("a known vault account must not write to Firestore")
        } catch {
            XCTAssertTrue(error is JournalUnavailableError)
        }
        XCTAssertThrowsError(try fixture.chats.stageVoiceTurn(message("m1", .user, "Spoken", 1), chatId: "c1"))
        let live = await firstValue(fixture.journals.recentEntries(limit: 20), within: 0.5)
        XCTAssertNil(live, "nothing is shown from either store")
        XCTAssertEqual(fixture.log.calls, [])
        XCTAssertEqual(fixture.factory.opens, 0)
        XCTAssertEqual(fixture.status.display, .unavailable)

        // The route recovers: the account is served from its vault again.
        fixture.switchToVault()
        fixture.clock.addTimeInterval(31)
        let entries = try await fixture.journals.entries(after: nil, limit: 20)
        XCTAssertEqual(entries, [])
        XCTAssertEqual(fixture.log.calls, [])
        XCTAssertEqual(fixture.factory.opens, 1)
    }

    func testProfileIdentityStaysOnFirestoreAndPersonalTextGoesToTheVault() async throws {
        let fixture = try await WiringFixture()
        fixture.switchToVault()
        await fixture.router.accountChanged(to: fixture.uid)

        var profile = try XCTUnwrap(fixture.profileBase.currentProfile)
        profile.biography = "Written on the vault."
        try await fixture.profiles.update(profile)
        try await fixture.profiles.addTotalWords(delta: 12)

        let read = await firstValue(fixture.profiles.profile())
        XCTAssertEqual(read.flatMap { $0 }?.biography, "Written on the vault.")
        let stack = try XCTUnwrap(fixture.runtime.existing(fixture.uid))
        let record = try await stack.session.record(id: VaultRecordIds.profile)
        XCTAssertNotNil(record?["fields"]?["biography"])
    }

    // MARK: Voice turns

    func testAVoiceTurnIsOnDiskBeforeTheCallReturnsAndThenInTheConversation() async throws {
        let fixture = try await WiringFixture()
        fixture.switchToVault()
        await fixture.router.accountChanged(to: fixture.uid)
        let chat = try await fixture.chats.createChat(kind: .voice, title: "Call", journalId: nil, journalTitle: nil, mirrorId: nil)

        var first = message("v1", .user, "First thing said", 1)
        first.voiceSequence = 1
        var second = message("v2", .assistant, "The reply", 2)
        second.voiceSequence = 2
        try fixture.chats.stageVoiceTurn(first, chatId: chat.id)
        try fixture.chats.stageVoiceTurn(second, chatId: chat.id)

        // Synchronously durable: both files exist before any await, and hold no plaintext.
        let files = Self.files(under: fixture.factory.voiceTurnDirectory)
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), ["v1", "v2"])
        for file in files {
            let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            XCTAssertFalse(text.contains("First thing said"))
            XCTAssertFalse(text.contains("The reply"))
        }

        // A read waits for the turns and returns them in spoken order.
        let messages = try await fixture.chats.fetchMessages(chatId: chat.id)
        XCTAssertEqual(messages.map(\.text), ["First thing said", "The reply"])
        XCTAssertEqual(Self.files(under: fixture.factory.voiceTurnDirectory), [], "removed once the pending store holds them")
        XCTAssertEqual(fixture.log.calls, [])
    }

    func testAVoiceTurnLeftOnDiskByACrashIsStagedAtTheNextStart() async throws {
        let harness = try await VaultSyncHarness()
        let directory = harness.root.appendingPathComponent("voice", isDirectory: true)
        let device = try await harness.device("phone")
        let session = await harness.session(device)
        let chats = VaultChatRepository(session: session, voiceTurnDirectory: directory)
        let chat = try await chats.createChat(kind: .voice, title: "Call", journalId: nil, journalTitle: nil, mirrorId: nil)

        // The app stops between the file write and the staging: write the file as `stageVoiceTurn` does.
        let turn = message("v1", .user, "Said just before the crash", 1)
        let folder = directory.appendingPathComponent(
            String(VaultHash.sha256Hex(Data(chat.id.utf8)).prefix(32)), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let payload = try JSONEncoder().encode(turn).base64EncodedString()
        let sealed = try harness.key.sealEnvelope(payload, aad: "voice.pending." + chat.id)
        let json: VaultJSON = ["chatId": .string(chat.id), "env": VaultEnvelope.json(sealed)]
        try Data(json.encodedString().utf8).write(to: folder.appendingPathComponent("v1"))

        let relaunched = VaultChatRepository(session: session, voiceTurnDirectory: directory)
        let before = try await relaunched.fetchMessages(chatId: chat.id)
        XCTAssertEqual(before, [])
        let replayed = await relaunched.replayStagedVoiceTurns()
        XCTAssertEqual(replayed, 1)
        let after = try await relaunched.fetchMessages(chatId: chat.id)
        XCTAssertEqual(after.map(\.text), ["Said just before the crash"])
        XCTAssertEqual(Self.files(under: directory), [])

        // A file sealed for another conversation is not accepted.
        let stray = try harness.key.sealEnvelope(payload, aad: "voice.pending.other")
        let moved: VaultJSON = ["chatId": .string(chat.id), "env": VaultEnvelope.json(stray)]
        try Data(moved.encodedString().utf8).write(to: folder.appendingPathComponent("v1"))
        let rejected = await relaunched.replayStagedVoiceTurns()
        XCTAssertEqual(rejected, 0)
    }

    private static func files(under directory: URL) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
    }

    // MARK: Sign-out and status

    func testSignOutWithPendingChangesAsksFirstAndKeepsThem() async throws {
        let fixture = try await WiringFixture()
        fixture.switchToVault()
        await fixture.router.accountChanged(to: fixture.uid)
        try await fixture.journals.save(entry("e1", "Not uploaded yet."))
        try await fixture.journals.save(entry("e2", "Nor this."))

        let pending = await fixture.runtime.pendingCount(uid: fixture.uid)
        XCTAssertEqual(pending, 2)
        let shown = await eventually { fixture.status.display == .saving }
        XCTAssertTrue(shown)

        let model = ProfileViewModel(
            auth: fixture.auth, profiles: fixture.profiles, subscriptions: MockSubscriptionService(),
            credits: MockCreditService(), media: MockMediaUploader(), speech: MockSpeechTranscriber())
        XCTAssertEqual(model.signOutPrompt.title, "Sign out of Argo?")
        await model.prepareSignOut(pending: { await fixture.runtime.pendingCount(uid: fixture.uid) })
        XCTAssertEqual(model.signOutPrompt.pending, 2)
        XCTAssertEqual(model.signOutPrompt.title, "Sign out with unsaved changes?")
        XCTAssertEqual(model.signOutPrompt.confirm, "Sign Out Anyway")
        XCTAssertTrue(model.signOutPrompt.message.contains("2 changes have not reached your journal storage"))
        XCTAssertTrue(model.signOutPrompt.message.contains("Nothing is deleted"))

        // Signing out anyway ends the session and keeps the changes on the device.
        let device = try XCTUnwrap(fixture.factory.lastDevice)
        model.signOut()
        await fixture.router.accountChanged(to: nil)
        XCTAssertEqual(fixture.factory.closed, 1)
        XCTAssertNil(fixture.runtime.existing(fixture.uid))
        XCTAssertNil(fixture.status.display)
        let kept = try await device.pending.count()
        XCTAssertEqual(kept, 2, "nothing is discarded at sign-out")
    }

    func testSignOutOfAFirestoreAccountAsksTheSameQuestionAsBefore() async throws {
        let fixture = try await WiringFixture()
        let model = ProfileViewModel(
            auth: fixture.auth, profiles: fixture.profiles, subscriptions: MockSubscriptionService(),
            credits: MockCreditService(), media: MockMediaUploader(), speech: MockSpeechTranscriber())
        await model.prepareSignOut(pending: { await fixture.runtime.pendingCount(uid: fixture.uid) })
        XCTAssertEqual(model.signOutPrompt.title, "Sign out of Argo?")
        XCTAssertEqual(model.signOutPrompt.confirm, "Sign Out")
        XCTAssertEqual(model.signOutPrompt.cancel, "Cancel")
        XCTAssertEqual(model.signOutPrompt.message, "Your journal stays safely in your account.")
        XCTAssertEqual(fixture.factory.opens, 0)
    }

    func testTheStatusRowSaysWhatTheEngineReports() {
        func display(_ block: VaultSyncBlock?, pending: Int = 0, phase: VaultSyncPhase = .blocked) -> VaultSyncDisplay {
            VaultSyncDisplay.from(VaultSyncStatus(phase: block == nil ? phase : .blocked, block: block, pending: pending))
        }
        XCTAssertEqual(display(nil, phase: .idle), .synced)
        XCTAssertEqual(display(nil, pending: 39, phase: .syncing), .saving)
        XCTAssertEqual(display(nil, pending: 1, phase: .idle), .saving)
        XCTAssertEqual(display(nil, pending: 1, phase: .error).title, "Sync paused")
        XCTAssertEqual(display(nil, pending: 3, phase: .offline), .waiting(count: 3))
        XCTAssertEqual(VaultSyncDisplay.waiting(count: 1).title, "1 change waiting")
        XCTAssertEqual(VaultSyncDisplay.waiting(count: 3).title, "3 changes waiting")
        XCTAssertEqual(display(.staleGeneration, pending: 1), .storageChanged(count: 1))
        XCTAssertEqual(display(.staleGeneration).title, "Storage changed")
        XCTAssertEqual(VaultSyncDisplay.unavailable.title, "Journal unavailable")

        // Every refusal to write is shown as paused with a plain reason.
        for block in [VaultSyncBlock.writesPaused, .clientUpdateRequired, .readOnlyFormat, .rollbackDetected, .locked] {
            let shown = display(block, pending: 2)
            guard case .paused(let reason, 2) = shown else { return XCTFail("\(block) is not shown as paused") }
            XCTAssertEqual(shown.title, "Sync paused")
            XCTAssertFalse(reason.isEmpty)
            XCTAssertTrue(shown.detail.contains("2 changes are kept on this iPhone."))
        }
        // No prompt to update: the owner decided against one.
        let update = display(.clientUpdateRequired).detail.lowercased()
        XCTAssertFalse(update.contains("update required"))
        XCTAssertFalse(update.contains("app store"))
        XCTAssertFalse(update.contains("please update"))
    }

    func testAPausedVaultShowsPausedAndKeepsTheChange() async throws {
        let fixture = try await WiringFixture()
        fixture.switchToVault()
        await fixture.router.accountChanged(to: fixture.uid)
        try await fixture.journals.save(entry("e1", "Written while paused."))
        fixture.harness.catalog.setWritesPaused(true)
        let device = try XCTUnwrap(fixture.factory.lastDevice)
        await device.engine.drain()

        let shown = await eventually {
            if case .paused(_, 1) = fixture.status.display { return true }
            return false
        }
        XCTAssertTrue(shown, "shown: \(String(describing: fixture.status.display))")
        let timeline = try await fixture.journals.entries(after: nil, limit: 20)
        XCTAssertEqual(timeline.map(\.id), ["e1"], "the change is still readable on this device")
    }

    // MARK: Media

    func testNewMediaOfAVaultAccountIsWrittenUnderVaultObjects() async throws {
        let fixture = try await WiringFixture()
        fixture.switchToVault()
        await fixture.router.accountChanged(to: fixture.uid)
        let media = makeUploader()
        media.vaultRoute = { [router = fixture.router] in try await router.vault()?.opened.media }
        WiringURLProtocol.requests = []

        let target = try await media.presignUpload(s3Key: nil, kind: .audio, ext: "m4a", bytes: 10, journalId: "e1")
        let prefix = "users/\(fixture.uid)/vault/objects/"
        XCTAssertTrue(target.s3Key.hasPrefix(prefix), target.s3Key)
        let ref = String(target.s3Key.dropFirst("users/\(fixture.uid)/".count))
        XCTAssertEqual(fixture.factory.uploadRefs, [ref])
        XCTAssertEqual(target.url.absoluteString, "https://storage.example/put/" + ref)

        // A retry of the same object signs the same key again.
        let again = try await media.presignUpload(s3Key: target.s3Key, kind: .audio, ext: "m4a", bytes: 10, journalId: "e1")
        XCTAssertEqual(again.s3Key, target.s3Key)
        let view = try await media.viewURL(for: target.s3Key)
        XCTAssertEqual(view.absoluteString, "https://storage.example/get/" + ref)
        XCTAssertEqual(WiringURLProtocol.requests, [], "the media routes are not called for a vault object")

        // The entry records the reference, and reads it back as the same storage key.
        var saved = entry("e1", "With a recording.")
        saved.media = [MediaItem(s3Key: target.s3Key, kind: .audio, durationSec: 3)]
        try await fixture.journals.save(saved)
        let stack = try XCTUnwrap(fixture.runtime.existing(fixture.uid))
        let record = try await stack.session.record(id: "e1")
        XCTAssertEqual(record?["attachments"]?.arrayValue?.first?["ref"]?.stringValue, ref)
        let read = try await fixture.journals.fetchEntries(ids: ["e1"])
        XCTAssertEqual(read.first?.media.first?.s3Key, target.s3Key)

        // A file uploaded before the switch keeps using the media route.
        let legacy = "users/\(fixture.uid)/journals/e0/audio.m4a"
        _ = try? await media.presignUpload(s3Key: legacy, kind: .audio, ext: "m4a", bytes: 10, journalId: "e0")
        XCTAssertEqual(WiringURLProtocol.requests, ["/v1/media/upload-urls"])
    }

    func testMediaOfAFirestoreAccountUsesTheMediaRoutesAsBefore() async throws {
        let fixture = try await WiringFixture()
        await fixture.router.accountChanged(to: fixture.uid)
        let media = makeUploader()
        media.vaultRoute = { [router = fixture.router] in try await router.vault()?.opened.media }
        WiringURLProtocol.requests = []

        let target = try await media.presignUpload(s3Key: nil, kind: .audio, ext: "m4a", bytes: 10, journalId: "e1")
        XCTAssertEqual(target.s3Key, "users/u/journals/e1/a.m4a")
        XCTAssertEqual(WiringURLProtocol.requests, ["/v1/media/upload-urls"])
        XCTAssertEqual(fixture.factory.opens, 0)
        XCTAssertEqual(fixture.factory.uploadRefs, [])
    }

    func testAVaultUploadCarriesTheSignedCreateOnlyHeaderAndOtherUploadsCarryNothingNew() {
        let vault = URL(string: "https://storage.example/put/vault/objects/ab/abc?sig=1")!
        let legacy = URL(string: "https://storage.example/put/journals/e1/a.m4a?sig=2")!
        SignedUploadHeaders.shared.set(["If-None-Match": "*"], for: vault)

        var request = URLRequest(url: vault)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        SignedUploadHeaders.shared.apply(to: &request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "*")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        // Already stored by an earlier attempt of the same upload: done, not failed.
        XCTAssertEqual(SignedUploadHeaders.shared.outcome(412, for: vault), 200)
        XCTAssertEqual(SignedUploadHeaders.shared.outcome(403, for: vault), 403)

        var other = URLRequest(url: legacy)
        other.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        SignedUploadHeaders.shared.apply(to: &other)
        XCTAssertEqual(other.allHTTPHeaderFields ?? [:], ["Content-Type": "application/octet-stream"])
        XCTAssertEqual(SignedUploadHeaders.shared.outcome(412, for: legacy), 412)
    }

    private func makeUploader() -> ProxyMediaUploader {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WiringURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = ProxyAPIClient(
            baseURL: URL(string: "https://example.test")!, tokenProvider: WiringTokenProvider(), session: session)
        let keys = UserKeyStore(provider: WiringKeyProvider(), secrets: WiringSecretStore())
        return ProxyMediaUploader(api: api, keys: keys, session: session)
    }
}

private final class WiringTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

private final class WiringKeyProvider: KeyProvider {
    func fetchDataKey(userId: String) async throws -> Data { Data(repeating: 7, count: 32) }
}

private final class WiringSecretStore: SecretStore {
    private var storage: [String: Data] = [:]
    func data(for account: String) -> Data? { storage[account] }
    func set(_ data: Data, for account: String) { storage[account] = data }
    func remove(for account: String) { storage[account] = nil }
}

/// Answers the media upload route and records which paths were called.
private final class WiringURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requests: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request.url?.path ?? "")
        let body = #"{"files":[{"s3Key":"users/u/journals/e1/a.m4a","uploadUrl":"https://storage.example/legacy"}]}"#
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
