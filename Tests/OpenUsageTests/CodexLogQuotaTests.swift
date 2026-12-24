import XCTest
@testable import OpenUsage

@MainActor
final class CodexLogQuotaTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let metadata = #"{"type":"session_meta","payload":{"account_scoped":true,"creator_account_id":"workspace","creator_user_id":"person","model_provider":"openai"}}"#
    private let limits = #"{"limit_id":"codex","primary":{"window_minutes":10080,"used_percent":37,"resets_at":1800100000},"secondary":null,"credits":{"balance":"21.97"},"plan_type":"pro"}"#
    private let response = HTTPResponse(statusCode: 200, headers: [:], body: Data(
        #"{"rate_limit":{"primary_window":{"limit_window_seconds":604800,"used_percent":12,"reset_at":1800100000}},"available_count":2,"credits":[{"status":"available","expires_at":1800200000}]}"#.utf8
    ))

    private func turn(_ time: Date, limits: String, total: Int = 33) -> String {
        let timestamp = OpenUsageISO8601.string(from: time)
        return #"{"type":"event_msg","timestamp":"\#(timestamp)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total),"output_tokens":1}},"rate_limits":\#(limits)}}"#
    }

    private func fixture(_ log: String) throws -> (CodexProvider, FakeHTTPClient, TestClock, UserDefaults) {
        let home = try CodexLogFixture.makeHome(files: ["sessions/test.jsonl": log + "\n"])
        let suite = "CodexLogQuotaTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: home)
        }
        let clock = TestClock(start)
        let http = FakeHTTPClient(response: response)
        let claims = #"{"https://api.openai.com/auth":{"chatgpt_account_id":"workspace","chatgpt_user_id":"person"}}"#
        let payload = Data(claims.utf8).base64EncodedString()
        let auth = #"{"tokens":{"access_token":"test.\#(payload).test","account_id":"workspace"}}"#
        let provider = CodexProvider.isolated(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(["CODEX_HOME": home.path]),
                files: FakeFiles([home.path + "/auth.json": auth]), keychain: FakeKeychain()
            ),
            usageClient: CodexUsageClient(http: http), logUsageScanner: CodexLogFixture.scanner(home: home),
            now: { clock.now }
        )
        return (provider, http, clock, defaults)
    }

    private func store(_ provider: CodexProvider, _ defaults: UserDefaults, _ clock: TestClock) -> WidgetDataStore {
        WidgetDataStore(
            registry: .from([provider]), providers: [provider],
            cache: ProviderSnapshotCache(userDefaults: defaults, now: { clock.now }),
            defaults: defaults, now: { clock.now }
        )
    }

    func testLocalOnlyWeeklyAndCreditsDoNotQueryOrInventResetCount() async throws {
        let observed = start.addingTimeInterval(-12)
        let (provider, http, clock, defaults) = try fixture(metadata + "\n" + turn(observed, limits: limits))
        let store = store(provider, defaults, clock)
        await store.refreshAll()
        let snapshot = try XCTUnwrap(store.snapshots["codex"])
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertEqual(snapshot.quotaFetchedAt, observed)
        XCTAssertEqual(snapshot.line(label: "Weekly"), .progress(
            label: "Weekly", used: 37, limit: 100, format: .percent,
            resetsAt: Date(timeIntervalSince1970: 1_800_100_000), periodDurationMs: MetricPeriod.weekMs
        ))
        XCTAssertNil(snapshot.line(label: "Session"))
        XCTAssertNil(snapshot.line(label: "Rate Limit Resets"))
        XCTAssertEqual(snapshot.line(label: "Credits"), .values(
            label: "Credits", values: [.init(number: 0.84, kind: .dollars), .init(number: 21, kind: .count, label: "credits")]
        ))
        XCTAssertNotNil(snapshot.line(label: "Today"))
        XCTAssertEqual(snapshot.plan, "Pro 200")
    }

    func testLocalUpdateKeepsVerifiedResetRowAndTimeAcrossRestartAndClaimRefresh() async throws {
        let observed = start.addingTimeInterval(540)
        let (provider, http, clock, defaults) = try fixture(metadata + "\n" + turn(observed, limits: limits))
        let first = store(provider, defaults, clock)
        await first.refreshOnUserRequest(providerID: "codex")
        let original = try XCTUnwrap(first.snapshots["codex"]?.line(label: "Rate Limit Resets"))
        XCTAssertEqual(http.requests.map(\.url), [CodexUsageClient.usageURL, CodexUsageClient.resetCreditsURL])
        clock.set(start.addingTimeInterval(600))
        let restarted = store(provider, defaults, clock)
        await restarted.refreshAll()
        XCTAssertEqual(http.requests.count, 2)
        let snapshot = try XCTUnwrap(restarted.snapshots["codex"])
        XCTAssertEqual(snapshot.refreshedAt, observed)
        XCTAssertEqual(snapshot.line(label: "Rate Limit Resets"), original)
        let descriptor = try XCTUnwrap(provider.widgetDescriptors.first { $0.id == "codex.rateLimitResets" })
        XCTAssertEqual(restarted.data(for: descriptor).resetCreditsFetchedAt, start)
        let state = LocalUsageAPI.State(
            enabledOrderedIDs: ["codex"], knownIDs: ["codex"], snapshots: restarted.snapshots,
            limitDescriptors: WidgetRegistry.from([provider]).limitDescriptorsByProvider
        )
        let limitsData = LocalLimitsAPI.encode(providerIDs: ["codex"], state: state)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: limitsData) as? [String: Any])
        let providers = try XCTUnwrap(envelope["providers"] as? [String: [String: Any]])
        let resources = try XCTUnwrap(providers["codex"]?["resources"] as? [String: [String: Any]])
        XCTAssertEqual(resources["rateLimitResets"]?["fetchedAt"] as? String, OpenUsageISO8601.string(from: start))
        XCTAssertEqual(providers["codex"]?["fetchedAt"] as? String, OpenUsageISO8601.string(from: observed))
        let legacy = try XCTUnwrap(LocalUsageAPI.respond(method: "GET", path: "/v1/usage/codex", state: state).body)
        let cards = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [[String: Any]])
        let lines = try XCTUnwrap(cards.first?["lines"] as? [[String: Any]])
        let reset = lines.first { $0["label"] as? String == "Rate Limit Resets" }
        XCTAssertEqual(reset?["fetchedAt"] as? String, OpenUsageISO8601.string(from: start))
        XCTAssertEqual(lines.filter { $0["fetchedAt"] != nil }.count, 1)
        await ResetClaimRefresh.run(dataStore: restarted, providerID: "codex", tag: "codex")
        XCTAssertEqual(http.requests.count, 4)
        XCTAssertEqual(restarted.snapshots["codex"]?.resetCreditsFetchedAt, clock.now)
    }

    func testRestartDoesNotQueryForAnAlreadyConsumedFractionalTimestamp() async throws {
        let observed = start.addingTimeInterval(-0.25)
        let (provider, http, clock, defaults) = try fixture(metadata + "\n" + turn(observed, limits: limits))
        let first = store(provider, defaults, clock)
        await first.refreshAll()
        XCTAssertEqual(first.snapshots["codex"]?.quotaFetchedAt, observed)
        clock.set(start.addingTimeInterval(900))
        let restarted = store(provider, defaults, clock)
        await restarted.refreshAll()
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testAutomaticUsageRequestKeepsResetDetailsAndCheckTime() async throws {
        let observed = start.addingTimeInterval(540)
        let (provider, http, clock, defaults) = try fixture(metadata + "\n" + turn(observed, limits: "null"))
        let store = store(provider, defaults, clock)
        await store.refreshOnUserRequest(providerID: "codex")
        let original = try XCTUnwrap(store.snapshots["codex"]?.line(label: "Rate Limit Resets"))
        clock.set(start.addingTimeInterval(600))
        await store.refreshAll()
        XCTAssertEqual(http.requests.map(\.url), [
            CodexUsageClient.usageURL, CodexUsageClient.resetCreditsURL, CodexUsageClient.usageURL
        ])
        let snapshot = try XCTUnwrap(store.snapshots["codex"])
        XCTAssertEqual(snapshot.refreshedAt, clock.now)
        XCTAssertEqual(snapshot.line(label: "Rate Limit Resets"), original)
        XCTAssertEqual(snapshot.resetCreditsFetchedAt, start)
    }

    func testWrongOwnerMissingLatestOrExpiredQuotaMakesOneAutomaticRequest() async throws {
        let local = turn(start.addingTimeInterval(-30), limits: limits)
        let inputs = [
            metadata.replacingOccurrences(of: "workspace", with: "different") + "\n" + local,
            metadata.replacingOccurrences(of: "person", with: "someone") + "\n" + local,
            metadata.replacingOccurrences(of: "true", with: "false") + "\n" + local,
            metadata + "\n" + local + "\n" + turn(start, limits: "null", total: 120),
            metadata + "\n" + local.replacingOccurrences(of: "1800100000", with: "1799999999"),
            metadata + "\n" + local.replacingOccurrences(of: "21.97", with: "invalid"),
            metadata + "\n" + local.replacingOccurrences(of: "10080", with: "42"),
            metadata + "\n" + local.replacingOccurrences(of: "codex", with: "codex-spark")
        ]
        for (index, input) in inputs.enumerated() {
            let (provider, http, clock, defaults) = try fixture(input)
            let store = store(provider, defaults, clock)
            await store.refreshAll()
            clock.set(start.addingTimeInterval(900))
            await store.refreshAll()
            XCTAssertEqual(http.requests.map(\.url), [CodexUsageClient.usageURL], "case \(index)")
        }
    }

    func testReplayIsIgnoredAndAccountBindingSurvivesIncrementalParsing() throws {
        var parser = CodexLogFileParser()
        _ = parser.parse(Data(metadata.utf8))
        let encoded = try JSONEncoder().encode(parser.state)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("person"))
        parser = CodexLogFileParser(state: try JSONDecoder().decode(CodexLogFileParser.ParseState.self, from: encoded))
        let session = #"{"window_minutes":300,"used_percent":4,"resets_at":1800003000}"#
        let both = limits.replacingOccurrences(of: "null", with: session)
        let quota = try XCTUnwrap(parser.parse(Data(turn(start, limits: both).utf8)).first?.quota)
        XCTAssertEqual(quota.session?.used, 4)
        XCTAssertTrue(parser.parse(Data(turn(start, limits: limits).utf8)).isEmpty)
        let foreign = ProviderSnapshot.make(
            provider: CodexProvider.makeProvider(), plan: nil,
            lines: [.values(label: "Rate Limit Resets", values: [.init(number: 5, kind: .count)])], refreshedAt: start
        )
        let fresh = try XCTUnwrap(quota.snapshot(for: CodexProvider.makeProvider(), observedAt: start, previous: foreign, now: start))
        XCTAssertNil(fresh.line(label: "Rate Limit Resets"))
    }
}
