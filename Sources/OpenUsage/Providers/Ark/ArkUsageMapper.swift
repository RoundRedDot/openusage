import Foundation

enum ArkMetric {
    static let codingSession = "Coding Session"
    static let codingWeekly = "Coding Weekly"
    static let codingMonthly = "Coding Monthly"
    static let agentFiveHour = "Agent 5h"
    static let agentWeekly = "Agent Weekly"
    static let agentMonthly = "Agent Monthly"
}

enum ArkPeriod {
    static let fiveHourMs = 5 * 60 * 60 * 1000
    static let weeklyMs = 7 * 24 * 60 * 60 * 1000
    static let monthlyMs = 30 * 24 * 60 * 60 * 1000
}

/// Turns `arkcli usage plan` JSON into metric lines.
///
/// Coding Plan windows are percentages. The backend omits absolute request counts, and this mapper
/// does not invent them. Agent Plan windows with `used` and `total` are AFP counts; a window that
/// only carries `percent` stays a percentage.
enum ArkUsageMapper {
    struct Mapped: Equatable, Sendable {
        var plan: String?
        var lines: [MetricLine]
        var warning: String?
    }

    static func map(_ data: Data) throws -> Mapped {
        guard let root = jsonObject(from: data), let rawItems = root["items"] as? [[String: Any]] else {
            throw ArkUsageError.invalidResponse
        }
        let authMethod = ((root["viewer"] as? [String: Any])?["auth_method"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let items = rawItems.compactMap(parseItem)
        let recognized = items.filter { family(of: $0.product) != nil }

        var lines: [MetricLine] = []
        var sawMalformed = false
        if let coding = preferred(recognized.filter { family(of: $0.product) == .coding }) {
            let mapped = mapWindows(coding, specs: codingSpecs, style: .percentOnly)
            lines.append(contentsOf: mapped.lines)
            sawMalformed = sawMalformed || mapped.malformed
        }
        if let agent = preferred(recognized.filter { family(of: $0.product) == .agent }) {
            let mapped = mapWindows(agent, specs: agentSpecs, style: .afpOrPercent)
            lines.append(contentsOf: mapped.lines)
            sawMalformed = sawMalformed || mapped.malformed
        }

        let subscribed = recognized.filter(\.subscribed)
        let plan = planName(for: subscribed)
        let warning = warningText(for: recognized.filter { $0.error != nil })

        if !lines.isEmpty {
            return Mapped(plan: plan, lines: lines, warning: warning)
        }
        guard !subscribed.isEmpty else {
            if authMethod == "none" {
                throw ArkUsageError.notLoggedIn
            }
            if let warning {
                throw ArkUsageError.bucketFailed(warning)
            }
            throw ArkUsageError.noPlan
        }
        if sawMalformed {
            throw ArkUsageError.invalidResponse
        }
        return Mapped(plan: plan, lines: [.noUsageData], warning: warning)
    }

    // MARK: - Private

    private enum Family: Equatable {
        case coding
        case agent
    }

    private enum WindowStyle {
        case percentOnly
        case afpOrPercent
    }

    private struct PlanItem {
        var product: String
        var edition: String?
        var tier: String?
        var subscribed: Bool
        var periods: [Period]
        var error: String?
        var malformed: Bool
    }

    private struct Period {
        var label: String
        var used: Double?
        var total: Double?
        var percent: Double?
        var resetAt: Date?
    }

    private struct WindowSpec {
        var label: String
        var metric: String
        var periodMs: Int
    }

    private static let codingSpecs = [
        WindowSpec(label: "session", metric: ArkMetric.codingSession, periodMs: ArkPeriod.fiveHourMs),
        WindowSpec(label: "weekly", metric: ArkMetric.codingWeekly, periodMs: ArkPeriod.weeklyMs),
        WindowSpec(label: "monthly", metric: ArkMetric.codingMonthly, periodMs: ArkPeriod.monthlyMs)
    ]

    private static let agentSpecs = [
        WindowSpec(label: "5h", metric: ArkMetric.agentFiveHour, periodMs: ArkPeriod.fiveHourMs),
        WindowSpec(label: "weekly", metric: ArkMetric.agentWeekly, periodMs: ArkPeriod.weeklyMs),
        WindowSpec(label: "monthly", metric: ArkMetric.agentMonthly, periodMs: ArkPeriod.monthlyMs)
    ]

    private static let productOrder = ["coding-plan", "coding-plan-team", "agent-plan", "agent-plan-team"]

    private static func jsonObject(from data: Data) -> [String: Any]? {
        if let object = ProviderParse.jsonObject(data) { return object }
        guard let text = String(data: data, encoding: .utf8),
              let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        return ProviderParse.jsonObject(Data(text[start...end].utf8))
    }

    private static func parseItem(_ raw: [String: Any]) -> PlanItem? {
        guard let product = (raw["product"] as? String)?.nilIfEmpty else { return nil }
        var malformed = false
        var periods: [Period] = []
        if let rawPeriods = raw["periods"] as? [[String: Any]] {
            for entry in rawPeriods {
                guard let label = (entry["label"] as? String)?.nilIfEmpty else {
                    malformed = true
                    continue
                }
                periods.append(Period(
                    label: label,
                    used: ProviderParse.number(entry["used"]),
                    total: ProviderParse.number(entry["total"]),
                    percent: ProviderParse.number(entry["percent"]),
                    resetAt: (entry["reset_at"] as? String).flatMap(OpenUsageISO8601.date(from:))
                ))
            }
        } else if raw["periods"] != nil {
            malformed = true
        }
        return PlanItem(
            product: product,
            edition: (raw["edition"] as? String)?.nilIfEmpty,
            tier: (raw["tier"] as? String)?.nilIfEmpty,
            subscribed: ProviderParse.bool(raw["subscribed"]) == true,
            periods: periods,
            error: errorText(raw["error"]),
            malformed: malformed
        )
    }

    private static func errorText(_ value: Any?) -> String? {
        guard let value else { return nil }
        let text: String
        if let string = value as? String {
            text = string
        } else {
            text = "request failed"
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 160 ? String(trimmed.prefix(160)) : trimmed
    }

    private static func family(of product: String) -> Family? {
        switch product {
        case "coding-plan", "coding-plan-team": .coding
        case "agent-plan", "agent-plan-team": .agent
        default: nil
        }
    }

    /// Personal windows win when they exist. A team seat fills the same meters only when the
    /// personal product has no periods.
    private static func preferred(_ items: [PlanItem]) -> PlanItem? {
        let personal = items.filter { !isTeam($0) }
        let team = items.filter(isTeam)
        if let item = personal.first(where: { $0.subscribed && !$0.periods.isEmpty }) { return item }
        if let item = team.first(where: { $0.subscribed && !$0.periods.isEmpty }) { return item }
        if let item = personal.first(where: \.subscribed) { return item }
        return team.first(where: \.subscribed)
    }

    private static func isTeam(_ item: PlanItem) -> Bool {
        item.product.hasSuffix("-team") || item.edition == "team"
    }

    private static func mapWindows(
        _ item: PlanItem,
        specs: [WindowSpec],
        style: WindowStyle
    ) -> (lines: [MetricLine], malformed: Bool) {
        var byLabel: [String: Period] = [:]
        for period in item.periods where byLabel[period.label] == nil {
            byLabel[period.label] = period
        }
        var lines: [MetricLine] = []
        var malformed = item.malformed
        for spec in specs {
            guard let period = byLabel[spec.label] else { continue }
            guard let line = line(for: period, spec: spec, style: style) else {
                malformed = true
                continue
            }
            lines.append(line)
        }
        return (lines, malformed)
    }

    private static func line(for period: Period, spec: WindowSpec, style: WindowStyle) -> MetricLine? {
        switch style {
        case .percentOnly:
            guard let percent = period.percent else { return nil }
            return .progress(
                label: spec.metric,
                used: ProviderParse.clampPercent(percent),
                limit: 100,
                format: .percent,
                resetsAt: period.resetAt,
                periodDurationMs: spec.periodMs
            )
        case .afpOrPercent:
            if let used = period.used, let total = period.total, used >= 0, total > 0 {
                return .progress(
                    label: spec.metric,
                    used: used,
                    limit: total,
                    format: .count(suffix: "AFP"),
                    resetsAt: period.resetAt,
                    periodDurationMs: spec.periodMs
                )
            }
            guard let percent = period.percent else { return nil }
            return .progress(
                label: spec.metric,
                used: ProviderParse.clampPercent(percent),
                limit: 100,
                format: .percent,
                resetsAt: period.resetAt,
                periodDurationMs: spec.periodMs
            )
        }
    }

    private static func planName(for items: [PlanItem]) -> String? {
        let names = productOrder.compactMap { product in
            items.first { $0.product == product }.map(displayName)
        }
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }

    private static func displayName(_ item: PlanItem) -> String {
        var parts = [family(of: item.product) == .agent ? "Agent" : "Coding"]
        if isTeam(item) { parts.append("Team") }
        if let tier = item.tier {
            parts.append(tier.prefix(1).uppercased() + tier.dropFirst().lowercased())
        }
        return parts.joined(separator: " ")
    }

    private static func warningText(for items: [PlanItem]) -> String? {
        let parts = productOrder.compactMap { product -> String? in
            guard let item = items.first(where: { $0.product == product }), let error = item.error else {
                return nil
            }
            return "\(displayName(item)): \(error)"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
