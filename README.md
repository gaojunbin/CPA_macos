<img src="Resources/AppIcon.svg" width="88" alt="CPA app icon">

# CPA for macOS

A menu bar companion for your self-hosted [CLIProxyAPI (CPA)](https://github.com/router-for-me/CLIProxyAPI). Connect to CPA running on your VPS and check account status, remaining quota, and reset times directly from your Mac.

## Features

- **Menu bar overview** — scan compact quota rings grouped by provider; opening it refreshes quotas older than the service's refresh interval.
- **Main window** — click a ring to inspect quota windows, reset times, request statistics, and models. Filter by provider or search by account or plan. Account login, models, routing, API keys, services, and updates live in the same window's sidebar.
- **Account management** — add an account through the provider's browser sign-in, or remove one from the main window, without opening the CPA web console.
- **Multiple servers** — save your CPA connections and switch between them from the menu bar or the main window.
- **Models and API keys** — browse models and routing, and create, copy, or remove proxy API keys.
- **Updates** — check, install, and relaunch from one dialog, or let CPA update itself in the background.

## Supported services

Manage CPA accounts for **Claude Code, Codex, Devin, Antigravity, Grok, Kimi, Kimi.ai, Meta, GitHub Copilot, and Google AI Ultra**, plus model and channel information for Gemini, Vertex AI, and OpenAI-compatible providers.

Available features depend on your CPA server version and provider. Live quota is shown where the provider supports it; not every service exposes quota data.

## Get started

Requires **macOS 13 or later**, on Apple Silicon or Intel, and **CLIProxyAPI v8.0.0 or later** on the server.

1. Download the DMG from [GitHub Releases](https://github.com/gaojunbin/CPA_macos/releases/latest) and drag CPA into Applications.
2. Open CPA. Its main window asks for your server's HTTPS address and management password.
3. Check quota from the menu bar. Open the main window to browse accounts or authorize a new one.

Your server must allow remote management. Management passwords are stored in macOS Keychain. See [setup and first-launch help](docs/REFERENCE.md) if needed.

---

[iOS companion](https://github.com/gaojunbin/CPA_IOS) · [Detailed guide](docs/REFERENCE.md) · [Development](docs/DEVELOPMENT.md)
