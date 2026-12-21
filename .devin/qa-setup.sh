#!/usr/bin/env bash
# Prepares CPA for a Devin validation round on the macOS VM: quits CPA, clears its saved services and
# Keychain items, and starts a local CLIProxyAPI server at http://127.0.0.1:8317 (management key
# qa-management-key) whose accounts are synthetic. Re-running it restores every fixture account.
set -euo pipefail

SERVER_BIN="$HOME/qa-tools/cliproxyapi/cli-proxy-api"
SERVER_DIR=/tmp/qa/cpa-server
AUTH_DIR="$SERVER_DIR/auths"
BASE_URL=http://127.0.0.1:8317
MANAGEMENT_KEY=qa-management-key
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
CODEX_ACCOUNTS=(qa-alpha@example.com:plus qa-keep@example.com:pro qa-remove@example.com:plus)
CLAUDE_ACCOUNT=qa-claude@example.com

stop_processes() {
  pkill -x CPA || true
  pkill -f "$SERVER_BIN" || true
  for _ in {1..20}; do
    if ! pgrep -x CPA >/dev/null && ! pgrep -f "$SERVER_BIN" >/dev/null; then return 0; fi
    sleep 0.5
  done
  echo "CPA or the QA server is still running" >&2
  return 1
}

reset_app_state() {
  defaults delete local.cpa.statusbar >/dev/null 2>&1 || true
  while security delete-generic-password -s com.local.CPAStatusBar >/dev/null 2>&1; do :; done
  # The build under test must not replace itself with a published release.
  defaults write local.cpa.statusbar automaticallyUpdatesCPA -bool false
}

write_config() {
  cat > "$SERVER_DIR/config.yaml" <<YAML
config-version: 8
server:
  host: "127.0.0.1"
  port: 8317
management:
  allow-remote: false
  secret-key: "$MANAGEMENT_KEY"
  disable-control-panel: true
access:
  api-keys:
    - "sk-qa-existing-key"
oauth:
  auth-dir: "$AUTH_DIR"
api-keys:
  openai-compatibility:
    - name: "qa-compat"
      base-url: "http://127.0.0.1:9/v1"
      keys:
        - api-key: "sk-qa-compat-key"
      models:
        - name: "qa-model"
          alias: "qa-model"
YAML
}

write_codex_account() {
  local email=$1 plan=$2
  cat > "$AUTH_DIR/codex-$email.json" <<JSON
{
  "type": "codex",
  "email": "$email",
  "access_token": "qa-fake-access-token",
  "refresh_token": "qa-fake-refresh-token",
  "id_token": "qa-fake-id-token",
  "account_id": "qa-account-${email%%@*}",
  "plan_type": "$plan",
  "last_refresh": "$NOW",
  "expired": "2099-01-01T00:00:00Z"
}
JSON
}

write_claude_account() {
  local email=$1
  cat > "$AUTH_DIR/claude-$email.json" <<JSON
{
  "type": "claude",
  "email": "$email",
  "access_token": "qa-fake-access-token",
  "refresh_token": "qa-fake-refresh-token",
  "id_token": "",
  "account_uuid": "qa-account-${email%%@*}",
  "organization_uuid": "qa-organization",
  "last_refresh": "$NOW",
  "expired": "2099-01-01T00:00:00Z"
}
JSON
}

server_lists_all_accounts() {
  local body
  body="$(curl -fsS -H "Authorization: Bearer $MANAGEMENT_KEY" "$BASE_URL/v8/management/credentials" 2>/dev/null)" || return 1
  for entry in "${CODEX_ACCOUNTS[@]}"; do
    [[ $body == *"codex-${entry%%:*}.json"* ]] || return 1
  done
  [[ $body == *"claude-$CLAUDE_ACCOUNT.json"* ]]
}

start_server() {
  # The server loads .env from its working directory, so it must not start inside the repository.
  (cd "$SERVER_DIR" && nohup "$SERVER_BIN" --config "$SERVER_DIR/config.yaml" --local-model \
    > "$SERVER_DIR/server.log" 2>&1 &)
  for _ in {1..60}; do
    if server_lists_all_accounts; then return 0; fi
    sleep 0.5
  done
  echo "The QA server did not list its accounts within 30 seconds. Last log lines:" >&2
  tail -n 40 "$SERVER_DIR/server.log" >&2
  return 1
}

if [[ ! -x $SERVER_BIN ]]; then
  echo "Missing $SERVER_BIN: the Devin snapshot predates .devin/blueprint.yaml; run client-validation-devin env apply" >&2
  exit 1
fi

stop_processes
reset_app_state
rm -rf "$SERVER_DIR"
mkdir -p "$AUTH_DIR" /tmp/qa/evidence
write_config
for entry in "${CODEX_ACCOUNTS[@]}"; do write_codex_account "${entry%%:*}" "${entry##*:}"; done
write_claude_account "$CLAUDE_ACCOUNT"
start_server
echo "QA server ready at $BASE_URL with $(ls "$AUTH_DIR" | wc -l | tr -d ' ') credential files; CPA settings cleared."
