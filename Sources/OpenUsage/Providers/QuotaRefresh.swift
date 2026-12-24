import Foundation

protocol ManualQuotaProvider: ProviderRuntime {}

protocol ActivityQuotaProvider: ProviderRuntime {
    func scanActivity() async -> QuotaActivity?
}

extension ActivityQuotaProvider {
    /// An automatic probe already scanned this account. Manual refreshes still fetch quota first.
    func currentActivity() async -> QuotaActivity? {
        if let activity = QuotaRefresh.current?.activity { return activity }
        return await scanActivity()
    }
}

struct QuotaActivity: Sendable {
    var sourceNote: String
    var usageHistory: ProviderUsageHistory?
    var latestUsageAt: Date?
    /// Present only when the latest billable turn itself supplied quota.
    var localQuota: (@MainActor @Sendable (Provider, ProviderSnapshot?, Date) async -> ProviderSnapshot?)?
}

extension QuotaActivity {
    init(sourceNote: String, scan: LogUsageScan) {
        self.init(
            sourceNote: sourceNote,
            usageHistory: ProviderUsageHistory(
                series: scan.series, modelUsage: scan.modelUsage,
                unknownModelsByDay: scan.unknownModelsByDay,
                fallbackPricingModelsByDay: scan.fallbackPricingModelsByDay
            ),
            latestUsageAt: scan.latestUsageAt
        )
    }
}

/// One card's refresh, scoped to its task so concurrent providers never share activity or 429s.
@MainActor
final class QuotaRefresh {
    @TaskLocal nonisolated static var current: QuotaRefresh?
    private let defaults: UserDefaults
    private let key: String
    private let now: () -> Date
    let previous: ProviderSnapshot?
    private(set) var localSnapshot: ProviderSnapshot?
    private(set) var activity: QuotaActivity?

    init(providerID: String, identity: String?, defaults: UserDefaults, previous: ProviderSnapshot?, now: @escaping () -> Date) {
        let account = identity.map {
            ProviderAccountID.make(family: ProviderAccountID.family(of: providerID), identityKey: $0)
        } ?? providerID
        self.key = "openusage.quotaRefresh.v1.\(account)"
        self.defaults = defaults
        self.previous = previous
        self.now = now
    }

    func shouldFetch(_ provider: ActivityQuotaProvider, localHistoryOnly: Bool) async -> Bool {
        activity = await provider.scanActivity()
        guard !localHistoryOnly, let usage = activity?.latestUsageAt, !Task.isCancelled else { return false }
        let date = now()
        guard usage <= date else { return false }
        let fetchedAt = previous?.quotaFetchedAt
        // The snapshot cache stores whole seconds. A restored turn's fractional part
        // must not turn it into fresh activity and cause a request after relaunch.
        if let fetchedAt, usage.timeIntervalSince1970.rounded(.down) <= fetchedAt.timeIntervalSince1970 {
            return false
        }
        if let localQuota = activity?.localQuota,
           date.timeIntervalSince(usage) <= RefreshSetting.quotaInterval,
           let snapshot = await localQuota(provider.provider, previous, date) {
            localSnapshot = snapshot
            return false
        }
        guard !Task.isCancelled, !isThrottled else { return false }

        // The app and one-shot CLI share this checkpoint. A failed attempt must not keep
        // retrying the same conversation forever. A later message stays pending until due.
        let attempted = defaults.object(forKey: key + ".attempt") as? Date
        let last = [attempted, fetchedAt].compactMap { $0 }.max()
        guard let last else {
            // Importing an old transcript on first launch is not a new conversation.
            return date.timeIntervalSince(usage) <= RefreshSetting.quotaInterval
        }
        return usage > last && date.timeIntervalSince(last) >= RefreshSetting.quotaInterval
    }

    func recordAttempt() {
        defaults.set(now(), forKey: key + ".attempt")
    }

    var isThrottled: Bool {
        guard let until = defaults.object(forKey: key + ".retryAfter") as? Date else { return false }
        return now() < until
    }

    func throttle(_ response: HTTPResponse) {
        let date = now()
        let seconds = response.retryAfterSeconds(now: date).map(TimeInterval.init) ?? RefreshSetting.quotaInterval
        defaults.set(date.addingTimeInterval(seconds), forKey: key + ".retryAfter")
        AppLog.warn(.refresh, "HTTP 429; pausing quota requests for \(seconds)s")
    }
}

extension HTTPClient {
    /// Stop follow-up lookups and alternate-host probes after a rate limit in the same pass.
    func sendQuota(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let refresh = QuotaRefresh.current else { return try await send(request) }
        if await refresh.isThrottled { throw QuotaCooldownError() }
        let response = try await send(request)
        if response.statusCode == 429 { await refresh.throttle(response) }
        return response
    }
}

struct QuotaCooldownError: LocalizedError {
    var errorDescription: String? { "Quota updates are rate limited. Try again later." }
}
