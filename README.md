# rune-usage — Claude & ChatGPT plan usage for OpenCode Rune

See what is **left** of your Claude and ChatGPT subscription limits at a glance, in the left sidebar of [OpenCode Rune](https://github.com/anomalyco/opencode-rune):

```
✳ 5h 12% · 7d 41%    ◎ 7d 23%
```

<img src="docs/sidebar.png" alt="Sidebar line: Claude 5h 99% · 7d 40%, ChatGPT 7d 23%" width="320">

Hover for a preview, or click the line to open the interactive details card. The single refresh icon at the top left checks both locally signed-in accounts (Claude Code and Codex) in parallel. Opening the card or hovering only shows cached readings. If one lookup fails, its previous observation is retained and the other result can still update.

After a successful check, the ChatGPT badge shows that account's last checked value. A reading from OpenCode's own OpenAI connection, if available, stays separate in the details: the two logins may differ. A failed check keeps the previous value and its original timestamp.

<img src="docs/details.png" alt="Details card with remaining share, reset times and sources" width="300">

Figures turn yellow at 25% left and red at 10% left. After the 5-hour reset time passes, `5h ↻` stays in the sidebar until a new reading replaces it. Dates follow the app's language.

> Unofficial. Not affiliated with or endorsed by Anthropic, OpenAI or the OpenCode team.

## Privacy first: no login tokens

This plugin **never reads, copies or uses a login token or credential file**, and never changes a model request or response. Automatic collection is passive:

| Plan | Source |
|---|---|
| Claude | The `rate_limit_event` that Claude Code itself sends, which OpenCode attaches to each step (`native.rateLimit`). Requires OpenCode's built-in **Claude Agent** provider. |
| ChatGPT | The `rate_limits` the Codex CLI writes to its own session logs (`$CODEX_HOME/sessions`, `~/.codex/sessions` by default). Rate-limit headers on OpenCode's own OpenAI responses are also read when present. |

For Claude, the manual check uses Claude Code’s experimental structured `get_usage` request in safe mode, without a user prompt, session persistence or the transcript behavior scan. The Claude badge shows the newest observation from that check or a Claude Agent reply, with its source in the details.

For ChatGPT, the plugin starts `codex app-server --listen stdio://` in the home directory, calls `account/rateLimits/read`, and closes the pipe. The official CLI handles its own authentication and network access. No coding session or model call is started. Only reported windows are shown; an absent 5-hour window is not assumed to be full.

Many usage plugins call an undocumented usage endpoint with your Claude login token. Anthropic's terms forbid third-party apps from collecting or using Claude credentials, so this plugin deliberately does not.

### Limitations

- **Manual checks need the respective signed-in CLI** (Claude Code with structured usage support, or Codex CLI) on the OpenCode server's PATH. Passive OpenCode response readings can still appear without it.
- **Antigravity is not supported.** The Antigravity CLI keeps no quota on disk and exposes none over its CLI or ACP, and reading it from Google's backend would require its credentials, which Google's terms forbid.

## Install

The plugin has two parts.

### 1. Server part (OpenCode server)

```sh
opencode plugin add 'github:nobadwordss/rune-usage#main::path:server'
```

Following `#main`, OpenCode checks for updates at startup and every 24 hours and installs new versions itself.

Or copy the `server/` folder to `~/.config/opencode/plugins/plan-usage/`.

### 2. Sidebar part (OpenCode Rune)

Copy `rune/plan-usage/` into Rune's plugin folder:

| OS | Folder |
|---|---|
| Linux | `~/.local/share/rune-opencode/plugins/plan-usage/` |
| macOS | `~/Library/Application Support/rune-opencode/plugins/plan-usage/` |
| Windows | `%APPDATA%\rune-opencode\plugins\plan-usage\` |

Restart Rune and choose **Enable** when it asks *Enable plugin "Usage"?*. Rune asks again whenever the plugin's files change.

## What it stores

In its data folder (`$XDG_DATA_HOME/opencode-plan-usage` on Linux, `~/Library/Application Support/opencode-plan-usage` on macOS, `%LOCALAPPDATA%\opencode-plan-usage` on Windows):

- `state.json` — the latest figures (percentages, reset times, plan type, source and observation time) and a shared lookup marker to deduplicate concurrent checks. No tokens, no conversation content.
- `ui-errors.log` — the sidebar part's own Luau errors, if any (capped at 64 KB).

## Languages

English, Japanese, Korean, Simplified Chinese and Traditional Chinese. Dates follow the app's language.

## Credits

Logos from [Simple Icons](https://simpleicons.org) (CC0 1.0). Claude and OpenAI logos are trademarks of their respective owners and are used only to identify each service.

## License

[MIT](LICENSE)
