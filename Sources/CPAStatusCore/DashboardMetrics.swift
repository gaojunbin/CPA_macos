import Foundation

/// A compact health signal for the menu bar. Quota percentages deliberately do
/// not affect this ratio: low balance is not a connection-health failure.
public struct AccountHealthRatio: Equatable, Sendable {
    public let healthy: Int
    public let total: Int

    public init(healthy: Int, total: Int) {
        self.healthy = healthy
        self.total = total
    }

    public var displayValue: String { "\(healthy)/\(total)" }
    public var isFullyHealthy: Bool { total > 0 && healthy == total }
}

public extension AccountQuota {
    var isHealthy: Bool {
        let status = auth.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !isDisabled && !isUnavailable && (errorMessage ?? "").isEmpty
            && status != "error" && status != "failed"
            && (detail?.lastErrorMessage ?? "").isEmpty
    }
}

public extension ProviderPool {
    var healthRatio: AccountHealthRatio {
        AccountHealthRatio(healthy: accounts.filter(\.isHealthy).count, total: accounts.count)
    }
}

public extension PoolSnapshot {
    var healthRatio: AccountHealthRatio {
        AccountHealthRatio(healthy: accounts.filter(\.isHealthy).count, total: accounts.count)
    }
}

extension QuotaWindow {
    /// Each provider's main weekly allowance, matched by the IDs `UsageParser` assigns.
    /// Model-specific weekly windows, such as Claude Opus, are not the main allowance.
    private static let weeklyQuotaIDs: Set<String> = [
        "code-7d", "claude-seven-day", "xai-weekly-credits", "devin-weekly", "kimi-summary", "meta-weekly"
    ]

    /// Antigravity names its buckets after the server's quota groups, so its weekly buckets match by period.
    var isWeeklyQuota: Bool {
        Self.weeklyQuotaIDs.contains(id) || (id.hasPrefix("antigravity-") && period == .weekly)
    }
}
