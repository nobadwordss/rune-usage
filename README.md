# Rune Usage

See Claude and Codex (ChatGPT) subscription limits side by side in the [OpenCode Rune](https://github.com/anomalyco/opencode-rune) bottom bar, regardless of which agent is active. Open the popover for reset times, individual limits, and extra usage credits.

<img src="docs/details.png" alt="Rune Usage popover showing Claude and Codex plan limits and reset times" width="351">

## Install

Open the [latest release](https://github.com/nobadwordss/rune-usage/releases/latest). Its server install command and desktop ZIP use the same release tag. Install both parts.

### 1. OpenCode server

Run the `opencode plugin add` command in the release notes. The tag pins the server plugin to that release. When updating, remove the previous Usage package first with `opencode plugin remove` and its exact package specifier (including the tag or branch), then run the new install command.

For account checks, sign in to Claude Code and Codex CLI on the machine running the OpenCode server and make sure their commands are on its `PATH`. Claude Code must support the structured `get_usage` request. Passive readings can still appear without an account check.

### 2. Rune desktop

Download the `rune-usage-desktop-*.zip` asset and extract its `plan-usage/` folder to:

| OS | Destination |
| --- | --- |
| Linux | `~/.local/share/rune-opencode/plugins/plan-usage/` |
| macOS | `~/Library/Application Support/rune-opencode/plugins/plan-usage/` |
| Windows | `%APPDATA%\rune-opencode\plugins\plan-usage\` |

When updating, replace the existing `plan-usage/` folder. Reopen Rune and choose **Enable** when asked to enable **Usage**. Rune asks again when the desktop plugin files change.

To install from source, use the [`server/`](server/) and [`rune/plan-usage/`](rune/plan-usage/) folders from the same checkout. Copy the server folder to `~/.config/opencode/plugins/plan-usage/` and the desktop folder to the destination above.

## Use the plugin

- **Bottom bar:** Each percentage uses the most restrictive current general limit (5-hour or weekly). A dash means neither window has a current reading. Click **Left** or **Used** to switch how percentages and bars are displayed. Warning colors reflect what remains: yellow at 25%, red at 10%.
- **Popover:** Click either provider in the bottom bar. **Compact** shows the limiting window and its reset countdown. Expand a provider row for its details, or choose **Details** to see both at once. When windows were checked at different times, each shows its own timestamp.
- **Extra usage credits:** In the expanded rows and **Details**, Claude shows its prepaid balance with the reported currency, and Codex shows its balance in credits. Amounts are displayed as whole units with the fractional part dropped. **Not reported** means no balance was supplied.
- **Sidebar:** Turn off **Settings → Plugins → Usage → Show usage in the bottom bar** to use the sidebar badges and hover preview. A passed 5-hour reset shows as `5h ↻` until a new reading arrives.

<img src="docs/sidebar.png" alt="Optional sidebar badges showing separate 5-hour and weekly limits" width="320">

Only reported limit windows are shown. Percentages just above 0% or just below 100% are displayed as `<1%` or `>99%`. Antigravity is shown as **Not reported** and is never queried.

### Resources on Linux

Click the memory-stick icon on the right of the bottom bar to see this PC's CPU and RAM use. The RAM bar shows system memory in use. Below it, the table shows CPU and memory (RSS) for Rune, the local OpenCode server, browsers, and terminals. CPU percentages use the whole machine's capacity, and RSS can count shared pages in more than one process.

The panel reads local counters when opened and about every two seconds while visible. It stops sampling when closed or when Rune is hidden. This view uses the standard Linux `ps` and `awk` tools and does not require the Usage server plugin.

Click the plug icon next to it to list local TCP listening ports and their process names and PIDs when available. Use the arrows to see more ports, or hover over a shortened address to see the full text. The list refreshes when opened or when you click **Refresh**. Use the copy button to copy an address; wildcard listeners copy a loopback address for local connections. This view uses Linux's `ss` tool.

Click the coffee icon to keep this PC awake **Always** while Rune is running or **While agents work**. **Off** is the default. Rune releases its lock when the active work ends in agent mode or when Rune quits. This feature requires Linux's `systemd-inhibit` and permission to hold a sleep lock.

### Refreshing readings

Cached readings appear immediately. Usage checks both accounts about every three minutes while a local Rune window is open. Open the popover and click **Refresh** to check both accounts immediately, or turn off **Settings → Plugins → Usage → Automatically refresh usage** to use manual checks and passive readings only.

Windows and workspaces share the same automatic check interval for each account. If a check fails, that provider keeps its last reading and original timestamp. Opening the popover or switching views only reads cached data.

## Data sources and privacy

Usage does not read login tokens or credential files, retain raw responses, or change model requests or replies. The installed CLIs handle their own sign-in. Account checks do not send a model prompt or save a conversation.

| Account | Manual and automatic checks | Passive readings |
| --- | --- | --- |
| Claude | Claude Code's structured `get_usage` request in safe mode, without session persistence or behavior scanning | Rate-limit events from OpenCode's built-in **Claude Agent** provider |
| Codex | `account/rateLimits/read` via `codex app-server --listen stdio://` | Rate-limit entries in Codex session logs (`$CODEX_HOME/sessions`, default `~/.codex/sessions`) and rate-limit data from OpenCode's own OpenAI responses |

Claude shows the newest reading from its account check or a Claude Agent reply. After a successful Codex check, the main badge uses that account's reading. Any separate OpenCode OpenAI reading stays in **Details**, because the two logins can differ. Extra usage credits come from the CLI account checks.

### Local files

Usage stores `state.json` (the latest figures, sources, timestamps, and lookup markers) and `ui-errors.log` (desktop errors, rotated after 64 KB) in:

| OS | Data folder |
| --- | --- |
| Linux | `$XDG_DATA_HOME/opencode-plan-usage/` (default: `~/.local/share/opencode-plan-usage/`) |
| macOS | `~/Library/Application Support/opencode-plan-usage/` |
| Windows | `%LOCALAPPDATA%\opencode-plan-usage\` |

## Languages

English, Japanese, Korean, Simplified Chinese, and Traditional Chinese. Dates follow Rune's language.

## Attribution and license

Rune Usage is unofficial and is not affiliated with or endorsed by Anthropic, OpenAI, or OpenCode.

The desktop plugin adapts Orca's reset countdown formatting and Codex rate-limit window duration tolerance. See the [third-party notices](rune/plan-usage/THIRD-PARTY-NOTICES.txt). Provider logos are from [Simple Icons](https://simpleicons.org) (CC0 1.0) and are used for identification.

Licensed under [MIT](LICENSE).
