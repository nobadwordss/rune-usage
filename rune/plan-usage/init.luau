--!strict
-- Usage (plan-usage): what is left of the Claude and ChatGPT plans, as a pill above the composer.
-- Reads the server half's RPC (plan-usage.get) and redraws on its "updated" event.
-- No login token is read: the server half records what OpenCode already receives.

local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

type Win = { key: string, usedPercent: number, resetsAt: number?, windowMinutes: number? }
type Snap = { windows: { Win }, updatedAt: number, source: string, plan: string? }
type Provider = "claude" | "chatgpt"

local BAR_WIDTH = 240
local BADGE_GAP = 4

-- Windows shown in the pill, in this order. Model-specific windows stay in the popover.
local PILL_ORDER = { "five_hour", "weekly" }

local function parseSnap(v: any): Snap?
    if type(v) ~= "table" or type(v.windows) ~= "table" then
        return nil
    end
    local wins: { Win } = {}
    for _, w in v.windows do
        if type(w) == "table" and type(w.key) == "string" and type(w.usedPercent) == "number" then
            table.insert(wins, {
                key = w.key,
                usedPercent = w.usedPercent,
                resetsAt = if type(w.resetsAt) == "number" then w.resetsAt else nil,
                windowMinutes = if type(w.windowMinutes) == "number" then w.windowMinutes else nil,
            })
        end
    end
    if #wins == 0 then
        return nil
    end
    return {
        windows = wins,
        updatedAt = if type(v.updatedAt) == "number" then v.updatedAt else 0,
        source = if type(v.source) == "string" then v.source else "",
        plan = if type(v.plan) == "string" then v.plan else nil,
    }
end

-- The general window kind ("five_hour" or "weekly"), or nil for a model-specific or other window.
local function kindOf(provider: Provider, w: Win): string?
    if provider == "claude" then
        if w.key == "five_hour" then
            return "five_hour"
        elseif w.key == "seven_day" then
            return "weekly"
        end
        return nil
    end
    if w.windowMinutes == 300 then
        return "five_hour"
    elseif w.windowMinutes == 10080 then
        return "weekly"
    end
    return nil
end

-- What is left, 0..100, from the exact value; round only for display.
local function leftExact(w: Win): number
    return math.clamp(100 - w.usedPercent, 0, 100)
end

local function leftShown(w: Win): number
    return math.floor(leftExact(w) + 0.5)
end

local function colorFor(remaining: number): Color
    if remaining <= 10 then
        return "status-danger"
    elseif remaining <= 25 then
        return "status-warning"
    end
    return "status-success"
end

