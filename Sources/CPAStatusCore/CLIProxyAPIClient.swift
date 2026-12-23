import Foundation
import Security

/// Generates a cryptographically random API key suitable for CLIProxyAPI's `api-keys` list.
/// Format: `<prefix>` + URL-safe base64 of `byteCount` random bytes (e.g. `sk-cpa-…`).
public func generateAPIKey(prefix: String = "sk-cpa-", byteCount: Int = 24) -> String {
    var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let data = status == errSecSuccess ? Data(bytes) : Data(UUID().uuidString.utf8)
    let token = data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return prefix + token
}

public enum PoolClientError: LocalizedError, Sendable {
    case notConfigured
    case invalidBaseURL(String)
    case httpStatus(Int, String)
    case invalidResponse(String)
    case unsupportedServer

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Pool URL and management key are required."
        case let .invalidBaseURL(value):
            return "Invalid pool URL: \(value)"
        case .unsupportedServer:
            return "CLIProxyAPI v8.0.0 or later with the management API enabled is required (/v8/management returned 404)."
        case let .httpStatus(status, body):
            let reason = errorBodySummary(body)
            return reason.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(reason.prefix(180))"
        case let .invalidResponse(message):
            return "Invalid response: \(message)"
        }
    }
}

public struct CLIProxyAPIClient: Sendable {
    public let settings: AppSettings
    public let timeout: TimeInterval
    private let session: URLSession
    private static let antigravityQuotaURLs = [
        "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"
    ]
    private static let antigravityLegacyModelURLs = [
        "https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels",
        "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:fetchAvailableModels",
        "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels"
    ]
    private static let antigravitySubscriptionURL =
        "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
    // Matches the management web UI's Antigravity Hub identity; Cloud Code withholds
    // newer models from clients below Hub 2.23.0.
    private static let antigravityUserAgent = "antigravity/hub/2.23.0 darwin/arm64"
    // cli-chat-proxy rejects Grok CLI versions below 1.0.13 with HTTP 426.
    private static let xaiClientVersion = "1.0.70"
    private static let xaiBillingWeeklyURL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
    private static let xaiBillingMonthlyURL = "https://cli-chat-proxy.grok.com/v1/billing"
    private static let claudeUserAgent = "claude-cli/2.1.280 (external, cli)"
    private static let codexUserAgent =
        "codex-tui/0.149.1 (Mac OS 26.5.2; arm64) iTerm.app/3.6.11 (codex-tui; 0.149.1)"
    private static let metaQuotaURL = "https://api.meta.ai/muse-code/key"

    private static let managementSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    public init(settings: AppSettings, session: URLSession? = nil, timeout: TimeInterval = 45) {
        self.settings = settings
        self.session = session ?? Self.managementSession
        self.timeout = timeout
    }

    public func fetchPoolSnapshot() async throws -> PoolSnapshot {
        // Config-based channels (openai-compatibility / api-key sections) never
        // appear in auth-files; fetch them concurrently and add their own sections.
        async let configChannels = fetchConfigChannelAccounts()
        let (allAuthFiles, details) = try await fetchAuthFilesAndDetails()
        let now = Date()

        let grouped = Dictionary(grouping: allAuthFiles) { auth -> String in
            let info = ProviderCatalog.info(for: auth.normalizedProvider)
            return info.key
        }

        var pools: [ProviderPool] = []
        for (providerKey, files) in grouped {
            try Task.checkCancellation()
            let providerInfo = ProviderCatalog.info(for: providerKey)
            let accounts: [AccountQuota]
            if providerInfo.supportsUsage {
                accounts = await fetchAccountQuotas(files, details: details)
            } else {
                accounts = files.map { AccountQuota(auth: $0, usage: nil, errorMessage: nil, detail: details[$0.id]) }
            }
            // Identical display names must keep their ring positions across concurrent refreshes.
            let sorted = accounts.sorted { left, right in
                let order = left.auth.displayName.localizedCaseInsensitiveCompare(right.auth.displayName)
                if order != .orderedSame { return order == .orderedAscending }
                if left.id != right.id { return left.id < right.id }
                return left.auth.authIndex < right.auth.authIndex
            }
            pools.append(ProviderPool(provider: providerInfo, accounts: sorted, fetchedAt: now))
        }

        let channels = await configChannels.accounts
        let hasPrefixes = channels.contains { $0.auth.prefix?.isEmpty == false }
        let forceModelPrefix = hasPrefixes ? await fetchRoutingPolicy().forcePrefix : false
        let groupedConfig = Dictionary(grouping: channels) { account in
            ProviderCatalog.info(for: account.auth.normalizedProvider).key
        }
        for (providerKey, channelAccounts) in groupedConfig {
            let providerInfo = ProviderCatalog.info(for: providerKey)
            let accounts = channelAccounts.map { account in
                AccountQuota(
                    auth: account.auth,
                    usage: nil,
                    errorMessage: nil,
                    detail: AccountDetail(dict: Self.configDetailDict(for: account)),
                    configModels: account.advertisedModels(forceModelPrefix: forceModelPrefix)
                )
            }
            pools.append(ProviderPool(provider: providerInfo, accounts: accounts, fetchedAt: now))
        }

        pools.sort { lhs, rhs in
            if lhs.provider.priority != rhs.provider.priority {
                return lhs.provider.priority < rhs.provider.priority
            }
            return lhs.provider.displayName.localizedCaseInsensitiveCompare(rhs.provider.displayName) == .orderedAscending
        }

        try Task.checkCancellation()
        return PoolSnapshot(providers: pools, fetchedAt: now)
    }

    /// Minimal detail payload for a config-channel credential so the detail
    /// screen's 账号信息 card has something truthful to show.
    private static func configDetailDict(for account: ConfigChannelAccount) -> [String: Any] {
        var dict: [String: Any] = ["source": "config"]
        if let baseURL = ModelRoutingResolver.sanitizedEndpoint(account.baseURL) {
            dict["note"] = baseURL
        }
        return dict
    }

    public func fetchAuthFiles() async throws -> [AuthFile] {
        try await fetchAuthFilesAndDetails().files
    }

    /// Fetches the auth-files list once, decoding both the typed `AuthFile` list (for the
    /// dashboard) and a lenient `AccountDetail` per account (for the detail view), paired by index.
    private func fetchAuthFilesAndDetails() async throws -> (files: [AuthFile], details: [String: AccountDetail]) {
        guard settings.isConfigured else {
            throw PoolClientError.notConfigured
        }

        let url = try Self.managementURL(baseURL: settings.baseURL, path: "/v8/management/credentials")
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        applyManagementHeaders(to: &request)

        let data: Data
        do {
            data = try await self.data(for: request)
        } catch PoolClientError.httpStatus(let status, _) where status == 404 {
            // Servers before v8.0.0 do not expose the /v8/management routes.
            throw PoolClientError.unsupportedServer
        }
        let files = try JSONDecoder().decode(AuthFilesResponse.self, from: data).files

        var details: [String: AccountDetail] = [:]
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawFiles = root["files"] as? [Any] {
            for (index, raw) in rawFiles.enumerated() where index < files.count {
                guard let dict = raw as? [String: Any] else { continue }
                details[files[index].id] = AccountDetail(dict: dict)
            }
        }
        return (files, details)
    }

