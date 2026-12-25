import XCTest
@testable import OpenUsage

final class AntigravityCLIQuotaTests: XCTestCase {
    private let models = """
    {"groups":[{"displayName":"All Models","buckets":[
      {"bucketId":"gemini-4-carbon-high","remainingFraction":1},
      {"bucketId":"claude-opus-5-5-max","remainingFraction":1}
    ]}]}
    """

    private let usage = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.94,"reset_time":"2026-12-29T13:55:47Z"},
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.97,"reset_time":"2026-12-25T12:47:23Z"}
      ]},
      {"name":"Claude and GPT models","buckets":[
        {"id":"3p-weekly","window":"weekly","remaining_fraction":1},
        {"id":"3p-5h","window":"5h","remaining_fraction":1}
      ]}
    ]}}}
    """

    @MainActor
    private func refresh(daily: String, production: String?, runner: UsageRunner) async -> ProviderSnapshot {
        let routing = RoutingHTTPClient { request in
            switch request.url.path {
            case AntigravityUsageClient.quotaSummaryPath:
                let json = request.url.host == "daily-cloudcode-pa.googleapis.com" ? daily : production
                guard let json else { return HTTPResponse(statusCode: 429, headers: [:], body: Data()) }
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(json.utf8))
            case AntigravityUsageClient.loadCodeAssistPath:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))
            default:
                XCTFail("Unexpected legacy endpoint \(request.url.path)")
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let provider = AntigravityProvider(
            authStore: AntigravityAuthStore(keychain: FakeKeychain("test-token"), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            cli: AntigravityCLI(runner: runner, executable: { "/test/agy" }),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectories: { [] }),
            pricing: { antigravityPricing }
        )
        return await provider.refresh()
    }

    @MainActor
    func testModelOnlySummaryUsesRealCLIWindowsOnce() async {
        let runner = UsageRunner(stdout: usage)
        let snapshot = await refresh(daily: models, production: models, runner: runner)
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(runner.calls.next(), 1)
        let expected = [("Session", 3.0, "2026-12-25T12:47:23Z"), ("Weekly", 6.0, "2026-12-29T13:55:47Z"),
                        ("Claude", 0.0, ""), ("Claude Weekly", 0.0, "")]
        for (label, percent, reset) in expected {
            guard case .progress(_, let used, _, _, let resetsAt, _, _)? = snapshot.line(label: label) else {
                return XCTFail("Missing quota for \(label)")
            }
            XCTAssertEqual(used, percent, accuracy: 0.0001)
            XCTAssertEqual(resetsAt, OpenUsageISO8601.date(from: reset))
        }
    }

    @MainActor
    func testWindowFromEitherHostOrEmptySummaryDoesNotRunCLI() async {
        let runner = UsageRunner(stdout: usage)
        let window = #"{"groups":[{"buckets":[{"bucketId":"gemini-weekly","remainingFraction":0.9}]}]}"#
        let empty = #"{"groups":[]}"#
        for (first, second) in [(window, window), (models, window), (window, models)] {
            let snapshot = await refresh(daily: first, production: second, runner: runner)
            XCTAssertEqual(snapshot.lines.map(\.label), ["Weekly"])
        }
        let snapshot = await refresh(daily: empty, production: empty, runner: runner)
        XCTAssertTrue(snapshot.lines.isEmpty)
        XCTAssertEqual(runner.calls.next(), 0)
    }

    @MainActor
    func testRateLimitOnSecondHostStopsCLI() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let quota = QuotaRefresh(providerID: "antigravity", identity: nil, defaults: defaults, previous: nil, now: Date.init)
        let runner = UsageRunner(stdout: usage)
        let snapshot = await QuotaRefresh.$current.withValue(quota) {
            await refresh(daily: models, production: nil, runner: runner)
        }
        XCTAssertTrue(quota.isThrottled)
        XCTAssertNotNil(snapshot.errorCategory)
        XCTAssertEqual(runner.calls.next(), 0)
    }

    @MainActor
    func testFailedOrUnusableCLIResponseSurfacesErrorWithoutLegacyProbes() async {
        for runner in [UsageRunner(stdout: usage, exitCode: 1), UsageRunner(stdout: "invalid"),
                       UsageRunner(stdout: usage.replacingOccurrences(of: "SUCCESS", with: "ERROR")),
                       UsageRunner(stdout: usage.replacingOccurrences(of: "remaining_fraction", with: "absent"))] {
            let snapshot = await refresh(daily: models, production: models, runner: runner)
            XCTAssertNotNil(snapshot.errorCategory)
            XCTAssertEqual(runner.calls.next(), 1)
        }
    }

    func testCLIAllowsSeparateArgonButDoesNotGuessUnknownOrMissingFractions() {
        let json = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini 4 Argon","buckets":[{"id":"argon-weekly","window":"weekly","remaining_fraction":0.3}]},
          {"name":"Gemini Models","buckets":[{"id":"gemini-weekly"},{"id":"other-5h","remaining_fraction":1}]}
        ]}}}
        """
        let lines = AntigravityUsageMapper.parseCLIUsage(Data(json.utf8))
        XCTAssertEqual(lines?.map(\.label), ["Argon Weekly"])
    }
}

private struct UsageRunner: ProcessRunning {
    let stdout: String
    var exitCode: Int32 = 0
    let calls = Counter()

    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        XCTAssertTrue(executable.hasSuffix("/agy"))
        XCTAssertEqual(arguments, ["usage", "--json"])
        XCTAssertFalse(Thread.isMainThread)
        _ = calls.next()
        return ProcessResult(exitCode: exitCode, stdout: stdout, stderr: "")
    }
}
