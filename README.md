<h1 align="center">Uzzy</h1>

<p align="center">
  <strong>Your AI tools have limits. Checking them shouldn’t be a task.</strong><br>
  See how much you’ve used, how much is left and when your usage limits reset, for Claude, Codex, Cursor and Antigravity, in one menu bar panel.
</p>

<p align="center">
  <a href="https://uzzy.app">uzzy.app</a> · <a href="https://github.com/aka-cronos/uzzy/releases/latest">Download</a>
</p>

<p align="center">
  <img alt="macOS 27" src="https://img.shields.io/badge/macOS-27-black?logo=apple">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-black">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>

<p align="center">
  <img src="docs/images/app.jpg" width="420" alt="The Uzzy panel open from the menu bar, with one card each for Claude, Codex, Cursor and Antigravity and each account's plan next to its title. Each usage limit has its own bar, its used percentage and its reset time.">
</p>

## Why Uzzy

Keep using Claude, Codex, Cursor and Antigravity. Uzzy brings their usage limits together so you can stop checking each one separately. It asks the official CLIs you already use (Claude Code, Codex CLI and the Antigravity CLI) for their usage reports, and reuses the session Cursor keeps on your Mac: no extra sign-in, no API key to paste.

## Features

- **Four tools. One quick check.** Open Uzzy from your menu bar to see Claude, Codex, Cursor and Antigravity together, with a separate card for each enabled provider, led by its logo and showing its plan.
- **Different limits stay different.** Check each usage limit («5 horas», «Semanal», «Cursor Models», «Gemini · Semanal»…) on its own, with its reset in local time, a countdown and how long ago it was last read. A limit you haven't used yet shows no reset, since its period only starts with your first use. Five-hour and weekly limits are never blended into one number, and usage credits, credit balances and banked resets are shown next to them.
- **Checks while you look.** Uzzy refreshes readings as you open the panel (unless the last reading is under five minutes old), then every five minutes while it stays open, and on demand with the refresh button. Close it and the requests stop, unless you turn on background refresh in Settings.
- **Alerts, if you want them.** With background refresh on, Uzzy checks your usage limits every 5, 10, 15 or 30 minutes while the panel is closed, reusing the session it last read when you opened the panel, so it never asks for Keychain access on its own. It can notify you when a usage limit nears a threshold you choose, when it reaches 100%, and when a limit at 100% resets and can be used again. Everything is off until you turn it on.
- **Missing doesn’t mean zero.** If a CLI isn't installed or signed in, a session expires or a provider can’t be reached, Uzzy tells you what happened (CLI not found, not signed in, expired session, offline, incompatible response…) and the other providers keep working. Setup cards include direct actions to **Install**, **Sign in**, **Allow Access** or **Turn off** the provider. When a refresh fails, the card keeps the last valid reading and marks it as out of date.
- **Native settings.** Organized into three tabs (General, Providers and Notifications) so you can choose whether the cards show how much is used or left, pick how detailed the countdown to a reset is and whether the resets available on an account are shown, turn the daily check for updates on or off, turn each provider on or off or change the order of the cards, and configure background refresh and usage limit alerts. The installed version and build are shown at the bottom of General.
- **Your language.** The interface follows the system language: English or Spanish.

<p align="center">
  <img src="docs/images/settings-general.jpg" width="260" alt="Uzzy Settings, General tab: Used / Left switch, Simple / Detailed reset countdown switch, resets available switch, update check switch, and installed version.">
  <img src="docs/images/settings-providers.jpg" width="260" alt="Uzzy Settings, Providers tab: Claude, Codex and Cursor with reorder controls, Keychain access revoke control and switches to turn each provider on or off.">
  <img src="docs/images/settings-notifications.jpg" width="260" alt="Uzzy Settings, Notifications tab: background refresh interval and switches for near-limit, reached and reset alerts.">
</p>

Open Settings with ⌘, from the panel; ⌘W closes it and ⌘Q quits. Your choices are remembered across launches. A provider you turn off has no card, and Uzzy does not run its CLI, read its session or query its usage limits.

## Supported providers

| Provider | How Uzzy reads it | What it shows |
|---|---|---|
| **Claude** | Claude Code's CLI: `claude -p` with its control protocol (`initialize` and `get_usage`) | 5 hours, weekly, and weekly per model when the plan has them; the account’s banked resets; also the usage credits spent this month and their monthly limit («Créditos de uso»), when usage credits are on; the credit balance («Saldo de créditos») and cloud session credits with their expiry («Créditos para sesiones en la nube»), when the account has any |
| **Codex** | Codex CLI signed in with ChatGPT: `codex app-server` (`account/read` and `account/rateLimits/read`) | 5 hours, weekly, any extra limit the plan has, the account's banked resets with their expiry, and its credit balance when it has one |
| **Cursor** | Cursor (its local `state.vscdb`, and its safeStorage key in the Keychain once you allow it) | Weekly included usage on unified plans; «Cursor Models» and «Other Models» for the billing cycle on legacy plans; the credit balance when the account has one |
| **Antigravity** | The Antigravity CLI: `agy -p "/usage" --output-format json` | 5 hours and weekly for each model group («Gemini», «Claude and GPT»); its report names no plan or credit balance |

Each card also shows the account's plan next to its title, e.g. «Claude · Max», when the provider reports a plan Uzzy knows: Claude Code and Codex report it with the usage limits and Cursor keeps it in `state.vscdb`.

### Official CLIs

