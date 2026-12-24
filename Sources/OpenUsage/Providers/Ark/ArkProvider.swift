import Foundation

@MainActor
final class ArkProvider: ManualQuotaProvider {
    let provider = Provider(
        id: "ark",
        displayName: "Ark",
        icon: .providerMark("ark"),
        links: [
            ProviderLink(
                label: "Dashboard",
                url: "https://ark.volcengine.com/region:cn-beijing/subscription/coding-plan"
            ),
            ProviderLink(label: "Usage", url: "https://www.volcengine.com/activity/agentplan")
        ]
    )

    let authStore: ArkAuthStore
    let usageClient: ArkUsageClient
    let now: @Sendable () -> Date

    init(
        authStore: ArkAuthStore = ArkAuthStore(),
        usageClient: ArkUsageClient = ArkUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authStore = authStore
        self.usageClient = usageClient
        self.now = now
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "ark.coding.session", provider: provider, title: ArkMetric.codingSession)
                .exportingLimit("codingSession", unit: "percent"),
            .percent(id: "ark.coding.weekly", provider: provider, title: ArkMetric.codingWeekly)
                .exportingLimit("codingWeekly", unit: "percent"),
            .percent(id: "ark.coding.monthly", provider: provider, title: ArkMetric.codingMonthly)
                .exportingLimit("codingMonthly", unit: "percent"),
            .boundedCount(
                id: "ark.agent.fiveHour", provider: provider, title: ArkMetric.agentFiveHour,
                limit: 1, suffix: "AFP", periodDurationMs: ArkPeriod.fiveHourMs
            )
            .exportingLimit("agentFiveHour", unit: "AFP"),
            .boundedCount(
                id: "ark.agent.weekly", provider: provider, title: ArkMetric.agentWeekly,
                limit: 1, suffix: "AFP", periodDurationMs: ArkPeriod.weeklyMs
            )
            .exportingLimit("agentWeekly", unit: "AFP"),
            .boundedCount(
                id: "ark.agent.monthly", provider: provider, title: ArkMetric.agentMonthly,
                limit: 1, suffix: "AFP", periodDurationMs: ArkPeriod.monthlyMs
            )
            .exportingLimit("agentMonthly", unit: "AFP")
        ]
    }

    func hasLocalCredentials() async -> Bool {
        await loadOffMainActor { [authStore] in
            if case .success = authStore.probe() { return true }
            return false
        }
    }

    func refresh() async -> ProviderSnapshot {
        let probed = await loadOffMainActor { [authStore] in authStore.probe() }
        let session: ArkSession
        switch probed {
        case .success(let found):
            session = found
        case .failure(let error):
            return ProviderSnapshot.error(provider: provider, error: error)
        }

        let fetched = await loadOffMainActor { [usageClient] () -> Result<Data, ArkUsageError> in
            do {
                return .success(try usageClient.fetchPlan(binaryPath: session.binaryPath))
            } catch let error as ArkUsageError {
                return .failure(error)
            } catch {
                return .failure(.commandFailed(exitCode: -1))
            }
        }
        switch fetched {
        case .failure(let error):
            return ProviderSnapshot.error(provider: provider, error: error)
        case .success(let data):
            do {
                let mapped = try ArkUsageMapper.map(data)
                return ProviderSnapshot.make(
                    provider: provider,
                    plan: mapped.plan,
                    lines: mapped.lines,
                    refreshedAt: now(),
                    warning: mapped.warning
                )
            } catch {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        }
    }
}
