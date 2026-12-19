import XCTest
@testable import CPAStatusCore

final class ProviderCompatibilityTests: XCTestCase {
    func testDevinQuotaUsesRemainingPercentAndObservationTime() throws {
        let quota = try JSONDecoder().decode(DevinQuota.self, from: Data(#"{"observed_at":"2026-09-21T12:00:00.123Z","signals":{"plan":"Pro","daily_quota_remaining_percent":"0%","weekly_quota_remaining_percent":"73%","daily_quota_reset_at":"2099-01-01T00:00:00Z","weekly_quota_reset_at":"2099-01-07T00:00:00Z","plan_end":"2099-02-01T00:00:00Z"}}"#.utf8))
        let usage = quota.usage()
        XCTAssertEqual(usage.planType, "Pro")
        XCTAssertEqual(usage.primary?.remainingPercent, 0)
        XCTAssertEqual(usage.primary?.usedPercent, 100)
        XCTAssertEqual(usage.weekly?.remainingPercent, 73)
        XCTAssertNotNil(quota.planEnd)
        XCTAssertEqual(usage.observation, .server(quota.observedAt))
        XCTAssertEqual(usage.fetchedAt, quota.observedAt)
    }

    func testMissingInvalidAndExpiredQuotaRemainUnknown() throws {
        for raw in [#"{}"#, #"{"signals":null}"#, #"{"signals":{"daily_quota_remaining_percent":"NaN","weekly_quota_remaining_percent":"101%"}}"#, #"{"signals":{"daily_quota_remaining_percent":"10%","daily_quota_reset_at":"2020-01-01T00:00:00Z"}}"#] {
            let quota = try JSONDecoder().decode(DevinQuota.self, from: Data(raw.utf8))
            XCTAssertFalse(quota.usage().hasQuotaSignal)
            XCTAssertEqual(quota.usage().observation, .server(nil))
        }
    }

    func testDevinMaxHidesItsDailyQuotaAndAnOmittedWeeklyPercentIsExhausted() throws {
        let usage = try XCTUnwrap(devinUsage([
            "planInfo": ["planName": "Max", "hideDailyQuota": true],
            "dailyQuotaRemainingPercent": 100, "dailyQuotaResetAtUnix": "2000050000",
            "weeklyQuotaResetAtUnix": "2000300000"
        ]))
        XCTAssertEqual(usage.planType, "Max")
        XCTAssertNil(usage.primary)
        let weekly = try XCTUnwrap(usage.weekly)
        XCTAssertEqual(weekly.remainingPercent, 0)
        XCTAssertEqual(weekly.usedPercent, 100)
        XCTAssertEqual(weekly.resetAt, Date(timeIntervalSince1970: 2_000_300_000))
        XCTAssertEqual(weekly.isUsable, false)
        let account = AccountQuota(auth: AuthFile(id: "devin", name: "devin.json", provider: "devin"), usage: usage, errorMessage: nil)
        XCTAssertEqual(account.overviewWindow, weekly)
    }

    func testDevinDailyQuotaIsBlockedWhileTheWeeklyQuotaIsExhausted() throws {
        let usage = try XCTUnwrap(devinUsage([
            "planInfo": ["planName": "Pro"],
            "dailyQuotaRemainingPercent": 60, "dailyQuotaResetAtUnix": "2000050000",
            "weeklyQuotaResetAtUnix": "2000300000"
        ]))
        XCTAssertEqual(usage.primary?.remainingPercent, 60)
        XCTAssertEqual(usage.primary?.isUsable, false)
        XCTAssertEqual(usage.primary?.detailText, "周限额已用尽")
        XCTAssertEqual(usage.weekly?.remainingPercent, 0)

        let available = try XCTUnwrap(devinUsage([
            "dailyQuotaRemainingPercent": 60, "weeklyQuotaRemainingPercent": "35", "weeklyQuotaResetAtUnix": "2000300000"
        ]))
        XCTAssertEqual(available.primary?.isUsable, true)
        XCTAssertNil(available.primary?.detailText)
        XCTAssertEqual(available.weekly?.remainingPercent, 35)

        let observed = try JSONDecoder().decode(DevinQuota.self, from: Data(#"{"signals":{"daily_quota_remaining_percent":"40%","weekly_quota_remaining_percent":"0%"}}"#.utf8)).usage()
        XCTAssertEqual(observed.primary?.isUsable, false)
        XCTAssertEqual(observed.primary?.detailText, "周限额已用尽")
    }

    func testDevinWindowsNeedAReadablePercentOrAResetAndHonorEitherPlanCopy() throws {
        let fromResponse = try XCTUnwrap(devinUsage(
            ["dailyQuotaRemainingPercent": 100, "weeklyQuotaRemainingPercent": 80, "planInfo": ["planName": "Max"]],
            response: ["hideDailyQuota": true]
        ))
        XCTAssertNil(fromResponse.primary)
        XCTAssertEqual(fromResponse.weekly?.remainingPercent, 80)
        XCTAssertEqual(fromResponse.planType, "Max")

        let weeklyHidden = try XCTUnwrap(devinUsage([
            "planInfo": ["hideWeeklyQuota": true], "dailyQuotaRemainingPercent": 30, "weeklyQuotaResetAtUnix": "2000300000"
        ]))
        XCTAssertNil(weeklyHidden.weekly)
        XCTAssertEqual(weeklyHidden.primary?.isUsable, true)

        for invalid: Any in [NSNull(), "n/a", 101, true] {
            XCTAssertNil(devinUsage(["weeklyQuotaRemainingPercent": invalid, "weeklyQuotaResetAtUnix": "2000300000"]))
        }
        XCTAssertNil(devinUsage(["weeklyQuotaResetAtUnix": "1999990000"]))
        XCTAssertNil(devinUsage(["weeklyQuotaResetAtUnix": "soon"]))
        XCTAssertNil(devinUsage(["planInfo": ["planName": "Pro"]]))
    }

    func testProviderFlowsAndRoutingCatalog() {
        XCTAssertFalse(OAuthProvider.devin.usesDeviceFlow)
        XCTAssertNil(OAuthProvider.devin.callbackPort)
        XCTAssertEqual(OAuthProvider.devin.authProvider, "devin")
        XCTAssertEqual(OAuthProvider.claude.authProvider, "claude")
        XCTAssertEqual(OAuthProvider.kimiAI.authProvider, "kimi-ai")
        XCTAssertTrue(OAuthProvider.meta.usesDeviceFlow)
        XCTAssertTrue(OAuthProvider.kimiAI.usesDeviceFlow)
        XCTAssertEqual(ProviderCatalog.info(for: "cognition").key, "devin")
        XCTAssertEqual(ProviderCatalog.info(for: "kimi-ai").displayName, "Kimi.ai")
        XCTAssertEqual(ProviderCatalog.info(for: "kimi.ai").key, "kimi-ai")
        XCTAssertEqual(ProviderCatalog.info(for: "kimi_ai").key, "kimi-ai")
        XCTAssertEqual(ProviderCatalog.info(for: "kimi.com").key, "kimi")
        XCTAssertTrue(ProviderCatalog.info(for: "meta").supportsUsage)
        XCTAssertEqual(APIKeyChannelKind.meta.definitionsChannel, "meta")
    }

    func testCallbackRejectsOtherSessionsAndInvalidURLs() throws {
        try validateOAuthCallback("http://127.0.0.1:18317/callback?code=test&state=session", state: "session")
        try validateOAuthCallback("http://127.0.0.1:8317/callback?error=access_denied&state=session", state: "session")
        for url in ["http://127.0.0.1:8317/callback?code=test&state=other", "https://example.com/?code=test&state=session", "http://localhost/?state=session", "http://localhost/?code=test&state=session&state=other"] {
            XCTAssertThrowsError(try validateOAuthCallback(url, state: "session"))
        }
    }

    func testDevinObservationsDoNotImplySchedulerCooldown() throws {
        let detail = AccountDetail(dict: ["quota": ["signals": ["daily_quota_remaining_percent": "0%", "plan": "Pro"]]])
        let account = AccountQuota(auth: AuthFile(id: "devin", name: "devin.json", provider: "devin"), usage: nil, errorMessage: nil, detail: detail)
        XCTAssertEqual(account.usage?.primary?.remainingPercent, 0)
        XCTAssertFalse(detail.quotaExceeded)
        XCTAssertTrue(detail.activeCooldowns.isEmpty)
        XCTAssertFalse(account.isUnavailable)
        XCTAssertEqual(account.overviewWindow?.id, "devin-daily")
    }

    private func devinUsage(_ planStatus: [String: Any], response plan: [String: Any]? = nil) -> UsageSnapshot? {
        var root: [String: Any] = ["userStatus": ["planStatus": planStatus]]
        root["planInfo"] = plan
        return UsageParser.devin(root, now: Date(timeIntervalSince1970: 2_000_000_000))
    }
}
