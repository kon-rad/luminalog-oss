import XCTest
@testable import LuminaLog

/// The API as the model sees it: one account answer and a queue of run answers.
private final class StubMigrationAPI: VaultMigrationAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var held = VaultAccount(backend: "firestore", migrationState: "none")
    private var runs: [Result<VaultMigrationRun, Error>] = []
    private var starts: [Result<VaultMigrationRun, Error>] = []
    private var keys: [Data] = []
    private var polls = 0

    init(backend: String = "firestore", allowed: Bool = true) {
        held.backend = backend
        held.migrationAllowed = allowed
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var sentKeys: [Data] { locked { keys } }
    var pollCount: Int { locked { polls } }
    /// Answers of `GET /migration/run`, in order. The last one repeats.
    func answer(_ runs: VaultMigrationRun...) { locked { self.runs = runs.map { .success($0) } } }
    func failPolls(_ error: Error) { locked { runs = [.failure(error)] } }
    /// Answers of `POST /migration/run`, in order. The last one repeats.
    func answerStart(_ results: Result<VaultMigrationRun, Error>...) { locked { starts = results } }

    func getAccount() async throws -> VaultAccount { locked { held } }

    func startMigrationRun(dataKey: Data) async throws -> VaultMigrationRun {
        try locked { () -> Result<VaultMigrationRun, Error> in
            keys.append(dataKey)
            if starts.count > 1 { return starts.removeFirst() }
            return starts.first ?? .success(VaultMigrationRun(state: "running"))
        }.get()
    }

    func migrationRun() async throws -> VaultMigrationRun {
        try locked { () -> Result<VaultMigrationRun, Error> in
            polls += 1
            if runs.count > 1 { return runs.removeFirst() }
            return runs.first ?? .success(VaultMigrationRun(state: "idle"))
        }.get()
    }
}

private final class OneAnswerTransport: VaultHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let body: String

    init(_ body: String) { self.body = body }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

@MainActor
final class VaultMigrationModelTests: XCTestCase {

    private let key = Data((0..<32).map { UInt8($0) })
    private var switchedCalls = 0
    private var defaults: UserDefaults!

    override func setUp() async throws {
        switchedCalls = 0
        let suite = "vault-migration-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    private func model(_ api: StubMigrationAPI?, key: Data? = nil, locked: Bool = false) -> VaultMigrationModel {
        let dataKey = locked ? nil : (key ?? self.key)
        return VaultMigrationModel(
            environment: .init(api: { api }, dataKey: { dataKey }, switched: { [weak self] in self?.switchedCalls += 1 }),
            defaults: defaults)
    }

    private func running(_ stage: String, _ done: Int = 0, _ total: Int = 0) -> VaultMigrationRun {
        VaultMigrationRun(state: "running", stage: stage, done: done, total: total)
    }

    // MARK: Offer

    func testOfferIsShownOnlyToAnAllowedAccountOnFirestore() async {
        let allowed = model(StubMigrationAPI())
        await allowed.refresh()
        XCTAssertEqual(allowed.state, .offer)
        XCTAssertTrue(allowed.presented)

        let refused = model(StubMigrationAPI(allowed: false))
        await refused.refresh()
        XCTAssertEqual(refused.state, .hidden)
        XCTAssertFalse(refused.presented)

        let onVault = model(StubMigrationAPI(backend: "vault", allowed: true))
        await onVault.refresh()
        XCTAssertEqual(onVault.state, .hidden)
        XCTAssertFalse(onVault.presented)

        let signedOut = model(nil)
        await signedOut.refresh()
        XCTAssertEqual(signedOut.state, .hidden)
    }

    func testAnOlderAPIThatDoesNotSayIsReadAsNotAllowed() throws {
        let account = try URLSessionCatalogClient.parseAccount(["backend": "firestore", "migrationState": "none"])
        XCTAssertFalse(account.migrationAllowed)
        let allowed = try URLSessionCatalogClient.parseAccount(["backend": "firestore", "migrationAllowed": true])
        XCTAssertTrue(allowed.migrationAllowed)
    }

    func testNotNowKeepsTheOfferInSettingsAndStopsOfferingItForADay() async {
        let api = StubMigrationAPI()
        let first = model(api)
        await first.refresh()
        first.snooze()
        XCTAssertFalse(first.presented)
        XCTAssertEqual(first.state, .offer)

        let nextLaunch = model(api)
        await nextLaunch.refresh()
        XCTAssertEqual(nextLaunch.state, .offer, "still reachable from Settings")
        XCTAssertFalse(nextLaunch.presented)

        defaults.set(Date().timeIntervalSince1970 - 1, forKey: "vaultMigration.snoozedUntil")
        let later = model(api)
        await later.refresh()
        XCTAssertTrue(later.presented)
    }

