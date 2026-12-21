import XCTest
@testable import CPAStatusCore

final class ClientContractTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testXAIAuthURLUsesDeviceFlowMetadata() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v8/management/oauth/auth-url")
            XCTAssertEqual(request.url?.query, "provider=xai")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer management-secret")
            return StubURLProtocol.jsonResponse(
                request,
                status: 200,
                object: [
                    "url": "https://accounts.x.ai/device?user_code=ABCD-EFGH",
                    "state": "xai-state",
                    "flow": "device",
                    "user_code": "ABCD-EFGH",
                    "expires_in": 1_800
                ]
            )
        }

        let client = makeClient()
        let response = try await client.requestOAuthURL(for: .xai)
        XCTAssertTrue(OAuthProvider.xai.usesDeviceFlow)
        XCTAssertTrue(response.isDeviceFlow)
        XCTAssertEqual(response.userCode, "ABCD-EFGH")
        XCTAssertEqual(response.expiresIn, 1_800)
    }

    func testGrokQuotaRequestsWeeklyAndMonthlyContracts() async throws {
        let recorder = RequestRecorder()
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v8/management/credentials" {
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "files": [[
                        "id": "xai-account",
                        "auth_index": "xai-index",
                        "name": "xai-account.json",
                        "provider": "xai"
                    ]]
                ])
            }
            if path == "/v8/management/credentials/download" {
                return StubURLProtocol.dataResponse(request, status: 200, data: Data(#"{"sub":"xai-user-123"}"#.utf8))
            }
            if path == "/v8/management/requests/api-call" {
                let payload = try XCTUnwrap(StubURLProtocol.jsonBody(request))
                recorder.append(payload)
                let target = payload["url"] as? String ?? ""
                if target.contains("format=credits") {
                    return StubURLProtocol.apiCallResponse(request, body: #"{"config":{"currentPeriod":{"type":"weekly","end":"2026-08-01T00:00:00Z"},"creditUsagePercent":25,"productUsage":[{"product":"Grok Code","usagePercent":40}]}}"#)
                }
                return StubURLProtocol.apiCallResponse(request, body: #"{"config":{"monthlyLimit":{"val":10000},"used":{"val":2000},"onDemandCap":{"val":5000},"billingPeriodEnd":"2026-08-01T00:00:00Z"}}"#)
            }
            return StubURLProtocol.jsonResponse(request, status: 404, object: ["error": "not found"])
        }

        let snapshot = try await makeClient().fetchPoolSnapshot()
        let account = try XCTUnwrap(snapshot.providers.first { $0.provider.key == "xai" }?.accounts.first)
        XCTAssertEqual(account.usage?.additionalWindows.first?.label, "周积分")
        XCTAssertEqual(account.usage?.additionalWindows.first?.remainingPercent, 75)

        let calls = recorder.values()
        XCTAssertEqual(calls.count, 2)
        let targets = Set(calls.compactMap { $0["url"] as? String })
        XCTAssertTrue(targets.contains("https://cli-chat-proxy.grok.com/v1/billing?format=credits"))
        XCTAssertTrue(targets.contains("https://cli-chat-proxy.grok.com/v1/billing"))
        for call in calls {
            let headers = try XCTUnwrap(call["header"] as? [String: String])
            XCTAssertEqual(headers["x-xai-token-auth"], "xai-grok-cli")
            XCTAssertEqual(headers["x-grok-client-version"], "1.0.70")
            XCTAssertEqual(headers["x-userid"], "xai-user-123")
        }
    }

    func testAntigravityUsesQuotaSummaryAndSubscriptionContracts() async throws {
        let recorder = RequestRecorder()
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v8/management/credentials" {
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "files": [[
                        "id": "antigravity-account",
                        "auth_index": "ag-index",
                        "name": "antigravity-account.json",
                        "provider": "antigravity",
                        "project_id": "project-123"
                    ]]
                ])
            }
            if path == "/v8/management/requests/api-call" {
                let payload = try XCTUnwrap(StubURLProtocol.jsonBody(request))
                recorder.append(payload)
                let target = payload["url"] as? String ?? ""
                if target.contains("loadCodeAssist") {
                    return StubURLProtocol.apiCallResponse(request, body: #"{"paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#)
                }
                if target.contains(".sandbox.") {
                    return StubURLProtocol.apiCallResponse(request, body: """
                    {"groups":[
                      {"displayName":"Claude and GPT Models","buckets":[
                        {"bucketId":"weekly","window":"weekly","remainingFraction":0.3},
                        {"bucketId":"claude-5h","window":"5h","remainingFraction":0.8}]},
                      {"displayName":"Gemini","buckets":[{"bucketId":"gemini-5h","remainingFraction":0.75}]}
                    ]}
                    """)
                }
                return StubURLProtocol.apiCallResponse(request, body: #"{"groups":[{"displayName":"Claude and GPT Models","buckets":[{"bucketId":"weekly","window":"weekly","remainingFraction":0}]}]}"#)
            }
            return StubURLProtocol.jsonResponse(request, status: 404, object: ["error": "not found"])
        }

        let snapshot = try await makeClient().fetchPoolSnapshot()
        let account = try XCTUnwrap(snapshot.providers.first { $0.provider.key == "antigravity" }?.accounts.first)
        XCTAssertEqual(account.effectivePlanType, "pro")
        XCTAssertEqual(account.usage?.additionalWindows.compactMap(\.remainingPercent), [80, 0, 75])
        XCTAssertEqual(account.usage?.additionalWindows.first?.isUsable, false)

        let calls = recorder.values()
        XCTAssertEqual(calls.count, 3)
        let targets = calls.compactMap { $0["url"] as? String }
        XCTAssertTrue(targets.contains { $0.contains("retrieveUserQuotaSummary") })
        XCTAssertTrue(targets.contains { $0.contains("loadCodeAssist") })
        XCTAssertFalse(targets.contains { $0.contains("fetchAvailableModels") })
        let quotaCall = try XCTUnwrap(calls.first { (($0["url"] as? String) ?? "").contains("retrieveUserQuotaSummary") })
        XCTAssertEqual(quotaCall["data"] as? String, #"{"project":"project-123"}"#)
        for call in calls {
            let headers = try XCTUnwrap(call["header"] as? [String: String])
            XCTAssertEqual(headers["User-Agent"], "antigravity/hub/2.23.0 darwin/arm64")
        }
    }

    func testMetaQuotaUsesPersistedDCATokenAndDropsResponseSecrets() async throws {
        let recorder = RequestRecorder()
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v8/management/credentials" {
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "files": [[
                        "id": "meta-account",
                        "auth_index": "meta-index",
                        "name": "meta-account.json",
                        "provider": "meta"
                    ]]
                ])
            }
            if path == "/v8/management/credentials/download" {
                return StubURLProtocol.dataResponse(request, status: 200, data: Data(#"{"type":"meta","api_key":"LLM|synthetic","dca_token":"dca:synthetic-token"}"#.utf8))
            }
            if path == "/v8/management/requests/api-call" {
                let payload = try XCTUnwrap(StubURLProtocol.jsonBody(request))
                recorder.append(payload)
                return StubURLProtocol.apiCallResponse(request, body: #"{"api_key":"LLM|synthetic-response","user_email":"fixture@example.invalid","subs_tier_name":"Muse Code Everyday Usage","subs_usage":{"window":{"used_percent":2,"window_duration_mins":300,"resets_at":4102444800},"weekly":{"used_percent":0,"resets_at":4103049600},"tier":"fixture-tier"}}"#)
            }
            return StubURLProtocol.jsonResponse(request, status: 404, object: ["error": "not found"])
        }

        let snapshot = try await makeClient().fetchPoolSnapshot()
        let account = try XCTUnwrap(snapshot.providers.first { $0.provider.key == "meta" }?.accounts.first)
        let usage = try XCTUnwrap(account.usage)
        XCTAssertEqual(usage.planType, "Muse Code Everyday Usage")
        XCTAssertEqual(usage.additionalWindows.map(\.id), ["meta-window", "meta-weekly"])
        XCTAssertEqual(usage.additionalWindows.map(\.remainingPercent), [98, 100])
        XCTAssertEqual(usage.additionalWindows.first?.detailText?.hasPrefix("5 小时周期"), true)

        let call = try XCTUnwrap(recorder.values().first)
        XCTAssertEqual(recorder.values().count, 1)
        XCTAssertEqual(call["url"] as? String, "https://api.meta.ai/muse-code/key")
        XCTAssertEqual(call["method"] as? String, "POST")
        XCTAssertEqual(call["data"] as? String, "{}")
        let headers = try XCTUnwrap(call["header"] as? [String: String])
        XCTAssertEqual(headers["Authorization"], "Bearer dca:synthetic-token")
        XCTAssertEqual(headers["x-api-version"], "1.0.0")
    }

    func testMetaQuotaRejectsCredentialsWithoutDCAToken() {
        XCTAssertNil(CLIProxyAPIClient.metaDCAToken(fromAuthFileBody: #"{"api_key":"LLM|synthetic"}"#))
        XCTAssertNil(CLIProxyAPIClient.metaDCAToken(fromAuthFileBody: #"{"dca_token":"LLM|synthetic"}"#))
        XCTAssertNil(CLIProxyAPIClient.metaDCAToken(fromAuthFileBody: #"{"dca_token":"dca:"}"#))
        XCTAssertEqual(CLIProxyAPIClient.metaDCAToken(fromAuthFileBody: #"{"dca_token":" dca:abc "}"#), "dca:abc")
    }

    func testOldServersWithoutV8RoutesReportUnsupportedVersion() async throws {
        StubURLProtocol.handler = { request in
            StubURLProtocol.jsonResponse(request, status: 404, object: ["error": "not found"])
        }
        do {
            _ = try await makeClient().fetchPoolSnapshot()
            XCTFail("expected an unsupported server error")
        } catch PoolClientError.unsupportedServer {
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testCodexUsageAlsoRequestsResetCreditsWithoutConsumingThem() async throws {
        let recorder = RequestRecorder()
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v8/management/credentials" {
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "files": [[
                        "id": "codex-account",
                        "auth_index": "codex-index",
                        "name": "codex-account.json",
                        "provider": "codex",
                        "account_id": "chatgpt-account"
                    ]]
                ])
            }
            if path == "/v8/management/requests/api-call" {
                let payload = try XCTUnwrap(StubURLProtocol.jsonBody(request))
                recorder.append(payload)
                let target = payload["url"] as? String ?? ""
                if target.hasSuffix("rate-limit-reset-credits") {
                    return StubURLProtocol.apiCallResponse(request, body: #"{"available_count":2,"credits":[]}"#)
                }
                return StubURLProtocol.apiCallResponse(request, body: #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":18000},"secondary_window":{"used_percent":30,"limit_window_seconds":604800}}}"#)
            }
            return StubURLProtocol.jsonResponse(request, status: 404, object: ["error": "not found"])
        }

        let snapshot = try await makeClient().fetchPoolSnapshot()
        let account = try XCTUnwrap(snapshot.providers.first { $0.provider.key == "codex" }?.accounts.first)
        XCTAssertEqual(account.usage?.additionalWindows.last?.label, "主动重置次数")
        XCTAssertEqual(account.usage?.additionalWindows.last?.displayValue, "2")

        let calls = recorder.values()
        XCTAssertEqual(calls.count, 2)
        XCTAssertFalse(calls.contains { (($0["url"] as? String) ?? "").contains("/consume") })
        let resetCall = try XCTUnwrap(calls.first { (($0["url"] as? String) ?? "").hasSuffix("rate-limit-reset-credits") })
        let headers = try XCTUnwrap(resetCall["header"] as? [String: String])
        XCTAssertEqual(headers["OpenAI-Beta"], "codex-1")
        XCTAssertEqual(headers["Originator"], "Codex Desktop")
        XCTAssertEqual(headers["ChatGPT-Account-Id"], "chatgpt-account")
        XCTAssertEqual(headers["User-Agent"], "codex-tui/0.149.1 (Mac OS 26.5.2; arm64) iTerm.app/3.6.11 (codex-tui; 0.149.1)")
    }

    func testClaudeQuotaSendsCLIUserAgent() async throws {
        let recorder = RequestRecorder()
        StubURLProtocol.handler = { request in
            let payload = try XCTUnwrap(StubURLProtocol.jsonBody(request))
            recorder.append(payload)
            if (payload["url"] as? String ?? "").hasSuffix("/usage") {
                return StubURLProtocol.apiCallResponse(request, body: #"{"five_hour":{"utilization":20,"resets_at":"2099-01-01T00:00:00Z"}}"#)
            }
            return StubURLProtocol.apiCallResponse(request, body: #"{"account":{"has_claude_pro":true}}"#)
        }
        let quota = await makeClient().refreshUsage(for: AuthFile(id: "claude", authIndex: "index", name: "claude.json", provider: "claude"))
        XCTAssertEqual(quota.usage?.additionalWindows.first?.remainingPercent, 80)
        XCTAssertEqual(quota.usage?.planType, "专业版")
        let calls = recorder.values()
        XCTAssertEqual(calls.count, 2)
        for call in calls {
            let headers = try XCTUnwrap(call["header"] as? [String: String])
            XCTAssertEqual(headers["User-Agent"], "claude-cli/2.1.280 (external, cli)")
            XCTAssertEqual(headers["anthropic-beta"], "oauth-2025-04-20")
        }
        let usageCall = try XCTUnwrap(calls.first { ($0["url"] as? String ?? "").hasSuffix("/usage") })
        XCTAssertEqual((usageCall["header"] as? [String: String])?["Accept"], "application/json")
    }

    func testRoutingSnapshotDownloadsEncodedSafePerAccountOverridesWithFallbacks() async throws {
        let downloadedNames = StringRecorder()
        let downloadURLs = StringRecorder()
        let specialName = "codex account+测试.json"
        StubURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/v8/management/credentials":
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "files": [
                        [
                            "id": "override-account",
                            "auth_index": "override-index",
                            "name": specialName,
                            "provider": "codex",
                            "prefix": "team",
                            "priority": 1,
                            "using_api": false,
                            "proxy_url": "http://fallback-user:fallback-pass@fallback-proxy.example:9000?secret=old",
                            "note": "Auth list fallback"
                        ],
                        [
                            "id": "failed-download-account",
                            "auth_index": "fallback-index",
                            "name": "fallback account.json",
                            "provider": "codex",
                            "prefix": "fallback"
                        ],
                        [
                            "id": "runtime-account",
                            "auth_index": "runtime-index",
                            "name": "runtime account.json",
                            "provider": "codex",
                            "prefix": "runtime",
                            "runtime_only": true
                        ]
                    ]
                ])

            case "/v8/management/credentials/download":
                let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
                let name = try XCTUnwrap(components.queryItems?.first { $0.name == "name" }?.value)
                downloadedNames.append(name)
                downloadURLs.append(try XCTUnwrap(request.url).absoluteString)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer management-secret")
                if name == specialName {
                    return StubURLProtocol.dataResponse(
                        request,
                        status: 200,
                        data: Data("""
                        {
                          "access_token": "super-secret-access-token",
                          "refresh_token": "super-secret-refresh-token",
                          "prefix": "secure-team",
                          "priority": "42",
                          "using-api": true,
                          "proxyURL": "http://proxy-user:proxy-pass@proxy.example:8080/tunnel?token=proxy-secret#fragment",
                          "note": "Primary OAuth egress",
                          "model-aliases": [
                            {"name": "account-upstream", "alias": "shared-client"},
                            {"name": "account-local", "alias": "local-client", "fork": true}
                          ],
                          "excluded_models": ["account-private-*", "GLOBAL-BLOCKED"]
                        }
                        """.utf8)
                    )
                }
                return StubURLProtocol.jsonResponse(request, status: 503, object: ["error": "temporarily unavailable"])

            case "/v8/management/credentials/models":
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "models": [["id": "gpt-5"]]
                ])

            case "/v8/management/config/oauth/model-alias":
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "codex": [
                        ["name": "global-upstream", "alias": "shared-client"],
                        ["name": "global-other", "alias": "other-client"]
                    ]
                ])

            case "/v8/management/config/oauth/excluded-models":
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "codex": ["global-blocked", "common-model"]
                ])

            case "/v8/management/config/routing":
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "strategy": "round-robin", "force-model-prefix": true
                ])

            default:
                return StubURLProtocol.jsonResponse(request, status: 404, object: ["error": "not found"])
            }
        }

        let snapshot = try await makeClient().fetchModelRoutingSnapshot()
        let codex = try XCTUnwrap(snapshot.providers.first { $0.provider.key == "codex" })

        XCTAssertTrue(codex.routes.contains {
            $0.publicModelID == "secure-team/shared-client" && $0.upstreamModelName == "account-upstream"
        })
        XCTAssertFalse(codex.routes.contains {
            $0.publicModelID == "secure-team/shared-client" && $0.upstreamModelName == "global-upstream"
        })
        XCTAssertTrue(codex.routes.contains {
            $0.publicModelID == "secure-team/other-client" && $0.upstreamModelName == "global-other"
        })
        XCTAssertTrue(codex.routes.contains {
            $0.publicModelID == "fallback/shared-client" && $0.upstreamModelName == "global-upstream"
        })
        XCTAssertTrue(codex.routes.contains {
            $0.publicModelID == "runtime/shared-client" && $0.upstreamModelName == "global-upstream"
        })
        XCTAssertTrue(codex.routes.contains {
            $0.publicModelID == "secure-team/account-local" && $0.upstreamModelName == "account-local" && $0.fork
        })
        XCTAssertEqual(codex.excludedModels, ["global-blocked", "common-model", "account-private-*"])
        XCTAssertEqual(codex.prefixes, ["secure-team", "fallback", "runtime"])
        XCTAssertEqual(codex.priorities, [42])
        XCTAssertEqual(codex.officialAPIAccounts, 1)
        XCTAssertEqual(codex.proxyURLs, ["http://proxy.example:8080/tunnel"])
        XCTAssertEqual(codex.notes, ["Primary OAuth egress"])
        XCTAssertTrue(codex.baseURLs.isEmpty)
        XCTAssertFalse(String(describing: snapshot).contains("super-secret"))
        XCTAssertFalse(String(describing: snapshot).contains("proxy-user"))
        XCTAssertFalse(String(describing: snapshot).contains("proxy-pass"))
        XCTAssertFalse(String(describing: snapshot).contains("proxy-secret"))
        XCTAssertFalse(String(describing: snapshot).contains("fallback-user"))
        XCTAssertFalse(String(describing: snapshot).contains("fallback-pass"))

        XCTAssertEqual(downloadedNames.values().sorted(), ["fallback account.json", specialName].sorted())
        XCTAssertFalse(downloadedNames.values().contains("runtime account.json"))
        let encodedURL = try XCTUnwrap(downloadURLs.values().first { $0.contains("%2B") })
        XCTAssertTrue(encodedURL.contains("%20"))
        XCTAssertTrue(encodedURL.contains("%E6%B5%8B%E8%AF%95"))
        XCTAssertFalse(encodedURL.contains("测试"))
    }

    func testModelLookupsUseDistinctAccountIDsForSharedFilenames() async throws {
        StubURLProtocol.handler = { request in
            let components = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
            XCTAssertFalse(components.percentEncodedQuery?.contains("+") == true)
            let id = try XCTUnwrap(components.queryItems?.first { $0.name == "name" }?.value)
            XCTAssertNotEqual(id, "shared.json")
            return StubURLProtocol.jsonResponse(request, status: 200, object: ["models": [["id": "model-\(id)"]]])
        }
        let client = makeClient()
        for id in ["virtual-a", "virtual-b", "work+account@example.com"] {
            let models = try await client.fetchModels(for: AuthFile(id: id, name: "shared.json", provider: "codex"))
            XCTAssertEqual(models.map(\.id), ["model-\(id)"])
        }
    }

    func testDisabledAccountDetailSkipsModelRequests() async throws {
        StubURLProtocol.handler = { request in
            XCTFail("Disabled credentials have no registered models")
            return StubURLProtocol.jsonResponse(request, status: 200, object: ["models": []])
        }
        let client = makeClient()
        for auth in [
            AuthFile(id: "one", name: "one.json", provider: "codex", disabled: true),
            AuthFile(id: "two", name: "two.json", provider: "claude", status: "Disabled")
        ] {
            let models = try await client.fetchModels(for: auth)
            XCTAssertTrue(models.isEmpty)
        }
    }

    func testCredentialDeletionTargetsTheFileByName() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.path, "/v8/management/credentials")
            XCTAssertEqual(request.url?.query, "name=codex-work%2Bteam@example.com.json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer management-secret")
            return StubURLProtocol.jsonResponse(request, status: 200, object: ["status": "ok"])
        }
        try await makeClient().deleteCredential(named: "codex-work+team@example.com.json")

        StubURLProtocol.handler = { request in
            StubURLProtocol.jsonResponse(request, status: 404, object: ["error": "auth file not found"])
        }
        do {
            try await makeClient().deleteCredential(named: "gone.json")
            XCTFail("A missing file must be reported")
        } catch PoolClientError.httpStatus(404, _) {}
    }

    func testSameNameAccountsKeepStablePositionsAcrossBatchesAndSkipDisabledCredentials() async throws {
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/v8/management/credentials":
                let files = (0..<10).reversed().map { index in
                    ["id": "id-\(index)", "label": "Work", "provider": "devin",
                     "auth-index": "index-\(index)", "status": index == 0 ? "disabled" : "active"]
                }
                return StubURLProtocol.jsonResponse(request, status: 200, object: ["files": files])
            case "/v8/management/requests/api-call":
                let body = try XCTUnwrap(StubURLProtocol.jsonBody(request))
                XCTAssertNotEqual(body["auth_index"] as? String, "index-0")
                return StubURLProtocol.apiCallResponse(request, body: #"{"userStatus":{"planStatus":{"dailyQuotaRemainingPercent":42}}}"#)
            default:
                return StubURLProtocol.jsonResponse(request, status: 404, object: [:])
            }
        }
        let snapshot = try await makeClient().fetchPoolSnapshot()
        XCTAssertEqual(snapshot.accounts.map(\.id), (0..<10).map { "id-\($0)" })
        XCTAssertNil(snapshot.accounts.first?.overviewWindow)
        XCTAssertEqual(snapshot.accounts.compactMap(\.overviewWindow).count, 9)
    }

    func testDevinConnectRequestUsesServerTokenSubstitution() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v8/management/requests/api-call")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer management-secret")
            let body = try XCTUnwrap(StubURLProtocol.jsonBody(request))
            XCTAssertEqual(body["auth_index"] as? String, "devin-index")
            XCTAssertTrue((body["data"] as? String)?.contains("$TOKEN$") == true)
            return StubURLProtocol.jsonResponse(request, status: 200, object: [
                "status_code": 200,
                "body": #"{"userStatus":{"planStatus":{"dailyQuotaRemainingPercent":91,"weeklyQuotaRemainingPercent":"23","planInfo":{"planName":"Pro"}}}}"#
            ])
        }
        let account = await makeClient().refreshUsage(for: AuthFile(
            id: "virtual-id", authIndex: "devin-index", name: "devin account.json", provider: "devin"
        ))
        XCTAssertNil(account.errorMessage)
        XCTAssertEqual(account.usage?.primary?.remainingPercent, 91)
        XCTAssertEqual(account.usage?.weekly?.remainingPercent, 23)
        XCTAssertFalse(String(describing: account).contains("synthetic-secret"))
    }

    func testDevinRefreshFailureKeepsDatedObservation() async throws {
        StubURLProtocol.handler = { request in
            StubURLProtocol.jsonResponse(request, status: 503, object: ["error": "unavailable"])
        }
        let detail = AccountDetail(dict: ["quota": ["observed_at": "2026-09-20T00:00:00Z", "signals": ["daily_quota_remaining_percent": "21%"]]])
        let account = await makeClient().refreshUsage(for: AuthFile(
            id: "devin", authIndex: "index", name: "devin.json", provider: "devin"
        ), detail: detail)
        XCTAssertNotNil(account.errorMessage)
        XCTAssertEqual(account.usage?.primary?.remainingPercent, 21)
        XCTAssertEqual(account.usage?.observation, .server(detail.devinQuota?.observedAt))
    }

    func testDevinOAuthCallbackPollingAndCancellation() async throws {
        let recorder = StringRecorder()
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            recorder.append(path)
            if path == "/v8/management/oauth/auth-url" {
                XCTAssertEqual(request.url?.query, "provider=devin")
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "url": "https://app.devin.ai/auth/cli/continue?redirect_uri=http%3A%2F%2F127.0.0.1%3A18317%2Fcallback", "state": "devin-state"
                ])
            }
            if path == "/v8/management/oauth/callback" {
                let body = try XCTUnwrap(StubURLProtocol.jsonBody(request))
                XCTAssertEqual(body["provider"] as? String, "devin")
                XCTAssertEqual(body["state"] as? String, "devin-state")
                XCTAssertTrue((body["redirect_url"] as? String ?? "").contains(":18317/callback"))
            }
            if path == "/v8/management/oauth/status" { XCTAssertEqual(request.url?.query, "state=devin-state") }
            if path == "/v8/management/oauth/session" { XCTAssertEqual(request.httpMethod, "DELETE") }
            return StubURLProtocol.jsonResponse(request, status: 200, object: ["status": "ok"])
        }
        let client = makeClient()
        let auth = try await client.requestOAuthURL(for: .devin)
        XCTAssertFalse(auth.isDeviceFlow)
        try await client.submitOAuthCallback(provider: "devin", redirectURL: "http://127.0.0.1:18317/callback?code=example&state=devin-state", state: auth.state)
        let status = try await client.pollOAuthStatus(state: auth.state)
        XCTAssertEqual(status, .ok)
        try await client.cancelOAuthSession(state: auth.state)
        XCTAssertEqual(recorder.values(), [
            "/v8/management/oauth/auth-url",
            "/v8/management/oauth/callback",
            "/v8/management/oauth/status",
            "/v8/management/oauth/session"
        ])
    }

    func testNewDeviceProvidersAndKimiAIDomain() async throws {
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path == "/v8/management/oauth/auth-url" {
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "url": "https://example.com/device", "state": "session", "flow": "device", "user_code": "EXAMPLE"
                ])
            }
            if path == "/v8/management/credentials/download" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
                return StubURLProtocol.jsonResponse(request, status: 200, object: [:])
            }
            XCTAssertEqual(path, "/v8/management/requests/api-call")
            let body = try XCTUnwrap(StubURLProtocol.jsonBody(request))
            let header = try XCTUnwrap(body["header"] as? [String: String])
            XCTAssertEqual(header["Authorization"], "Bearer $TOKEN$")
            if body["url"] as? String == "https://api.kimi.ai/coding/v1/me" {
                return StubURLProtocol.apiCallResponse(request, body: #"{"user_id":"example","user_level_name":"Moderato"}"#)
            }
            XCTAssertEqual(body["url"] as? String, "https://api.kimi.ai/coding/v1/usages")
            return StubURLProtocol.apiCallResponse(request, body: #"{"usage":{"limit":100,"used":20,"remaining":80}}"#)
        }
        let client = makeClient()
        for provider in [OAuthProvider.meta, .kimiAI, .copilot] {
            let auth = try await client.requestOAuthURL(for: provider)
            XCTAssertTrue(auth.isDeviceFlow)
            XCTAssertEqual(auth.userCode, "EXAMPLE")
        }
        for provider in ["kimi-ai", "kimi.ai", "kimi_ai"] {
            let quota = await client.refreshUsage(for: AuthFile(id: provider, authIndex: "index", name: "\(provider).json", provider: provider))
            XCTAssertNil(quota.errorMessage)
            XCTAssertEqual(quota.effectivePlanType, "Moderato")
            XCTAssertEqual(quota.usage?.additionalWindows.first?.remainingPercent, 80)
        }
    }

    func testKimiUsesTrustedHostAndKeepsQuotaWhenProfileIsUnavailable() async {
        StubURLProtocol.handler = { request in
            if request.url?.path == "/v8/management/credentials/download" {
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "type": "kimi", "domain": "ai", "base_url": "https://custom.invalid"
                ])
            }
            let body = try XCTUnwrap(StubURLProtocol.jsonBody(request))
            if body["url"] as? String == "https://api.kimi.ai/coding/v1/me" {
                return StubURLProtocol.apiCallResponse(request, body: #"{"user_level_name":"Ignored"}"#)
            }
            XCTAssertEqual(body["url"] as? String, "https://api.kimi.ai/coding/v1/usages")
            return StubURLProtocol.apiCallResponse(request, body: #"{"usage":{"limit":100,"used":20,"reset_in":1800}}"#)
        }
        let auth = AuthFile(id: "kimi", authIndex: "index", name: "kimi.json", provider: "kimi")
        let quota = await makeClient().refreshUsage(for: auth)
        XCTAssertNil(quota.effectivePlanType)
        XCTAssertEqual(quota.usage?.additionalWindows.first?.remainingPercent, 80)
        XCTAssertNotNil(quota.usage?.additionalWindows.first?.resetAt)
    }

    func testCopilotPremiumQuotaUsesOnlyFileBackedGitHubOAuth() async throws {
        XCTAssertTrue(OAuthProvider.copilot.usesDeviceFlow)
        let account = AuthFile(id: "copilot", authIndex: "gh-index", name: "gh.json", provider: "copilot")
        StubURLProtocol.handler = { request in
            if request.url?.path == "/v8/management/credentials/download" {
                XCTAssertEqual(request.url?.query, "name=gh.json")
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "type": "copilot", "access_token": "inference", "refresh_token": "synthetic-gh"
                ])
            }
            XCTAssertEqual(request.url?.path, "/v8/management/requests/api-call")
            let payload = try XCTUnwrap(StubURLProtocol.jsonBody(request))
            XCTAssertEqual(payload["url"] as? String, "https://api.github.com/copilot_internal/user")
            XCTAssertEqual(payload["auth_index"] as? String, "gh-index")
            let header = try XCTUnwrap(payload["header"] as? [String: String])
            XCTAssertTrue(header["Authorization"] == "Bearer synthetic-gh")
            return StubURLProtocol.apiCallResponse(request, body: """
            {"copilot_plan":"pro","quota_snapshots":{"premium_interactions":{
                "percent_remaining":62.5,"quota_remaining":125,"entitlement":200
            }}}
            """)
        }
        let client = makeClient()
        let quota = await client.refreshUsage(for: account)
        XCTAssertEqual(quota.usage?.primary?.remainingPercent, 62.5)
        XCTAssertEqual(quota.usage?.primary?.amountText, "125 / 200")
        XCTAssertFalse(String(describing: quota).contains("synthetic-gh"))
        StubURLProtocol.handler = { request in
            XCTFail("Virtual and plugin credentials must not trigger a download")
            return StubURLProtocol.jsonResponse(request, status: 400, object: [:])
        }
        let unsupported = [
            #"{"provider":"copilot","runtime_only":true,"name":"gh.json","auth_index":"gh-index"}"#,
            #"{"provider":"copilot","quota_plugin_id":"custom","name":"gh.json","auth_index":"gh-index"}"#,
            #"{"provider":"copilot","quotaPluginId":"custom","name":"gh.json","authIndex":"gh-index"}"#,
            #"{"provider":"meta","runtime_only":true,"name":"meta.json","auth_index":"meta-index"}"#,
            #"{"provider":"kimi-ai","runtimeOnly":true,"name":"kimi.json","auth_index":"kimi-index"}"#
        ]
        for credential in unsupported {
            let data = Data(credential.utf8)
            let auth = try JSONDecoder().decode(AuthFile.self, from: data)
            let unavailable = await client.refreshUsage(for: auth)
            XCTAssertNil(unavailable.usage)
            XCTAssertNil(unavailable.errorMessage)
            XCTAssertTrue(unavailable.isHealthy)
        }
        let unlimited = try XCTUnwrap(UsageParser.copilot([
            "copilot_plan": "enterprise",
            "quota_snapshots": ["premium_interactions": ["unlimited": true, "percent_remaining": 0]]
        ]))
        XCTAssertEqual(unlimited.planType, "enterprise")
        XCTAssertEqual(unlimited.primary?.displayValue, "无限额")
        XCTAssertNil(unlimited.primary?.remainingPercent)
        XCTAssertNil(UsageParser.copilot(["quota_snapshots": ["premium_interactions": ["percent_remaining": "n/a"]]]))
    }

    func testGoogleUltraVersionAndZeroQuotaOmission() async throws {
        XCTAssertEqual(OAuthProvider.googleUltra.callbackPort, 8787)
        XCTAssertFalse(OAuthProvider.googleUltra.usesDeviceFlow)
        StubURLProtocol.handler = { request in
            if request.url?.path == "/v8/management/config/oauth/providers/google-ultra/client-version" {
                return StubURLProtocol.dataResponse(request, status: 200, data: Data(#""example-version""#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/v8/management/requests/api-call")
            let payload = try XCTUnwrap(StubURLProtocol.jsonBody(request))
            XCTAssertEqual(payload["url"] as? String, "https://generativelanguage.googleapis.com/v1alpha:getUsagePerUserQuota")
            let header = try XCTUnwrap(payload["header"] as? [String: String])
            XCTAssertEqual(header["Authorization"], "Bearer $TOKEN$")
            XCTAssertEqual(header["x-goog-api-client"], "example-version")
            XCTAssertEqual(header["User-Agent"], "example-version")
            return StubURLProtocol.apiCallResponse(request, body: #"{"reset_time":"2099-01-01T00:00:00Z"}"#)
        }
        let account = await makeClient().refreshUsage(for: AuthFile(
            id: "ultra", authIndex: "g-index", name: "g.json", provider: "google-ultra"
        ))
        XCTAssertEqual(account.usage?.primary?.remainingPercent, 0)
        XCTAssertNotNil(account.usage?.primary?.resetAt)
        XCTAssertNil(UsageParser.googleUltra([:]))
        XCTAssertNil(UsageParser.googleUltra(["resetTime": "1234"]))
        XCTAssertNil(UsageParser.googleUltra(["remainingPercentage": true]))
        XCTAssertNil(UsageParser.googleUltra(["remainingPercentage": 101]))
        XCTAssertEqual(UsageParser.googleUltra(["remainingPercentage": 42])?.primary?.remainingPercent, 42)
    }

    func testCredentialMetadataAndRecoveryFlags() throws {
        let data = Data("""
        [{"provider":"kimi","oauth_provider":"kimi-ai","requires_sign_in":true},
         {"provider":"codex","next_action":"sign_in"},
         {"provider":"codex","recovery_stage":"sign_in_required"},
         {"provider":"claude","rate_limit_tier":"default_claude_max_20x","status":"active","unavailable":false,
          "quota_blocked":true,"recovery_stage":"quota_blocked"}]
        """.utf8)
        let accounts = try JSONDecoder().decode([AuthFile].self, from: data)
        XCTAssertEqual(accounts[0].providerKey, "kimi-ai")
        for account in accounts.prefix(3) {
            XCTAssertTrue(account.unavailable)
            XCTAssertEqual(account.statusMessage, "需要在当前服务重新登录")
        }
        // The server raises quota_blocked for any cooling model, so the credential itself stays healthy.
        let modelCooldown = AccountQuota(auth: accounts[3], usage: nil, errorMessage: nil)
        XCTAssertEqual(modelCooldown.auth.planType, "Max 20x")
        XCTAssertNil(modelCooldown.auth.statusMessage)
        XCTAssertFalse(modelCooldown.isUnavailable)
        XCTAssertTrue(modelCooldown.isHealthy)
    }

    func testConfigGroupsPreserveInheritanceAndEmptyExclusions() async throws {
        StubURLProtocol.handler = { request in
            guard request.url?.path == "/v8/management/config/api-keys/codex" else {
                return StubURLProtocol.jsonResponse(request, status: 404, object: [:])
            }
            let groups = """
            [{"base-url":"https://example.invalid","prefix":"team","excluded-models":["test-*"],
              "models":[{"name":"upstream","alias":"test-chat","display-name":"Friendly"}],
              "keys":[{"auth_index":"first","prefix":null},{"auth-index":"second","excluded-models":[]}]}]
            """
            return StubURLProtocol.dataResponse(request, status: 200, data: Data(groups.utf8))
        }
        let config = await makeClient().fetchConfigChannelAccounts()
        XCTAssertTrue(config.failedSections.isEmpty)
        let first = try XCTUnwrap(config.accounts.first { $0.auth.authIndex == "first" })
        let second = try XCTUnwrap(config.accounts.first { $0.auth.authIndex == "second" })
        XCTAssertEqual(first.auth.prefix, "team")
        XCTAssertTrue(first.models.isEmpty)
        XCTAssertEqual(second.baseURL, "https://example.invalid")
        XCTAssertEqual(second.models.first { $0.id == "team/test-chat" }?.displayName, "Friendly")
    }

    func testAccountDetailAndPoolUseTheSamePublishedConfigModelIDs() async throws {
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/v8/management/credentials":
                return StubURLProtocol.jsonResponse(request, status: 200, object: [
                    "files": [["id": "disabled", "name": "disabled.json", "provider": "codex", "status": "disabled"]]
                ])
            case "/v8/management/config/routing":
                return StubURLProtocol.jsonResponse(request, status: 200, object: ["force-model-prefix": true])
            case "/v8/management/config/api-keys/openai-compatibility":
                let groups = """
                [{"name":"gateway","prefix":"team","keys":[{"authIndex":"config-id","api-key":"tiny"}],
                  "models":[{"name":"a","alias":"chat","display-name":"Chat"},
                            {"name":"b","alias":"team/full"},{"name":"c","alias":"team"}]}]
                """
                return StubURLProtocol.dataResponse(request, status: 200, data: Data(groups.utf8))
            case "/v8/management/credentials/models", "/v8/management/credentials/download":
                XCTFail("Disabled credentials should not be queried for model inventory or routing")
                return StubURLProtocol.jsonResponse(request, status: 404, object: [:])
            default:
                return StubURLProtocol.jsonResponse(request, status: 404, object: [:])
            }
        }
        let client = makeClient()
        let snapshot = try await client.fetchPoolSnapshot()
        let channel = try XCTUnwrap(snapshot.accounts.first { $0.auth.authIndex == "config-id" })
        XCTAssertEqual(channel.auth.label, "••••")
        let models = try XCTUnwrap(channel.configModels)
        XCTAssertEqual(models.first { $0.id == "team/chat" }?.displayName, "Chat")
        let expected: Set<String> = ["team/chat", "team/team/full", "team", "team/team"]
        XCTAssertEqual(Set(models.map(\.id)), expected)
        let pool = try await client.fetchModelPool()
        XCTAssertEqual(Set(pool.providers.flatMap(\.models).map(\.id)), expected)
        let routing = try await client.fetchModelRoutingSnapshot()
        XCTAssertEqual(Set(routing.providers.flatMap(\.routes).map(\.publicModelID)), expected)
    }

    func testEarlyV8WithoutETagDeletesOnlyTheRequestedKey() async throws {
        let recorder = StringRecorder()
        StubURLProtocol.handler = { request in
            recorder.append(request.httpMethod ?? "")
            if request.httpMethod == "GET" {
                XCTAssertEqual(request.url?.path, "/v8/management/config/access/api-keys")
                return StubURLProtocol.dataResponse(request, status: 200, data: Data(#"["a+b","other"]"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/v0/management/api-keys")
            XCTAssertEqual(request.url?.query, "value=a%2Bb")
            return StubURLProtocol.jsonResponse(request, status: 200, object: [:])
        }
        try await makeClient().deleteAPIKey("a+b")
        XCTAssertEqual(recorder.values(), ["GET", "DELETE"])
    }

    func testAPIKeyWriteHonorsConfigConflict() async throws {
        let recorder = StringRecorder()
        StubURLProtocol.handler = { request in
            recorder.append(request.httpMethod ?? "")
            XCTAssertEqual(request.url?.path, "/v8/management/config/access/api-keys")
            XCTAssertNil(request.url?.query)
            if request.httpMethod == "GET" {
                return StubURLProtocol.dataResponse(request, status: 200, data: Data(#"["old"]"#.utf8), headers: ["ETag": #""rev""#])
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), #""rev""#)
            return StubURLProtocol.jsonResponse(request, status: 412, object: ["error": "precondition_failed"])
        }
        do {
            try await makeClient().addAPIKey("test-value")
            XCTFail("Concurrent edits must be surfaced")
        } catch PoolClientError.httpStatus(412, _) {}
        XCTAssertEqual(recorder.values(), ["GET", "PUT"])
    }

    private func makeClient() -> CLIProxyAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return CLIProxyAPIClient(
            settings: AppSettings(baseURL: "https://pool.example", managementKey: "management-secret"),
            session: session,
            timeout: 5
        )
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[String: Any]] = []

    func append(_ value: [String: Any]) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    func values() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class StringRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ value: String) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    func values() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.handler else {
                throw URLError(.badServerResponse)
            }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func jsonBody(_ request: URLRequest) -> [String: Any]? {
        let body: Data?
        if let direct = request.httpBody {
            body = direct
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            body = data
        } else {
            body = nil
        }
        guard let body else { return nil }
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    static func apiCallResponse(_ request: URLRequest, body: String) -> (HTTPURLResponse, Data) {
        jsonResponse(request, status: 200, object: ["status_code": 200, "body": body])
    }

    static func jsonResponse(
        _ request: URLRequest,
        status: Int,
        object: Any
    ) -> (HTTPURLResponse, Data) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return dataResponse(request, status: status, data: data, headers: ["Content-Type": "application/json"])
    }

    static func dataResponse(
        _ request: URLRequest,
        status: Int,
        data: Data,
        headers: [String: String] = [:]
    ) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        return (response, data)
    }
}
