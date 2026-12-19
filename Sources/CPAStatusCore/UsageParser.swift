import Foundation

public enum UsageParser {
    public static func parse(_ body: String, now: Date = Date()) -> UsageSnapshot? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data)
        else {
            return nil
        }

        guard let root = json as? [String: Any] else {
            return parseGeneric(json, now: now)
        }

        if let snapshot = parseAntigravityQuotaSummaryPayload(root, now: now) {
            return snapshot
        }

        if let snapshot = parseAntigravityModelsPayload(root, now: now) {
            return snapshot
        }

        if let snapshot = parseAntigravityCreditsPayload(root, now: now) {
            return snapshot
        }

        if let snapshot = parseMetaPayload(root, now: now) {
            return snapshot
        }

        if let snapshot = parseClaudePayload(root, now: now) {
            return snapshot
        }

        if let snapshot = parseKimiPayload(root, now: now) {
            return snapshot
        }

        if let snapshot = parseXAIPayload(root, now: now) {
            return snapshot
        }

        if let snapshot = parseWhamPayload(root, now: now) {
            return snapshot
        }

        return parseGeneric(json, now: now)
    }

    private static func percentage(_ raw: Any?) -> Double? {
        if let string = raw as? String,
           string.trimmingCharacters(in: .whitespacesAndNewlines).range(
               of: #"^[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression
           ) == nil { return nil }
        guard let value = numberValue(raw), (0...100).contains(value) else { return nil }
        return value
    }

    static func googleUltra(_ root: [String: Any]) -> UsageSnapshot? {
        let raw = root["remainingPercentage"] ?? root["remaining_percentage"]
        let reset = root["resetTime"] ?? root["reset_time"]
        let remaining = percentage(raw)
        let resetText = reset as? String
        let resetAt = dateValue(resetText, now: Date())
        // Proto3 may omit a zero percentage. Only a valid reset confirms exhaustion.
        if let raw, !(raw is NSNull), (raw is String || remaining == nil) { return nil }
        if let reset, !(reset is NSNull) {
            guard let resetText, resetText.isEmpty || (resetText.contains("T") && resetAt != nil) else { return nil }
        }
        guard remaining != nil || resetAt != nil else { return nil }
        let window = QuotaWindow(
            id: "google-ultra-monthly", label: "每月额度", usedPercent: 100 - (remaining ?? 0),
            remainingPercent: remaining ?? 0, resetAfterSeconds: nil, resetAt: resetAt, period: .monthly
        )
        return UsageSnapshot(planType: nil, primary: window, weekly: nil, rawStatus: nil)
    }

    static func copilot(_ root: [String: Any]) -> UsageSnapshot? {
        guard let premium = nested(root, "quota_snapshots", "premium_interactions") as? [String: Any] else { return nil }
        if boolValue(premium["unlimited"]) == true {
            // Unlimited plans report no percentage; show them like unlimited Codex credits instead of failing.
            let window = QuotaWindow(
                id: "copilot-premium", label: "高级请求", usedPercent: nil, remainingPercent: nil,
                resetAfterSeconds: nil, resetAt: nil, displayValue: "无限额"
            )
            return UsageSnapshot(planType: firstString(root["copilot_plan"]), primary: window, weekly: nil, rawStatus: nil)
        }
        guard let remaining = percentage(premium["percent_remaining"]) else { return nil }
        var amount: String?
        if let left = numberValue(premium["quota_remaining"]), left >= 0, left.isFinite,
           let total = numberValue(premium["entitlement"]), total >= 0, total.isFinite {
            amount = String(format: "%.0f / %.0f", left, total)
        }
        let window = QuotaWindow(
            id: "copilot-premium", label: "高级请求", usedPercent: 100 - remaining,
            remainingPercent: remaining, resetAfterSeconds: nil,
            resetAt: dateValue(root["quota_reset_date"], now: Date()), period: .monthly, amountText: amount
        )
        return UsageSnapshot(planType: firstString(root["copilot_plan"]), primary: window, weekly: nil, rawStatus: nil)
    }

    static func devin(_ root: [String: Any], now: Date = Date()) -> UsageSnapshot? {
        guard let status = nested(root, "userStatus", "planStatus") as? [String: Any] else { return nil }
        // GetUserStatus may also return the plan beside the user status; either copy can hide a window.
        let plans = [status["planInfo"], root["planInfo"]].compactMap { $0 as? [String: Any] }
        func allowance(_ period: String, hiddenBy flag: String) -> DevinQuota.Allowance? {
            // Plans such as Max hide a window that the server still reports, pinned at 100%.
            if plans.contains(where: { boolValue($0[flag]) == true }) { return nil }
            let rawReset = status[period + "QuotaResetAtUnix"]
            let reset = numberValue(rawReset).flatMap { seconds -> Date? in
                if let string = rawReset as? String,
                   !string.trimmingCharacters(in: .whitespacesAndNewlines).allSatisfy(\.isNumber) { return nil }
                guard seconds > 0, seconds < 253402300800, seconds.rounded() == seconds else { return nil }
                return Date(timeIntervalSince1970: seconds)
            }
            if let reset, reset <= now { return nil }
            guard let rawRemaining = status[period + "QuotaRemainingPercent"] else {
                // Proto3 JSON omits a zero, so a window with a reset but no percentage is exhausted.
                return reset.map { (remaining: 0, reset: $0) }
            }
            return percentage(rawRemaining).map { (remaining: $0, reset: reset) }
        }
        let windows = DevinQuota.windows(
            daily: allowance("daily", hiddenBy: "hideDailyQuota"),
            weekly: allowance("weekly", hiddenBy: "hideWeeklyQuota")
        )
        let usage = UsageSnapshot(
            planType: plans.lazy.compactMap { firstString($0["planName"] as? String) }.first,
            primary: windows.daily, weekly: windows.weekly, rawStatus: nil, fetchedAt: now
        )
        return usage.hasQuotaSignal ? usage : nil
    }

    private static func parseWhamPayload(_ root: [String: Any], now: Date) -> UsageSnapshot? {
        let rateLimit = firstDictionary(
            root["rate_limit"],
            root["rateLimit"],
            findFirstDictionary(named: "rate_limit", in: root),
            findFirstDictionary(named: "rateLimit", in: root)
        )
        let codeReviewRateLimit = firstDictionary(
            root["code_review_rate_limit"],
            root["codeReviewRateLimit"],
            findFirstDictionary(named: "code_review_rate_limit", in: root),
            findFirstDictionary(named: "codeReviewRateLimit", in: root)
        )

        let planType = firstString(
            root["plan_type"],
            root["planType"],
            nested(root, "account_plan", "plan_type"),
            nested(root, "accountPlan", "planType")
        )
        let limitReached = boolValue(firstValue(rateLimit?["limit_reached"], rateLimit?["limitReached"]))
        let allowed = boolValue(firstValue(rateLimit?["allowed"]))
        let exhaustedHint = limitReached == true || allowed == false
        let primaryRaw = firstDictionary(rateLimit?["primary_window"], rateLimit?["primaryWindow"])
        let secondaryRaw = firstDictionary(rateLimit?["secondary_window"], rateLimit?["secondaryWindow"])
        let windows = pickPrimaryAndWeekly(primaryRaw, secondaryRaw, exhaustedHint: exhaustedHint, now: now)
        var additional = parseCodeReviewWindows(codeReviewRateLimit, now: now)
        additional.append(contentsOf: parseAdditionalWindows(root, now: now))
        additional.append(contentsOf: buildCodexResetCreditsWindows(root, now: now))
        if let creditBalance = buildCodexCreditBalanceWindow(root) {
            additional.append(creditBalance)
        }
        let status = firstString(root["status"], root["code"], nested(root, "error", "code"))

        let snapshot = UsageSnapshot(
            planType: planType,
            primary: windows.primary,
            weekly: windows.weekly,
            additionalWindows: additional,
            rawStatus: status,
            fetchedAt: now
        )
        return snapshot.hasQuotaSignal ? snapshot : nil
    }

    /// Meta Muse quota (`{"_provider":"meta","quota":{...}}`). Only plan and usage fields are read:
    /// the upstream response also carries an API key and profile data that must not be retained.
    /// A response without `subs_usage` is a successful observation with unknown quota, not zero.
    private static func parseMetaPayload(_ root: [String: Any], now: Date) -> UsageSnapshot? {
        guard firstString(root["_provider"])?.lowercased() == "meta" else {
            return nil
        }
        let quota = firstDictionary(root["quota"]) ?? [:]
        let usage = firstDictionary(quota["subs_usage"])
        var windows: [QuotaWindow] = []
        if let usage {
            let rolling = firstDictionary(usage["window"]) ?? [:]
            let minutes = integerValue(rolling["window_duration_mins"]).flatMap { $0 > 0 ? $0 : nil }
            let durationText = minutes.map { $0 % 60 == 0 ? "\($0 / 60) 小时周期" : "\($0) 分钟周期" }
            windows.append(buildMetaWindow(
                id: "meta-window", label: "周期额度", raw: rolling,
                period: minutes.map { .seconds(Double($0) * 60) }, durationText: durationText, now: now
            ))
            windows.append(buildMetaWindow(
                id: "meta-weekly",
                label: "每周额度",
                raw: firstDictionary(usage["weekly"]) ?? [:],
                period: .weekly,
                durationText: nil,
                now: now
            ))
        }
        return UsageSnapshot(
            planType: firstString(quota["subs_tier_name"], usage?["tier"]),
            primary: nil,
            weekly: nil,
            additionalWindows: windows,
            rawStatus: usage == nil ? "usage_unknown" : "usage_available",
            fetchedAt: now
        )
    }

    private static func buildMetaWindow(
        id: String,
        label: String,
        raw: [String: Any],
        period: QuotaWindow.Period?,
        durationText: String?,
        now: Date
    ) -> QuotaWindow {
        let used = numberValue(raw["used_percent"]).map { clamp($0, min: 0, max: 100) }
        let remaining = used.map { 100 - $0 }
        let resetAt = numberValue(raw["resets_at"]).flatMap { $0 > 0 ? dateValue($0, now: now) : nil }
        let detailParts = uniqueNonEmptyStrings([durationText, displayShortDate(resetAt)])
        return QuotaWindow(
            id: id,
            label: label,
            usedPercent: used,
            remainingPercent: remaining,
            resetAfterSeconds: nil,
            resetAt: resetAt,
            period: period,
            displayValue: displayPercent(remaining),
            detailText: detailParts.isEmpty ? nil : detailParts.joined(separator: " · "),
            isUsable: remaining.map { $0 > 0 }
        )
    }

    /// Codex credits: a balance is shown only when it is a plain non-negative decimal.
    private static func buildCodexCreditBalanceWindow(_ root: [String: Any]) -> QuotaWindow? {
        guard let credits = firstDictionary(root["credits"]) else {
            return nil
        }
        let unlimited = boolValue(credits["unlimited"]) == true
        let balance: String?
        if let text = credits["balance"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            balance = trimmed.range(of: #"^\d+(\.\d+)?$"#, options: .regularExpression) == nil ? nil : trimmed
        } else if let value = numberValue(credits["balance"]), value >= 0 {
            balance = displayCount(value)
        } else {
            balance = nil
        }
        guard unlimited || balance != nil else {
            return nil
        }
        return QuotaWindow(
            id: "codex-credit-balance",
            label: "Credit 余额",
            usedPercent: nil,
            remainingPercent: nil,
            resetAfterSeconds: nil,
            resetAt: nil,
            displayValue: unlimited ? "无限额" : balance,
            isUsable: nil
        )
    }

    private static let antigravityModelGroups: [AntigravityModelGroup] = [
        AntigravityModelGroup(id: "claude-gpt", label: "Claude/GPT", identifiers: ["claude-sonnet-4-6", "claude-opus-4-6-thinking", "gpt-oss-120b-medium"]),
        AntigravityModelGroup(id: "gemini-3-pro", label: "Gemini 3 Pro", identifiers: ["gemini-3-pro-high", "gemini-3-pro-low"]),
        AntigravityModelGroup(id: "gemini-3-1-pro-series", label: "Gemini 3.1 Pro Series", identifiers: ["gemini-3.1-pro-high", "gemini-3.1-pro-low"]),
        AntigravityModelGroup(id: "gemini-2-5-flash", label: "Gemini 2.5 Flash", identifiers: ["gemini-2.5-flash", "gemini-2.5-flash-thinking"]),
        AntigravityModelGroup(id: "gemini-2-5-flash-lite", label: "Gemini 2.5 Flash Lite", identifiers: ["gemini-2.5-flash-lite"]),
        AntigravityModelGroup(id: "gemini-2-5-cu", label: "Gemini 2.5 CU", identifiers: ["rev19-uic3-1p"]),
        AntigravityModelGroup(id: "gemini-3-flash", label: "Gemini 3 Flash", identifiers: ["gemini-3-flash"]),
        AntigravityModelGroup(id: "gemini-image", label: "gemini-3.1-flash-image", identifiers: ["gemini-3.1-flash-image"], labelFromModel: true)
    ]

    private static func parseAntigravityQuotaSummaryPayload(_ root: [String: Any], now: Date) -> UsageSnapshot? {
        let provider = firstString(root["_provider"])?.lowercased()
        let quota: [String: Any]
        if firstArray(root["groups"]) != nil {
            quota = root
        } else if provider == "antigravity",
                  let wrappedQuota = firstDictionary(root["quota"]),
                  firstArray(wrappedQuota["groups"]) != nil {
            quota = wrappedQuota
        } else {
            return nil
        }

        return antigravitySummary(
            groups: firstArray(quota["groups"]) ?? [],
            subscription: firstDictionary(root["subscription"]),
            now: now
        )
    }

    /// Daily hosts sometimes only return Claude/GPT. Merge before applying weekly blocks.
    struct AntigravityGroups {
        private(set) var groups: [[String: Any]] = []
        private var groupIndices: [String: Int] = [:]
        private var bucketIDs: [String: Set<String>] = [:]
        private(set) var hasGemini = false

        mutating func append(_ rawGroups: [Any]) {
            for (index, raw) in rawGroups.enumerated() {
                guard let group = raw as? [String: Any], let buckets = group["buckets"] as? [Any] else { continue }
                let label = firstString(group["displayName"], group["display_name"], group["name"])
                    ?? "Quota Group \(index + 1)"
                let id = stableIdentifier(label, fallback: "quota-group-\(index + 1)")
                var additions: [[String: Any]] = []
                for (offset, value) in buckets.enumerated() {
                    guard let bucket = value as? [String: Any],
                          fractionOrPercentFractionValue(firstValue(bucket["remainingFraction"], bucket["remaining_fraction"])) != nil
                    else { continue }
                    let bucketID = firstString(bucket["bucketId"], bucket["bucket_id"])
                        ?? "\(firstString(bucket["window"]) ?? "bucket")-\(offset + 1)"
                    guard bucketIDs[id, default: []].insert(bucketID).inserted else { continue }
                    if bucketID.lowercased().hasPrefix("gemini-") { hasGemini = true }
                    additions.append(bucket)
                }
                guard !additions.isEmpty else { continue }
                if let position = groupIndices[id] {
                    let current = groups[position]["buckets"] as? [[String: Any]] ?? []
                    groups[position]["buckets"] = current + additions
                } else {
                    groupIndices[id] = groups.count
                    groups.append(["displayName": label, "buckets": additions])
                }
            }
        }
    }

    static func antigravitySummary(
        groups: [Any], subscription: [String: Any]?, now: Date = Date()
    ) -> UsageSnapshot {
        var windows = buildAntigravityQuotaSummaryWindows(groups, now: now)
        if let paidTier = firstDictionary(subscription?["paidTier"], subscription?["paid_tier"]),
           firstArray(paidTier["availableCredits"], paidTier["available_credits"]) != nil {
            windows.append(buildAntigravityCreditsWindow(paidTier))
        }
        return UsageSnapshot(
            planType: antigravitySubscriptionPlanType(subscription),
            primary: nil,
            weekly: nil,
            additionalWindows: windows,
            rawStatus: windows.isEmpty ? "empty_groups" : "groups_available",
            fetchedAt: now
        )
    }

    private static func buildAntigravityQuotaSummaryWindows(_ groups: [Any], now: Date) -> [QuotaWindow] {
        var windows: [QuotaWindow] = []

        for (groupIndex, rawGroup) in groups.enumerated() {
            guard let group = rawGroup as? [String: Any] else {
                continue
            }
            let groupLabel = firstString(
                group["displayName"],
                group["display_name"],
                group["name"]
            ) ?? "Quota Group \(groupIndex + 1)"
            let buckets = firstArray(group["buckets"]) ?? []
            let orderedBuckets = buckets.enumerated()
                .compactMap { index, value -> (Int, [String: Any])? in
                    guard let bucket = value as? [String: Any] else {
                        return nil
                    }
                    return (index, bucket)
                }
                .sorted { lhs, rhs in
                    let orderDifference = antigravityBucketTiming(lhs.1).order - antigravityBucketTiming(rhs.1).order
                    if orderDifference != 0 {
                        return orderDifference < 0
                    }
                    let lhsLabel = firstString(lhs.1["displayName"], lhs.1["display_name"], lhs.1["bucketId"], lhs.1["bucket_id"]) ?? ""
                    let rhsLabel = firstString(rhs.1["displayName"], rhs.1["display_name"], rhs.1["bucketId"], rhs.1["bucket_id"]) ?? ""
                    return lhsLabel.localizedCaseInsensitiveCompare(rhsLabel) == .orderedAscending
                }
            // Upstream keeps a full 5h bucket at 1.0 while the group's weekly limit is exhausted,
            // but that 5h allowance cannot be used until the weekly window resets.
            let weeklyExhausted = orderedBuckets.contains { _, bucket in
                antigravityBucketTiming(bucket).order == 1 && (fractionOrPercentFractionValue(firstValue(
                    bucket["remainingFraction"],
                    bucket["remaining_fraction"]
                )) ?? 1) <= 0
            }

            for (bucketIndex, bucket) in orderedBuckets {
                guard let remainingFraction = fractionOrPercentFractionValue(firstValue(
                          bucket["remainingFraction"],
                          bucket["remaining_fraction"]
                      ))
                else {
                    continue
                }

                let rawBucketID = firstString(bucket["bucketId"], bucket["bucket_id"])
                    ?? "bucket-\(bucketIndex + 1)"
                let bucketLabel = firstString(
                    bucket["displayName"],
                    bucket["display_name"],
                    bucket["description"],
                    bucket["window"]
                ) ?? rawBucketID
                let window = firstString(bucket["window"])
                let rawResetTime = firstString(bucket["resetTime"], bucket["reset_time"])
                let resetAt = rawResetTime.flatMap { dateValue($0, now: now) }
                let normalizedFraction = clamp(remainingFraction, min: 0, max: 1)
                let remainingPercent = normalizedFraction * 100
                let groupID = stableIdentifier(groupLabel, fallback: "quota-group-\(groupIndex + 1)")
                let bucketID = stableIdentifier(rawBucketID, fallback: "bucket-\(bucketIndex + 1)")
                let period = antigravityBucketTiming(bucket).period
                let blockedByWeekly = weeklyExhausted && period == .fiveHours
                let detailParts = uniqueNonEmptyStrings([
                    window,
                    displayShortDate(resetAt) ?? rawResetTime,
                    blockedByWeekly ? "周限额已用尽" : nil
                ])

                windows.append(QuotaWindow(
                    id: "antigravity-\(groupID)-\(bucketID)",
                    label: "\(groupLabel) · \(bucketLabel)",
                    usedPercent: clamp(100 - remainingPercent, min: 0, max: 100),
                    remainingPercent: remainingPercent,
                    resetAfterSeconds: nil,
                    resetAt: resetAt,
                    period: period,
                    displayValue: displayPercent(remainingPercent),
                    detailText: detailParts.isEmpty ? nil : detailParts.joined(separator: " · "),
                    isUsable: remainingPercent > 0 && !blockedByWeekly
                ))
            }
        }

        return windows
    }

    private static func antigravityBucketTiming(_ bucket: [String: Any]) -> (order: Int, period: QuotaWindow.Period?) {
        switch firstString(bucket["window"])?.lowercased() {
        case "5h", "five-hour", "five_hour":
            return (0, .fiveHours)
        case "weekly", "week":
            return (1, .weekly)
        case "7d":
            return (2, .weekly)
        case "daily", "day", "24h":
            return (2, .daily)
        case "monthly", "month":
            return (2, .monthly)
        default:
            return (2, nil)
        }
    }

    private static func antigravitySubscriptionPlanType(_ subscription: [String: Any]?) -> String? {
        guard let subscription else {
            return nil
        }
        let plan = firstString(subscription["plan"])
        if let plan, plan.lowercased() != "unknown" {
            return plan
        }
        return firstString(
            subscription["tierName"],
            subscription["tier_name"],
            subscription["tierId"],
            subscription["tier_id"],
            plan
        )
    }

    private static func parseAntigravityModelsPayload(_ root: [String: Any], now: Date) -> UsageSnapshot? {
        guard let models = firstDictionary(root["models"], root["modelQuotas"], root["model_quotas"]) else {
            return nil
        }

        let windows = buildAntigravityModelWindows(models, now: now)
        return UsageSnapshot(
            planType: nil,
            primary: nil,
            weekly: nil,
            additionalWindows: windows,
            rawStatus: windows.isEmpty ? "empty_models" : "models_available",
            fetchedAt: now
        )
    }

    private static func buildAntigravityModelWindows(_ models: [String: Any], now: Date) -> [QuotaWindow] {
        let groupByID = Dictionary(uniqueKeysWithValues: antigravityModelGroups.map { ($0.id, $0) })
        var windows: [QuotaWindow] = []

        @discardableResult
        func appendGroup(_ id: String, resetTimeOverride: String? = nil) -> AntigravityParsedGroup? {
            guard let group = groupByID[id],
                  let parsed = parseAntigravityModelGroup(group, models: models, resetTimeOverride: resetTimeOverride, now: now)
            else {
                return nil
            }
            windows.append(parsed.window)
            return parsed
        }

        appendGroup("claude-gpt")
        let gemini31Pro = appendGroup("gemini-3-1-pro-series")
        let gemini3Pro = appendGroup("gemini-3-pro")
        let imageResetTime = gemini31Pro?.resetTime ?? gemini3Pro?.resetTime
        appendGroup("gemini-2-5-flash")
        appendGroup("gemini-2-5-flash-lite")
        appendGroup("gemini-2-5-cu")
        appendGroup("gemini-3-flash")
        appendGroup("gemini-image", resetTimeOverride: imageResetTime)

        return windows
    }

    private static func parseAntigravityModelGroup(
        _ group: AntigravityModelGroup,
        models: [String: Any],
        resetTimeOverride: String?,
        now: Date
    ) -> AntigravityParsedGroup? {
        let entries = group.identifiers.compactMap { identifier -> AntigravityModelQuota? in
            guard let match = antigravityModelEntry(in: models, identifier: identifier) else {
                return nil
            }
            let quota = firstDictionary(match.entry["quotaInfo"], match.entry["quota_info"]) ?? [:]
            let remaining = fractionOrPercentFractionValue(firstValue(quota["remainingFraction"], quota["remaining_fraction"]))
                ?? percentNumberValue(firstValue(
                    quota["remainingPercent"],
                    quota["remaining_percent"],
                    quota["remainingPercentage"],
                    quota["remaining_percentage"]
                )).map { $0 / 100 }
                ?? fractionOrPercentFractionValue(quota["remaining"])
            let resetTime = firstString(quota["resetTime"], quota["reset_time"])
            let displayName = firstString(match.entry["displayName"], match.entry["display_name"])
            let effectiveRemaining = remaining ?? (resetTime == nil ? nil : 0)
            guard let effectiveRemaining else {
                return nil
            }
            return AntigravityModelQuota(
                id: match.id,
                remainingFraction: clamp(effectiveRemaining, min: 0, max: 1),
                resetTime: resetTime,
                displayName: displayName
            )
        }

        guard !entries.isEmpty else {
            return nil
        }

        let remainingFraction = entries.map(\.remainingFraction).min() ?? 0
        let percent = clamp(remainingFraction * 100, min: 0, max: 100)
        let resetTime = resetTimeOverride ?? entries.compactMap(\.resetTime).first
        let resetAt = resetTime.flatMap { dateValue($0, now: now) }
        let modelDisplayName = entries.compactMap(\.displayName).first
        let label = group.labelFromModel ? (modelDisplayName ?? group.label) : group.label

        let window = QuotaWindow(
            id: group.id,
            label: label,
            usedPercent: clamp(100 - percent, min: 0, max: 100),
            remainingPercent: percent,
            resetAfterSeconds: nil,
            resetAt: resetAt,
            displayValue: "\(Int(percent.rounded()))%",
            detailText: displayAntigravityReset(resetAt),
            isUsable: percent > 0
        )
        return AntigravityParsedGroup(window: window, resetTime: resetTime)
    }

    private static func antigravityModelEntry(
        in models: [String: Any],
        identifier: String
    ) -> (id: String, entry: [String: Any])? {
        if let entry = firstDictionary(models[identifier]) {
            return (identifier, entry)
        }

        let lowerIdentifier = identifier.lowercased()
        for (id, value) in models {
            guard let entry = value as? [String: Any] else {
                continue
            }
            let displayName = firstString(entry["displayName"], entry["display_name"])?.lowercased()
            if displayName == lowerIdentifier {
                return (id, entry)
            }
        }
        return nil
    }

    private static func displayAntigravityReset(_ date: Date?) -> String? {
        displayShortDate(date)
    }

    private static func displayShortDate(_ date: Date?) -> String? {
        guard let date else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private static func parseAntigravityCreditsPayload(_ root: [String: Any], now: Date) -> UsageSnapshot? {
        guard let paidTier = firstDictionary(
            root["paidTier"],
            root["paid_tier"],
            findFirstDictionary(named: "paidTier", in: root),
            findFirstDictionary(named: "paid_tier", in: root)
        ) else {
            return nil
        }

        let planType = firstString(
            paidTier["id"],
            paidTier["name"],
            root["tier_id"],
            root["tierId"]
        )
        let window = buildAntigravityCreditsWindow(paidTier)
        let status = window.isUsable == true ? "credits_available" : "credits_unavailable"
        return UsageSnapshot(
            planType: planType,
            primary: nil,
            weekly: nil,
            additionalWindows: [window],
            rawStatus: status,
            fetchedAt: now
        )
    }

    private static func buildAntigravityCreditsWindow(_ paidTier: [String: Any]) -> QuotaWindow {
        let credits = firstArray(paidTier["availableCredits"], paidTier["available_credits"]) ?? []
        let credit = credits
            .compactMap { $0 as? [String: Any] }
            .first { item in
                firstString(item["creditType"], item["credit_type"])?.caseInsensitiveCompare("GOOGLE_ONE_AI") == .orderedSame
            }

        let creditAmount = numberValue(firstValue(credit?["creditAmount"], credit?["credit_amount"])) ?? (credit == nil ? 0 : nil)
        let minimumAmount = numberValue(firstValue(credit?["minimumCreditAmountForUsage"], credit?["minimum_credit_amount_for_usage"]))
        let percent = antigravityCreditsProgress(creditAmount: creditAmount, minimumAmount: minimumAmount)
        let isUsable = antigravityCreditsUsable(creditAmount: creditAmount, minimumAmount: minimumAmount)
        return QuotaWindow(
            id: "antigravity-google-one-ai",
            label: "Google One AI",
            usedPercent: percent.map { clamp(100 - $0, min: 0, max: 100) },
            remainingPercent: percent,
            resetAfterSeconds: nil,
            resetAt: nil,
            displayValue: displayCredits(creditAmount),
            amountText: minimumAmount.map { "min \(displayCredits($0))" },
            detailText: nil,
            isUsable: isUsable
        )
    }

    private static func antigravityCreditsProgress(creditAmount: Double?, minimumAmount: Double?) -> Double? {
        guard let creditAmount else {
            return nil
        }
        guard let minimumAmount, minimumAmount > 0 else {
            return creditAmount > 0 ? 100 : 0
        }
        return clamp((creditAmount / minimumAmount) * 100, min: 0, max: 100)
    }

    private static func antigravityCreditsUsable(creditAmount: Double?, minimumAmount: Double?) -> Bool? {
        guard let creditAmount else {
            return nil
        }
        guard let minimumAmount, minimumAmount > 0 else {
            return creditAmount > 0
        }
        return creditAmount >= minimumAmount
    }

    private static let claudeWindows: [(key: String, id: String, label: String)] = [
        ("five_hour", "five-hour", "5 小时限额"),
        ("seven_day", "seven-day", "7 天限额"),
        ("seven_day_oauth_apps", "seven-day-oauth-apps", "7 天 OAuth 应用"),
        ("seven_day_opus", "seven-day-opus", "7 天 Opus"),
        ("seven_day_sonnet", "seven-day-sonnet", "7 天 Sonnet"),
        ("seven_day_cowork", "seven-day-cowork", "7 天 Cowork"),
        ("iguana_necktie", "seven-day-fable", "7 天 Fable 5")
    ]

    private static let claudeDollarFields = ["limit_dollars", "used_dollars", "remaining_dollars", "utilization", "resets_at"]

    private static func parseClaudePayload(_ root: [String: Any], now: Date) -> UsageSnapshot? {
        let provider = firstString(root["_provider"])?.lowercased()
        let usage = provider == "claude" ? firstDictionary(root["usage"]) ?? [:] : root
        let fableLimit = claudeFableLimit(usage)

        var windows: [QuotaWindow] = []
        for definition in claudeWindows {
            guard let raw = firstDictionary(usage[definition.key]),
                  raw.keys.contains("utilization") || raw.keys.contains("resets_at") || raw.keys.contains("resetsAt")
            else {
                continue
            }
            if definition.key == "iguana_necktie" {
                // The same key also carries the dollar-denominated cloud session pool.
                if isClaudeDollarWindow(raw) {
                    windows.append(buildClaudeCloudSessionWindow(raw, now: now))
                    continue
                }
                if fableLimit != nil {
                    continue
                }
            }
            windows.append(buildClaudeWindow(
                id: "claude-\(definition.id)",
                label: definition.label,
                period: definition.key == "five_hour" ? .fiveHours : .weekly,
                used: numberValue(raw["utilization"]),
                rawReset: firstValue(raw["resets_at"], raw["resetsAt"]),
                now: now
            ))
        }
        if let fableLimit {
            windows.append(buildClaudeWindow(
                id: "claude-seven-day-fable",
                label: "7 天 Fable 5",
                period: .weekly,
                used: numberValue(fableLimit["percent"]),
                rawReset: firstValue(fableLimit["resets_at"], fableLimit["resetsAt"]),
                now: now
            ))
        }

        guard !windows.isEmpty || provider == "claude" else {
            return nil
        }

        windows.append(contentsOf: buildClaudeDollarWindows(usage, now: now))
        if let extraUsage = firstDictionary(usage["extra_usage"], usage["extraUsage"]) {
            windows.append(buildClaudeExtraUsageWindow(extraUsage))
        }

        let profile = firstDictionary(root["profile"])
        return UsageSnapshot(
            planType: claudePlanType(profile),
            primary: nil,
            weekly: nil,
            additionalWindows: windows,
            rawStatus: windows.isEmpty ? "empty_windows" : "usage_available",
            fetchedAt: now
        )
    }

    private static func buildClaudeWindow(
        id: String, label: String, period: QuotaWindow.Period? = nil, used rawUsed: Double?, rawReset: Any?, now: Date
    ) -> QuotaWindow {
        let used = rawUsed.map { clamp($0, min: 0, max: 100) }
        let resetAt = dateValue(rawReset, now: now)
        return QuotaWindow(
            id: id,
            label: label,
            usedPercent: used,
            remainingPercent: used.map { clamp(100 - $0, min: 0, max: 100) },
            resetAfterSeconds: nil,
            resetAt: resetAt,
            period: period,
            displayValue: used.map { displayPercent(clamp(100 - $0, min: 0, max: 100)) },
            detailText: displayShortDate(resetAt),
            isUsable: used.map { $0 < 100 }
        )
    }

    /// Claude reports the Fable weekly window in `limits[]`; it supersedes `iguana_necktie`.
    private static func claudeFableLimit(_ usage: [String: Any]) -> [String: Any]? {
        let candidates = (firstArray(usage["limits"]) ?? []).compactMap { $0 as? [String: Any] }.filter { limit in
            let scope = firstDictionary(limit["scope"]) ?? [:]
            let model = firstString(nested(scope, "model", "display_name"))?.lowercased()
            return firstString(limit["kind"])?.lowercased() == "weekly_scoped"
                && (model == "fable" || model == "fable 5")
                && numberValue(limit["percent"]) != nil
        }
        return candidates.first { boolValue($0["is_active"]) == true } ?? candidates.first
    }

    private static func isClaudeDollarWindow(_ raw: [String: Any]) -> Bool {
        ["limit_dollars", "used_dollars", "remaining_dollars"].contains { numberValue(raw[$0]) != nil }
    }

    private static func buildClaudeCloudSessionWindow(_ raw: [String: Any], now: Date) -> QuotaWindow {
        let window = buildClaudeWindow(
            id: "claude-cloud-session-credits",
            label: "云端会话额度",
            used: numberValue(raw["utilization"]),
            rawReset: raw["resets_at"],
            now: now
        )
        return QuotaWindow(
            id: window.id,
            label: window.label,
            usedPercent: window.usedPercent,
            remainingPercent: window.remainingPercent,
            resetAfterSeconds: nil,
            resetAt: window.resetAt,
            displayValue: window.displayValue,
            amountText: claudeDollarAmount(raw),
            detailText: window.detailText,
            isUsable: window.isUsable
        )
    }

    /// Independent dollar balances are any other usage objects carrying the full dollar field set.
    private static func buildClaudeDollarWindows(_ usage: [String: Any], now: Date) -> [QuotaWindow] {
        let skippedKeys: Set<String> = ["five_hour", "seven_day", "extra_usage", "iguana_necktie"]
        return usage.keys.sorted().compactMap { key -> QuotaWindow? in
            guard !skippedKeys.contains(key),
                  let raw = usage[key] as? [String: Any],
                  claudeDollarFields.allSatisfy({ raw.keys.contains($0) })
            else {
                return nil
            }
            let used = numberValue(raw["utilization"]).map { clamp($0, min: 0, max: 100) }
            let remainingDollars = numberValue(raw["remaining_dollars"])
            let resetAt = dateValue(raw["resets_at"], now: now)
            return QuotaWindow(
                id: "claude-balance-\(stableIdentifier(key, fallback: "balance"))",
                label: key,
                usedPercent: used,
                remainingPercent: used.map { clamp(100 - $0, min: 0, max: 100) },
                resetAfterSeconds: nil,
                resetAt: resetAt,
                displayValue: "剩余 \(displayDollars(remainingDollars))",
                amountText: claudeDollarAmount(raw),
                detailText: displayShortDate(resetAt) ?? "重置时间未提供",
                isUsable: remainingDollars.map { $0 > 0 }
            )
        }
    }

    private static func claudeDollarAmount(_ raw: [String: Any]) -> String? {
        let used = numberValue(raw["used_dollars"])
        let limit = numberValue(raw["limit_dollars"])
        guard used != nil || limit != nil else {
            return nil
        }
        return "已花费 \(displayDollars(used)) / 限额 \(displayDollars(limit))"
    }

    /// Extra usage is shown whether or not it is enabled; its amounts are minor currency units.
    private static func buildClaudeExtraUsageWindow(_ extraUsage: [String: Any]) -> QuotaWindow {
        let enabled = boolValue(firstValue(extraUsage["is_enabled"], extraUsage["isEnabled"]))
        let currency = firstString(extraUsage["currency"])
        let used = centsValue(firstValue(extraUsage["used_credits"], extraUsage["usedCredits"]))
        let limit = centsValue(firstValue(extraUsage["monthly_limit"], extraUsage["monthlyLimit"]))
        let notes = uniqueNonEmptyStrings([
            numberValue(extraUsage["utilization"]).map { "已使用 \(displayCount($0))%" },
            boolValue(extraUsage["user_disabled"]) == true ? "用户已禁用" : nil,
            boolValue(extraUsage["spend_limit_reached"]) == true ? "已达到消费限额" : nil,
            firstString(extraUsage["disabled_reason"]).map { "原因：\($0)" }
        ])
        return QuotaWindow(
            id: "claude-extra-usage",
            label: "额外用量",
            usedPercent: nil,
            remainingPercent: nil,
            resetAfterSeconds: nil,
            resetAt: nil,
            displayValue: enabled.map { $0 ? "已启用" : "已禁用" } ?? "未知",
            amountText: "已花费 \(displayCurrency(cents: used, code: currency)) / 限额 \(displayCurrency(cents: limit, code: currency))",
            detailText: notes.isEmpty ? nil : notes.joined(separator: " · "),
            isUsable: nil
        )
    }

    static func claudeMaxTier(_ raw: String?) -> String? {
        guard let tier = raw?.lowercased() else { return nil }
        if tier.hasSuffix("claude_max_20x") { return "Max 20x" }
        if tier.hasSuffix("claude_max_5x") { return "Max 5x" }
        return nil
    }

    private static func claudePlanType(_ profile: [String: Any]?) -> String? {
        guard let profile else {
            return nil
        }
        // Account flags include personal subscriptions even for a Team-scoped token.
        let organization = firstDictionary(profile["organization"]) ?? [:]
        let organizationType = firstString(organization["organization_type"])?.lowercased()
        let subscriptionStatus = firstString(organization["subscription_status"])?.lowercased()
        if organizationType == "claude_team", subscriptionStatus == "active" {
            return "团队版"
        }
        if let tier = claudeMaxTier(firstString(organization["rate_limit_tier"], organization["rateLimitTier"])) {
            return tier
        }
        let account = firstDictionary(profile["account"]) ?? [:]
        let hasMax = boolValue(account["has_claude_max"])
        if hasMax == true {
            return "Max"
        }
        let hasPro = boolValue(account["has_claude_pro"])
        if hasPro == true {
            return "专业版"
        }
        if hasMax == false, hasPro == false {
            return "免费版"
        }
        return nil
    }

    static func parseKimiPayload(
        _ root: [String: Any], planName: String? = nil, now: Date = Date()
    ) -> UsageSnapshot? {
        let monthlyTotal = firstDictionary(nested(root, "usages", "limit_month_total"))
        guard root["usage"] != nil || root["limits"] != nil || monthlyTotal != nil else {
            return nil
        }

        // Rolling limits come first, then the weekly summary, then the monthly total.
        var windows: [QuotaWindow] = []
        if let limits = firstArray(root["limits"]) {
            for (index, item) in limits.enumerated() {
                guard let item = item as? [String: Any] else {
                    continue
                }
                let raw = firstDictionary(item["detail"]) ?? item
                let limit = kimiLimitInfo(item: item, raw: raw, index: index)
                if let window = buildKimiWindow(
                    id: "kimi-limit-\(index)", raw: raw, fallbackLabel: limit.label, period: limit.period, now: now
                ) {
                    windows.append(window)
                }
            }
        }

        if let usage = firstDictionary(root["usage"]),
           let window = buildKimiWindow(id: "kimi-summary", raw: usage, fallbackLabel: "周限额", period: .weekly, now: now) {
            windows.append(window)
        }

        // Plans without a weekly limit report only a monthly used ratio.
        if let monthlyTotal, let ratio = numberValue(monthlyTotal["used_ratio"]), (0...1).contains(ratio) {
            var raw: [String: Any] = ["used": Int((ratio * 100).rounded()), "limit": 100]
            raw["reset_time"] = monthlyTotal["reset_time"]
            if let window = buildKimiWindow(id: "kimi-monthly", raw: raw, fallbackLabel: "月限额", period: .monthly, now: now) {
                windows.append(window)
            }
        }

        return UsageSnapshot(
            planType: planName,
            primary: nil,
            weekly: nil,
            additionalWindows: windows,
            rawStatus: windows.isEmpty ? "empty_data" : "usage_available",
            fetchedAt: now
        )
    }

    private static func buildKimiWindow(
        id: String, raw: [String: Any], fallbackLabel: String, period: QuotaWindow.Period?, now: Date
    ) -> QuotaWindow? {
        let limit = integerValue(raw["limit"])
        var used = integerValue(raw["used"])
        if used == nil, let remaining = integerValue(raw["remaining"]), let limit {
            used = Swift.max(0, limit - remaining)
        }
        guard used != nil || limit != nil else {
            return nil
        }

        let usedValue = Double(used ?? 0)
        let limitValue = Double(limit ?? 0)
        let usedPercent: Double?
        let remainingPercent: Double?
        if limitValue > 0 {
            usedPercent = clamp((usedValue / limitValue) * 100, min: 0, max: 100)
            remainingPercent = clamp(((limitValue - usedValue) / limitValue) * 100, min: 0, max: 100)
        } else if usedValue > 0 {
            usedPercent = 100
            remainingPercent = 0
        } else {
            usedPercent = nil
            remainingPercent = nil
        }

        let label = firstString(raw["name"], raw["title"], raw["scope"]) ?? fallbackLabel
        let reset = kimiResetDate(raw, now: now)
        return QuotaWindow(
            id: id,
            label: label,
            usedPercent: usedPercent,
            remainingPercent: remainingPercent,
            resetAfterSeconds: nil,
            resetAt: reset,
            period: period,
            displayValue: displayPercent(remainingPercent),
            amountText: limitValue > 0 ? "\(Int(usedValue)) / \(Int(limitValue))" : nil,
            detailText: reset.map { date in
                let remaining = date.timeIntervalSince(now)
                return remaining > 0 ? "\(displayDuration(seconds: remaining))后重置" : "已重置"
            },
            isUsable: remainingPercent.map { $0 > 0 }
        )
    }

    private static func kimiLimitInfo(
        item: [String: Any], raw: [String: Any], index: Int
    ) -> (label: String, period: QuotaWindow.Period?) {
        let label = firstString(item["name"], item["title"], item["scope"], raw["name"], raw["title"], raw["scope"])
        let window = firstDictionary(item["window"]) ?? [:]
        guard let duration = integerValue(firstValue(window["duration"], item["duration"], raw["duration"])), duration > 0 else {
            return (label ?? "限额 #\(index + 1)", nil)
        }
        // Kimi sends protobuf enum names such as TIME_UNIT_MINUTE. A missing unit means minutes.
        let unit = firstString(
            window["timeUnit"], window["time_unit"], item["timeUnit"], item["time_unit"], raw["timeUnit"], raw["time_unit"]
        )
        var normalized = unit?.uppercased() ?? ""
        if normalized.hasPrefix("TIME_UNIT_") {
            normalized.removeFirst("TIME_UNIT_".count)
        }
        switch normalized {
        case "SECOND", "SECONDS":
            return (label ?? "\(duration)秒限额", .seconds(Double(duration)))
        case "HOUR", "HOURS":
            return (label ?? "\(duration)小时限额", .seconds(Double(duration) * 3_600))
        case "DAY", "DAYS":
            return (label ?? "\(duration)天限额", .seconds(Double(duration) * 86_400))
        case "WEEK", "WEEKS":
            return (label ?? "\(duration)周限额", .seconds(Double(duration) * 604_800))
        default:
            let text = duration % 60 == 0 ? "\(duration / 60)小时" : "\(duration)分钟"
            return (label ?? "\(text)限额", .seconds(Double(duration) * 60))
        }
    }

    private static func kimiResetDate(_ raw: [String: Any], now: Date) -> Date? {
        for key in ["reset_at", "resetAt", "reset_time", "resetTime"] {
            if let resetAt = dateValue(raw[key], now: now) {
                return resetAt
            }
        }
        for key in ["reset_in", "resetIn", "ttl"] {
            if let seconds = numberValue(raw[key]), seconds > 0 {
                return now.addingTimeInterval(seconds)
            }
        }
        return nil
    }

    private static func parseXAIPayload(_ root: [String: Any], now: Date) -> UsageSnapshot? {
        let provider = firstString(root["_provider"])?.lowercased()
        let weeklyConfig = xaiConfig(from: root["weekly"])
        let monthlyConfig = xaiConfig(from: root["monthly"])
        let legacyConfig = firstDictionary(root["config"])
        let isWrappedPayload = provider == "xai" || provider == "x-ai" || provider == "grok"
        guard legacyConfig != nil || weeklyConfig != nil || monthlyConfig != nil else {
            return nil
        }

        var windows: [QuotaWindow] = []
        if let weeklyConfig {
            windows.append(contentsOf: buildXAIWeeklyWindows(weeklyConfig, now: now))
        }

        if let monthlyConfig {
            windows.append(contentsOf: buildXAIMonthlyWindows(
                monthlyConfig,
                now: now,
                detailedPayAsYouGo: true
            ))
        }

        if weeklyConfig == nil, monthlyConfig == nil, let legacyConfig {
            if hasXAIWeeklyData(legacyConfig) {
                windows.append(contentsOf: buildXAIWeeklyWindows(legacyConfig, now: now))
            }
            if hasXAIMonthlyData(legacyConfig) {
                windows.append(contentsOf: buildXAIMonthlyWindows(
                    legacyConfig,
                    now: now,
                    detailedPayAsYouGo: isWrappedPayload && firstValue(
                        legacyConfig["onDemandUsed"],
                        legacyConfig["on_demand_used"]
                    ) != nil
                ))
            }
        }

        guard !windows.isEmpty else {
            return nil
        }

        return UsageSnapshot(
            planType: nil,
            primary: nil,
            weekly: nil,
            additionalWindows: windows,
            rawStatus: "billing_available",
            fetchedAt: now
        )
    }

    private static func xaiConfig(from value: Any?) -> [String: Any]? {
        guard let container = firstDictionary(value) else {
            return nil
        }
        return firstDictionary(container["config"]) ?? container
    }

    private static func hasXAIWeeklyData(_ config: [String: Any]) -> Bool {
        if firstValue(config["creditUsagePercent"], config["credit_usage_percent"]) != nil {
            return true
        }
        if let productUsage = firstArray(config["productUsage"], config["product_usage"]),
           !productUsage.isEmpty {
            return true
        }
        let period = firstDictionary(config["currentPeriod"], config["current_period"])
        return firstString(period?["type"])?.lowercased().contains("weekly") == true
    }

    private static func hasXAIMonthlyData(_ config: [String: Any]) -> Bool {
        firstValue(
            config["monthlyLimit"],
            config["monthly_limit"],
            config["used"],
            config["onDemandCap"],
            config["on_demand_cap"],
            config["onDemandUsed"],
            config["on_demand_used"],
            config["billingPeriodStart"],
            config["billing_period_start"],
            config["billingPeriodEnd"],
            config["billing_period_end"]
        ) != nil
    }

    private static func buildXAIWeeklyWindows(_ config: [String: Any], now: Date) -> [QuotaWindow] {
        var windows: [QuotaWindow] = []
        let period = firstDictionary(config["currentPeriod"], config["current_period"]) ?? [:]
        let rawReset = firstString(
            period["end"],
            config["billingPeriodEnd"],
            config["billing_period_end"]
        )
        let resetAt = rawReset.flatMap { dateValue($0, now: now) }
        let start = dateValue(firstValue(period["start"], config["billingPeriodStart"], config["billing_period_start"]), now: now)
        let rawWeeklyUsed = xaiUsagePercent(
            in: config,
            keys: ["creditUsagePercent", "credit_usage_percent"],
            defaultsToZero: firstString(period["type"])?.lowercased().contains("weekly") == true
        )
        let weeklyUsed = rawWeeklyUsed.map { clamp($0, min: 0, max: 100) }
        let weeklyRemaining = weeklyUsed.map { clamp(100 - $0, min: 0, max: 100) }

        if hasXAIWeeklyData(config) {
            windows.append(QuotaWindow(
                id: "xai-weekly-credits",
                label: "周积分",
                usedPercent: weeklyUsed,
                remainingPercent: weeklyRemaining,
                resetAfterSeconds: nil,
                resetAt: resetAt,
                period: xaiPeriod(start: start, end: resetAt, fallback: .weekly),
                displayValue: displayPercent(weeklyRemaining),
                amountText: weeklyUsed.map { "已用 \(displayPercent($0))" },
                detailText: displayShortDate(resetAt) ?? rawReset,
                isUsable: weeklyRemaining.map { $0 > 0 }
            ))
        }

        // Product rows break down usage of the shared weekly credits; they are not separate allowances.
        let productUsage = firstArray(config["productUsage"], config["product_usage"]) ?? []
        for (index, rawItem) in productUsage.enumerated() {
            guard let item = rawItem as? [String: Any] else {
                continue
            }
            let product = firstString(item["product"]) ?? "Product \(index + 1)"
            let rawUsed = xaiUsagePercent(
                in: item,
                keys: ["usagePercent", "usage_percent"],
                defaultsToZero: firstString(item["product"]) != nil
            )
            let used = rawUsed.map { clamp($0, min: 0, max: 100) }
            windows.append(QuotaWindow(
                id: "xai-product-\(stableIdentifier(product, fallback: "\(index + 1)"))",
                label: "\(product) 使用",
                usedPercent: used,
                remainingPercent: nil,
                resetAfterSeconds: nil,
                resetAt: nil,
                displayValue: used.map { "已用 \(displayPercent($0))" } ?? "用量暂不可用",
                detailText: "共享配额明细",
                isUsable: nil
            ))
        }

        return windows
    }

    private static func buildXAIMonthlyWindows(
        _ config: [String: Any],
        now: Date,
        detailedPayAsYouGo: Bool
    ) -> [QuotaWindow] {
        let monthlyLimit = xaiCentsValue(firstValue(config["monthlyLimit"], config["monthly_limit"]))
        let used = xaiCentsValue(config["used"])
        let onDemandCap = xaiCentsValue(firstValue(config["onDemandCap"], config["on_demand_cap"]))
        let explicitOnDemandUsed = xaiCentsValue(firstValue(config["onDemandUsed"], config["on_demand_used"]))
        let derivedOnDemandUsed: Double? = {
            guard let used, let monthlyLimit else {
                return nil
            }
            return Swift.max(0, used - monthlyLimit)
        }()
        let onDemandUsed = explicitOnDemandUsed ?? (detailedPayAsYouGo ? derivedOnDemandUsed : nil)
        let billingPeriodEnd = firstString(firstValue(config["billingPeriodEnd"], config["billing_period_end"]))
        guard hasXAIMonthlyData(config) else {
            return []
        }
        let start = dateValue(firstValue(config["billingPeriodStart"], config["billing_period_start"]), now: now)
        let resetAt = billingPeriodEnd.flatMap { dateValue($0, now: now) }
        let period = xaiPeriod(start: start, end: resetAt, fallback: .monthly)

        var windows: [QuotaWindow] = []
        let payAsYouGoEnabled = (onDemandCap ?? 0) > 0
        let payAsYouGoUsedPercent: Double?
        let payAsYouGoRemainingPercent: Double?
        if let onDemandCap, onDemandCap > 0, let onDemandUsed {
            payAsYouGoUsedPercent = clamp((onDemandUsed / onDemandCap) * 100, min: 0, max: 100)
            payAsYouGoRemainingPercent = clamp(100 - (payAsYouGoUsedPercent ?? 0), min: 0, max: 100)
        } else {
            payAsYouGoUsedPercent = nil
            payAsYouGoRemainingPercent = nil
        }
        let payAsYouGoAmount: String?
        if payAsYouGoEnabled, detailedPayAsYouGo, let onDemandUsed {
            payAsYouGoAmount = "已用 \(displayCurrency(cents: onDemandUsed)) / 封顶 \(displayCurrency(cents: onDemandCap))"
        } else if payAsYouGoEnabled {
            payAsYouGoAmount = "封顶 \(displayCurrency(cents: onDemandCap))"
        } else {
            payAsYouGoAmount = nil
        }
        windows.append(QuotaWindow(
            id: "xai-pay-as-you-go",
            label: "按量付费",
            usedPercent: payAsYouGoUsedPercent,
            remainingPercent: payAsYouGoRemainingPercent,
            resetAfterSeconds: nil,
            resetAt: payAsYouGoRemainingPercent == nil ? nil : resetAt,
            period: period,
            displayValue: payAsYouGoRemainingPercent.map { displayPercent($0) }
                ?? (payAsYouGoEnabled ? "已启用" : "未启用"),
            amountText: payAsYouGoAmount,
            detailText: nil,
            isUsable: nil
        ))

        let includedUsed: Double? = {
            guard let used else {
                return nil
            }
            if let monthlyLimit, monthlyLimit > 0 {
                return Swift.min(used, monthlyLimit)
            }
            return used
        }()
        let usedPercent: Double?
        let remainingPercent: Double?
        if let monthlyLimit, monthlyLimit > 0, let includedUsed {
            usedPercent = clamp((includedUsed / monthlyLimit) * 100, min: 0, max: 100)
            remainingPercent = clamp(100 - (usedPercent ?? 0), min: 0, max: 100)
        } else if monthlyLimit == 0, includedUsed == 0 {
            usedPercent = 0
            remainingPercent = nil
        } else {
            usedPercent = nil
            remainingPercent = nil
        }
        windows.append(QuotaWindow(
            id: "xai-monthly-credits",
            label: "月度积分",
            usedPercent: usedPercent,
            remainingPercent: remainingPercent,
            resetAfterSeconds: nil,
            resetAt: resetAt,
            period: period,
            displayValue: remainingPercent.map { displayPercent($0) }
                ?? usedPercent.map { "已用 \(displayPercent($0))" },
            amountText: xaiAmount(usedCents: includedUsed, limitCents: monthlyLimit),
            detailText: displayShortDate(resetAt) ?? billingPeriodEnd,
            isUsable: remainingPercent.map { $0 > 0 }
        ))

        return windows
    }

    private static func xaiPeriod(
        start: Date?, end: Date?, fallback: QuotaWindow.Period
    ) -> QuotaWindow.Period {
        guard let start, let end, start < end else { return fallback }
        return .seconds(end.timeIntervalSince(start))
    }

    private static func xaiUsagePercent(
        in object: [String: Any],
        keys: [String],
        defaultsToZero: Bool
    ) -> Double? {
        for key in keys where object[key] != nil {
            return percentNumberValue(object[key])
        }
        // ProtoJSON omits zero-valued scalars inside a known usage record.
        return defaultsToZero ? 0 : nil
    }

    private static func xaiCentsValue(_ value: Any?) -> Double? {
        // A present, empty Cent message represents zero, not missing data.
        if let dictionary = value as? [String: Any], dictionary.isEmpty {
            return 0
        }
        return centsValue(value)
    }

    private static func centsValue(_ value: Any?) -> Double? {
        if let dictionary = value as? [String: Any] {
            return centsValue(dictionary["val"])
        }
        if let currency = currencyCentsValue(value) {
            return currency
        }
        return numberValue(value)
    }

    private static func xaiAmount(usedCents: Double?, limitCents: Double?) -> String? {
        guard usedCents != nil || limitCents != nil else {
            return nil
        }
        let used = displayCurrency(cents: usedCents)
        guard limitCents != nil else {
            return used
        }
        return "\(used) / \(displayCurrency(cents: limitCents))"
    }

    private static func pickPrimaryAndWeekly(
        _ first: [String: Any]?,
        _ second: [String: Any]?,
        exhaustedHint: Bool,
        now: Date
    ) -> (primary: QuotaWindow?, weekly: QuotaWindow?) {
        let classified = classifyCodexWindows(first, second)
        let secondaryIsMonthly = isCodexMonthlyWindow(classified.secondary)

        return (
            primary: buildWindow(
                id: "code-5h",
                label: "5h",
                defaultPeriod: .fiveHours,
                raw: classified.fiveHour,
                exhaustedHint: exhaustedHint,
                now: now
            ),
            weekly: buildWindow(
                id: secondaryIsMonthly ? "code-monthly" : "code-7d",
                label: secondaryIsMonthly ? "月度限额" : "7d",
                defaultPeriod: .weekly,
                raw: classified.secondary,
                exhaustedHint: exhaustedHint,
                now: now
            )
        )
    }

    private static func classifyCodexWindows(
        _ first: [String: Any]?,
        _ second: [String: Any]?
    ) -> (fiveHour: [String: Any]?, secondary: [String: Any]?) {
        let candidates = [(0, first), (1, second)].compactMap { index, value in
            value.map { (index, $0) }
        }
        var fiveHour: [String: Any]?
        var secondary: [String: Any]?
        var fiveHourIndex: Int?
        var secondaryIndex: Int?

        for (index, candidate) in candidates {
            let duration = codexWindowDuration(candidate)
            if duration == 18_000, fiveHour == nil {
                fiveHour = candidate
                fiveHourIndex = index
            } else if (duration == 604_800 || isCodexMonthlyWindow(candidate)), secondary == nil {
                secondary = candidate
                secondaryIndex = index
            }
        }

        if fiveHour == nil, let first, secondaryIndex != 0 {
            fiveHour = first
            fiveHourIndex = 0
        }
        if secondary == nil, let second, fiveHourIndex != 1 {
            secondary = second
            secondaryIndex = 1
        }

        return (fiveHour, secondary)
    }

    private static func codexWindowDuration(_ window: [String: Any]?) -> Double? {
        guard let window else {
            return nil
        }
        return numberValue(firstValue(window["limit_window_seconds"], window["limitWindowSeconds"]))
    }

    private static func isCodexMonthlyWindow(_ window: [String: Any]?) -> Bool {
        guard let duration = codexWindowDuration(window) else {
            return false
        }
        let day = 24.0 * 60 * 60
        return duration >= 28 * day && duration <= 31 * day
    }

    private static func parseCodeReviewWindows(_ rateLimit: [String: Any]?, now: Date) -> [QuotaWindow] {
        guard let rateLimit else {
            return []
        }
        let limitReached = boolValue(firstValue(rateLimit["limit_reached"], rateLimit["limitReached"]))
        let allowed = boolValue(rateLimit["allowed"])
        let exhaustedHint = limitReached == true || allowed == false
        let classified = classifyCodexWindows(
            firstDictionary(rateLimit["primary_window"], rateLimit["primaryWindow"]),
            firstDictionary(rateLimit["secondary_window"], rateLimit["secondaryWindow"])
        )
        var result: [QuotaWindow] = []

        if let primary = buildWindow(
            id: "code-review-5h",
            label: "代码审查 5h",
            defaultPeriod: .fiveHours,
            raw: classified.fiveHour,
            exhaustedHint: exhaustedHint,
            now: now
        ) {
            result.append(primary)
        }
        let secondaryIsMonthly = isCodexMonthlyWindow(classified.secondary)
        if let secondary = buildWindow(
            id: secondaryIsMonthly ? "code-review-monthly" : "code-review-7d",
            label: secondaryIsMonthly ? "代码审查月度限额" : "代码审查周限额",
            defaultPeriod: .weekly,
            raw: classified.secondary,
            exhaustedHint: exhaustedHint,
            now: now
        ) {
            result.append(secondary)
        }
        return result
    }

    private static func buildCodexResetCreditsWindows(_ root: [String: Any], now: Date) -> [QuotaWindow] {
        guard let resetCredits = firstDictionary(
            root["rate_limit_reset_credits"],
            root["rateLimitResetCredits"],
            findFirstDictionary(named: "rate_limit_reset_credits", in: root),
            findFirstDictionary(named: "rateLimitResetCredits", in: root)
        ) else {
            return []
        }

        var windows: [QuotaWindow] = []
        if let availableCount = numberValue(firstValue(
            resetCredits["available_count"],
            resetCredits["availableCount"]
        )) {
            windows.append(QuotaWindow(
                id: "code-reset-credits",
                label: "主动重置次数",
                usedPercent: nil,
                remainingPercent: nil,
                resetAfterSeconds: nil,
                resetAt: nil,
                displayValue: displayCount(availableCount),
                amountText: nil,
                detailText: nil,
                isUsable: nil
            ))
        }

        let credits = firstArray(resetCredits["credits"]) ?? []
        var availableIndex = 0
        for (sourceIndex, rawCredit) in credits.enumerated() {
            guard let credit = rawCredit as? [String: Any],
                  firstString(credit["status"])?.lowercased() == "available",
                  firstString(credit["reset_type"], credit["resetType"])?.lowercased() == "codex_rate_limits",
                  let rawExpiresAt = firstString(credit["expires_at"], credit["expiresAt"])
            else {
                continue
            }

            availableIndex += 1
            let resetAt = dateValue(rawExpiresAt, now: now)
            let rawID = firstString(credit["id"]) ?? "\(sourceIndex + 1)"
            windows.append(QuotaWindow(
                id: "code-reset-credit-\(stableIdentifier(rawID, fallback: "\(sourceIndex + 1)"))",
                label: "主动重置券 #\(availableIndex)",
                usedPercent: nil,
                remainingPercent: nil,
                resetAfterSeconds: nil,
                resetAt: resetAt,
                displayValue: "可用",
                amountText: nil,
                detailText: "到期 \(displayShortDate(resetAt) ?? rawExpiresAt)",
                isUsable: nil
            ))
        }

        return windows
    }

    private static func parseAdditionalWindows(_ root: [String: Any], now: Date) -> [QuotaWindow] {
        guard let items = firstValue(root["additional_rate_limits"], root["additionalRateLimits"]) as? [Any] else {
            return []
        }

        var result: [QuotaWindow] = []
        for (index, item) in items.enumerated() {
            guard let itemDict = item as? [String: Any],
                  let rateLimit = firstDictionary(itemDict["rate_limit"], itemDict["rateLimit"])
            else {
                continue
            }
            let name = firstString(itemDict["limit_name"], itemDict["limitName"], itemDict["metered_feature"], itemDict["meteredFeature"]) ?? "extra-\(index + 1)"
            let exhaustedHint = boolValue(firstValue(rateLimit["limit_reached"], rateLimit["limitReached"])) == true ||
                boolValue(firstValue(rateLimit["allowed"])) == false
            if let primary = buildWindow(
                id: "\(name)-5h",
                label: "\(name) 5h",
                defaultPeriod: .fiveHours,
                raw: firstDictionary(rateLimit["primary_window"], rateLimit["primaryWindow"]),
                exhaustedHint: exhaustedHint,
                now: now
            ) {
                result.append(primary)
            }
            let secondaryRaw = firstDictionary(rateLimit["secondary_window"], rateLimit["secondaryWindow"])
            let secondaryIsMonthly = isCodexMonthlyWindow(secondaryRaw)
            if let weekly = buildWindow(
                id: "\(name)-\(secondaryIsMonthly ? "monthly" : "7d")",
                label: secondaryIsMonthly ? "\(name) 月度限额" : "\(name) 7d",
                defaultPeriod: .weekly,
                raw: secondaryRaw,
                exhaustedHint: exhaustedHint,
                now: now
            ) {
                result.append(weekly)
            }
        }
        return result
    }

    private static func buildWindow(
        id: String,
        label: String,
        defaultPeriod: QuotaWindow.Period,
        raw: [String: Any]?,
        exhaustedHint: Bool,
        now: Date
    ) -> QuotaWindow? {
        guard let raw else {
            return nil
        }

        var used = percentNumberValue(firstValue(raw["used_percent"], raw["usedPercent"]))
        var remaining = percentNumberValue(firstValue(
            raw["remaining_percent"],
            raw["remainingPercent"],
            raw["remaining_percentage"],
            raw["remainingPercentage"]
        ))
        let resetAfter = numberValue(firstValue(raw["reset_after_seconds"], raw["resetAfterSeconds"]))
        let resetAt = dateValue(firstValue(raw["reset_at"], raw["resetAt"]), now: now)
        if used == nil, remaining == nil, exhaustedHint, resetAfter != nil || resetAt != nil {
            used = 100
        }
        if used == nil, let remaining {
            used = 100 - remaining
        }
        if remaining == nil, let used {
            remaining = 100 - used
        }
        let normalizedUsed = used.map { clamp($0, min: 0, max: 100) }
        let normalizedRemaining = remaining.map { clamp($0, min: 0, max: 100) }
        return QuotaWindow(
            id: id,
            label: label,
            usedPercent: normalizedUsed,
            remainingPercent: normalizedRemaining,
            resetAfterSeconds: resetAfter,
            resetAt: resetAt,
            period: codexWindowDuration(raw).map(QuotaWindow.Period.seconds) ?? defaultPeriod
        )
    }

    private static func parseGeneric(_ json: Any, now: Date) -> UsageSnapshot? {
        let pairs = flatten(json)
        let used = firstPercentInPairs(pairs, matching: [
            "used_percent", "usedpercent", "usage_percent", "usagepercent"
        ])
        let remaining = firstPercentInPairs(pairs, matching: [
            "remaining_percent", "remainingpercent", "remaining_percentage", "remainingpercentage"
        ])
        let resetSeconds = firstNumberInPairs(pairs, matching: [
            "reset_after_seconds", "resetafterseconds", "retry_after", "retryafter"
        ])
        let duration = firstNumberInPairs(pairs, matching: ["limit_window_seconds", "limitwindowseconds"])
        let resetAt = firstValueInPairs(pairs, matching: ["reset_at", "resetat", "reset_time", "resettime"])
            .flatMap { dateValue($0, now: now) }
        let status = firstStringInPairs(pairs, matching: ["status", "code", "message", "error"])
        let lowerStatus = status?.lowercased() ?? ""
        let limitSignal = ["rate limit", "quota", "usage limit", "insufficient_quota", "limit_reached"].contains { lowerStatus.contains($0) }

        var primaryUsed = used
        var primaryRemaining = remaining
        if primaryUsed == nil, primaryRemaining == nil, limitSignal, resetSeconds != nil || resetAt != nil {
            primaryUsed = 100
        }
        if primaryUsed == nil, let primaryRemaining {
            primaryUsed = 100 - primaryRemaining
        }
        if primaryRemaining == nil, let primaryUsed {
            primaryRemaining = 100 - primaryUsed
        }

        guard primaryUsed != nil || primaryRemaining != nil || resetSeconds != nil || resetAt != nil else {
            return nil
        }

        let normalizedUsed = primaryUsed.map { clamp($0, min: 0, max: 100) }
        let normalizedRemaining = primaryRemaining.map { clamp($0, min: 0, max: 100) }
        let window = QuotaWindow(
            id: "generic",
            label: "quota",
            usedPercent: normalizedUsed,
            remainingPercent: normalizedRemaining,
            resetAfterSeconds: resetSeconds,
            resetAt: resetAt,
            period: duration.map(QuotaWindow.Period.seconds)
        )
        return UsageSnapshot(
            planType: firstStringInPairs(pairs, matching: ["plan_type", "plantype", "plan"]),
            primary: window,
            weekly: nil,
            rawStatus: status,
            fetchedAt: now
        )
    }

    private static func flatten(_ value: Any, path: String = "") -> [(String, Any)] {
        if let dictionary = value as? [String: Any] {
            return dictionary.flatMap { key, nested in
                flatten(nested, path: path.isEmpty ? key : "\(path).\(key)")
            }
        }
        if let array = value as? [Any] {
            return array.enumerated().flatMap { index, nested in
                flatten(nested, path: "\(path)[\(index)]")
            }
        }
        return [(path.lowercased(), value)]
    }

    private static func firstNumberInPairs(_ pairs: [(String, Any)], matching keys: [String]) -> Double? {
        for key in keys {
            if let match = pairs.first(where: { path, _ in pathComponent(path, matches: key) }),
               let number = numberValue(match.1) {
                return number
            }
        }
        return nil
    }

    private static func firstPercentInPairs(_ pairs: [(String, Any)], matching keys: [String]) -> Double? {
        for key in keys {
            if let match = pairs.first(where: { path, _ in pathComponent(path, matches: key) }),
               let number = percentNumberValue(match.1) {
                return number
            }
        }
        return nil
    }

    private static func firstStringInPairs(_ pairs: [(String, Any)], matching keys: [String]) -> String? {
        for key in keys {
            if let match = pairs.first(where: { path, _ in pathComponent(path, matches: key) }),
               let string = firstString(match.1) {
                return string
            }
        }
        return nil
    }

    private static func firstValueInPairs(_ pairs: [(String, Any)], matching keys: [String]) -> Any? {
        for key in keys {
            if let match = pairs.first(where: { path, _ in pathComponent(path, matches: key) }) {
                return match.1
            }
        }
        return nil
    }

    private static func pathComponent(_ path: String, matches key: String) -> Bool {
        let normalizedKey = key.lowercased()
        let components = path
            .replacingOccurrences(of: "[", with: ".")
            .replacingOccurrences(of: "]", with: "")
            .split(separator: ".")
            .map { String($0).lowercased() }
        return components.contains { component in
            component == normalizedKey || component.replacingOccurrences(of: "_", with: "") == normalizedKey
        }
    }

    private static func stableIdentifier(_ value: String, fallback: String) -> String {
        let mapped = value.lowercased().map { character -> Character in
            character.isLetter || character.isNumber ? character : "-"
        }
        let identifier = String(mapped)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return identifier.isEmpty ? fallback : identifier
    }

    private static func uniqueNonEmptyStrings(_ values: [String?]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else {
                continue
            }
            result.append(trimmed)
        }
        return result
    }

    private static func displayCount(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(value - rounded) < 0.000_001 {
            return String(Int(rounded))
        }
        return String(format: "%.2f", value)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
    }
}