    func testARunThatIsUnderWayIsPickedUpAtLaunch() async {
        let api = StubMigrationAPI()
        api.answer(running("copying_messages", 40, 90))
        let model = model(api)
        model.snooze()
        await model.refresh()
        XCTAssertEqual(model.state, .running(running("copying_messages", 40, 90)))
        XCTAssertTrue(model.presented, "a running move is shown even after Not now")
        XCTAssertTrue(api.sentKeys.isEmpty)
    }

    func testADryRunOnTheServerIsNotShownAsAMove() async {
        let api = StubMigrationAPI()
        api.answer(VaultMigrationRun(state: "running", stage: "copying_entries", dryRun: true))
        let model = model(api)
        await model.refresh()
        XCTAssertEqual(model.state, .offer)
    }

    // MARK: Start

    func testStartSendsTheDataKey() async {
        let api = StubMigrationAPI()
        let model = model(api)
        await model.refresh()
        await model.start()
        XCTAssertEqual(api.sentKeys, [key])
        XCTAssertTrue(model.isRunning)
    }

    func testStartWithoutAKeySendsNothing() async {
        let api = StubMigrationAPI()
        let model = model(api, locked: true)
        await model.start()
        XCTAssertTrue(api.sentKeys.isEmpty)
        XCTAssertEqual(model.state, .failed(VaultMigrationModel.locked))
    }

    func testStartRefusals() async {
        let notAllowed = StubMigrationAPI()
        notAllowed.answerStart(.failure(VaultCatalogError.http(status: 403, code: "migration_not_allowed")))
        let hidden = model(notAllowed)
        await hidden.refresh()
        await hidden.start()
        XCTAssertEqual(hidden.state, .hidden)
        XCTAssertFalse(hidden.presented)

        let already = StubMigrationAPI()
        already.answerStart(.failure(VaultCatalogError.http(status: 409, code: "already_on_vault")))
        let done = model(already)
        await done.start()
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(switchedCalls, 1)

        let down = StubMigrationAPI()
        down.answerStart(.failure(VaultCatalogError.unavailable(status: 503)))
        let failed = model(down)
        await failed.start()
        XCTAssertEqual(failed.state, .failed(VaultMigrationModel.noConnection))

        // A 409 or 400 that is not "already on the vault" is a refusal, never a success.
        for (status, code) in [(409, "too_many_runs"), (400, "data_key_rejected")] {
            let refusing = StubMigrationAPI()
            refusing.answerStart(.failure(VaultCatalogError.http(status: status, code: code)))
            let refused = model(refusing)
            await refused.start()
            XCTAssertEqual(refused.state, .failed(VaultMigrationModel.refused))
        }
        XCTAssertEqual(switchedCalls, 1)
    }

    // MARK: Progress

    func testPollingMapsEveryStage() async {
        let stages: [(String, String)] = [
            ("starting", "Getting ready"), ("copying_entries", "Entries 120 of 340"),
            ("copying_conversations", "Conversations 120 of 340"), ("copying_messages", "Messages 120 of 340"),
            ("copying_profile", "Profile 120 of 340"), ("copying_reports", "Reports and reflections 120 of 340"),
            ("copying_memories", "Memories 120 of 340"), ("verifying", "Checking the copy 120 of 340"),
            ("fencing", "Pausing changes 120 of 340"), ("copying_changes", "Copying recent changes 120 of 340"),
            ("switching", "Finishing 120 of 340"),
        ]
        let api = StubMigrationAPI()
        let model = model(api)
        await model.start()
        var previous = -1.0
        for (stage, label) in stages {
            let run = stage == "starting" ? running(stage) : running(stage, 120, 340)
            api.answer(run)
            await model.poll()
            XCTAssertEqual(model.state, .running(run))
            XCTAssertEqual(run.label, label)
            XCTAssertGreaterThan(run.fraction, previous, "\(stage) moves the bar forward")
            XCTAssertLessThanOrEqual(run.fraction, 1)
            previous = run.fraction
        }
        XCTAssertEqual(running("copying_entries", 500, 340).label, "Entries 340 of 340")
        XCTAssertEqual(running("switching", 1, 1).fraction, 1)
        XCTAssertEqual(running("a_stage_from_the_future", 1, 2).label, "Getting ready 1 of 2")
    }

