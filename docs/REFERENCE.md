# Feature and integration reference

[Project overview](../README.md) · [Development](DEVELOPMENT.md)

## Connection setup

CLIProxyAPI v8.0.0 or later must already be running on your server. Enable remote management with `management.allow-remote: true` (legacy layout: `remote-management.allow-remote`) and configure `management.secret-key` or `MANAGEMENT_PASSWORD`. Use HTTPS for an internet-facing server.

Credentials, live quota calls, OAuth, and model definitions use `/v8/management`. The app reads provider groups, OAuth aliases and exclusions, routing policy, and client keys from `/v8/management/config`.

On first launch, CPA opens its main window on **服务 (Services)**. Click **添加服务… (Add service)** and enter:

- **名称 (Name)**, optional; defaults to the host
- **服务器地址 (Server address)**, for example `https://your-vps.example.com` or `http://127.0.0.1:8317`
- **管理密钥 (Management key)**, the management password
- **自动刷新 (Auto-refresh)**, in minutes: opening the menu bar popover refreshes the service only when its quotas are at least this old. Nothing refreshes on a timer, and the refresh buttons always reload.

The management password is stored in macOS Keychain. You can add more services and switch between them at any time (see **Multiple services**).

## Monitoring and quota semantics

It reads the management API with the configured password, then refreshes each Codex account through:

- `GET /v8/management/credentials`
- `POST /v8/management/requests/api-call`
- Upstream target `https://chatgpt.com/backend-api/wham/usage`

Quota requests follow the management web UI's current contracts and client identities:

- Antigravity uses `retrieveUserQuotaSummary` groups/buckets plus `loadCodeAssist` subscription metadata with the Antigravity Hub user agent, keeping the legacy model-map endpoint as a fallback. Gemini and Claude/GPT groups each report 5h and weekly windows; a full 5h bucket is unusable while its group's weekly limit is exhausted.
- Claude reads usage and profile with the Claude CLI user agent, including the Fable 5 weekly window, the cloud session credit pool, independent dollar balances, and extra usage whether or not it is enabled. Team organizations take precedence over personal plan flags.
- Codex WHAM usage also shows the credit balance (or unlimited credits) and reset credits.
- Kimi lists rolling limits, weekly and monthly totals, and the plan when `/me` returns a valid profile. Kimi.ai accounts use their own coding API host.
- GitHub Copilot shows premium requests for file-backed credentials. The built-in query skips runtime-only credentials and accounts assigned to a quota plugin.
- Google AI Ultra uses the server's `oauth.providers.google-ultra.client-version` for its monthly quota request. A valid reset time confirms zero remaining when the response omits the percentage.
- Devin reads daily and weekly balances from `GetUserStatus` through `/v8/management/requests/api-call`. When live usage is unavailable, the app can display the gateway's last quota observation with its original timestamp. Expired windows stay unknown. Observed balances do not set scheduler cooldowns.
- Grok merges weekly credits with monthly and on-demand billing using the current Grok CLI version; per-product rows are a breakdown of the shared weekly credits, not separate allowances.
- Meta reads the Muse quota endpoint with the credential's persisted `dca:` token (never the LLM key) and keeps only plan, rolling-window, and weekly usage. Missing usage stays unknown.

The menu bar shows the healthy account and channel count over the total. Click it to see one ring per account, grouped by provider. Each ring shows the remaining weekly quota, even when a shorter window such as 5h is also reported. Accounts without a weekly percentage show their first reported percentage instead. A dash means there is no percentage to display.

When all accounts with a provider share a plan, its name appears beside the provider. Mixed groups show the plan below each ring and **未知** for missing plans. Groups with no plan data omit the labels. Hover over a ring or its label to see the account, full plan name, and quota period.

On rings and detail bars, gray shows usage and color shows the remaining balance. A black tick tracks elapsed time from the left edge of a bar or clockwise from twelve o'clock on a ring. If gray extends past the tick, usage is ahead of an even pace. The tick updates every minute when the period and reset time are known and disappears after the window expires.

Click a ring to open its account in the main window, a provider heading to filter the list, or **查看全部账号** to browse all providers. Search by account or plan. The detail pane shows quota windows, reset dates and countdowns, request counts, models, and account information. Refreshing an account also updates its ring.

CLIProxyAPI substitutes `$TOKEN$` on the server for providers that use its inference credential. Copilot and Meta require separate authorization values from the credential file. Those values stay local to the request and are excluded from snapshots.

## Config-based channels on the dashboard (配置渠道)

