# rune-usage — Claude & ChatGPT plan usage for OpenCode Rune

See what is **left** of your Claude and ChatGPT subscription limits at a glance, in the left sidebar of [OpenCode Rune](https://github.com/anomalyco/opencode-rune):

```
✳ 5h 12% · 7d 41%    ◎ 7d 23%
```

<img src="docs/sidebar.png" alt="Sidebar line: Claude 5h 99% · 7d 40%, ChatGPT 7d 23%" width="320">

Hover or click the line for details: each window's remaining share, when it resets, and where the figure came from.

<img src="docs/details.png" alt="Details card with remaining share, reset times and sources" width="300">

Figures turn yellow at 25% left and red at 10% left. After the 5-hour reset time passes, `5h ↻` stays in the sidebar until a new reading replaces it. Dates follow the app's language.

> Unofficial. Not affiliated with or endorsed by Anthropic, OpenAI or the OpenCode team.

## Privacy first: no login tokens

This plugin **never reads, copies or uses a login token or credential file**, and never changes a request or response. It only uses figures that already reach your machine:

| Plan | Source |
|---|---|
| Claude | The `rate_limit_event` that Claude Code itself sends, which OpenCode attaches to each step (`native.rateLimit`). Requires OpenCode's built-in **Claude Agent** provider. |
| ChatGPT | The `rate_limits` the Codex CLI writes to its own session logs (`$CODEX_HOME/sessions`, `~/.codex/sessions` by default). Rate-limit headers on OpenCode's own OpenAI responses are also read when present. |

Many usage plugins call an undocumented usage endpoint with your Claude login token. Anthropic's terms forbid third-party apps from collecting or using Claude credentials, so this plugin deliberately does not.

### Limitations

- **ChatGPT figures come from the Codex CLI.** If you don't use the Codex CLI on this machine, no ChatGPT line is shown. The figure is as fresh as the last Codex CLI turn.
- **Claude figures update after a Claude Agent reply** in OpenCode.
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

- `state.json` — the latest figures (percentages, reset times, plan type). No tokens, no conversation content.
- `ui-errors.log` — the sidebar part's own Luau errors, if any (capped at 64 KB).

## Languages

English, Japanese, Korean, Simplified Chinese and Traditional Chinese. Dates follow the app's language.

## Credits

Logos from [Simple Icons](https://simpleicons.org) (CC0 1.0). Claude and OpenAI logos are trademarks of their respective owners and are used only to identify each service.

## License

[MIT](LICENSE)