    func testAPollThatFailsChangesNothing() async {
        let api = StubMigrationAPI()
        let model = model(api)
        await model.start()
        api.answer(running("copying_entries", 5, 10))
        await model.poll()
        api.failPolls(VaultCatalogError.network("offline"))
        await model.poll()
        XCTAssertEqual(model.state, .running(running("copying_entries", 5, 10)))
    }

    func testInterruptedSendsTheKeyAgain() async {
        let api = StubMigrationAPI()
        let model = model(api)
        await model.start()
        api.answer(VaultMigrationRun(state: "interrupted", stage: "copying_messages", done: 10, total: 90))
        api.answerStart(.success(running("copying_messages", 10, 90)))
        await model.poll()
        XCTAssertEqual(api.sentKeys, [key, key])
        XCTAssertEqual(model.state, .running(running("copying_messages", 10, 90)))
    }

    func testInterruptedAtLaunchSendsTheKeyWithoutATap() async {
        let api = StubMigrationAPI()
        api.answer(VaultMigrationRun(state: "interrupted", stage: "verifying"))
        api.answerStart(.success(running("verifying")))
        let model = model(api)
        await model.refresh()
        XCTAssertEqual(api.sentKeys, [key])
        XCTAssertEqual(model.state, .running(running("verifying")))
        XCTAssertTrue(model.presented)
    }

    func testFailedShowsTheReasonAndTryAgainStartsOver() async {
        let api = StubMigrationAPI()
        let model = model(api)
        await model.start()
        api.answer(VaultMigrationRun(state: "failed", stage: "verifying", error: "2 entries could not be read."))
        await model.poll()
        XCTAssertEqual(model.state, .failed("2 entries could not be read."))
        XCTAssertEqual(switchedCalls, 0)

        api.answer(VaultMigrationRun(state: "failed"))
        await model.start()
        XCTAssertEqual(api.sentKeys.count, 2)
        XCTAssertTrue(model.isRunning)
        await model.poll()
        XCTAssertEqual(model.state, .failed(VaultMigrationModel.stopped), "a failure without a reason still says something")
    }

    func testDoneSwitchesTheBackend() async {
        let api = StubMigrationAPI()
        let model = model(api)
        await model.refresh()
        await model.start()
        api.answer(running("switching"), VaultMigrationRun(state: "done", stage: "switching"))
        await model.poll()
        XCTAssertEqual(switchedCalls, 0)
        await model.poll()
        XCTAssertEqual(model.state, .done)
        XCTAssertEqual(switchedCalls, 1)
        XCTAssertEqual(model.switches, 1)

        let before = api.pollCount
        await model.poll()
        XCTAssertEqual(api.pollCount, before, "nothing is asked once the run ended")
    }

    func testFollowStopsWhenTheRunEnds() async {
        let api = StubMigrationAPI()
        let model = model(api)
        await model.start()
        api.answer(VaultMigrationRun(state: "done"))
        await model.follow()
        XCTAssertEqual(model.state, .done)
        XCTAssertEqual(api.pollCount, 1)
    }

    // MARK: Requests

    func testTheClientCallsTheRunRouteWithTheKeyAndBothHeaders() async throws {
        let transport = OneAnswerTransport(#"{"runId":"r1","state":"running","stage":"copying_entries","done":3,"total":9,"error":null,"dryRun":false}"#)
        let client = URLSessionCatalogClient(
            baseURL: URL(string: "https://api.example.test/v1/vault")!,
            gate: VaultAccountGate(account: "alice", currentAccount: { "alice" }), deviceId: "ios-device-1",
            token: { _ in "token-1" }, transport: transport)

        let started = try await client.startMigrationRun(dataKey: key)
        let status = try await client.migrationRun()
        XCTAssertEqual(started, VaultMigrationRun(state: "running", stage: "copying_entries", done: 3, total: 9))
        XCTAssertEqual(status, started)

        let post = transport.requests[0]
        XCTAssertEqual(post.httpMethod, "POST")
        XCTAssertEqual(post.url?.absoluteString, "https://api.example.test/v1/vault/migration/run")
        let body = try VaultJSON.parse(post.httpBody ?? Data())
        XCTAssertEqual(body["dataKey"]?.stringValue, key.base64EncodedString())
        XCTAssertEqual(body["dryRun"]?.boolValue, false)
        let get = transport.requests[1]
        XCTAssertEqual(get.httpMethod, "GET")
        XCTAssertEqual(get.url?.absoluteString, "https://api.example.test/v1/vault/migration/run")
        XCTAssertNil(get.httpBody)
        for request in [post, get] {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Argo-Vault-Format"), "1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Argo-Device-Id"), "ios-device-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-1")
        }
    }
}
