import XCTest
@testable import CPAStatusCore

final class UpstreamCompatibilityTests: XCTestCase {
    func testCurrentManagementConfigContracts() throws {
        try validateConfiguredModels { value, message in
            XCTAssertTrue(value, message)
        }
    }

    func testCurrentCooldownSnapshotsPreserveScopeAndUnknownState() throws {
        let model: [String: Any] = ["scope": "model", "model_key": "gpt-5", "reason": "quota",
                                    "retry_at": "2099-01-01T00:00:00.123456789Z", "remaining_seconds": 20]
        let partial = AccountDetail(dict: ["cooldowns": [model], "quota": ["signals": ["used": "100"]]])
        XCTAssertEqual(partial.activeModelCooldowns.map(\.model), ["gpt-5"])
        XCTAssertEqual(partial.modelRuntimeStates["gpt-5"]?.statusMessage, "模型额度冷却")
        XCTAssertNotNil(partial.nextRecoveryDate)
        XCTAssertFalse(partial.quotaExceeded)
        let auth = AuthFile(id: "test", name: "test.json", provider: "codex", status: "active")
        XCTAssertTrue(AccountQuota(auth: auth, usage: nil, errorMessage: nil, detail: partial).isHealthy)

        var credential = model
        credential["scope"] = "credential"
        credential["reason"] = "credential_quota"
        let blocked = AccountDetail(dict: ["cooldowns": [credential]])
        XCTAssertTrue(blocked.activeModelCooldowns.isEmpty)
        XCTAssertTrue(AccountQuota(auth: auth, usage: nil, errorMessage: nil, detail: blocked).isUnavailable)
        XCTAssertNil(AccountDetail(dict: [:]).cooldowns)
        XCTAssertNil(AccountDetail(dict: ["cooldowns": NSNull()]).cooldowns)
        XCTAssertEqual(AccountDetail(dict: ["cooldowns": []]).cooldowns, [])

        var expired = model
        expired["retry_at"] = "2000-01-01T00:00:00Z"
        let cleared = AccountDetail(dict: ["cooldowns": [expired], "model_states": ["stale": ["unavailable": true]]])
        XCTAssertTrue(cleared.activeModelCooldowns.isEmpty)
        XCTAssertNil(cleared.nextRecoveryDate)
        XCTAssertTrue(cleared.modelRuntimeStates.isEmpty)
        var invalid = model
        invalid["retry_at"] = "invalid"
        XCTAssertTrue(AccountDetail(dict: ["cooldowns": [invalid]]).activeCooldowns.isEmpty)
    }

