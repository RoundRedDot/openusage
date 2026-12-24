import CryptoKit
import Foundation

/// A rollout names both the workspace and its user. Shared histories and account switches
/// make a path, plan name or workspace alone insufficient to identify a quota snapshot.
enum CodexQuotaOwner {
    static func fingerprint(account: String?, user: String?) -> String? {
        guard let account = account?.nilIfEmpty, let user = user?.nilIfEmpty else { return nil }
        let identity = account.lowercased() + "\0" + user
        return Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    static func fingerprint(auth: CodexAuth) -> String? {
        guard let account = CodexAccountIdentity(auth: auth)?.accountID.nilIfEmpty,
              let token = auth.tokens?.accessToken,
              let payload = ProviderParse.jwtPayload(token),
              let claims = payload["https://api.openai.com/auth"] as? [String: Any],
              (claims["chatgpt_account_id"] as? String)?.lowercased() == account else { return nil }
        return fingerprint(account: account, user: claims["chatgpt_user_id"] as? String)
    }
}

/// Only normalized quota fields enter the incremental scan cache. Never store raw session metadata.
struct CodexLogQuota: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        let used: Double
        let reset: Date

        init?(_ record: [String: Any]) {
            guard let percent = ProviderParse.number(record["used_percent"]), (0...100).contains(percent),
                  let seconds = ProviderParse.number(record["resets_at"]) else { return nil }
            used = percent
            reset = Date(timeIntervalSince1970: seconds)
        }
    }

    let owner: String
    let weekly: Window
    let session: Window?
    let credits: Double
    let plan: String?

    init?(payload: [String: Any], owner: String?) {
        guard let owner, let limits = payload["rate_limits"] as? [String: Any],
              limits["limit_id"] as? String == "codex",
              let balance = limits["credits"] as? [String: Any],
              let remaining = ProviderParse.number(balance["balance"]),
              remaining >= 0, remaining < Double(Int.max) else { return nil }
        var weekly: Window?
        var session: Window?
        for key in ["primary", "secondary"] {
            guard let value = limits[key], !(value is NSNull) else { continue }
            guard let raw = value as? [String: Any], let window = Window(raw) else { return nil }
            switch ProviderParse.number(raw["window_minutes"]) {
            case 300 where session == nil: session = window
            case 10080 where weekly == nil: weekly = window
            default: return nil
            }
        }
        guard let weekly else { return nil }
        self.owner = owner
        self.weekly = weekly
        self.session = session
        self.credits = remaining
        self.plan = CodexUsageMapper.formatCodexPlan(limits["plan_type"])
    }

    func snapshot(
        for provider: Provider, observedAt: Date, previous: ProviderSnapshot?, now: Date
    ) -> ProviderSnapshot? {
        guard weekly.reset > now, session.map({ $0.reset > now }) ?? true else { return nil }
        let prior = previous?.codexQuotaOwner == owner ? previous : nil
        // A weekly-only plan is valid. Don't erase known windows that this event cannot replace.
        if session == nil, prior?.line(label: "Session") != nil { return nil }
        if prior?.line(label: "Spark") != nil || prior?.line(label: "Spark Weekly") != nil { return nil }

        let mapped = CodexUsageMapper.mapLogQuota(self)
        var snapshot = ProviderSnapshot.make(
            provider: provider, plan: mapped.plan ?? prior?.plan, lines: mapped.lines, refreshedAt: observedAt
        )
        snapshot.codexQuotaOwner = owner
        snapshot.retainCodexResets(from: prior)
        return snapshot
    }
}

extension ProviderSnapshot {
    /// Log updates never advance the timestamp of the separately queried reset balance.
    mutating func retainCodexResets(from previous: ProviderSnapshot?) {
        guard let codexQuotaOwner, previous?.codexQuotaOwner == codexQuotaOwner,
              let previous, let resets = previous.line(label: "Rate Limit Resets") else { return }
        lines.removeAll { $0.label == resets.label }
        let index = lines.firstIndex { $0.label == "Credits" } ?? lines.endIndex
        lines.insert(resets, at: index)
        resetCreditsFetchedAt = previous.resetCreditsFetchedAt ?? previous.refreshedAt
    }
}