    public func fetchModels(for auth: AuthFile) async throws -> [CPAModelDefinition] {
        guard settings.isConfigured else {
            throw PoolClientError.notConfigured
        }
        guard !auth.isDisabled else { return [] }
        // Multiple virtual accounts can share a filename; the server also accepts the unique auth ID.
        let queryName = auth.id.isEmpty ? auth.name : auth.id
        let url = try managementURL(path: "/v8/management/credentials/models", parameter: "name", value: queryName)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        applyManagementHeaders(to: &request)
        let data = try await data(for: request)
        return try JSONDecoder().decode(ModelsResponse.self, from: data).models
    }

    /// Deletes a credential file by name, as the management web UI does. The server also
    /// drops the virtual credentials it derived from that file.
    public func deleteCredential(named name: String) async throws {
        guard settings.isConfigured else {
            throw PoolClientError.notConfigured
        }
        let url = try managementURL(path: "/v8/management/credentials", parameter: "name", value: name)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "DELETE"
        applyManagementHeaders(to: &request)
        _ = try await data(for: request)
    }

    /// Aggregates the models every enabled account can serve into a per-provider snapshot —
    /// the menu bar equivalent of the proxy's `/v1/models`, but reachable with just the
    /// management key. Disabled accounts are skipped because the server drops them from
    /// rotation (their registry model list is empty anyway). Config-based channels
    /// (openai-compatibility and the api-key sections) never appear in the auth-files
    /// list, so they are read from their own config endpoints and merged in.
    public func fetchModelPool() async throws -> ModelPoolSnapshot {
        async let configChannels = fetchConfigChannelAccounts()
        async let routing = fetchRoutingPolicy()
        let files = try await fetchAuthFiles()
        return await buildModelPool(
            files: files, config: await configChannels,
            forceModelPrefix: await routing.forcePrefix
        )
    }

    private func buildModelPool(
        files: [AuthFile], config: ConfigChannelFetch, forceModelPrefix: Bool
    ) async -> ModelPoolSnapshot {
        let authFiles = files.filter { !$0.isDisabled && !$0.unavailable }

        var results: [AuthModelsResult] = []
        let batchSize = 8
        var start = 0
        while start < authFiles.count {
            let batch = Array(authFiles[start..<Swift.min(start + batchSize, authFiles.count)])
            let batchResults = await withTaskGroup(of: AuthModelsResult.self, returning: [AuthModelsResult].self) { group in
                for auth in batch {
                    group.addTask {
                        do {
                            return AuthModelsResult(auth: auth, models: try await self.fetchModels(for: auth))
                        } catch {
                            return AuthModelsResult(auth: auth, models: nil)
                        }
                    }
                }
                var values: [AuthModelsResult] = []
                for await value in group {
                    values.append(value)
                }
                return values
            }
            results.append(contentsOf: batchResults)
            start += batchSize
        }

        results.append(contentsOf: config.accounts.map { account in
            AuthModelsResult(auth: account.auth, models: account.advertisedModels(forceModelPrefix: forceModelPrefix))
        })
        results.append(contentsOf: config.failedSections.map { ConfigChannelSynthesizer.failureResult(providerKey: $0) })
        return ModelPoolAggregator.aggregate(results)
    }