return plugin.defineWindow(function(ctx)
    local Server = ctx:GetService("Server")
    local Servers = ctx:GetService("Servers")
    local Composer = ctx:GetService("Composer")
    local I18n = ctx:GetService("I18n")
    local System = ctx:GetService("System")

    -- Luau errors go to the server half's log (ui-errors.log in its data folder), once each.
    local reported: { [string]: boolean } = {}
    local function report(where: string, err: any)
        local message = tostring(err)
        local key = `{where}\n{message}`
        if reported[key] then
            return
        end
        reported[key] = true
        task.defer(function()
            pcall(function()
                Server:RequestAsync(
                    "POST",
                    "/api/rpc/plan-usage/report",
                    { input = { where = where, message = message } },
                    { server = "local", timeout = 10 }
                )
            end)
        end)
    end

    local changed = ctx:CreateSignal()
    local state: { claude: Snap?, chatgpt: Snap? } = {}
    local loading = false
    local again = false
    local againRescan = false
    local failed = false
    local lastOkMs = 0
    -- Right after the server starts it loads plugins lazily, so the first read can fail: retry soon.
    local RETRY_DELAYS = { 3, 10, 30 }
    local retries = 0

    local function nowSeconds(): number
        return System:Now() / 1000
    end

    local function expired(w: Win): boolean
        local at = w.resetsAt
        return at ~= nil and at <= nowSeconds()
    end

    local function refresh(rescan: boolean?)
        if loading then
            -- An update arrived mid-read: read once more when this one ends.
            again = true
            againRescan = againRescan or rescan == true
            return
        end
        loading = true
        task.spawn(function()
            local dir = Composer:Directory()
            local path = "/api/rpc/plan-usage/get"
            if dir and dir ~= "" then
                path = `{path}?location%5Bdirectory%5D={Server:EncodeUri(dir)}`
            end
            local ok, res = pcall(function()
                return Server:RequestAsync(
                    "POST",
                    path,
                    { input = { rescan = rescan == true } },
                    { server = "local", timeout = 15 }
                )
            end)
            loading = false
            local out = if ok and res and res.ok and res.json
                then (res.json.output or (res.json.data and res.json.data.output))
                else nil
            if type(out) == "table" then
                state.claude = parseSnap(out.claude)
                state.chatgpt = parseSnap(out.chatgpt)
                failed = false
                lastOkMs = System:Now()
                retries = 0
            else
                failed = true
                retries += 1
                local delay = RETRY_DELAYS[retries]
                if delay then
                    task.delay(delay, function()
                        refresh(false)
                    end)
                end
            end
            changed:Fire()
            if again then
                local r = againRescan
                again = false
                againRescan = false
                refresh(r)
            end
        end)
    end

    local function windowName(provider: Provider, w: Win): string
        local kind = kindOf(provider, w)
        if kind then
            return I18n:T(`window.{kind}`)
        end
        if provider == "claude" then
            local key = `window.claude.{w.key}`
            return if I18n:Has(key) then I18n:T(key) else w.key
        end
        local minutes = w.windowMinutes
        if minutes then
            if minutes % 1440 == 0 then
                return I18n:T("window.days", { count = minutes // 1440 })
            elseif minutes % 60 == 0 then
                return I18n:T("window.hours", { count = minutes // 60 })
            end
            return I18n:T("window.minutes", { count = minutes })
        end
        return w.key
    end

    local function resetText(provider: Provider, w: Win): string?
        local at = w.resetsAt
        if not at then
            return nil
        end
        local diff = at - nowSeconds()
        if diff <= 0 then
            return I18n:T("reset.passed", { provider = if provider == "claude" then "Claude" else "ChatGPT" })
        end
        local when = I18n:Date(at * 1000, if diff < 20 * 3600 then "time" else "monthDayTime")
        local rel: string
        if diff < 3600 then
            rel = I18n:RelativeTime(math.max(1, math.floor(diff / 60 + 0.5)), "minute")
        elseif diff < 48 * 3600 then
            rel = I18n:RelativeTime(math.floor(diff / 3600 + 0.5), "hour")
        else
            rel = I18n:RelativeTime(math.floor(diff / 86400 + 0.5), "day")
        end
        return I18n:T("reset.at", { when = when, rel = rel })
    end

    local function sourceText(snap: Snap): string
        local key = `source.{snap.source}`
        local label = if I18n:Has(key) then I18n:T(key) else snap.source
        local updated = "?"
        if snap.updatedAt > 0 then
            local today = math.floor((System:Now() - snap.updatedAt) / 1000) < 20 * 3600
            updated = I18n:Date(snap.updatedAt, if today then "time" else "monthDayTime")
        end
        return I18n:T("updated", { when = updated, source = label })
    end

    local function providerTitle(provider: Provider, snap: Snap): string
        if provider == "claude" then
            return "Claude"
        end
        local plan = snap.plan
        if plan and plan ~= "" then
            return `ChatGPT {string.upper(string.sub(plan, 1, 1))}{string.sub(plan, 2)}`
        end
        return "ChatGPT"
    end

    local function windowBlock(provider: Provider, w: Win): UiNode
        local isExpired = expired(w)
        local remaining = leftShown(w)
        local filled = math.floor(BAR_WIDTH * leftExact(w) / 100 + 0.5)
        local valueText = if isExpired then I18n:T("left.unknown") else I18n:T("left", { percent = remaining })
        local valueColor: Color = if isExpired
            then "text-weaker"
            elseif remaining <= 25 then colorFor(remaining)
            else "text-strong"
        local children: { UiNode } = {
            ui.row({ key = "head", w = "full", align = "center", gap = 8 }, {
                ui.text(windowName(provider, w), { size = 12, color = "text-base" }),
                ui.spacer(),
                ui.text(valueText, { size = 12, weight = "semibold", color = valueColor }),
            }),
        }
        if not isExpired then
            table.insert(
                children,
                ui.box({ key = "track", w = BAR_WIDTH, h = 4, radius = 2, fill = "surface-3", clip = true }, {
                    ui.box({ key = "fill", w = math.max(filled, 0), h = 4, radius = 2, fill = colorFor(remaining) }),
                })
            )
        end
        local reset = resetText(provider, w)
        if reset then
            table.insert(children, ui.text(reset, { key = "reset", size = 11, color = "text-weaker" }))
        end
        return ui.col({ key = `{provider}.{w.key}`, w = "full", gap = 3 }, children)
    end

    local function section(provider: Provider, snap: Snap?): UiNode?
        if not snap then
            return nil
        end
        local children: { UiNode } = {
            ui.text(providerTitle(provider, snap), { key = "title", size = 12, weight = "semibold", color = "text-strong" }),
        }
        for _, w in snap.windows do
            table.insert(children, windowBlock(provider, w))
        end
        table.insert(children, ui.text(sourceText(snap), { key = "source", size = 10, color = "text-weaker" }))
        return ui.col({ key = provider, w = "full", gap = 6 }, children)
    end

    Server:OnEvent("rpc.plan-usage.updated", { server = "*" }):Connect(function()
        refresh(false)
    end)
    I18n.Changed:Connect(function()
        changed:Fire()
    end)

    -- Redraw each minute for the countdowns and expiry, and re-read every 5 minutes.
    local ticks = 0
    local function tick()
        ticks += 1
        if ticks % 5 == 0 then
            refresh(false)
        else
            changed:Fire()
        end
        task.delay(60, tick)
    end
    task.delay(60, tick)
    refresh(false)


    local function isThisMachine(key: string?): boolean
        if key == nil or key == "local" then
            return true
        end
        local ok, isLocal = pcall(function()
            for _, info in Servers:List() do
                if info.key == key then
                    return info.isLocal
                end
            end
            return true -- unknown key: do not hide
        end)
        return (not ok) or isLocal == true
    end

    local claudeColor: Color = "icon-strong"
    local okHex, hex = pcall(function()
        return ui.hex("#D97757")
    end)
    if okHex then
        claudeColor = hex
    else
        report("ui.hex", hex)
    end
    local LOGO_COLOR: { [Provider]: Color } = {
        claude = claudeColor,
        chatgpt = "icon-strong",
    }

    -- One provider's group on the line: logo, then "5h 17% · 7d 42%".
    local function lineGroup(provider: Provider, snap: Snap?): UiNode?
        if not snap then
            return nil
        end
        local windows: { UiNode } = {}
        for _, kind in PILL_ORDER do
            for _, w in snap.windows do
                if kindOf(provider, w) == kind then
                    local isExpired = expired(w)
                    if isExpired and kind ~= "five_hour" then
                        continue
                    end
                    if #windows > 0 then
                        table.insert(windows, ui.text("·", { key = `dot{#windows}`, size = 12, color = "text-weaker" }))
                    end
                    local remaining = leftShown(w)
                    table.insert(
                        windows,
                        ui.row({ key = kind, align = "center", gap = BADGE_GAP }, {
                            ui.text(I18n:T(`short.{kind}`), { key = "name", size = 12, color = "text-weak" }),
                            ui.text(if isExpired then "↻" else `{remaining}%`, {
                                key = "value",
                                size = 12,
                                weight = "medium",
                                color = if isExpired then "text-weaker" elseif remaining <= 25 then colorFor(remaining) else "text-base",
                            }),
                        })
                    )
                    break
                end
            end
        end
        if #windows == 0 then
            table.insert(windows, ui.text("–", { key = "waiting", size = 12, color = "text-weaker" }))
        end
        return ui.row({ key = provider, align = "center", gap = BADGE_GAP }, {
            ui.icon(if provider == "claude" then "claude" else "openai", {
                key = "logo",
                size = 13,
                color = LOGO_COLOR[provider],
                label = if provider == "claude" then "Claude" else "ChatGPT",
            }),
            ui.row({ key = "windows", align = "center", gap = BADGE_GAP }, windows),
        })
    end

    -- The "more info" card beside the line: each window with what is left, when it resets, and the source.
    local function infoCard(): UiNode
        local children: { UiNode } = {}
        local claude = section("claude", state.claude)
        local gpt = section("chatgpt", state.chatgpt)
        if claude then
            table.insert(children, claude)
        end
        if claude and gpt then
            table.insert(children, ui.divider({ key = "divider" }))
        end
        if gpt then
            table.insert(children, gpt)
        end
        if not claude and not gpt then
            table.insert(children, ui.text(I18n:T("empty"), { key = "empty", size = 12, color = "text-weaker" }))
        end
        if failed then
            local since = if lastOkMs > 0 then I18n:Date(lastOkMs, "time") else "?"
            table.insert(
                children,
                ui.text(I18n:T("error", { when = since }), { key = "error", size = 11, color = "status-warning" })
            )
        end
        return ui.col({ key = "usage-info", w = BAR_WIDTH + 24, pad = 12, gap = 10 }, children)
    end

    -- Hover shows the card; a click keeps it open until the next click.
    local infoOpen = false
    local hovering = false
    local hoverToken = 0

    local function setHover(entered: boolean)
        hoverToken += 1
        local token = hoverToken
        if entered then
            if not hovering then
                hovering = true
                changed:Fire()
            end
        else
            -- A short grace period so the card does not flicker at the row's edge.
            task.delay(0.12, function()
                if token == hoverToken and hovering then
                    hovering = false
                    changed:Fire()
                end
            end)
        end
    end

    local okSlot, slotError = pcall(function()
        ctx:AddSlot({
            id = "sidebar",
            at = "sidebar.section",
            order = 1000,
            render = function(view, props)
                -- The figures are this machine's accounts: hide them only for a server on another machine.
                -- (The app's own server is not always keyed "local", e.g. "sidecar".)
                if not isThisMachine(props.server) then
                    return nil
                end
                if not state.claude and not state.chatgpt and not failed then
                    return nil -- nothing to show yet (a memo must return a node)
                end
                local ok, node = pcall(function()
                    local version = `{changed:Version()}:{I18n:Locale().id}:{infoOpen}:{hovering}`
                    return view:Memo("usage-sidebar", version, function()
                        local items: { UiNode } = {}
                        local claude = lineGroup("claude", state.claude)
                        local gpt = lineGroup("chatgpt", state.chatgpt)
                        if claude then
                            table.insert(items, claude)
                        end
                        if gpt then
                            table.insert(items, gpt)
                        end
                        if #items == 0 then
                            table.insert(
                                items,
                                ui.text(I18n:T("pill.error"), { key = "error", size = 12, color = "status-warning" })
                            )
                        end
                        local line = ui.row({
                            key = "usage-sidebar",
                            w = "full",
                            align = "center",
                            gap = 12,
                            px = 10,
                            py = 6,
                            radius = 6,
                            hover = "surface-hover",
                            press = "surface-press",
                            selected = infoOpen,
                            cursor = "pointer",
                            role = "button",
                            label = I18n:T("title"),
                            onHover = view:Handler(function(event)
                                setHover(event.entered == true)
                            end),
                            onPress = view:Handler(function()
                                infoOpen = not infoOpen
                                if infoOpen then
                                    refresh(false)
                                end
                                changed:Fire()
                            end),
                        }, items)
                        return ui.tooltip(
                            { key = "usage-tip", side = "right", align = "start", gap = 8, open = if infoOpen or hovering then true else nil },
                            { line, infoCard() }
                        )
                    end)
                end)
                if not ok then
                    report("sidebar.render", node)
                    return ui.text(I18n:T("pill.error"), { key = "usage-error", size = 12, color = "status-warning" })
                end
                return node
            end,
        })
    end)
    if not okSlot then
        report("sidebar.add", slotError)
    end

    ctx:AddCommand({
        id = "refresh",
        title = I18n:T("command.refresh"),
        run = function()
            refresh(true)
        end,
    })
end)