private func displayCurrency(cents: Double?, code: String? = nil) -> String {
    guard let cents, cents.isFinite else {
        return "--"
    }
    let currency = code?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
    guard !currency.isEmpty, currency != "USD" else {
        return String(format: "$%.2f", cents / 100)
    }
    return String(format: "%.2f ", cents / 100) + currency
}

private func displayDollars(_ value: Double?) -> String {
    displayCurrency(cents: value.map { $0 * 100 })
}

private struct AntigravityModelGroup {
    let id: String
    let label: String
    let identifiers: [String]
    let labelFromModel: Bool

    init(id: String, label: String, identifiers: [String], labelFromModel: Bool = false) {
        self.id = id
        self.label = label
        self.identifiers = identifiers
        self.labelFromModel = labelFromModel
    }
}

private struct AntigravityModelQuota {
    let id: String
    let remainingFraction: Double
    let resetTime: String?
    let displayName: String?
}

private struct AntigravityParsedGroup {
    let window: QuotaWindow
    let resetTime: String?
}

func firstValue(_ values: Any?...) -> Any? {
    for value in values {
        if let value, !(value is NSNull) {
            return value
        }
    }
    return nil
}

func nested(_ dictionary: [String: Any], _ first: String, _ second: String) -> Any? {
    guard let nested = dictionary[first] as? [String: Any] else {
        return nil
    }
    return nested[second]
}