    func testRuntimeErrorsAreNotHealthyAndPassiveQuotaIsNotCooldown() throws {
        let data = Data(#"{"files":[{"id":"account","name":"account.json","provider":"codex","auth_index":"index","status":"error","disabled":false,"unavailable":false,"quota":{"observed_at":"2026-09-09T00:00:00Z","signals":{"X-Codex-Primary-Used-Percent":"100"}}}]}"#.utf8)
        let auth = try XCTUnwrap(JSONDecoder().decode(AuthFilesResponse.self, from: data).files.first)
        XCTAssertFalse(AccountQuota(auth: auth, usage: nil, errorMessage: nil).isHealthy)
        let detail = AccountDetail(dict: ["quota": ["signals": ["X-Codex-Primary-Used-Percent": "100"]]])
        XCTAssertFalse(detail.quotaExceeded)
        XCTAssertTrue(detail.modelStates.isEmpty)
        XCTAssertNil(detail.nextRecoveryDate)
    }
}

private func validateConfiguredModels(_ check: (Bool, String) throws -> Void) throws {
    // Fixture shapes follow CLIProxyAPI v7.3.10 config handlers and model registration.
    for kind in APIKeyChannelKind.allCases {
        let root: [String: Any] = [kind.rawValue: [[
            "api-key": "",
            "base-url": "http://localhost:8080/v1",
            "prefix": "team",
            "excluded-models": ["blocked-*"],
            "models": [
                ["name": "upstream-a", "alias": "blocked-a"],
                ["name": "upstream-b", "alias": "chat", "display-name": "Custom Chat",
                 "max-context-length": 1_048_576, "thinking": ["levels": ["low", "high"]]],
                ["name": "upstream-c", "alias": "chat", "display-name": "Second Route"]
            ]
        ]]]
        let entries = ConfigChannelSynthesizer.apiKeyEntries(kind: kind, root: root)
        let accounts = ConfigChannelSynthesizer.apiKeyAccounts(
            kind: kind, entries: entries, staticModels: [CPAModelDefinition(id: "default-only")]
        )
        try check(accounts.count == 1, "Base-URL-only credentials must remain visible")
        let account = accounts[0]
        try check(account.models.map(\.id) == ["chat", "team/chat"], "Exclusions apply to aliases before prefix expansion")
        try check(account.routes.map(\.name) == ["upstream-b", "upstream-c"], "Distinct upstreams sharing an alias must remain visible")
        for model in account.models {
            try check(model.displayName == "Custom Chat", "First configured display name must survive deduplication and prefixes")
            try check(model.contextLength == 1_048_576, "Configured context length must survive prefixes")
            try check(model.thinking?.levels == ["low", "high"], "Configured thinking capabilities must survive prefixes")
        }

        let excludedRoot: [String: Any] = [kind.rawValue: [[
            "models": [["name": "upstream", "alias": "blocked"]], "excluded-models": ["blocked"]
        ]]]
        let excluded = ConfigChannelSynthesizer.apiKeyAccounts(
            kind: kind,
            entries: ConfigChannelSynthesizer.apiKeyEntries(kind: kind, root: excludedRoot),
            staticModels: [CPAModelDefinition(id: "unrelated-default")]
        )
        try check(excluded.first?.models.isEmpty == true, "Fully excluded overrides must not restore default models")
        try check(excluded.first?.routes.isEmpty == true, "Fully excluded routes must not remain advertised")

        let inheritedRoot: [String: Any] = [kind.rawValue: [[
            "prefix": "team",
            "models": [["name": "catalog-model(high)", "alias": "chat"], ["name": "custom", "alias": "other"]]
        ]]]
        let inherited = ConfigChannelSynthesizer.apiKeyAccounts(
            kind: kind,
            entries: ConfigChannelSynthesizer.apiKeyEntries(kind: kind, root: inheritedRoot),
            staticModels: [CPAModelDefinition(
                id: "catalog-model", displayName: "Catalog Model", contextLength: 200_000,
                supportedInputModalities: ["text", "image"], supportedOutputModalities: ["text"]
            )]
        )
        try check(inherited[0].models.map(\.id) == ["chat", "team/chat", "other", "team/other"], "Catalog models must not be advertised for overrides")
        for model in inherited[0].models.prefix(2) {
            try check(model.supportedInputModalities == ["text", "image"], "Overrides must inherit input modalities by upstream name")
            try check(model.supportedOutputModalities == ["text"], "Overrides must inherit output modalities by upstream name")
            try check(model.displayName == "catalog-model(high)" && model.contextLength == nil, "Only modalities are inherited")
        }
        try check(inherited[0].models[2].supportedInputModalities.isEmpty, "Unknown upstream models must keep unknown modalities")

        let defaults = ConfigChannelSynthesizer.apiKeyAccounts(
            kind: kind,
            entries: [APIKeyChannelEntry(overrideModelIDs: [], excludedPatterns: [], prefix: "team")],
            staticModels: [CPAModelDefinition(
                id: "default", displayName: "Default Model", description: "Static metadata",
                contextLength: 200_000, maxCompletionTokens: 32_000,
                supportedInputModalities: ["text", "image"], supportedOutputModalities: ["text"],
                supportsWebSearch: true
            )]
        )
        for model in defaults[0].models {
            try check(model.displayName == "Default Model", "Static display names must survive prefixes")
            try check(model.contextLength == 200_000 && model.maxCompletionTokens == 32_000, "Static token limits must remain intact")
            try check(model.supportedInputModalities == ["text", "image"] && model.supportsWebSearch == true, "Static capabilities must remain intact")
            try check(model.description == "Static metadata", "Static descriptions must remain intact")
        }
    }

    let variants = ["claude/Claude-Opus-5-6", "claude-opus-5-6[1m]", "claude-opus-5-6-20261201[1m]"]
    for (kind, resolves) in [(APIKeyChannelKind.claude, true), (.vertex, false)] {
        let entries = ConfigChannelSynthesizer.apiKeyEntries(
            kind: kind, root: [kind.rawValue: [["models": variants.map { ["name": $0] }]]]
        )
        let family = ConfigChannelSynthesizer.apiKeyAccounts(kind: kind, entries: entries, staticModels: [
            CPAModelDefinition(id: "claude-opus-5-6", supportedInputModalities: ["text", "image"])
        ])
        try check(family[0].models.map(\.id) == variants, "Claude variants must keep their configured IDs")
        for model in family[0].models {
            try check(model.supportedInputModalities.isEmpty != resolves, "Only the Claude channel resolves family variants: \(model.id)")
        }
    }

    let compat = ConfigChannelSynthesizer.compatAccounts(root: ["openai-compatibility": [[
        "name": "gateway", "prefix": "team", "base-url": "http://localhost:8080/v1",
        "models": [["name": "upstream", "alias": "chat", "display-name": "Gateway Chat",
                    "max-context-length": 128_000, "input-modalities": ["TEXT", "IMAGE"],
                    "output-modalities": ["TEXT"]]]
    ]]])
    try check(compat.count == 1, "Keyless compatibility channels must remain visible")
    try check(compat[0].models.map(\.id) == ["chat", "team/chat"], "Compatibility prefixes must remain intact")
    for model in compat[0].models {
        try check(model.displayName == "Gateway Chat" && model.contextLength == 128_000, "Compatibility model metadata must remain intact")
        try check(model.supportedInputModalities == ["text", "image"], "Configured input modalities must be normalized")
        try check(model.supportedOutputModalities == ["text"], "Configured output modalities must remain intact")
    }
}
