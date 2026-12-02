# rune-usage — Claude & ChatGPT plan usage for OpenCode Rune

The bottom bar of [OpenCode Rune](https://github.com/anomalyco/opencode-rune) shows the remaining limits for both subscriptions, regardless of which agent is active:

```
Left    Claude 39%    Codex 10%
```

Click **Left** in the bar to switch to **Used** (for example, 39% left becomes 61% used). The popover has the same choice. Percentages and bars follow the saved choice; warning colors always reflect how close the limit is. Click a provider in the bar to open the popover.

By default, each number is the lowest remaining share among the provider’s unexpired, general 5-hour and weekly windows. A dash means there is no current general reading; it is never treated as 0%. The **Compact** view shows the matching window and reset countdown. Click a row to expand that provider’s windows and sources, or choose **Details** to see all providers at once. The view choice is remembered. Antigravity is marked **Not reported** and is never queried.

Expanded rows and **Details** show extra usage credits separately from the included limits. Claude shows the prepaid balance with its currency if Claude Code reports it; Codex shows the balance in credits. These figures come from the same signed-in CLI account checks. An unreported balance is never shown as zero.

<img src="docs/details.png" alt="Compact bottom-bar popover with sample Claude and Codex limits, reset countdowns, and unreported Antigravity usage" width="351">

To keep the original sidebar badges and hover preview, turn off **Settings → Plugins → Usage → Show usage in the bottom bar**.

<img src="docs/sidebar.png" alt="Optional sidebar: Claude and ChatGPT with separate 5-hour and weekly readings" width="320">

Usage shows cached figures immediately. While a local Rune window is open, it starts checking both signed-in accounts on the first minute tick after the server is ready, then about every 5 minutes. Windows and workspaces share the same per-account check interval, including after a failure. Turn off **Settings → Plugins → Usage → Automatically refresh usage** for passive readings and manual checks only.

The refresh icon checks both locally signed-in accounts (Claude Code and Codex) in parallel without waiting for the next automatic check. Opening the card or changing views only reads cached account data. If one lookup fails, its previous observation is retained and the other result can still update.

After a successful check, the ChatGPT badge shows that account's last checked value. A reading from OpenCode's own OpenAI connection, if available, stays separate in the details: the two logins may differ. A failed check keeps the previous value and its original timestamp.

Figures turn yellow at 25% left and red at 10% left. A fractional reading near either endpoint is shown as `<1%` or `>99%`; only an actual endpoint is labeled `0%` or `100%`. If the windows were observed at different times, Details shows each window's own observation time. After the 5-hour reset time passes, `5h ↻` stays in the sidebar until a new reading replaces it. Dates follow the app's language.

> Unofficial. Not affiliated with or endorsed by Anthropic, OpenAI or the OpenCode team.

## Privacy first: no login tokens

This plugin **never reads, copies or uses a login token or credential file**, and never changes a model request or response. In addition to account checks, it collects these passive readings:

| Plan | Source |
|---|---|
| Claude | The `rate_limit_event` that Claude Code itself sends, which OpenCode attaches to each step (`native.rateLimit`). Requires OpenCode's built-in **Claude Agent** provider. |
| ChatGPT | The `rate_limits` the Codex CLI writes to its own session logs (`$CODEX_HOME/sessions`, `~/.codex/sessions` by default). Rate-limit headers on OpenCode's own OpenAI responses are also read when present. |

For Claude, both scheduled and manual checks use Claude Code’s experimental structured `get_usage` request in safe mode, without a user prompt, session persistence or the transcript behavior scan. The Claude badge shows the newest observation from that check or a Claude Agent reply, with its source in the details.

For ChatGPT, the plugin starts `codex app-server --listen stdio://` in the home directory, calls `account/rateLimits/read`, and closes the pipe. The official CLI handles its own authentication and network access. No coding session or model call is started. Only reported windows are shown; an absent 5-hour window is not assumed to be full.

Many usage plugins call an undocumented usage endpoint with your Claude login token. Anthropic's terms forbid third-party apps from collecting or using Claude credentials, so this plugin deliberately does not.

### Limitations

- **Account checks need the respective signed-in CLI** (Claude Code with structured usage support, or Codex CLI) on the OpenCode server's PATH. Passive OpenCode response readings can still appear without it.
- **Antigravity is not supported.** The Antigravity CLI keeps no quota on disk and exposes none over its CLI or ACP, and reading it from Google's backend would require its credentials, which Google's terms forbid.

## Install

The plugin has two parts.

### 1. Server part (OpenCode server)

```sh
opencode plugin add 'github:nobadwordss/rune-usage#main::path:server'
```

Following `#main`, OpenCode checks for updates at startup and every 24 hours and installs new versions itself.

Or copy the `server/` folder to `~/.config/opencode/plugins/plan-usage/`.

### 2. Desktop part (OpenCode Rune)

Download the desktop ZIP from the [latest release](https://github.com/nobadwordss/rune-usage/releases/latest) and extract its `plan-usage/` folder into Rune’s plugin directory, or copy `rune/plan-usage/` from this repository:

| OS | Folder |
|---|---|
| Linux | `~/.local/share/rune-opencode/plugins/plan-usage/` |
| macOS | `~/Library/Application Support/rune-opencode/plugins/plan-usage/` |
| Windows | `%APPDATA%\rune-opencode\plugins\plan-usage\` |

Restart Rune and choose **Enable** when it asks *Enable plugin "Usage"?*. Rune asks again whenever the plugin's files change.

## What it stores

In its data folder (`$XDG_DATA_HOME/opencode-plan-usage` on Linux, `~/Library/Application Support/opencode-plan-usage` on macOS, `%LOCALAPPDATA%\opencode-plan-usage` on Windows):

- `state.json` — the latest figures (percentages, reset times, plan type, credit balances or status, sources and observation times) and a shared lookup marker to deduplicate concurrent checks. No tokens, no conversation content.
- `ui-errors.log` — the desktop part's own Luau errors, if any (capped at 64 KB).

## Languages

English, Japanese, Korean, Simplified Chinese and Traditional Chinese. Dates follow the app's language.

## Credits

The desktop plugin adapts Orca’s reset countdown formatting and Codex rate-limit window duration tolerance. See [source attribution and MIT notice](rune/plan-usage/THIRD-PARTY-NOTICES.txt).

Logos from [Simple Icons](https://simpleicons.org) (CC0 1.0). Claude and OpenAI logos are trademarks of their respective owners and are used only to identify each service.

## License

[MIT](LICENSE)
