import XCTest
@testable import CPAStatusCore

final class DashboardMetricsTests: XCTestCase {
    func testOverviewOnlySharesAPlanWhenEveryAccountHasIt() {
        let codex = ProviderCatalog.info(for: "codex")
        let plus = account(id: "a", provider: "codex", plan: " plus ")
        let same = account(id: "b", provider: "codex", plan: "PLUS", disabled: true)
        let missing = account(id: "c", provider: "codex")
        let unknown = account(id: "d", provider: "codex", plan: "Unknown")

        XCTAssertEqual(ProviderPool(provider: codex, accounts: [plus]).overviewPlanLabels, .shared("Plus"))
        XCTAssertEqual(ProviderPool(provider: codex, accounts: [plus, same]).overviewPlanLabels, .shared("Plus"))
        XCTAssertEqual(ProviderPool(provider: codex, accounts: [plus, missing]).overviewPlanLabels, .perAccount)
        XCTAssertEqual(ProviderPool(provider: codex, accounts: [unknown, plus]).overviewPlanLabels, .perAccount)
        XCTAssertEqual(ProviderPool(provider: codex, accounts: [missing, unknown]).overviewPlanLabels, .hidden)
    }

    func testOverviewPlanLabelsFollowLivePlansWithoutChangingDetails() {
        let claude = ProviderCatalog.info(for: "claude")
        let first = account(id: "a", provider: "claude", plan: "Max 5x")
        let second = account(id: "b", provider: "claude", plan: "Max 20x")
        let pool = ProviderPool(provider: claude, accounts: [first, second])
        XCTAssertEqual(pool.overviewPlanLabels, .perAccount)

        let usage = UsageSnapshot(planType: "Max 20x", primary: nil, weekly: nil, rawStatus: nil)
        let updated = AccountQuota(auth: first.auth, usage: usage, errorMessage: nil)
        let refreshed = PoolSnapshot(providers: [pool]).replacing(updated)
        XCTAssertEqual(refreshed.providers.first?.overviewPlanLabels, .shared("Max 20x"))
        XCTAssertEqual(refreshed.accounts.map(\.id), ["a", "b"])

        let ultra = account(id: "c", provider: "antigravity", plan: "Google AI Ultra")
        XCTAssertEqual(ultra.overviewPlanName, "Ultra")
        XCTAssertEqual(ultra.effectivePlanType, "Google AI Ultra")
        XCTAssertEqual(account(id: "d", provider: "claude", plan: "专业版").overviewPlanName, "Pro")
    }

    func testOverviewPrefersTheWeeklyQuotaIncludingZero() {
        let fiveHour = window(id: "code-5h", label: "5h", remaining: 85)
        let exhausted = window(id: "code-7d", label: "7d", remaining: 0, usable: false)
        XCTAssertEqual(account(id: "codex", provider: "codex", primary: fiveHour, weekly: exhausted).overviewWindow, exhausted)

        let claudeWeekly = window(id: "claude-seven-day", label: "7 天限额", remaining: 70)
        let claude = account(id: "claude", provider: "claude", additional: [
            window(id: "claude-five-hour", label: "5 小时限额", remaining: 90),
            window(id: "claude-seven-day-opus", label: "7 天 Opus", remaining: 10),
            claudeWeekly
        ])
        XCTAssertEqual(claude.overviewWindow, claudeWeekly)

        let grokWeekly = window(id: "xai-weekly-credits", label: "周积分", remaining: 65)
        let grok = account(id: "grok", provider: "xai", additional: [
            window(id: "xai-product-grok-code", label: "Grok Code 使用", remaining: 5),
            window(id: "xai-monthly-credits", label: "月度积分", remaining: 75),
            grokWeekly
        ])
        XCTAssertEqual(grok.overviewWindow, grokWeekly)

        let kimiWeekly = window(id: "kimi-summary", label: "周限额", remaining: 30)
        let kimi = account(id: "kimi", provider: "kimi", additional: [window(id: "kimi-limit-0", label: "5小时限额", remaining: 95), kimiWeekly])
        XCTAssertEqual(kimi.overviewWindow, kimiWeekly)
    }

    func testOverviewFallsBackToTheFirstReportedPeriod() {
        let fiveHour = window(id: "code-5h", label: "5h", remaining: 85)
        let monthly = window(id: "code-monthly", label: "月度限额", remaining: 90)
        XCTAssertEqual(account(id: "monthly", provider: "codex", primary: fiveHour, weekly: monthly).overviewWindow, fiveHour)

        let unknownWeekly = QuotaWindow(
            id: "code-7d", label: "7d", usedPercent: nil, remainingPercent: nil, resetAfterSeconds: nil, resetAt: nil
        )
        XCTAssertEqual(account(id: "unknown", provider: "codex", primary: fiveHour, weekly: unknownWeekly).overviewWindow, fiveHour)

        let premium = window(id: "copilot-premium", label: "高级请求", remaining: 40)
        XCTAssertEqual(account(id: "copilot", provider: "copilot", primary: premium).overviewWindow, premium)
        XCTAssertNil(account(id: "disabled", provider: "codex", weekly: monthly, disabled: true).overviewWindow)
        XCTAssertNil(account(id: "config", provider: "codex-api-key").overviewWindow)
        XCTAssertNil(account(id: "offline", provider: "codex", error: "offline").overviewWindow)
    }

