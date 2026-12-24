import Foundation

enum RefreshSetting {
    /// Local checks, ordinary provider refreshes and snapshot cache TTL.
    static let defaultMinutes = 5
    static let interval = TimeInterval(defaultMinutes * 60)
    /// Minimum time between automatic quota queries for activity-aware cards.
    static let quotaInterval: TimeInterval = 10 * 60
}