    /// Reads routing strategy, prefix policy, OAuth aliases/exclusions, config-channel
    /// mappings, and the currently advertised model catalog into a compact snapshot.
    public func fetchModelRoutingSnapshot() async throws -> ModelRoutingSnapshot {
        async let authTask = fetchAuthFilesAndDetails()
        async let configTask = fetchConfigChannelAccounts()
        async let aliasesTask = fetchOptionalManagementJSON(path: "/v8/management/config/oauth/model-alias")
        async let excludedTask = fetchOptionalManagementJSON(path: "/v8/management/config/oauth/excluded-models")
        async let routingTask = fetchRoutingPolicy()

        let authResult = try await authTask
        let authFiles = authResult.files
        let routingAuthFiles = authFiles.filter { !$0.isDisabled }
        let downloadableRoutingAuthFiles = routingAuthFiles.filter {
            authResult.details[$0.id]?.runtimeOnly != true
        }
        async let accountOverridesTask = fetchOAuthAccountRoutingOverrides(downloadableRoutingAuthFiles)
        let config = await configTask
        let (strategy, forceModelPrefix) = await routingTask
        let modelPool = await buildModelPool(files: authFiles, config: config, forceModelPrefix: forceModelPrefix)
        let accountOverrides = await accountOverridesTask
        let aliases = OAuthModelRoutingParser.aliases(root: ["oauth-model-alias": await aliasesTask ?? [:]])
        let excluded = OAuthModelRoutingParser.excludedModels(root: ["oauth-excluded-models": await excludedTask ?? [:]])
        var allKeys = Set<String>()
        var authByKey: [String: [AuthFile]] = [:]
        var configByKey: [String: [ConfigChannelAccount]] = [:]
        var routesByKey: [String: [ModelRouteDefinition]] = [:]
        var excludedByKey: [String: [String]] = [:]
        var advertisedByKey: [String: Int] = [:]
        var globalAliasesByKey: [String: [OAuthModelAliasEntry]] = [:]

        for auth in routingAuthFiles {
            let key = Self.canonicalRoutingKey(auth.normalizedProvider)
            authByKey[key, default: []].append(auth)
            allKeys.insert(key)
        }
        for account in config.accounts {
            let key = Self.canonicalRoutingKey(account.auth.normalizedProvider)
            configByKey[key, default: []].append(account)
            allKeys.insert(key)
        }
        for (key, accounts) in configByKey {
            routesByKey[key, default: []].append(contentsOf: ModelRoutingResolver.configRoutes(
                accounts: accounts,
                forceModelPrefix: forceModelPrefix
            ))
        }
        for (rawProvider, entries) in aliases {
            let key = Self.canonicalRoutingKey(rawProvider)
            globalAliasesByKey[key, default: []].append(contentsOf: entries)
            allKeys.insert(key)
        }
        for key in Set(authByKey.keys).union(globalAliasesByKey.keys) {
            routesByKey[key, default: []].append(contentsOf: ModelRoutingResolver.oauthRoutes(
                globalEntries: globalAliasesByKey[key] ?? [],
                auths: authByKey[key] ?? [],
                accountOverrides: accountOverrides,
                forceModelPrefix: forceModelPrefix
            ))
        }
        for (rawProvider, patterns) in excluded {
            let key = Self.canonicalRoutingKey(rawProvider)
            excludedByKey[key, default: []].append(contentsOf: patterns)
            allKeys.insert(key)
        }
        for group in modelPool.providers {
            let key = Self.canonicalRoutingKey(group.provider.key)
            advertisedByKey[key, default: 0] += group.models.count
            allKeys.insert(key)
        }

        let providers = allKeys.compactMap { key -> ProviderRoutingGroup? in
            let auths = authByKey[key] ?? []
            let configs = configByKey[key] ?? []
            let routes = ModelRoutingResolver.deduplicated(routesByKey[key] ?? []).sorted { lhs, rhs in
                let aliasOrder = lhs.publicModelID.localizedCaseInsensitiveCompare(rhs.publicModelID)
                if aliasOrder != .orderedSame { return aliasOrder == .orderedAscending }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            let prefixes = Self.uniqueStrings(
                auths.compactMap {
                    ModelRoutingResolver.effectivePrefix(for: $0, accountOverrides: accountOverrides)
                } + configs.compactMap { $0.auth.prefix }
            )
            let priorities = Array(Set(
                auths.compactMap {
                    ModelRoutingResolver.effectivePriority(for: $0, accountOverrides: accountOverrides)
                } + configs.compactMap { $0.auth.priority }
            )).sorted(by: >)
            let baseURLs = Self.uniqueStrings(configs.compactMap { ModelRoutingResolver.sanitizedEndpoint($0.baseURL) })
            let proxyURLs = Self.uniqueStrings(
                auths.compactMap {
                    ModelRoutingResolver.effectiveProxyURL(for: $0, accountOverrides: accountOverrides)
                } + configs.compactMap { ModelRoutingResolver.sanitizedEndpoint($0.auth.proxyURL) }
            )
            let notes = Self.uniqueStrings(auths.compactMap {
                ModelRoutingResolver.effectiveNote(for: $0, accountOverrides: accountOverrides)
            })
            let mergedExcludedModels = ModelRoutingResolver.mergedExcludedModels(
                global: (excludedByKey[key] ?? []) + configs.flatMap(\.excludedPatterns),
                auths: auths,
                accountOverrides: accountOverrides
            )
            return ProviderRoutingGroup(
                provider: ProviderCatalog.info(for: key),
                accountCount: auths.count + configs.count,
                advertisedModelCount: advertisedByKey[key] ?? 0,
                routes: routes,
                excludedModels: mergedExcludedModels,
                prefixes: prefixes,
                priorities: priorities,
                baseURLs: baseURLs,
                proxyURLs: proxyURLs,
                notes: notes,
                officialAPIAccounts: auths.filter {
                    ModelRoutingResolver.effectiveUsingAPI(for: $0, accountOverrides: accountOverrides) == true
                }.count
            )
        }.sorted { lhs, rhs in
            if lhs.provider.priority != rhs.provider.priority {
                return lhs.provider.priority < rhs.provider.priority
            }
            return lhs.provider.displayName.localizedCaseInsensitiveCompare(rhs.provider.displayName) == .orderedAscending
        }

        return ModelRoutingSnapshot(
            strategy: strategy,
            forceModelPrefix: forceModelPrefix,
            providers: providers,
            failedSections: config.failedSections
        )
    }

    /// Reads the config-based channels (openai-compatibility plus the claude / codex /
    /// gemini / interactions / vertex api-key sections) and synthesizes one account per credential.
    /// Failed sections are reported by name; a 404 (endpoint absent on older servers)
    /// counts as "no such channels".
    public func fetchConfigChannelAccounts() async -> ConfigChannelFetch {
        await withTaskGroup(
            of: (accounts: [ConfigChannelAccount], failedSection: String?).self,
            returning: ConfigChannelFetch.self
        ) { group in
            group.addTask { await self.compatChannelAccounts() }
            for kind in APIKeyChannelKind.allCases {
                group.addTask { await self.apiKeyChannelAccounts(kind: kind) }
            }
            var accounts: [ConfigChannelAccount] = []
            var failedSections: [String] = []
            for await value in group {
                accounts.append(contentsOf: value.accounts)
                if let failed = value.failedSection {
                    failedSections.append(failed)
                }
            }
            return ConfigChannelFetch(accounts: accounts, failedSections: failedSections.sorted())
        }
    }

    private func compatChannelAccounts() async -> (accounts: [ConfigChannelAccount], failedSection: String?) {
        do {
            let root = try await configGroups(
                path: "/v8/management/config/api-keys/openai-compatibility", key: "openai-compatibility"
            )
            return (ConfigChannelSynthesizer.compatAccounts(root: root), nil)
        } catch {
            return ([], Self.isNotFound(error) ? nil : "openai-compatibility")
        }
    }

    private func apiKeyChannelAccounts(kind: APIKeyChannelKind) async -> (accounts: [ConfigChannelAccount], failedSection: String?) {
        do {
            let root = try await configGroups(path: kind.managementPath, key: kind.rawValue)
            let entries = ConfigChannelSynthesizer.apiKeyEntries(kind: kind, root: root)
            guard !entries.isEmpty else { return ([], nil) }
            var staticModels: [CPAModelDefinition] = []
            if entries.contains(where: { $0.overrideModelIDs.isEmpty }) {
                staticModels = (try? await fetchStaticModelDefinitions(channel: kind.definitionsChannel)) ?? []
            }
            return (ConfigChannelSynthesizer.apiKeyAccounts(kind: kind, entries: entries, staticModels: staticModels), nil)
        } catch {
            return ([], Self.isNotFound(error) ? nil : kind.rawValue)
        }
    }

    /// Static default models for a channel (`GET /v8/management/routing/model-definitions/:channel`),
    /// used for api-key entries that don't override `models`.
    public func fetchStaticModelDefinitions(channel: String) async throws -> [CPAModelDefinition] {
        let url = try Self.managementURL(baseURL: settings.baseURL, path: "/v8/management/routing/model-definitions/\(channel)")
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        applyManagementHeaders(to: &request)
        let data = try await data(for: request)
        return try JSONDecoder().decode(ModelsResponse.self, from: data).models
    }

    private func managementData(path: String) async throws -> Data {
        let url = try Self.managementURL(baseURL: settings.baseURL, path: path)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        applyManagementHeaders(to: &request)
        return try await data(for: request)
    }

    private func configGroups(path: String, key: String) async throws -> [String: Any] {
        let data = try await managementData(path: path)
        guard let groups = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PoolClientError.invalidResponse("Invalid configuration groups")
        }
        return [key: groups]
    }

    private func fetchRoutingPolicy() async -> (strategy: String, forcePrefix: Bool) {
        let routing = await fetchOptionalManagementJSON(path: "/v8/management/config/routing")
        return (firstString(routing?["strategy"]) ?? "round-robin", boolValue(routing?["force-model-prefix"]) ?? false)
    }

    private func fetchOptionalManagementJSON(path: String) async -> [String: Any]? {
        guard let data = try? await managementData(path: path) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func canonicalRoutingKey(_ raw: String) -> String {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        switch normalized {
        case "anthropic": return "claude"
        case "grok", "x-ai": return "xai"
        default: return ProviderCatalog.info(for: normalized).key
        }
    }

    private static func uniqueStrings(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { return nil }
            return trimmed
        }
    }