    func testDetailRefreshUpdatesOnlyMatchingCredentialAndPreservesPoolTimestamp() {
        let date = Date(timeIntervalSince1970: 1000)
        let codex = account(id: "work", provider: "codex", error: "offline")
        let claude = account(id: "work", provider: "claude")
        let pool = PoolSnapshot(providers: [
            ProviderPool(provider: ProviderCatalog.info(for: "codex"), accounts: [codex], fetchedAt: date),
            ProviderPool(provider: ProviderCatalog.info(for: "claude"), accounts: [claude], fetchedAt: date)
        ], fetchedAt: date)
        let refreshed = account(
            id: "work", provider: "codex", primary: window(id: "rolling", label: "5h", remaining: 42)
        )
        let updated = pool.replacing(refreshed)
        XCTAssertEqual(pool.healthRatio.healthy, 1)
        XCTAssertEqual(updated.healthRatio.healthy, 2)
        XCTAssertEqual(updated.accounts, [refreshed, claude])
        XCTAssertEqual(updated.fetchedAt, date)
        XCTAssertEqual(updated.providers.first?.summary.fetchedAt, date)
        XCTAssertEqual(updated.replacing(account(id: "deleted", provider: "codex")), updated)
    }

    func testRemovedCredentialLeavesThePoolAtOnce() {
        let date = Date(timeIntervalSince1970: 1000)
        let work = account(id: "work", provider: "codex")
        let home = account(id: "home", provider: "codex")
        let claude = account(id: "work", provider: "claude")
        let pool = PoolSnapshot(providers: [
            ProviderPool(provider: ProviderCatalog.info(for: "codex"), accounts: [work, home], fetchedAt: date),
            ProviderPool(provider: ProviderCatalog.info(for: "claude"), accounts: [claude], fetchedAt: date)
        ], fetchedAt: date)

        let removed = pool.removing(work)
        XCTAssertEqual(removed.accounts, [home, claude])
        XCTAssertEqual(removed.summary.totalAccounts, 2)
        XCTAssertEqual(removed.fetchedAt, date)
        XCTAssertEqual(removed.providers.first?.summary.fetchedAt, date)
        XCTAssertEqual(removed.removing(claude).providers.map(\.id), ["codex"])
        XCTAssertEqual(removed.removing(work), removed)
    }

    func testOnlyCredentialFilesCanBeRemoved() throws {
        XCTAssertTrue(account(id: "work", provider: "codex", disabled: true).isRemovable)
        let config = AccountQuota(
            auth: AuthFile(id: "codex-api-key-0", name: "codex-api-key-0", provider: "codex-api-key"),
            usage: nil, errorMessage: nil, configModels: []
        )
        XCTAssertFalse(config.isRemovable)
        let json = #"{"id":"gh-virtual","name":"gh.json","provider":"copilot","runtime_only":true}"#
        let virtual = try JSONDecoder().decode(AuthFile.self, from: Data(json.utf8))
        XCTAssertFalse(AccountQuota(auth: virtual, usage: nil, errorMessage: nil).isRemovable)
    }

    func testOverlappingRefreshesKeepLatestQuotaAndLatestCredentialStatistics() {
        let auth = AuthFile(id: "work", authIndex: "1", name: "work.json", provider: "codex")
        let start = Date(timeIntervalSince1970: 1000)
        func snapshot(offset: TimeInterval, remaining: Double, success: Int) -> PoolSnapshot {
            let usage = UsageSnapshot(
                planType: nil, primary: window(id: "rolling", label: "5h", remaining: remaining),
                weekly: nil, rawStatus: nil, fetchedAt: start.addingTimeInterval(offset)
            )
            let account = AccountQuota(
                auth: auth, usage: usage, errorMessage: nil, detail: AccountDetail(dict: ["success": success])
            )
            return PoolSnapshot(providers: [ProviderPool(provider: ProviderCatalog.info(for: "codex"), accounts: [account])])
        }
        let batch = snapshot(offset: 1, remaining: 90, success: 100)
        let manual = snapshot(offset: 2, remaining: 80, success: 99)
        let merged = batch.mergingDetailRefreshes(from: manual, since: start)
        XCTAssertEqual(merged.accounts.first?.primaryRemainingPercent, 80)
        XCTAssertEqual(merged.accounts.first?.detail?.success, 100)
        XCTAssertEqual(manual.mergingDetailRefreshes(from: batch, since: start), manual)
        XCTAssertEqual(batch.mergingDetailRefreshes(from: manual, since: start.addingTimeInterval(3)), batch)
    }