The overview also groups OpenAI-compatible channels and configured provider keys. A dash represents channels without live quota. Open a channel to inspect its models, sanitized base URL, and configuration source.

## Main window

The menu bar popover is for checking quota. Its **•••** menu opens the main window, checks for updates, or quits CPA. The main window's sidebar holds the current service's **账号 (Accounts)**, **添加账号 (Add account)**, **模型列表 (Models)**, **上游模型路由 (Routing)**, and **API 密钥 (API keys)**, followed by **服务 (Services)** and **软件更新 (Software update)**. The service name at the top of the sidebar switches the service for the whole app.

## Multiple services

The app can connect to multiple CLIProxyAPI services ("号池" / pools) and switch between them instantly. Services are fully independent and never share data.

- The popover title and the top of the main window's sidebar double as switchers: click the current service name to pick another service, or choose **管理服务… (Manage services)** to open **服务 (Services)** in the main window.
- **服务 (Services)** lists every service. Set one as current, edit it, or click **添加服务… (Add service)** to create another. The editor can also delete a service after confirmation. Each service keeps its own endpoint, management password, and refresh interval.
- Each service's management password is stored separately in the macOS Keychain, keyed per service.
- The menu bar shows the healthy/total account and channel ratio for the currently selected service. Switching shows that service's last-loaded data instantly and refreshes it in the background only when it was never loaded or is older than the service's refresh interval.
- Upgrading from a single-service build automatically migrates your existing connection into the first service.

## Account & key management (账号与密钥管理)

Beyond monitoring, the dashboard can manage the connected service directly, so routine account/key chores no longer require the CLIProxyAPI web console.

### Copy an account email (复制邮箱)

Open an account's detail screen, then click the account name at the top (or the **邮箱 / ChatGPT Account ID / 账号标识** rows) to copy that value to the clipboard. A brief "已复制" toast confirms the copy.

### OAuth login (OAuth 登录)

When an account drops its login, re-authorize it without opening the web UI. The flow is browser-independent: copy the authorization link, then either paste the loopback callback or finish the provider's device flow, so you can log in with **any browser**, not just the system default:

1. Open **添加账号 (Add account)** in the main window.
2. Pick a provider. The available options include Codex, Claude, Antigravity, Grok/xAI, Kimi, Kimi.ai, Devin, Meta, GitHub Copilot, and Google AI Ultra.
3. **复制授权链接**, open it in whichever browser you like, and log in.
4. For Codex, Claude, Antigravity, Devin, and Google AI Ultra, copy the full loopback URL from the browser even if the page fails to load. Paste it into the app and click **提交**. For GitHub Copilot, Grok/xAI, Kimi, Kimi.ai, and Meta, complete the device flow in the browser using the displayed code when prompted.

The app requests `/v8/management/oauth/auth-url?provider=<provider>` and polls `/v8/management/oauth/status` until the server confirms completion. Redirect providers use `/v8/management/oauth/callback` to relay your pasted URL. The server performs the token exchange. A login keeps running while you switch to other sections; closing the main window cancels it.

> The loopback callback URL works even when CLIProxyAPI runs on a remote VPS — you're only relaying the URL the provider handed your browser, and the server completes the exchange.

Devin uses `http://127.0.0.1:<server-port>/callback`, so retain the actual callback URL instead of assuming a fixed port. Callbacks must match the current login state; closing or restarting authorization cancels the pending server session.

### Remove an account (移除账号)

Select an account under **账号 (Accounts)** in the main window and click **移除账号…** in its detail header, or right-click the account in the list. After you confirm, the app sends `DELETE /v8/management/credentials?name=<file name>`, as the web UI does. The server deletes the credential file along with any virtual credentials derived from it. The account leaves the list at once, the next account is selected, and the service refreshes, along with the model list and routing sections. Removal cannot be undone; sign in again to restore the account.

Only credential files can be removed. Config-based channels live in `config.yaml`, and runtime-only (virtual) credentials have no file of their own, so neither offers **移除账号…**. If the server no longer has the file, the app says so and resyncs the list.

### API key management (API 密钥)

Open **API 密钥 (API keys)** in the main window to view the current service's API keys.

- **🎲 生成随机密钥并复制** — one click creates a strong random key, saves it, and copies it to the clipboard.
- Add a specific key by typing it and clicking **添加**.
- Copy any key, or delete one (with an inline confirmation).

Keys are masked until you copy them. The app reads `/v8/management/config/access/api-keys` and sends `If-Match` with the current `ETag` when updating the list. If another editor changes the configuration, reload the keys before retrying. Early v8 servers without an `ETag` use single-key `PATCH` and `DELETE` requests to `/v0/management/api-keys`.

