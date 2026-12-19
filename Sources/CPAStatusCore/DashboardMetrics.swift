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
    /// Short names for the overview only. Account details retain the reported plan.
    var overviewPlanName: String? {
        guard let plan = effectivePlanType else { return nil }
        switch plan.lowercased() {
        case "unknown", "未知", "n/a", "-", "—": return nil
        case "专业版", "pro", "google ai pro": return "Pro"
        case "团队版", "team": return "Team"
        case "免费版", "free": return "Free"
        case "ultra", "google ai ultra": return "Ultra"
        case "ultra-lite", "google ai ultra lite": return "Ultra Lite"
        case "plus", "max", "business", "enterprise": return plan.capitalized
        default: return plan
        }
    }

    var isHealthy: Bool {
        let status = auth.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !isDisabled && !isUnavailable && (errorMessage ?? "").isEmpty
            && status != "error" && status != "failed"
            && (detail?.lastErrorMessage ?? "").isEmpty
    }
}

public enum OverviewPlanLabels: Equatable, Sendable {
    case hidden
    case shared(String)
    case perAccount
}

public extension ProviderPool {
    var overviewPlanLabels: OverviewPlanLabels {
        // Include missing values so one known plan never gets attributed to the whole pool.
        let first = accounts.first?.overviewPlanName
        let key = first?.lowercased()
        guard accounts.dropFirst().allSatisfy({ $0.overviewPlanName?.lowercased() == key }) else {
            return .perAccount
        }
        return first.map(OverviewPlanLabels.shared) ?? .hidden
    }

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
