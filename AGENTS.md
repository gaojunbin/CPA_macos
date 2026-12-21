# CPA macOS agent instructions

Native macOS menu bar client (Swift Package Manager, Swift 5 language mode, macOS 13+).

## Scope and working rules

- This is a native client for remotely deployed CLIProxyAPI. Do not add Docker or embed the proxy server.
- Treat `../CLIProxyAPI` as a read-only upstream reference: do not edit, fetch, pull, checkout, or build into that directory during client compatibility work.
- Compatibility sync includes current upstream built-in provider additions, their account/model information, and native authorization flows. Keep quota semantics aligned with upstream; do not invent availability or expand into unrelated plugin/Home administration.
- Communicate with the user in Chinese. Write code, comments, documentation, branches, and commit messages in English. Preserve the existing Chinese product UI.
- Keep functions focused and use the existing directory structure. Do not introduce version-suffixed replacements or commented-out code.
- Keep temporary scripts, build output, and logs under `/tmp`; do not commit one-off validation scripts.
- Preserve service profiles, per-service Keychain isolation, and existing settings. Edit symlinked configuration files in place.
- Management credentials and downloaded auth JSON must never appear in logs, fixtures, docs, or persisted snapshots. Use synthetic credentials for tests.

## Compatibility workflow

1. Read [CPA_SYNC.md](CPA_SYNC.md) for the last synced CLIProxyAPI and management web UI commits, then diff both upstream repositories from there.
2. Inspect all working trees before changes. Compare the recorded upstream commit with the local upstream HEAD; do not assume the cloud deployment runs either version.
3. Check existing endpoints against upstream `internal/api/server_management_v8.go`, `internal/api/server_management.go`, `docs/management-api-v8.md`, and `internal/api/handlers/management/`. Check config model resolution against `sdk/cliproxy/service_models.go` and field names against `internal/config/` and `internal/registry/`. Compare live quota request contracts with the current management web UI (`router-for-me/Cli-Proxy-API-Management-Center`).
4. Use `/v8/management` for operational endpoints and its grouped `config` tree for provider keys, OAuth settings, routing, and client API keys. Use `If-Match` for client key writes when the server returns an `ETag`. Only early v8 servers without an `ETag` need single-key operations on `/v0/management/api-keys`. Servers before v8.0.0 are unsupported. Preserve `Authorization: Bearer <management-key>`, `auth_index`, and server-side `$TOKEN$` substitution. The `api-call` request `data` and response `body` fields are JSON strings. The upstream HTTP status is nested in `status_code`.
5. Keep config model aliases, duplicate upstream routing targets, wildcard exclusions, prefix policy, display names, and capability metadata aligned. Fully excluded explicit models must stay empty, without falling back to defaults. Base-URL-only credentials remain valid.
6. Missing model runtime state is unknown. Current `quota`/`model_quotas` observations are not cooldown state. Neither model registration nor account `status: active` proves live quota availability. Low quota alone is not a connection-health failure.
7. Fix the corresponding existing behavior in the sibling client when applicable; preserve platform-specific feature scope.
8. Run relevant regression checks and the native build. After a sync, update only the date, commits, and versions in `CPA_SYNC.md` of both clients; keep change details and validation evidence in commit messages and release notes.

## Code map

- `Sources/CPAStatusCore/CLIProxyAPIClient.swift`: management networking, live quota requests, model/routing reads, OAuth and API key management.
- `Models.swift`, `UsageParser.swift`, `DashboardMetrics.swift`: account/model decoding, provider quota interpretation, and health summaries.
- `ConfigChannels.swift`, `ConfiguredModelMetadata.swift`, `RoutingModels.swift`: config models and routing metadata. Preserve metadata when generating prefixed model IDs.
- `Sources/CPAStatusBar/CPAStatusBarMain.swift`: AppKit dashboard, details, model pool, routing, service settings, OAuth, and API key UI.
- `Tests/CPAStatusCoreTests/`: persistent unit and request-contract regression tests.
- `JXA/CPAQuotaBar.jxa`: legacy lightweight fallback; it does not have native feature parity. Do not expand it as part of native maintenance.

## Build and verify

Run from this repository. Use a full Xcode installation for XCTest; inspect `xcode-select -p`. On the machine used for the current audit, Xcode is at `/Applications/Xcode-beta.app` (recheck on other machines).

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift test --scratch-path /tmp/cpa-macos-validation
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift build -c release --product CPAStatusBar --scratch-path /tmp/cpa-macos-validation
git diff --check
```

To run the client from source:

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift run CPAStatusBar
```

First setup takes the server URL and management password. The UI displays existing account health, live quota, models, and routing. The password stays in Keychain. `Scripts/build_app.sh` creates `dist/CPA.app`; packaging, installation, signing, and release publication are separate steps from source validation.

## Client validation on Devin (only where it is set up)

This repository can be validated on Devin cloud macOS VMs with the `client-validation-devin` skill. Whether that
is required depends on the machine you run on, not on the person: some contributors have no Devin account, and
their changes are verified by hand.

After any change that can affect what the app does or shows:

1. Run `client-validation-devin available --online` from the repository.
2. Exit code 0: cloud validation is required before you report the work as done. Follow the
   `client-validation-devin` skill: commit, run it with `--focus` written as the acceptance test of the
   request (what changed, the steps to exercise it, the expected result), fix what the report finds,
   re-run until macOS passes, and give the result with the report path. `.devin/qa-setup.sh` starts the
   local CLIProxyAPI server with synthetic accounts that the scenarios in `.devin/qa.toml` use.
3. Command not found or a non-zero exit: this machine is not set up for cloud validation, and that is
   fine. Do not install the tool, ask for keys or wait for it. Finish the work and give a manual check
   list instead: the steps for each changed flow, and what to look at (the smallest and a large main
   window, light and dark mode, the menu bar popover, crashes). Say that the change was not validated
   on Devin.
4. If validation was required but could not finish (key rejected, Devin quota used up, environment
   blocked), say why and fall back to the manual check list of step 3.
