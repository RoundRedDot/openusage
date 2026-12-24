import XCTest
@testable import OpenUsage

@MainActor
final class QuotaRefreshTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func suite() -> UserDefaults {
        let name = "QuotaRefreshTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func store(_ providers: [ProviderRuntime], _ defaults: UserDefaults,
                       now: @escaping () -> Date) -> WidgetDataStore {
        WidgetDataStore(
            registry: .from(providers), providers: providers,
            cache: ProviderSnapshotCache(userDefaults: defaults, now: now),
            defaults: defaults, now: now
        )
    }

    func testCoalescesUntilTenMinutesAcrossRelaunchAndKeepsIdleCardsQuiet() async {
        let defaults = suite()
        let active = Card("codex@a", now: start)
        let idle = Card("codex@b", now: start)
        let cards = [active, idle]
        let first = store(cards, defaults) { active.now }
        await first.refreshAll()
        XCTAssertEqual(active.calls, 0)
        active.latest = start
        await first.refreshAll()
        XCTAssertEqual(active.calls, 1)
        active.latest = start.addingTimeInterval(100)
        active.now = start.addingTimeInterval(300)
        await first.refreshAll()
        XCTAssertEqual(first.snapshots[active.provider.id]?.quotaFetchedAt, start)
        active.latest = start.addingTimeInterval(310)
        let relaunched = store(cards, defaults) { active.now }
        active.now = start.addingTimeInterval(599)
        await relaunched.refreshAll()
        XCTAssertEqual(active.calls, 1)
        active.now = start.addingTimeInterval(600)
        await relaunched.refreshAll()
        XCTAssertEqual(active.calls, 2)
        active.now = start.addingTimeInterval(3600)
        await relaunched.refreshAll()
        XCTAssertEqual(active.calls, 2)
        XCTAssertEqual(idle.calls, 0)
    }

    func testRepricingUpdatesHistoryWithoutSpendingOrConsumingPendingActivity() async {
        let card = Card("codex", now: start)
        card.latest = start
        let store = store([card], suite()) { card.now }
        await store.refresh(providerID: "codex", localHistoryOnly: true)
        XCTAssertEqual(card.calls, 0)
        XCTAssertNil(store.snapshots["codex"]?.quotaFetchedAt)
        XCTAssertNotNil(store.snapshots["codex"]?.line(label: "Today"))
        await store.refreshAll()
        XCTAssertEqual(card.calls, 1)
    }

    func testManualRefreshJoiningIdleLocalScanStillFetchesQuota() async {
        let card = Card("codex", now: start)
        card.pauseScan = true
        let store = store([card], suite()) { card.now }
        let check = Task { await store.refresh(providerID: "codex") }
        for _ in 0..<1000 where card.scanWaiter == nil { await Task.yield() }
        XCTAssertNotNil(card.scanWaiter)
        let manual = Task { await store.refresh(providerID: "codex", force: true) }
        for _ in 0..<1000 where store.inflightJoinCount(for: "codex") == 0 { await Task.yield() }
        XCTAssertEqual(store.inflightJoinCount(for: "codex"), 1)
        card.pauseScan = false
        card.scanWaiter?.resume()
        let localResult = await check.value
        let manualResult = await manual.value
        XCTAssertEqual(localResult, .cacheHit)
        XCTAssertEqual(manualResult, .refreshed)
        XCTAssertEqual(card.calls, 1)
    }

    func testUserRefreshBypassesActivityAndRestartsInterval() async {
        let card = Card("grok", now: start)
        let store = store([card], suite()) { card.now }
        await store.refreshOnUserRequest()
        card.now.addTimeInterval(120)
        await store.refreshOnUserRequest(providerID: "grok")
        XCTAssertEqual(card.calls, 2)
        card.latest = start.addingTimeInterval(121)
        card.now = start.addingTimeInterval(600)
        await store.refreshAll()
        XCTAssertEqual(card.calls, 2)
        card.now = start.addingTimeInterval(720)
        await store.refreshAll()
        XCTAssertEqual(card.calls, 3)
    }

    func testLocalHistoryRollsOverWithoutClaimingFreshQuotaOrTriggeringNetwork() async throws {
        let defaults = suite()
        let first = Card("one", now: start)
        let second = Card("two", now: start)
        let cards = [first, second]
        let store = store(cards, defaults) { first.now }
        for card in cards { card.latest = start.addingTimeInterval(-3600) }
        var writes = 0
        store.onLocalHistoryChanged = { writes += 1 }
        await store.refreshAll()
        XCTAssertEqual(writes, 1)
        XCTAssertNotNil(store.snapshots["one"]?.line(label: "Today"))
        XCTAssertNil(store.snapshots["one"]?.quotaFetchedAt)
        first.now.addTimeInterval(86400)
        await store.refreshAll()
        XCTAssertNotNil(store.snapshots["one"]?.line(label: "Yesterday"))
        XCTAssertNil(store.snapshots["one"]?.line(label: "Today"))
        XCTAssertEqual(first.calls + second.calls, 0)
        let result = try await UsageReader(userDefaults: defaults, providers: cards).read(providerID: "one")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
        XCTAssertTrue(try XCTUnwrap(wire["providers"] as? [String: Any]).isEmpty)
        XCTAssertEqual(first.calls, 0)
    }

    func testCLIStaleCacheHonorsActivityAndForce() async throws {
        let now = Date()
        let card = Card("grok", now: now)
        let defaults = suite()
        let reader = UsageReader(userDefaults: defaults, providers: [card])
        card.now = now.addingTimeInterval(-360)
        _ = try await reader.read(providerID: "grok", force: true)
        card.now = now
        card.latest = now.addingTimeInterval(-60)
        _ = try await reader.read(providerID: "grok")
        XCTAssertEqual(card.calls, 1)
        _ = try await reader.read(providerID: "grok", force: true)
        XCTAssertEqual(card.calls, 2)
    }

    func testRealCodexScanAndHTTP429BlockSecondaryLookupAndSurviveRestart() async throws {
        let now = start
        let timestamp = OpenUsageISO8601.string(from: now.addingTimeInterval(-5))
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/turn.jsonl": CodexLogFixture.tokenCount(
                timestamp: timestamp, last: CodexLogFixture.usage(input: 20, output: 10)
            ) + "\n"
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let http = FakeHTTPClient(response: .init(statusCode: 429, headers: ["retry-after": "1800"], body: Data()))
        let provider = CodexProvider.isolated(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(["CODEX_HOME": home.path]),
                files: FakeFiles([home.path + "/auth.json": #"{"tokens":{"access_token":"token"}}"#]),
                keychain: FakeKeychain()
            ),
            usageClient: CodexUsageClient(http: http),
            logUsageScanner: CodexLogFixture.scanner(home: home), now: { now }
        )
        let defaults = suite()
        let first = store([provider], defaults) { now }
        await first.refreshAll()
        XCTAssertEqual(http.requests.map(\.url), [CodexUsageClient.usageURL])
        XCTAssertNotNil(first.providerErrors["codex"])
        XCTAssertNil(first.snapshots["codex"]?.quotaFetchedAt)
        var date = now.addingTimeInterval(1799)
        let restarted = store([provider], defaults) { date }
        await restarted.refreshAll(force: true)
        XCTAssertEqual(http.requests.count, 1)
        date.addTimeInterval(61)
        // Even after cooldown, the same conversation must not cause endless retries.
        await restarted.refreshAll()
        XCTAssertEqual(http.requests.count, 1)
        http.response = .init(statusCode: 200, headers: [:], body: Data("{}".utf8))
        await restarted.refreshAll(force: true)
        XCTAssertEqual(http.requests.map(\.url), [
            CodexUsageClient.usageURL, CodexUsageClient.usageURL, CodexUsageClient.resetCreditsURL
        ])
        XCTAssertNil(restarted.providerErrors["codex"])
    }
}

@MainActor
private final class Card: ActivityQuotaProvider {
    let provider: Provider
    var now: Date
    var latest: Date?
    var calls = 0
    var pauseScan = false
    var scanWaiter: CheckedContinuation<Void, Never>?
    var widgetDescriptors: [WidgetDescriptor] {
        [.usageTrend(provider: provider).exportingHistory(scope: .machineLocal, estimatedCost: true, sourceNote: "Logs")]
    }

    init(_ id: String, now: Date) {
        provider = Provider(id: id, displayName: id, icon: .providerMark("codex"))
        self.now = now
    }

    func scanActivity() async -> QuotaActivity? {
        if pauseScan { await withCheckedContinuation { scanWaiter = $0 } }
        guard let latest else { return nil }
        var accumulator = DailyUsageAccumulator()
        accumulator.recordUsage(at: latest)
        accumulator.add(day: DailyUsageAccumulator.dayKey(from: latest), tokens: 100, cost: 1, model: "test")
        return QuotaActivity(sourceNote: "Logs", scan: accumulator.build())
    }

    func refresh() async -> ProviderSnapshot {
        calls += 1
        return .make(provider: provider, plan: nil, lines: [], refreshedAt: now,
                     usageHistory: await currentActivity()?.usageHistory)
    }
}