func firstString(_ values: Any?...) -> String? {
    for value in values {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        } else if let number = value as? NSNumber {
            if isBooleanNumber(number) {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
    }
    return nil
}

func firstDictionary(_ values: Any?...) -> [String: Any]? {
    for value in values {
        if let dictionary = value as? [String: Any] {
            return dictionary
        }
    }
    return nil
}

func firstArray(_ values: Any?...) -> [Any]? {
    for value in values {
        if let array = value as? [Any] {
            return array
        }
    }
    return nil
}

func findFirstDictionary(named target: String, in value: Any) -> [String: Any]? {
    if let dictionary = value as? [String: Any] {
        for (key, nestedValue) in dictionary {
            if key == target, let result = nestedValue as? [String: Any] {
                return result
            }
            if let result = findFirstDictionary(named: target, in: nestedValue) {
                return result
            }
        }
    } else if let array = value as? [Any] {
        for nestedValue in array {
            if let result = findFirstDictionary(named: target, in: nestedValue) {
                return result
            }
        }
    }
    return nil
}

func numberValue(_ value: Any?) -> Double? {
    if let number = value as? NSNumber, isBooleanNumber(number) {
        return nil
    }
    switch value {
    case let value as Double:
        return value.isFinite ? value : nil
    case let value as Float:
        let double = Double(value)
        return double.isFinite ? double : nil
    case let value as Int:
        return Double(value)
    case let value as Int64:
        return Double(value)
    case let value as NSNumber:
        guard !isBooleanNumber(value) else {
            return nil
        }
        let double = value.doubleValue
        return double.isFinite ? double : nil
    case let value as String:
        guard let numeric = normalizedNumericString(value) else {
            return nil
        }
        return Double(numeric)
    default:
        return nil
    }
}

private func normalizedNumericString(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return nil
    }
    guard !trimmed.hasSuffix("%") else {
        return nil
    }
    let normalized = trimmed.replacingOccurrences(of: ",", with: "")
    guard isPlainDecimalString(normalized) else {
        return nil
    }
    return normalized
}