For Claude, Codex and Antigravity, Uzzy runs the official CLI you already have and reads the usage report it prints. Each CLI keeps and renews its own sign-in; Uzzy never reads their credentials or token files, and never contacts Anthropic, OpenAI or Google itself.

- Each run is short and one-shot: it starts no chat, keeps no session and uses no tokens. Claude Code and Codex answer over standard input and output, and Uzzy closes their input as soon as the answer arrives.
- An app opened from the Finder doesn't get your terminal's `PATH`, so Uzzy looks for `claude`, `codex` and `agy` in `PATH`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, `~/.gemini/bin`, common Node/JS runtime directories (Volta, fnm, pnpm, Bun) and the shims of mise, asdf and nvm. Only if a CLI isn't found in those known directories does Uzzy ask your login shell for its `PATH` (cached until you click Refresh).
- Each CLI runs with Uzzy's own environment; only its `PATH` is extended as above. A variable exported in a shell profile such as `~/.zshrc` reaches the programs you start from a terminal, not an app opened from the Finder, Spotlight or Login Items, so it doesn't reach the CLIs Uzzy runs either. If you set `CODEX_HOME` that way, Codex CLI run by Uzzy looks for its session in `~/.codex` instead, and the Codex card asks you to sign in while Codex CLI works in your terminal.
- Each run starts in a temporary folder, never one of your projects, has a time limit, and is stopped with every process it started when it ends, times out, or the panel closes while background refresh is off. Nothing is left running.
- If a CLI isn't installed or isn't signed in, its card says so and offers **Install**, **Sign in** (which opens Terminal with a temporary self-cleaning `.command` script for that CLI) or **Turn off**; the other cards keep working.

Since Cursor 3.27, Cursor encrypts its session in `state.vscdb` with a key it keeps in the Keychain (`Cursor Safe Storage`, account `Cursor`). That key also protects Cursor's other secrets, such as its MCP sign-ins, so Uzzy never reads it on its own:

- The Cursor card asks first. Only after you click **Allow Access** does Uzzy read the key, and macOS may show its Keychain prompt. Uzzy reads the item itself, never through `/usr/bin/security`, so choosing **Always Allow** trusts Uzzy alone and no other program.
- Uzzy uses the key only to decrypt the access token, then discards the key. The token stays in memory, like every other session, and is never written anywhere. Uzzy never reads the refresh token or Cursor's other secrets, and never changes the item or its access control.
- Only opening the panel or clicking Refresh reads the key; automatic refreshes reuse the token already decrypted.
- Turning Cursor off, or **Revoke…** in Settings, withdraws your consent and forgets the session; turning Cursor on asks again. If you chose **Always Allow**, macOS keeps trusting Uzzy until you remove it: open Keychain Access, search for `Cursor Safe Storage` (account `Cursor`), and remove Uzzy in **Access Control**.
- A session Cursor stores unencrypted, as older versions do, is read as before, without the Keychain.

## Privacy

- Asks the official Claude Code, Codex and Antigravity CLIs for their usage reports, and never reads their credentials, Keychain items or token files. Reuses, **read-only**, the session that already exists in Cursor. It never asks for passwords, signs in, refreshes tokens or writes credentials. Cursor's encrypted session is read only after you allow it (see above).
- Turning a provider off stops its CLI if it is running and drops everything Uzzy held of it (its session, account and figures) at once; turning it on reads it again.
- Uzzy itself only connects to `api2.cursor.sh` to read Cursor's usage limits, plan and credit balance, and to `api.github.com` once a day to ask for the latest version. The CLIs connect to their own providers, as they do when you use them. That check sends no token and nothing about you or your usage, and you can turn it off in Settings. No telemetry and no server of its own.
- Usage data lives only in memory; nothing is written to disk.
- Display magnitude, countdown style, whether to show resets available, which providers are turned on, provider order, background refresh and usage limit alert preferences, whether to check for updates, whether you allowed access to Cursor's key and initial setup state are stored in local `UserDefaults`; they contain no usage data, token, email or account identifier.

## Install

Download `Uzzy.dmg` from [uzzy.app](https://uzzy.app) or [GitHub Releases](https://github.com/aka-cronos/uzzy/releases/latest), open it and drag Uzzy to Applications. It is signed with Developer ID and notarized by Apple, so it opens like any other app.

- Requires macOS 27.0 or later on Apple Silicon.
- Requires, for each provider you use, its official tool installed and signed in: Claude Code (`claude`), Codex CLI (`codex`, signed in with ChatGPT), the Antigravity CLI (`agy`) or Cursor.

To open it at login, add it under System Settings → General → Login Items.

Uzzy doesn't update itself. When a newer version is published, an **Update** button appears next to the name in the panel and downloads the new `Uzzy.dmg`; install it the same way.

To build it yourself, see [CONTRIBUTING.md](CONTRIBUTING.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Disclaimer

Uzzy reads Claude, Codex and Antigravity usage limits through their official CLIs, whose usage reports may change without notice. Cursor's usage limits come from an endpoint that is **internal and undocumented** by Cursor, which may change or stop working without notice; each person is responsible for using it within Cursor's terms.

Uzzy is an independent project, not affiliated with, endorsed by or sponsored by the makers of Claude, Codex, ChatGPT, Cursor or Antigravity. All product names and trademarks belong to their respective owners.

## Acknowledgements

Endpoint research was informed by [OpenUsage](https://github.com/robinebers/openusage) (MIT) and [openai/codex](https://github.com/openai/codex) (Apache-2.0). No code was copied from either.

## License

[MIT](LICENSE). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for the providers' logos and the background photo.