    /// Downloads only route metadata for file-backed OAuth accounts. Each raw
    /// payload is parsed and discarded inside its task; failures are intentionally
    /// omitted so callers fall back to provider-global routing configuration.
    private func fetchOAuthAccountRoutingOverrides(
        _ authFiles: [AuthFile]
    ) async -> [String: OAuthAccountRoutingOverride] {
        let candidates = authFiles.filter { !$0.runtimeOnly && Self.downloadableAuthJSONName($0.name) != nil }
        guard !candidates.isEmpty else { return [:] }

        var overrides: [String: OAuthAccountRoutingOverride] = [:]
        let batchSize = 8
        var start = 0
        while start < candidates.count {
            let batch = Array(candidates[start..<Swift.min(start + batchSize, candidates.count)])
            let results = await withTaskGroup(
                of: (String, OAuthAccountRoutingOverride?).self,
                returning: [(String, OAuthAccountRoutingOverride?)].self
            ) { group in
                for auth in batch {
                    group.addTask {
                        (auth.id, await self.fetchOAuthAccountRoutingOverride(for: auth))
                    }
                }
                var values: [(String, OAuthAccountRoutingOverride?)] = []
                for await value in group {
                    values.append(value)
                }
                return values
            }
            for (authID, override) in results {
                if let override {
                    overrides[authID] = override
                }
            }
            start += batchSize
        }
        return overrides
    }

    private func fetchOAuthAccountRoutingOverride(
        for auth: AuthFile
    ) async -> OAuthAccountRoutingOverride? {
        guard let name = Self.downloadableAuthJSONName(auth.name) else { return nil }
        do {
            let url = try managementURL(path: "/v8/management/credentials/download", parameter: "name", value: name)
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = "GET"
            applyManagementHeaders(to: &request)
            let payload = try await data(for: request)
            return OAuthAuthFileRoutingParser.parse(
                data: payload,
                provider: Self.canonicalRoutingKey(auth.normalizedProvider)
            )
        } catch {
            return nil
        }
    }

    private static func downloadableAuthJSONName(_ filename: String) -> String? {
        let name = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.lowercased().hasSuffix(".json"),
              !name.contains("/"),
              !name.contains("\\")
        else {
            return nil
        }
        return name
    }

    private static func isNotFound(_ error: Error) -> Bool {
        if case let PoolClientError.httpStatus(status, _) = error {
            return status == 404
        }
        return false
    }

    /// Re-fetches live quota for a single account (used by the detail screen's refresh button).
    /// Carries the previously parsed `detail` through unchanged.
    public func refreshUsage(for auth: AuthFile, detail: AccountDetail? = nil) async -> AccountQuota {
        await quota(for: auth, detail: detail)
    }