    func testHealthRatiosOnlyReflectConnectionHealth() {
        let healthyButEmpty = account(
            id: "healthy-empty",
            provider: "codex",
            primary: window(id: "code-5h", label: "5h", remaining: 0, usable: false)
        )
        let configChannel = account(id: "config", provider: "codex-api-key")
        let failed = account(id: "failed", provider: "claude", error: "HTTP 401")
        let disabled = account(id: "disabled", provider: "xai", disabled: true)
        let codexPool = ProviderPool(
            provider: ProviderCatalog.info(for: "codex"),
            accounts: [healthyButEmpty]
        )
        let configPool = ProviderPool(
            provider: ProviderCatalog.info(for: "codex-api-key"),
            accounts: [configChannel]
        )
        let failedPool = ProviderPool(
            provider: ProviderCatalog.info(for: "claude"),
            accounts: [failed]
        )
        let disabledPool = ProviderPool(
            provider: ProviderCatalog.info(for: "xai"),
            accounts: [disabled]
        )

        let snapshot = PoolSnapshot(providers: [codexPool, configPool, failedPool, disabledPool])
        XCTAssertEqual(snapshot.healthRatio, AccountHealthRatio(healthy: 2, total: 4))
        XCTAssertEqual(codexPool.healthRatio.displayValue, "1/1")
        XCTAssertTrue(healthyButEmpty.isHealthy, "Low or exhausted quota is not a connection-health warning")
    }

    func testAntigravityOverviewShowsTheFirstWeeklyBucket() throws {
        let body = """
        {
          "_provider": "antigravity",
          "quota": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "description": "Models within this group: Gemini Flash, Gemini Pro",
                "buckets": [
                  { "bucketId": "gemini-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "resetTime": "2099-10-23T02:43:12Z", "remainingFraction": 0.4 },
                  { "bucketId": "gemini-5h", "displayName": "Five Hour Limit Remaining", "window": "5h", "resetTime": "2099-10-20T02:43:12Z", "remainingFraction": 0.9 }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  { "bucketId": "3p-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "resetTime": "2099-10-23T02:43:12Z", "remainingFraction": 0 },
                  { "bucketId": "3p-5h", "displayName": "Five Hour Limit Remaining", "window": "5h", "resetTime": "2099-10-20T02:43:12Z", "remainingFraction": 1 }
                ]
              }
            ]
          },
          "subscription": {}
        }
        """
        let usage = try XCTUnwrap(UsageParser.parse(body))
        func bucket(_ id: String) throws -> QuotaWindow {
            try XCTUnwrap(usage.additionalWindows.first { $0.id == id }, id)
        }
        let geminiFiveHour = try bucket("antigravity-gemini-models-gemini-5h")
        XCTAssertEqual(try XCTUnwrap(geminiFiveHour.remainingPercent), 90, accuracy: 0.001)
        XCTAssertEqual(geminiFiveHour.isUsable, true)
        XCTAssertEqual(try bucket("antigravity-claude-and-gpt-models-3p-weekly").remainingPercent, 0)

        // A full 5h bucket cannot be used while its group's weekly limit is exhausted.
        let blocked = try bucket("antigravity-claude-and-gpt-models-3p-5h")
        XCTAssertEqual(blocked.remainingPercent, 100)
        XCTAssertEqual(blocked.isUsable, false)
        XCTAssertEqual(blocked.detailText?.hasSuffix("周限额已用尽"), true)

        let auth = AuthFile(id: "ag", authIndex: "idx-ag", name: "ag.json", provider: "antigravity")
        let overview = AccountQuota(auth: auth, usage: usage, errorMessage: nil).overviewWindow
        XCTAssertEqual(overview, try bucket("antigravity-gemini-models-gemini-weekly"))
        XCTAssertEqual(try XCTUnwrap(overview?.remainingPercent), 40, accuracy: 0.001)
    }

    private func account(
        id: String,
        provider: String,
        plan: String? = nil,
        primary: QuotaWindow? = nil,
        weekly: QuotaWindow? = nil,
        additional: [QuotaWindow] = [],
        error: String? = nil,
        disabled: Bool = false,
        unavailable: Bool = false
    ) -> AccountQuota {
        let auth = AuthFile(
            id: id,
            authIndex: "idx-\(id)",
            name: "\(id).json",
            provider: provider,
            type: provider,
            planType: plan,
            disabled: disabled,
            unavailable: unavailable
        )
        let usage: UsageSnapshot? = (primary != nil || weekly != nil || !additional.isEmpty)
            ? UsageSnapshot(
                planType: nil,
                primary: primary,
                weekly: weekly,
                additionalWindows: additional,
                rawStatus: "test"
            )
            : nil
        return AccountQuota(auth: auth, usage: usage, errorMessage: error)
    }

    private func window(
        id: String,
        label: String,
        remaining: Double,
        usable: Bool? = true
    ) -> QuotaWindow {
        QuotaWindow(
            id: id,
            label: label,
            usedPercent: 100 - remaining,
            remainingPercent: remaining,
            resetAfterSeconds: nil,
            resetAt: nil,
            displayValue: displayPercent(remaining),
            amountText: nil,
            detailText: nil,
            isUsable: usable
        )
    }
}
