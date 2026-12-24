import XCTest
@testable import OpenUsage

final class ArkUsageMapperTests: XCTestCase {
    func testMapsBothPlansWithoutInventingCodingCounts() throws {
        let mapped = try ArkUsageMapper.map(data(#"""
        {
          "viewer": {"auth_method": "sso"},
          "items": [
            {
              "product": "coding-plan",
              "edition": "personal",
              "tier": "pro",
              "subscribed": true,
              "periods": [
                {"label": "session", "percent": 40, "reset_at": "2026-12-20T04:51:40+08:00"},
                {"label": "weekly", "percent": 10},
                {"label": "monthly", "percent": 150}
              ]
            },
            {
              "product": "agent-plan",
              "edition": "personal",
              "tier": "medium",
              "subscribed": true,
              "has_developer_reward": false,
              "periods": [
                {"label": "5h", "used": 239.4231, "total": 10000, "percent": 2.394231, "reset_at": "2026-12-20T04:51:40+08:00"},
                {"label": "weekly", "used": 12.5, "total": 35000, "percent": 0.03},
                {"label": "monthly", "used": 20, "total": 100000, "percent": 0.02},
                {"label": "daily", "used": 1, "total": 2, "percent": 50}
              ]
            }
          ]
        }
        """#))

        XCTAssertEqual(mapped.plan, "Coding Pro · Agent Medium")
        XCTAssertNil(mapped.warning)
        XCTAssertEqual(mapped.lines.map(\.label), [
            "Coding Session", "Coding Weekly", "Coding Monthly",
            "Agent 5h", "Agent Weekly", "Agent Monthly"
        ])

        let session = try progress(mapped.lines, "Coding Session")
        XCTAssertEqual(session.used, 40, accuracy: 0.001)
        XCTAssertEqual(session.limit, 100, accuracy: 0.001)
        XCTAssertEqual(session.format, .percent)
        XCTAssertEqual(session.resetsAt, OpenUsageISO8601.date(from: "2026-12-20T04:51:40+08:00"))
        XCTAssertEqual(session.periodDurationMs, ArkPeriod.fiveHourMs)

        let monthly = try progress(mapped.lines, "Coding Monthly")
        XCTAssertEqual(monthly.used, 100, accuracy: 0.001)

        let fiveHour = try progress(mapped.lines, "Agent 5h")
        XCTAssertEqual(fiveHour.used, 239.4231, accuracy: 0.0001)
        XCTAssertEqual(fiveHour.limit, 10000, accuracy: 0.001)
        XCTAssertEqual(fiveHour.format, .count(suffix: "AFP"))
        XCTAssertEqual(fiveHour.periodDurationMs, ArkPeriod.fiveHourMs)
    }

    func testAgentPercentOnlyWhenAbsoluteAFPIsMissing() throws {
        let mapped = try ArkUsageMapper.map(data(#"""
        {"items":[{"product":"agent-plan","tier":"small","subscribed":true,
          "periods":[{"label":"5h","percent":15}]}]}
        """#))
        let line = try progress(mapped.lines, "Agent 5h")
        XCTAssertEqual(line.format, .percent)
        XCTAssertEqual(line.used, 15, accuracy: 0.001)
        XCTAssertEqual(line.limit, 100, accuracy: 0.001)
        XCTAssertEqual(mapped.plan, "Agent Small")
    }

    func testUnsubscribedSnapshotIsNoPlan() {
        XCTAssertThrowsError(try ArkUsageMapper.map(data(#"""
        {"viewer":{"auth_method":"sso"},"items":[
          {"product":"coding-plan","subscribed":false,"periods":[]},
          {"product":"agent-plan","subscribed":false,"periods":[]}
        ]}
        """#))) { error in
            XCTAssertEqual(error as? ArkUsageError, .noPlan)
        }
    }

    func testLoggedOutViewerIsNotLoggedIn() {
        XCTAssertThrowsError(try ArkUsageMapper.map(data(#"""
        {"viewer":{"auth_method":"none"},"items":[]}
        """#))) { error in
            XCTAssertEqual(error as? ArkUsageError, .notLoggedIn)
        }
    }

    func testOneBucketErrorKeepsTheOtherPlan() throws {
        let mapped = try ArkUsageMapper.map(data(#"""
        {"items":[
          {"product":"coding-plan","subscribed":true,"periods":[{"label":"session","percent":8}]},
          {"product":"agent-plan","subscribed":false,"periods":[],"error":"AccessDenied"}
        ]}
        """#))
        XCTAssertEqual(mapped.lines.map(\.label), ["Coding Session"])
        XCTAssertEqual(mapped.plan, "Coding")
        XCTAssertEqual(mapped.warning, "Agent: AccessDenied")
    }

    func testEveryBucketFailingSurfacesTheError() {
        XCTAssertThrowsError(try ArkUsageMapper.map(data(#"""
        {"items":[{"product":"agent-plan","subscribed":false,"periods":[],"error":"AccessDenied"}]}
        """#))) { error in
            XCTAssertEqual(error as? ArkUsageError, .bucketFailed("Agent: AccessDenied"))
        }
    }

    func testTeamSeatFillsMetersWhenPersonalPlanIsAbsent() throws {
        let mapped = try ArkUsageMapper.map(data(#"""
        {"items":[{"product":"coding-plan-team","edition":"team","tier":"lite","subscribed":true,
          "periods":[{"label":"weekly","percent":22}]}]}
        """#))
        XCTAssertEqual(mapped.plan, "Coding Team Lite")
        XCTAssertEqual(mapped.lines.map(\.label), ["Coding Weekly"])
    }

    func testPersonalWindowsWinOverTeamWindows() throws {
        let mapped = try ArkUsageMapper.map(data(#"""
        {"items":[
          {"product":"agent-plan","tier":"medium","subscribed":true,
            "periods":[{"label":"5h","used":1,"total":10,"percent":10}]},
          {"product":"agent-plan-team","edition":"team","tier":"large","subscribed":true,
            "periods":[{"label":"5h","used":9,"total":10,"percent":90}]}
        ]}
        """#))
        XCTAssertEqual(mapped.plan, "Agent Medium · Agent Team Large")
        let line = try progress(mapped.lines, "Agent 5h")
        XCTAssertEqual(line.used, 1, accuracy: 0.001)
    }

    func testSubscribedPlanWithNoWindowsReportsNoUsageData() throws {
        let mapped = try ArkUsageMapper.map(data(#"""
        {"items":[{"product":"coding-plan","tier":"lite","subscribed":true,"periods":[]}]}
        """#))
        XCTAssertEqual(mapped.plan, "Coding Lite")
        XCTAssertEqual(mapped.lines, [.noUsageData])
    }

    func testKnownWindowMissingPercentIsInvalid() {
        XCTAssertThrowsError(try ArkUsageMapper.map(data(#"""
        {"items":[{"product":"coding-plan","subscribed":true,"periods":[{"label":"session"}]}]}
        """#))) { error in
            XCTAssertEqual(error as? ArkUsageError, .invalidResponse)
        }
    }

    private func data(_ json: String) -> Data { Data(json.utf8) }

    private func progress(
        _ lines: [MetricLine],
        _ label: String
    ) throws -> (used: Double, limit: Double, format: ProgressFormat, resetsAt: Date?, periodDurationMs: Int?) {
        guard case .progress(_, let used, let limit, let format, let resetsAt, let periodDurationMs, _) =
            lines.first(where: { $0.label == label }) else {
            XCTFail("missing \(label)")
            throw ArkUsageError.invalidResponse
        }
        return (used, limit, format, resetsAt, periodDurationMs)
    }
}

@MainActor
final class ArkProviderTests: XCTestCase {
    func testAutomaticChecksNeverRunArkCLIAndForceStillDoes() async throws {
        let runner = ScriptedProcessRunner(.success(ProcessResult(exitCode: 0, stdout: "{}", stderr: "")))
        let provider = makeProvider(runner: runner)
        let suite = "ArkRefresh.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = UsageReader(userDefaults: defaults, providers: [provider])
        _ = try await reader.read(providerID: "ark")
        XCTAssertTrue(runner.calls.isEmpty)
        _ = try await reader.read(providerID: "ark", force: true)
        XCTAssertEqual(runner.calls.map(\.arguments), [["usage", "plan"]])
    }

    func testRefreshReadsUsagePlanAndMapsBothProducts() async throws {
        let runner = ScriptedProcessRunner(.success(ProcessResult(
            exitCode: 0,
            stdout: #"{"items":[{"product":"agent-plan","tier":"medium","subscribed":true,"periods":[{"label":"5h","used":3,"total":10,"percent":30}]}]}"#,
            stderr: ""
        )))
        let provider = makeProvider(runner: runner)
        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.plan, "Agent Medium")
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertNotNil(snapshot.line(label: "Agent 5h"))
        XCTAssertEqual(runner.calls.map(\.arguments), [["usage", "plan"]])
        XCTAssertEqual(runner.calls.map(\.executable), ["/tmp/arkcli-test"])
        XCTAssertEqual(runner.calls.map(\.environment), [[:]])
        XCTAssertEqual(runner.calls.map(\.timeout), [ArkUsageClient.timeout])
    }

    func testMissingBinaryDoesNotRunTheCommand() async {
        let runner = ScriptedProcessRunner(.success(ProcessResult(exitCode: 0, stdout: "{}", stderr: "")))
        let provider = makeProvider(runner: runner, executable: false, identity: true)
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        XCTAssertTrue(runner.calls.isEmpty)
        let detected = await provider.hasLocalCredentials()
        XCTAssertFalse(detected)
    }

    func testMissingIdentityDoesNotRunTheCommand() async {
        let runner = ScriptedProcessRunner(.success(ProcessResult(exitCode: 0, stdout: "{}", stderr: "")))
        let provider = makeProvider(runner: runner, executable: true, identity: false)
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testTimeoutAndCommandFailureCategories() async {
        let timeout = ScriptedProcessRunner(.failure(ProcessRunnerError.timedOut(executable: "/tmp/arkcli-test", timeout: 20)))
        let timedOut = await makeProvider(runner: timeout).refresh()
        XCTAssertEqual(timedOut.errorCategory, .network)

        let failed = ScriptedProcessRunner(.success(ProcessResult(exitCode: 2, stdout: "", stderr: "nope")))
        let snapshot = await makeProvider(runner: failed).refresh()
        XCTAssertEqual(snapshot.errorCategory, .other)
    }

    func testNoPlanCategory() async {
        let runner = ScriptedProcessRunner(.success(ProcessResult(
            exitCode: 0,
            stdout: #"{"viewer":{"auth_method":"sso"},"items":[]}"#,
            stderr: ""
        )))
        let snapshot = await makeProvider(runner: runner).refresh()
        XCTAssertEqual(snapshot.errorCategory, .notAvailable)
    }

    func testLocalCredentialsMatchTheProbe() async {
        let present = makeProvider(
            runner: ScriptedProcessRunner(.success(ProcessResult(exitCode: 0, stdout: "{}", stderr: ""))),
            executable: true,
            identity: true
        )
        let detected = await present.hasLocalCredentials()
        XCTAssertTrue(detected)
    }

    func testDescriptorsDefaultsOrderAndLinks() throws {
        let provider = ArkProvider()
        let ids = provider.widgetDescriptors.map(\.id)
        XCTAssertEqual(ids, [
            "ark.coding.session", "ark.coding.weekly", "ark.coding.monthly",
            "ark.agent.fiveHour", "ark.agent.weekly", "ark.agent.monthly"
        ])
        XCTAssertTrue(ids.allSatisfy(DefaultLayout.metricIDs.contains))
        XCTAssertEqual(
            DefaultLayout.pinnedMetricIDs.filter { $0.hasPrefix("ark.") },
            ["ark.coding.session", "ark.agent.fiveHour"]
        )
        XCTAssertFalse(DefaultLayout.expandedMetricIDs.contains("ark.coding.session"))
        XCTAssertFalse(DefaultLayout.expandedMetricIDs.contains("ark.agent.fiveHour"))
        XCTAssertTrue(["ark.coding.weekly", "ark.coding.monthly", "ark.agent.weekly", "ark.agent.monthly"]
            .allSatisfy(DefaultLayout.expandedMetricIDs.contains))
        XCTAssertEqual(provider.provider.visibleLinks.map(\.label), ["Dashboard", "Usage"])

        let catalog = ProviderCatalog.make().map { $0.provider.id }
        XCTAssertLessThan(try XCTUnwrap(catalog.firstIndex(of: "antigravity")), try XCTUnwrap(catalog.firstIndex(of: "ark")))
        XCTAssertLessThan(try XCTUnwrap(catalog.firstIndex(of: "ark")), try XCTUnwrap(catalog.firstIndex(of: "copilot")))
        XCTAssertNotNil(ProviderMarks.mark(for: "ark"))
    }

    func testBinaryResolutionAndIdentityDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ark-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferred = try executable(root.appendingPathComponent("preferred/arkcli"))
        let onPath = try executable(root.appendingPathComponent("path/arkcli"))
        let login = try executable(root.appendingPathComponent("login/arkcli"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".arkcli/identities/volc-test"),
            withIntermediateDirectories: true
        )

        let override = store(
            home: root,
            environment: ["ARKCLI": preferred.path, "PATH": onPath.deletingLastPathComponent().path]
        )
        XCTAssertEqual(try override.probe().get().binaryPath, preferred.path)

        let fromPath = store(
            home: root,
            environment: ["PATH": onPath.deletingLastPathComponent().path, "ARKCLI": "arkcli"]
        )
        XCTAssertEqual(try fromPath.probe().get().binaryPath, onPath.path)

        let fromLogin = store(
            home: root,
            environment: ["PATH": root.appendingPathComponent("missing").path],
            loginPath: login.deletingLastPathComponent().path
        )
        XCTAssertEqual(try fromLogin.probe().get().binaryPath, login.path)

        let hiddenOnly = FileManager.default.temporaryDirectory.appendingPathComponent("ark-hidden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: hiddenOnly.appendingPathComponent(".arkcli/identities/.hidden"),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: hiddenOnly) }
        let noIdentity = ArkAuthStore(
            homeDirectory: { hiddenOnly },
            environment: { ["ARKCLI": preferred.path] },
            loginPath: { nil },
            isExecutable: { $0 == preferred.path },
            hasIdentityDirectory: ArkAuthStore.defaultHasIdentityDirectory
        )
        XCTAssertEqual(noIdentity.probe(), .failure(.notLoggedIn))

        let noBinary = store(home: root, environment: [:])
        XCTAssertEqual(noBinary.probe(), .failure(.cliMissing))
    }

    private func makeProvider(
        runner: ScriptedProcessRunner,
        executable: Bool = true,
        identity: Bool = true
    ) -> ArkProvider {
        ArkProvider(
            authStore: ArkAuthStore(
                homeDirectory: { URL(fileURLWithPath: "/tmp/ark-home") },
                environment: { ["ARKCLI": "/tmp/arkcli-test"] },
                loginPath: { nil },
                isExecutable: { path in executable && path == "/tmp/arkcli-test" },
                hasIdentityDirectory: { _ in identity }
            ),
            usageClient: ArkUsageClient(runner: runner),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
    }

    private func store(home: URL, environment: [String: String], loginPath: String? = nil) -> ArkAuthStore {
        ArkAuthStore(
            homeDirectory: { home },
            environment: { environment },
            loginPath: { loginPath },
            isExecutable: { path in
                path.hasPrefix(home.path + "/") && FileManager.default.isExecutableFile(atPath: path)
            },
            hasIdentityDirectory: ArkAuthStore.defaultHasIdentityDirectory
        )
    }

    private func executable(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\nexit 0\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}

private final class ScriptedProcessRunner: ProcessRunning, @unchecked Sendable {
    struct Call: Equatable {
        var executable: String
        var arguments: [String]
        var environment: [String: String]
        var timeout: TimeInterval
    }

    private let lock = NSLock()
    private let result: Result<ProcessResult, Error>
    private var recorded: [Call] = []

    init(_ result: Result<ProcessResult, Error>) {
        self.result = result
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        lock.lock()
        recorded.append(Call(executable: executable, arguments: arguments, environment: environment, timeout: timeout))
        lock.unlock()
        return try result.get()
    }
}