### Supported model list (模型列表)

Open **模型列表 (Models)** in the main window to inspect models advertised by the current service using its management key. This is an inventory of account and config-channel models, not a live inference check.

- Models are grouped by provider (Codex, Claude, Gemini, …) and deduplicated across that provider's accounts.
- Each OpenAI-compatible group uses its configured name. Claude, Codex, Gemini, Interactions, Vertex, Grok, and Meta key groups have separate entries.
- The header shows the distinct model count and how many accounts were aggregated.
- Type in the search field to filter by model ID, display name, owner, or provider name.
- Click any model row to copy its model ID — handy when configuring clients that talk to the proxy.
- A `2/3`-style pill flags models only some of a provider's accounts can serve; a note appears if any account's model query failed.
- Where the server returns capability metadata, rows compactly show context/output limits, thinking, multimodal input/output, and Web Search support.

The app lists credentials at `/v8/management/credentials` and queries `/v8/management/credentials/models?name=…` in batches for enabled, available accounts. It reads config channels at `/v8/management/config/api-keys/<provider>`. Individual keys inherit group settings unless overridden. Model resolution applies aliases, exclusions and prefix policy to configured models or the defaults from `/v8/management/routing/model-definitions/<channel>`.

### Upstream model routing (上游模型路由)

Open **上游模型路由 (Routing)** in the main window to inspect the service's routing configuration.

- global `round-robin`, `weighted-round-robin`, or `fill-first` strategy and `force-model-prefix` policy
- OAuth `name → alias` mappings, including `fork` and `force-mapping` flags;
- account-local OAuth aliases, exclusions, prefixes, priorities, Grok official-API mode, proxy, and notes;
- repeated aliases as multi-upstream routing pools instead of silently deduplicating them;
- config-channel prefixes, priorities, base URLs, exclusions, credential counts, and advertised model counts;
- `interactions-api-key` alongside Codex, Claude, Gemini, Vertex, and OpenAI-compatible channels.

The routing view reads `oauth/model-alias`, `oauth/excluded-models`, and `routing` under `/v8/management/config`, along with credential models and provider groups. It extracts account overrides from file-backed credentials and discards the raw file. It removes proxy userinfo, query strings, and fragments before building the snapshot.

## Automatic application updates

The native application checks the public GitHub Releases API for `gaojunbin/CPA_macos` on launch when a check is due, then every six hours. Automatic checking and installation are enabled by default; turn them off under **软件更新 (Software update)** in the main window. Update requests use a separate session and never include service management credentials.

To update manually, choose **检查更新… (Check for updates)** from the popover's **•••** menu or the Software update section. A dialog shows the result and the release notes. **安装更新 (Install update)** downloads, verifies, and installs the release, then relaunches CPA. Closing the dialog cancels a check or download in progress.

Automatic updates download and verify a newer stable release in the background, then install it once the popover and the main window are closed. Either way, CPA exits, replaces its bundle, and relaunches. The installer keeps the previous bundle until the new application acknowledges startup, and restores it if replacement or startup fails. Service profiles and Keychain credentials remain in their existing stores.

Update eligibility requires:

- A stable three-part version such as `v1.4.1`, greater than the installed version; drafts, prereleases, and downgrades are ignored.
- A `CPA-<version>-macOS.zip` asset in that release, with GitHub's SHA-256 `digest` and matching download size.
- Matching bundle identity and embedded version, a valid code signature, the same Developer ID team when the installed app has one, a supported macOS minimum, and the current CPU architecture.
- A native bundle containing the update helper and `CPAUpdateProtocol` metadata, produced by the current packaging script.
- A writable installed `.app` and parent directory. Disk images, App Translocation, source execution, and read-only installations cannot be replaced automatically. Use `/Applications` or `~/Applications` with write access.

GitHub HTTPS and the release asset digest authenticate the repository's download; the default ad-hoc signature verifies bundle integrity, not an independent publisher identity. Developer ID signing and notarization remain separate release steps. The updater does not remove quarantine attributes or request administrator privileges.

Existing versions through 1.3.1 do not contain the updater. Install the first updater-enabled release manually once; subsequent compatible releases can update automatically. The legacy JXA app is outside this update channel.

## First launch

Download the DMG from [GitHub Releases](https://github.com/gaojunbin/CPA_macos/releases/latest), open it, and drag CPA into Applications. The app appears in the menu bar and opens its main window so you can add a service.

Release builds are ad-hoc signed and are not notarized. If macOS blocks first launch, verify that the download came from this repository, then use System Settings > Privacy & Security > Open Anyway.