    private func managementURL(path: String, parameter: String, value: String) throws -> URL {
        let base = try Self.managementURL(baseURL: settings.baseURL, path: path)
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw PoolClientError.invalidBaseURL(settings.baseURL)
        }
        components.queryItems = [URLQueryItem(name: parameter, value: value)]
        // Go decodes an unescaped plus as a space, including in email addresses and typed keys.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw PoolClientError.invalidResponse("invalid management URL") }
        return url
    }

    public static func managementURL(baseURL: String, path: String) throws -> URL {
        let raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw PoolClientError.invalidBaseURL(baseURL)
        }

        let candidate = raw.contains("://") ? raw : "https://\(raw)"
        guard var components = URLComponents(string: candidate),
              components.scheme != nil,
              components.host != nil
        else {
            throw PoolClientError.invalidBaseURL(baseURL)
        }

        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = "/" + [basePath, suffix].filter { !$0.isEmpty }.joined(separator: "/")
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw PoolClientError.invalidBaseURL(baseURL)
        }
        return url
    }

    private func fetchAccountQuotas(_ authFiles: [AuthFile], details: [String: AccountDetail]) async -> [AccountQuota] {
        guard !authFiles.isEmpty else {
            return []
        }

        var output: [AccountQuota] = []
        let batchSize = 8
        var start = 0
        while start < authFiles.count && !Task.isCancelled {
            let batch = Array(authFiles[start..<Swift.min(start + batchSize, authFiles.count)])
            let results = await withTaskGroup(of: AccountQuota.self, returning: [AccountQuota].self) { group in
                for auth in batch {
                    let detail = details[auth.id]
                    group.addTask {
                        await quota(for: auth, detail: detail)
                    }
                }
                var values: [AccountQuota] = []
                for await value in group {
                    values.append(value)
                }
                return values
            }
            output.append(contentsOf: results)
            start += batchSize
        }

        return output
    }

    private func quota(for auth: AuthFile, detail: AccountDetail? = nil) async -> AccountQuota {
        if auth.isDisabled || !auth.supportsLiveQuota {
            return AccountQuota(auth: auth, usage: nil, errorMessage: nil, detail: detail)
        }
        if auth.authIndex.isEmpty {
            return AccountQuota(auth: auth, usage: nil, errorMessage: "missing auth_index", detail: detail)
        }

        do {
            let usage = try await fetchUsage(auth: auth)
            return AccountQuota(auth: auth, usage: usage, errorMessage: nil, detail: detail)
        } catch {
            return AccountQuota(auth: auth, usage: auth.isDevin ? detail?.devinQuota?.usage() : nil, errorMessage: error.userMessage, detail: detail)
        }
    }

    private func fetchUsage(auth: AuthFile) async throws -> UsageSnapshot {
        if auth.providerKey == "google-ultra" {
            return try await fetchGoogleUltraUsage(index: auth.authIndex)
        }
        if auth.providerKey == "copilot" {
            return try await fetchCopilotUsage(name: auth.name, index: auth.authIndex)
        }
        if auth.isDevin {
            return try await fetchDevinUsage(auth: auth)
        }
        if auth.isAntigravity {
            return try await fetchAntigravityUsage(auth: auth)
        }
        if auth.isClaude {
            return try await fetchClaudeUsage(auth: auth)
        }
        if auth.isKimi {
            return try await fetchKimiUsage(auth: auth)
        }
        if auth.isXAI {
            return try await fetchXAIUsage(auth: auth)
        }
        if auth.isMeta {
            return try await fetchMetaUsage(auth: auth)
        }
        return try await fetchWhamUsage(auth: auth)
    }

    private func fetchWhamUsage(auth: AuthFile) async throws -> UsageSnapshot {
        var headers = [
            "Authorization": "Bearer $TOKEN$",
            "Accept": "application/json",
            "Content-Type": "application/json",
            "User-Agent": Self.codexUserAgent
        ]
        if let accountID = auth.accountID, !accountID.isEmpty {
            headers["ChatGPT-Account-Id"] = accountID
        }

        let usagePayload = APICallRequest(
            authIndex: auth.authIndex,
            method: "GET",
            url: "https://chatgpt.com/backend-api/wham/usage",
            header: headers,
            data: nil
        )
        var resetHeaders = headers
        resetHeaders["OpenAI-Beta"] = "codex-1"
        resetHeaders["Originator"] = "Codex Desktop"
        let resetPayload = APICallRequest(
            authIndex: auth.authIndex,
            method: "GET",
            url: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits",
            header: resetHeaders,
            data: nil
        )

        async let usageTask = fetchAPICallEnvelope(payload: usagePayload)
        async let resetTask = fetchOptionalAPICallEnvelope(payload: resetPayload)
        let usageEnvelope = try await usageTask
        let resetEnvelope = await resetTask

        guard (200..<300).contains(usageEnvelope.statusCode) else {
            throw PoolClientError.httpStatus(usageEnvelope.statusCode, usageEnvelope.body)
        }
        var usageObject = Self.jsonObject(from: usageEnvelope.body) ?? [:]
        if let resetEnvelope,
           (200..<300).contains(resetEnvelope.statusCode),
           let resetObject = Self.jsonObject(from: resetEnvelope.body) {
            usageObject["rate_limit_reset_credits"] = resetObject
        }
        if let snapshot = UsageParser.parse(try jsonString(usageObject)) {
            return snapshot
        }
        throw PoolClientError.invalidResponse("empty Codex quota")
    }

    private func fetchAntigravityUsage(auth: AuthFile) async throws -> UsageSnapshot {
        guard let projectID = await antigravityProjectID(for: auth) else {
            throw PoolClientError.invalidResponse("missing Antigravity project_id")
        }
        let payloadBody = try jsonString(["project": projectID])
        let headers = [
            "Authorization": "Bearer $TOKEN$",
            "Content-Type": "application/json",
            "User-Agent": Self.antigravityUserAgent
        ]

        async let subscriptionTask = fetchAntigravitySubscription(auth: auth, headers: headers)
        var lastError: Error?
        var summary = UsageParser.AntigravityGroups()
        var sawSuccessfulResponse = false

        for url in Self.antigravityQuotaURLs {
            try Task.checkCancellation()
            let payload = APICallRequest(
                authIndex: auth.authIndex,
                method: "POST",
                url: url,
                header: headers,
                data: payloadBody
            )

            do {
                let envelope = try await fetchAPICallEnvelope(payload: payload)
                guard (200..<300).contains(envelope.statusCode) else {
                    lastError = PoolClientError.httpStatus(envelope.statusCode, envelope.body)
                    continue
                }

                sawSuccessfulResponse = true
                guard let groups = Self.jsonObject(from: envelope.body)?["groups"] as? [Any] else { continue }
                summary.append(groups)
                if summary.hasGemini { break }
            } catch {
                lastError = error
            }
        }

        let snapshot = await UsageParser.antigravitySummary(groups: summary.groups, subscription: subscriptionTask)
        if sawSuccessfulResponse && snapshot.hasQuotaSignal { return snapshot }

        // Older CLIProxyAPI deployments and cached management panels still use the
        // model-map endpoint. Keep it as a compatibility fallback after the current
        // summary endpoint has been attempted.
        for url in Self.antigravityLegacyModelURLs {
            try Task.checkCancellation()
            let payload = APICallRequest(
                authIndex: auth.authIndex,
                method: "POST",
                url: url,
                header: headers,
                data: payloadBody
            )
            do {
                let envelope = try await fetchAPICallEnvelope(payload: payload)
                guard (200..<300).contains(envelope.statusCode) else {
                    lastError = PoolClientError.httpStatus(envelope.statusCode, envelope.body)
                    continue
                }
                sawSuccessfulResponse = true
                if let snapshot = UsageParser.parse(envelope.body), snapshot.hasQuotaSignal {
                    return snapshot
                }
            } catch {
                lastError = error
            }
        }

        if sawSuccessfulResponse {
            return snapshot
        }

        throw lastError ?? PoolClientError.invalidResponse("empty Antigravity model quota")
    }

    private func fetchAntigravitySubscription(
        auth: AuthFile,
        headers: [String: String]
    ) async -> [String: Any]? {
        let body = try? jsonString(["metadata": ["ideType": "ANTIGRAVITY"]])
        let payload = APICallRequest(
            authIndex: auth.authIndex,
            method: "POST",
            url: Self.antigravitySubscriptionURL,
            header: headers,
            data: body
        )
        guard let envelope = try? await fetchAPICallEnvelope(payload: payload),
              (200..<300).contains(envelope.statusCode)
        else {
            return nil
        }
        guard let root = Self.jsonObject(from: envelope.body) else { return nil }
        let paidTier = firstDictionary(root["paidTier"], root["paid_tier"])
        let currentTier = firstDictionary(root["currentTier"], root["current_tier"])
        let tier = (firstString(paidTier?["id"]) == nil ? currentTier : paidTier) ?? [:]
        let tierID = firstString(tier["id"])
        let plan: String
        switch tierID?.lowercased() {
        case "free-tier": plan = "free"
        case "g1-pro-tier": plan = "pro"
        case "g1-ultra-tier": plan = "ultra"
        case "g1-ultra-lite-tier": plan = "ultra-lite"
        default: plan = "unknown"
        }
        var normalized: [String: Any] = ["plan": plan]
        if let tierID { normalized["tierId"] = tierID }
        if let tierName = firstString(tier["name"]) { normalized["tierName"] = tierName }
        if let paidTier { normalized["paidTier"] = paidTier }
        return normalized
    }

    private func fetchClaudeUsage(auth: AuthFile) async throws -> UsageSnapshot {
        var headers = [
            "Authorization": "Bearer $TOKEN$",
            "Content-Type": "application/json",
            "User-Agent": Self.claudeUserAgent,
            "anthropic-beta": "oauth-2025-04-20"
        ]
        let profileHeaders = headers
        headers["Accept"] = "application/json"
        let usagePayload = APICallRequest(
            authIndex: auth.authIndex,
            method: "GET",
            url: "https://api.anthropic.com/api/oauth/usage",
            header: headers,
            data: nil
        )
        let profilePayload = APICallRequest(
            authIndex: auth.authIndex,
            method: "GET",
            url: "https://api.anthropic.com/api/oauth/profile",
            header: profileHeaders,
            data: nil
        )
        async let usageTask = fetchAPICallEnvelope(payload: usagePayload)
        async let profileTask = fetchOptionalAPICallEnvelope(payload: profilePayload)
        let usageEnvelope = try await usageTask
        let profileEnvelope = await profileTask
        guard (200..<300).contains(usageEnvelope.statusCode) else {
            throw PoolClientError.httpStatus(usageEnvelope.statusCode, usageEnvelope.body)
        }

        let usageObject = Self.jsonObject(from: usageEnvelope.body) ?? [:]
        let profileObject = profileEnvelope.flatMap { envelope -> [String: Any]? in
            guard (200..<300).contains(envelope.statusCode) else {
                return nil
            }
            return Self.jsonObject(from: envelope.body)
        }
        let body = try jsonString([
            "_provider": "claude",
            "usage": usageObject,
            "profile": profileObject ?? [:]
        ])
        if let snapshot = UsageParser.parse(body) {
            return snapshot
        }
        throw PoolClientError.invalidResponse("empty Claude quota")
    }

    private func fetchGoogleUltraUsage(index: String) async throws -> UsageSnapshot {
        let path = "/v8/management/config/oauth/providers/google-ultra/client-version"
        let data = try await managementData(path: path)
        guard let version = try? JSONDecoder().decode(String.self, from: data),
              !version.trimmingCharacters(in: .whitespaces).isEmpty,
              version.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PoolClientError.invalidResponse("Google AI Ultra 缺少客户端版本")
        }
        let envelope = try await fetchAPICallEnvelope(payload: APICallRequest(
            authIndex: index, method: "GET",
            url: "https://generativelanguage.googleapis.com/v1alpha:getUsagePerUserQuota",
            header: ["Authorization": "Bearer $TOKEN$", "Accept": "application/json",
                     "User-Agent": version, "x-goog-api-client": version], data: nil
        ))
        guard (200..<300).contains(envelope.statusCode), let root = Self.jsonObject(from: envelope.body),
              let usage = UsageParser.googleUltra(root) else {
            throw PoolClientError.invalidResponse("无法读取 Google AI Ultra 额度")
        }
        return usage
    }

    private func fetchCopilotUsage(name: String, index: String) async throws -> UsageSnapshot {
        // The GitHub account endpoint requires the OAuth token, not the inference token.
        // Keep it local to this call and suppress transport errors containing response bodies.
        guard let body = try? await downloadAuthFile(named: name),
              let credential = Self.jsonObject(from: body), credential["type"] as? String == "copilot",
              let token = credential["refresh_token"] as? String, !token.isEmpty,
              token.range(of: #"\A[A-Za-z0-9._~-]+\z"#, options: .regularExpression) != nil,
              let envelope = try? await fetchAPICallEnvelope(payload: APICallRequest(
                authIndex: index, method: "GET", url: "https://api.github.com/copilot_internal/user",
                header: ["Authorization": "Bearer \(token)", "User-Agent": "copilot/1.0.114",
                         "Accept": "application/json"], data: nil
              )),
              (200..<300).contains(envelope.statusCode), let root = Self.jsonObject(from: envelope.body),
              let usage = UsageParser.copilot(root) else {
            throw PoolClientError.invalidResponse("无法读取 GitHub Copilot 额度")
        }
        return usage
    }

    private func fetchDevinUsage(auth: AuthFile) async throws -> UsageSnapshot {
        let metadata = [
            "ideName": "chisel", "ideVersion": "3000.10.21", "apiKey": "$TOKEN$",
            "locale": "en", "os": "darwin", "extensionVersion": "3000.10.21", "clientName": "chisel"
        ]
        let envelope = try await fetchAPICallEnvelope(payload: APICallRequest(
            authIndex: auth.authIndex, method: "POST",
            url: "https://server.codeium.com/exa.seat_management_pb.SeatManagementService/GetUserStatus",
            header: ["Content-Type": "application/json", "Connect-Protocol-Version": "1"],
            data: try jsonString(["metadata": metadata])
        ))
        guard (200..<300).contains(envelope.statusCode), let root = Self.jsonObject(from: envelope.body),
              let usage = UsageParser.devin(root) else {
            throw PoolClientError.invalidResponse("无法读取 Devin 额度")
        }
        return usage
    }

    private func fetchKimiUsage(auth: AuthFile) async throws -> UsageSnapshot {
        guard let base = await kimiBaseURL(name: auth.name, provider: auth.providerKey) else {
            throw PoolClientError.invalidResponse("无法确定 Kimi 额度域名")
        }
        let index = auth.authIndex
        let envelope = try await fetchAPICallEnvelope(payload: APICallRequest(
            authIndex: index, method: "GET", url: base + "/usages",
            header: ["Authorization": "Bearer $TOKEN$"], data: nil
        ))
        guard (200..<300).contains(envelope.statusCode),
              let usage = Self.jsonObject(from: envelope.body) else {
            throw PoolClientError.invalidResponse("无法读取 Kimi 额度")
        }
        let plan = await kimiPlanName(base: base, index: index)
        guard let snapshot = UsageParser.parseKimiPayload(usage, planName: plan) else {
            throw PoolClientError.invalidResponse("Kimi 额度数据无效")
        }
        return snapshot
    }

    /// Use credential metadata only to select one of the two trusted coding hosts.
    private func kimiBaseURL(name: String, provider: String) async -> String? {
        guard let body = try? await downloadAuthFile(named: name),
              let file = Self.jsonObject(from: body) else { return nil }
        let ai = "https://api.kimi.ai/coding/v1"
        let com = "https://api.kimi.com/coding/v1"
        func domain(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
            if ["ai", "kimi-ai", "kimi.ai"].contains(value) || value.hasSuffix(".kimi.ai") { return ai }
            if ["com", "kimi", "kimi.com"].contains(value) || value.hasSuffix(".kimi.com") { return com }
            return nil
        }
        if let explicit = firstString(file["domain"] as? String) { return domain(explicit) ?? com }
        if let raw = (file["base_url"] ?? file["base-url"]) as? String,
           let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() {
            if host == "kimi.ai" || host.hasSuffix(".kimi.ai") { return ai }
            if host == "kimi.com" || host.hasSuffix(".kimi.com") { return com }
        }
        return domain(file["type"] as? String) ?? domain(provider)
    }

    private func kimiPlanName(base: String, index: String) async -> String? {
        let payload = APICallRequest(
            authIndex: index, method: "GET", url: base + "/me",
            header: ["Authorization": "Bearer $TOKEN$", "Accept": "application/json"], data: nil
        )
        guard let result = try? await fetchAPICallEnvelope(payload: payload, requestTimeout: 8),
              (200..<300).contains(result.statusCode), let profile = Self.jsonObject(from: result.body),
              firstString(profile["user_id"] as? String) != nil else { return nil }
        return firstString(profile["user_level_name"] as? String)
    }

    /// Meta's quota endpoint takes the persisted DCA token, not the LLM key behind `$TOKEN$`.
    /// The token and the response body stay request-local: errors never include the body,
    /// which can echo the API key and profile data.
    private func fetchMetaUsage(auth: AuthFile) async throws -> UsageSnapshot {
        guard let body = try? await downloadAuthFile(named: auth.name),
              let dcaToken = Self.metaDCAToken(fromAuthFileBody: body)
        else {
            throw PoolClientError.invalidResponse("missing Meta dca_token")
        }
        let payload = APICallRequest(
            authIndex: auth.authIndex,
            method: "POST",
            url: Self.metaQuotaURL,
            header: [
                "Accept": "application/json",
                "Content-Type": "application/json",
                "Authorization": "Bearer \(dcaToken)",
                "x-api-version": "1.0.0"
            ],
            data: "{}"
        )
        let envelope = try await fetchAPICallEnvelope(payload: payload)
        guard (200..<300).contains(envelope.statusCode) else {
            throw PoolClientError.httpStatus(envelope.statusCode, "Meta quota request failed")
        }
        guard let response = Self.jsonObject(from: envelope.body) else {
            throw PoolClientError.invalidResponse("invalid Meta quota response")
        }
        var quota: [String: Any] = [:]
        quota["subs_usage"] = response["subs_usage"]
        quota["subs_tier_name"] = response["subs_tier_name"]
        guard let snapshot = UsageParser.parse(try jsonString(["_provider": "meta", "quota": quota])) else {
            throw PoolClientError.invalidResponse("invalid Meta quota response")
        }
        return snapshot
    }

    private func fetchXAIUsage(auth: AuthFile) async throws -> UsageSnapshot {
        var headers = [
            "Authorization": "Bearer $TOKEN$",
            "x-xai-token-auth": "xai-grok-cli",
            "x-grok-client-version": Self.xaiClientVersion,
            "Accept": "*/*",
            "User-Agent": "grok-pager/\(Self.xaiClientVersion) grok-shell/\(Self.xaiClientVersion) (macos; aarch64)"
        ]
        if let userID = await xaiUserID(for: auth) {
            headers["x-userid"] = userID
        }

        let weeklyPayload = APICallRequest(
            authIndex: auth.authIndex,
            method: "GET",
            url: Self.xaiBillingWeeklyURL,
            header: headers,
            data: nil
        )
        let monthlyPayload = APICallRequest(
            authIndex: auth.authIndex,
            method: "GET",
            url: Self.xaiBillingMonthlyURL,
            header: headers,
            data: nil
        )
        async let weeklyTask = fetchOptionalAPICallEnvelope(payload: weeklyPayload)
        async let monthlyTask = fetchOptionalAPICallEnvelope(payload: monthlyPayload)
        let weeklyEnvelope = await weeklyTask
        let monthlyEnvelope = await monthlyTask

        let weeklyObject = weeklyEnvelope.flatMap { envelope in
            (200..<300).contains(envelope.statusCode) ? Self.jsonObject(from: envelope.body) : nil
        }
        let monthlyObject = monthlyEnvelope.flatMap { envelope in
            (200..<300).contains(envelope.statusCode) ? Self.jsonObject(from: envelope.body) : nil
        }
        guard weeklyObject != nil || monthlyObject != nil else {
            let failed = weeklyEnvelope ?? monthlyEnvelope
            throw PoolClientError.httpStatus(failed?.statusCode ?? 502, failed?.body ?? "empty Grok billing response")
        }
        let combined: [String: Any] = [
            "_provider": "xai",
            "weekly": weeklyObject ?? [:],
            "monthly": monthlyObject ?? [:]
        ]
        if let snapshot = UsageParser.parse(try jsonString(combined)), snapshot.hasQuotaSignal {
            return snapshot
        }
        throw PoolClientError.invalidResponse("empty Grok quota")
    }

    private func fetchOptionalAPICallEnvelope(payload: APICallRequest) async -> APICallEnvelope? {
        try? await fetchAPICallEnvelope(payload: payload)
    }

    private func fetchAPICallEnvelope(
        payload: APICallRequest, requestTimeout: TimeInterval? = nil
    ) async throws -> APICallEnvelope {
        var request = URLRequest(
            url: try Self.managementURL(baseURL: settings.baseURL, path: "/v8/management/requests/api-call"),
            timeoutInterval: requestTimeout ?? timeout
        )
        request.httpMethod = "POST"
        applyManagementHeaders(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)

        var lastError: Error?
        for attempt in 1...2 {
            do {
                let data = try await data(for: request)
                return try decodeAPICallEnvelope(data)
            } catch {
                lastError = error
                if requestTimeout != nil || attempt == 2 || !shouldRetry(error: error) {
                    break
                }
                try await Task.sleep(nanoseconds: 700_000_000)
            }
        }
        throw lastError ?? PoolClientError.invalidResponse("empty quota response")
    }

    private func antigravityProjectID(for auth: AuthFile) async -> String? {
        if let projectID = auth.projectID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !projectID.isEmpty {
            return projectID
        }
        if !auth.runtimeOnly, let body = try? await downloadAuthFile(named: auth.name),
           let projectID = Self.projectID(fromAuthFileBody: body) {
            return projectID
        }
        return nil
    }

    private func xaiUserID(for auth: AuthFile) async -> String? {
        guard !auth.runtimeOnly, let body = try? await downloadAuthFile(named: auth.name),
              let data = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return firstNonEmpty(
            firstString(root["sub"]),
            firstString(root["subject"]),
            firstString(root["user_id"]),
            firstString(root["userId"]),
            firstString(nested(root, "oauth", "sub")),
            firstString(nested(root, "user", "sub")),
            firstString(nested(root, "user", "id"))
        )
    }

    private func downloadAuthFile(named name: String) async throws -> String {
        guard let trimmed = Self.downloadableAuthJSONName(name) else {
            throw PoolClientError.invalidResponse("invalid credential filename")
        }
        let url = try managementURL(path: "/v8/management/credentials/download", parameter: "name", value: trimmed)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        applyManagementHeaders(to: &request)
        let data = try await data(for: request)
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func projectID(fromAuthFileBody body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return firstNonEmpty(
            firstString(root["project_id"]),
            firstString(root["projectId"]),
            firstString(nested(root, "installed", "project_id")),
            firstString(nested(root, "installed", "projectId")),
            firstString(nested(root, "web", "project_id")),
            firstString(nested(root, "web", "projectId"))
        )
    }

    /// Only the persisted `dca:` token is accepted; the LLM API key is never a fallback.
    static func metaDCAToken(fromAuthFileBody body: String) -> String? {
        guard let token = firstString(jsonObject(from: body)?["dca_token"]),
              token.range(of: #"^dca:\S+$"#, options: .regularExpression) != nil
        else {
            return nil
        }
        return token
    }

    private static func jsonObject(from body: String) -> [String: Any]? {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return object
    }

    private func jsonString(_ object: [String: String]) throws -> String {
        try jsonString(object as [String: Any])
    }

    private func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let string = String(data: data, encoding: .utf8) else {
            throw PoolClientError.invalidResponse("failed to encode JSON payload")
        }
        return string
    }

    private func data(for request: URLRequest) async throws -> Data {
        try await response(for: request).0
    }

    private func response(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PoolClientError.invalidResponse("missing HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw PoolClientError.httpStatus(http.statusCode, body)
        }
        return (data, http)
    }

    private func applyManagementHeaders(to request: inout URLRequest) {
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer \(settings.managementKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.setValue("CPAStatusBar/1.0", forHTTPHeaderField: "User-Agent")
    }

    private func shouldRetry(error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return [
            "timed out",
            "timeout",
            "request failed",
            "bad gateway",
            "service unavailable",
            "gateway timeout",
            "connection reset",
            "network connection was lost"
        ].contains { message.contains($0) }
    }

    private func decodeAPICallEnvelope(_ data: Data) throws -> APICallEnvelope {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PoolClientError.invalidResponse("api-call did not return a JSON object")
        }
        guard let statusCode = intValue(firstValue(object["status_code"], object["statusCode"])) else {
            throw PoolClientError.invalidResponse("api-call response missing status_code")
        }
        let body = bodyString(firstValue(object["body"], object["data"]) ?? "")
        return APICallEnvelope(statusCode: statusCode, body: body)
    }

    private func intValue(_ value: Any?) -> Int? {
        if let value = value as? Int {
            return value
        }
        if let value = value as? NSNumber {
            return value.intValue
        }
        if let value = value as? String {
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private func bodyString(_ value: Any) -> String {
        if let value = value as? String {
            return value
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let string = String(data: data, encoding: .utf8) {
            return string
        }
        return String(describing: value)
    }
}

private struct APICallRequest: Encodable {
    let authIndex: String
    let method: String
    let url: String
    let header: [String: String]
    let data: String?

    private enum CodingKeys: String, CodingKey {
        case authIndex = "auth_index"
        case method
        case url
        case header
        case data
    }
}

private struct APICallEnvelope {
    let statusCode: Int
    let body: String
}

// MARK: - OAuth login & API key management
//
// These live in the same file as `CLIProxyAPIClient` so they can reuse its private request
// helpers (`applyManagementHeaders`, `data(for:)`). The management server performs the actual
// token exchange and persistence; the client polls every flow and only relays callbacks for
// redirect-based providers.
public extension CLIProxyAPIClient {
    /// Requests an authorization URL and opaque session state for the given provider.
    /// Note: `is_webui` is intentionally omitted — the server would otherwise spin up its own
    /// loopback forwarder. Redirect providers are completed by a manually pasted callback URL,
    /// while device providers are completed by server-side polling.
    func requestOAuthURL(for provider: OAuthProvider) async throws -> OAuthAuthURL {
        guard settings.isConfigured else { throw PoolClientError.notConfigured }
        let url = try managementURL(path: "/v8/management/oauth/auth-url", parameter: "provider", value: provider.authProvider)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        applyManagementHeaders(to: &request)
        let data = try await data(for: request)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PoolClientError.invalidResponse("auth-url response was not JSON")
        }
        guard let authURL = firstString(object["url"]),
              let components = URLComponents(string: authURL), components.scheme == "https", components.host != nil,
              let sessionState = firstString(object["state"]), !sessionState.isEmpty else {
            throw PoolClientError.invalidResponse(firstString(object["error"]) ?? "auth-url response missing url")
        }
        return OAuthAuthURL(
            url: authURL,
            state: sessionState,
            flow: firstString(object["flow"]),
            userCode: firstString(firstValue(object["user_code"], object["userCode"])),
            expiresIn: intValue(firstValue(object["expires_in"], object["expiresIn"]))
        )
    }

    /// Relays a captured authorization `code` + `state` to the management server.
    func submitOAuthCallback(provider: String, code: String, state: String) async throws {
        try await postOAuthCallback(body: ["provider": provider, "code": code, "state": state])
    }

    /// Relays a full redirect URL (manual paste fallback); the server extracts `code`/`state`.
    func submitOAuthCallback(provider: String, redirectURL: String, state: String) async throws {
        try validateOAuthCallback(redirectURL, state: state)
        var body: [String: Any] = ["provider": provider, "redirect_url": redirectURL]
        if !state.isEmpty { body["state"] = state }
        try await postOAuthCallback(body: body)
    }

    private func postOAuthCallback(body: [String: Any]) async throws {
        let url = try Self.managementURL(baseURL: settings.baseURL, path: "/v8/management/oauth/callback")
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        applyManagementHeaders(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await data(for: request)
    }

    /// Polls `/v8/management/oauth/status` for one tick.
    func pollOAuthStatus(state: String) async throws -> OAuthStatus {
        let url = try managementURL(path: "/v8/management/oauth/status", parameter: "state", value: state)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        applyManagementHeaders(to: &request)
        let data = try await data(for: request)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        switch (firstString(object["status"]) ?? "").lowercased() {
        case "ok":
            return .ok
        case "error":
            return .error(firstString(object["error"]) ?? "授权失败")
        default:
            return .wait
        }
    }

    func cancelOAuthSession(state: String) async throws {
        guard !state.isEmpty else { return }
        let url = try managementURL(path: "/v8/management/oauth/session", parameter: "state", value: state)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "DELETE"
        applyManagementHeaders(to: &request)
        _ = try await data(for: request)
    }

    private static let apiKeysPath = "/v8/management/config/access/api-keys"

    func fetchAPIKeys() async throws -> [String] {
        try await apiKeyList().keys
    }

    func addAPIKey(_ key: String) async throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PoolClientError.invalidResponse("API 密钥不能为空") }
        try await setAPIKey(trimmed, present: true)
    }

    func deleteAPIKey(_ key: String) async throws {
        try await setAPIKey(key, present: false)
    }

    private func readConfig(_ path: String) async throws -> (Data, HTTPURLResponse) {
        guard settings.isConfigured else { throw PoolClientError.notConfigured }
        let url = try Self.managementURL(baseURL: settings.baseURL, path: path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        applyManagementHeaders(to: &request)
        return try await response(for: request)
    }

    private func apiKeyList() async throws -> (keys: [String], etag: String?) {
        do {
            let (data, response) = try await readConfig(Self.apiKeysPath)
            let keys = try JSONDecoder().decode([String]?.self, from: data) ?? []
            return (keys, response.value(forHTTPHeaderField: "ETag"))
        } catch PoolClientError.httpStatus(404, _) {
            // An omitted key list has no ETag. Read the parent document to create it safely.
            struct Config: Decodable {
                struct Access: Decodable {
                    let keys: [String]?
                    enum CodingKeys: String, CodingKey { case keys = "api-keys" }
                }
                let access: Access?
            }
            let (data, response) = try await readConfig("/v8/management/config")
            let keys = try JSONDecoder().decode(Config.self, from: data).access?.keys ?? []
            return (keys, response.value(forHTTPHeaderField: "ETag"))
        }
    }

    private func setAPIKey(_ key: String, present: Bool) async throws {
        let (keys, etag) = try await apiKeyList()
        guard keys.contains(key) != present else { return }
        // Early v8 releases have no conditional writes. Keep their atomic single-key operations.
        guard let etag, !etag.isEmpty else {
            if present { try await appendLegacyAPIKey(key) }
            else { try await removeLegacyAPIKey(key) }
            return
        }
        let updated = present ? keys + [key] : keys.filter { $0 != key }
        let url = try Self.managementURL(baseURL: settings.baseURL, path: Self.apiKeysPath)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        applyManagementHeaders(to: &request)
        request.httpMethod = "PUT"
        request.setValue(etag, forHTTPHeaderField: "If-Match")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(updated)
        _ = try await data(for: request)
    }

    private func appendLegacyAPIKey(_ trimmed: String) async throws {
        let url = try Self.managementURL(baseURL: settings.baseURL, path: "/v0/management/api-keys")
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "PATCH"
        applyManagementHeaders(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["old": trimmed, "new": trimmed])
        _ = try await data(for: request)
    }

    private func removeLegacyAPIKey(_ key: String) async throws {
        let url = try managementURL(path: "/v0/management/api-keys", parameter: "value", value: key)
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "DELETE"
        applyManagementHeaders(to: &request)
        _ = try await data(for: request)
    }
}