private func isPlainDecimalString(_ value: String) -> Bool {
    guard !value.isEmpty else {
        return false
    }

    var index = value.startIndex
    if value[index] == "+" || value[index] == "-" {
        index = value.index(after: index)
        guard index < value.endIndex else {
            return false
        }
    }

    var hasDigit = false
    var hasDecimalSeparator = false
    while index < value.endIndex {
        let character = value[index]
        if character == "." {
            guard !hasDecimalSeparator else {
                return false
            }
            hasDecimalSeparator = true
        } else if character.isNumber {
            hasDigit = true
        } else {
            return false
        }
        index = value.index(after: index)
    }
    return hasDigit
}

private func currencyCentsValue(_ value: Any?) -> Double? {
    guard let string = value as? String else {
        return nil
    }
    var trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    let currencySymbols = CharacterSet(charactersIn: "$¥￥€£")
    guard let first = trimmed.unicodeScalars.first, currencySymbols.contains(first) else {
        return nil
    }
    while let first = trimmed.unicodeScalars.first, currencySymbols.contains(first) {
        trimmed.removeFirst()
        trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let number = normalizedNumericString(trimmed).flatMap(Double.init), number.isFinite else {
        return nil
    }
    return number * 100
}

func percentNumberValue(_ value: Any?) -> Double? {
    if let string = value as? String {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("%") {
            let raw = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if let number = Double(raw), number.isFinite {
                return number
            }
        }
    }
    return numberValue(value)
}

func integerValue(_ value: Any?) -> Int? {
    guard let number = numberValue(value) else {
        return nil
    }
    return Int(exactly: number.rounded(.down))
}

func fractionValue(_ value: Any?) -> Double? {
    if let number = numberValue(value) {
        return number
    }
    guard let string = firstString(value) else {
        return nil
    }
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasSuffix("%") {
        let raw = String(trimmed.dropLast())
        if let percent = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return percent / 100
        }
    }
    return nil
}

func fractionOrPercentFractionValue(_ value: Any?) -> Double? {
    guard let fraction = fractionValue(value), fraction.isFinite else {
        return nil
    }
    if fraction > 1, fraction <= 100 {
        return fraction / 100
    }
    return fraction
}

func boolValue(_ value: Any?) -> Bool? {
    switch value {
    case let value as NSNumber:
        if isBooleanNumber(value) {
            return value.boolValue
        }
        if value.doubleValue == 1 {
            return true
        }
        if value.doubleValue == 0 {
            return false
        }
        return nil
    case let value as Bool:
        return value
    case let value as String:
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    default:
        return nil
    }
}

private func isBooleanNumber(_ value: NSNumber) -> Bool {
    CFGetTypeID(value) == CFBooleanGetTypeID()
}

func dateValue(_ value: Any?, now: Date) -> Date? {
    if let seconds = numberValue(value) {
        if seconds > 4_000_000_000 {
            return Date(timeIntervalSince1970: seconds / 1_000)
        }
        return Date(timeIntervalSince1970: seconds)
    }
    if let string = firstString(value) {
        if let seconds = Double(string) {
            return dateValue(seconds, now: now)
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.replacingOccurrences(
            of: #"\.(\d{6})\d+(Z|[+-]\d{2}:?\d{2})$"#,
            with: ".$1$2",
            options: .regularExpression
        )
        if let date = ISO8601DateParsers.fractional.date(from: normalized) ?? ISO8601DateParsers.standard.date(from: normalized) {
            return date
        }
    }
    return nil
}

func clamp(_ value: Double, min: Double, max: Double) -> Double {
    Swift.max(min, Swift.min(max, value))
}

private enum ISO8601DateParsers {
    static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let standard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
