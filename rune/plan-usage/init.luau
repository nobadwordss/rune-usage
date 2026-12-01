--!strict
-- Usage (plan-usage): remaining Claude and Codex limits in the footer or sidebar.
-- Reads the server half's RPC (plan-usage.get) and redraws on its "updated" event.
-- Passive readings are cached; the details button checks both signed-in CLIs.

local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

type Win = { key: string, usedPercent: number, resetsAt: number?, windowMinutes: number? }
type Snap = { windows: { Win }, updatedAt: number, source: string, plan: string? }
type Provider = "claude" | "chatgpt"

local BAR_WIDTH = 240
local BADGE_GAP = 4

-- Windows shown in the pill, in this order. Model-specific windows stay in the popover.
local PILL_ORDER = { "five_hour", "weekly" }
local PROVIDERS: { Provider } = { "claude", "chatgpt" }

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
    -- Orca's classifyWindowDuration tolerates one minute of drift in older CLI reports.
    -- Unknown durations remain unknown here (see THIRD-PARTY-NOTICES.txt).
    local minutes = w.windowMinutes
    if not minutes then return nil end
    if math.abs(minutes - 300) <= 1 then
        return "five_hour"
    elseif math.abs(minutes - 10080) <= 1 then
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
    local Popover = ctx:GetService("Popover")
    local Composer = ctx:GetService("Composer")
    local I18n = ctx:GetService("I18n")
    local System = ctx:GetService("System")
    local Store = ctx:GetService("Store")
    local inFooter = Store:Value("showInFooter", true)
    local detailed = Store:Value("showAllDetails", false)
    local expanded: Provider? = nil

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
    local state: { claude: Snap?, chatgpt: Snap?, openaiResponse: Snap? } = {}
    local canLookupAll = false
    local lookingUp = false
    local claudeLookupFailed = false
    local codexLookupFailed = false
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

    local function request(method: string, input: { [string]: any }): any
        local path = `/api/rpc/plan-usage/{method}`
        local dir = Composer:Directory()
        if dir and dir ~= "" then
            path = `{path}?location%5Bdirectory%5D={Server:EncodeUri(dir)}`
        end
        local ok, res = pcall(function()
            return Server:RequestAsync("POST", path, { input = input }, { server = "local", timeout = 20 })
        end)
        return if ok and res and res.ok and res.json then (res.json.output or (res.json.data and res.json.data.output)) else nil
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
            local out = request("get", { rescan = rescan == true })
            loading = false
            if type(out) == "table" then
                state.claude = parseSnap(out.claude)
                state.chatgpt = parseSnap(out.chatgpt)
                state.openaiResponse = parseSnap(out.openaiResponse)
                canLookupAll = out.canLookupAll == true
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

    local function lookupAll()
        if lookingUp then return end
        lookingUp = true
        claudeLookupFailed = false
        codexLookupFailed = false
        changed:Fire()
        task.spawn(function()
            local out = request("lookupAll", {})
            claudeLookupFailed = not (type(out) == "table" and out.claude == true)
            codexLookupFailed = not (type(out) == "table" and out.codex == true)
            lookingUp = false
            refresh(false)
            changed:Fire()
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

    local function resetText(provider: Provider, w: Win, source: string): string?
        local at = w.resetsAt
        if not at then
            return nil
        end
        local diff = at - nowSeconds()
        if diff <= 0 then
            if source == "codex-account" or source == "claude-account" then return I18n:T("lookup.reset") end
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

    local function providerTitle(provider: Provider, snap: Snap?): string
        if provider == "claude" then
            return "Claude"
        end
        local plan = if snap then snap.plan else nil
        if plan and plan ~= "" then
            return `Codex · {string.upper(string.sub(plan, 1, 1))}{string.sub(plan, 2)}`
        end
        return "Codex"
    end

    local function remainingBar(w: Win, width: number): UiNode
        return ui.box({ key = "track", w = width, h = 4, radius = 2, fill = "surface-3", clip = true }, {
            ui.box({ key = "fill", w = math.floor(width * leftExact(w) / 100 + 0.5), h = 4, radius = 2, fill = colorFor(leftShown(w)) }),
        })
    end

    local function windowBlock(provider: Provider, w: Win, source: string): UiNode
        local isExpired = expired(w)
        local remaining = leftShown(w)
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
            table.insert(children, remainingBar(w, BAR_WIDTH))
        end
        local reset = resetText(provider, w, source)
        if reset then
            table.insert(children, ui.text(reset, { key = "reset", size = 11, color = "text-weaker" }))
        end
        return ui.col({ key = `{provider}.{w.key}`, w = "full", gap = 3 }, children)
    end

    local function section(provider: Provider, snap: Snap?, sectionKey: string?, hideTitle: boolean?): UiNode?
        if not snap then return nil end
        local children: { UiNode } = {}
        if not hideTitle then
            table.insert(children, ui.text(providerTitle(provider, snap), { key = "title", size = 12, weight = "semibold", color = "text-strong" }))
        end
        for _, w in snap.windows do
            table.insert(children, windowBlock(provider, w, snap.source))
        end
        table.insert(children, ui.text(sourceText(snap), { key = "source", size = 10, color = "text-weaker" }))
        return ui.col({ key = sectionKey or provider, w = "full", gap = 6 }, children)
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

    -- One number per provider: the most restrictive *current general* window.
    -- Use the very same window for the row's countdown; model-specific pools stay in details.
    local function headline(provider: Provider, snap: Snap?): Win?
        local best: Win? = nil
        if snap then
            for _, w in snap.windows do
                if kindOf(provider, w) and not expired(w) and (not best or leftExact(w) < leftExact(best)) then
                    best = w
                end
            end
        end
        return best
    end

    -- Luau adaptation of Orca's formatResetDuration: floor to whole units and omit a
    -- zero trailing unit, so 23h 59m never becomes 1d early. See THIRD-PARTY-NOTICES.txt.
    local function resetIn(w: Win): string?
        if not w.resetsAt then return nil end
        local seconds = w.resetsAt - nowSeconds()
        if seconds <= 0 then return nil end
        local minutes = math.floor(seconds / 60)
        if minutes < 60 then
            return I18n:T("duration.minute", { count = minutes })
        end
        local hours = minutes // 60
        if hours >= 24 then
            local days = I18n:T("duration.day", { count = hours // 24 })
            local extraHours = hours % 24
            return if extraHours == 0 then days else days .. " " .. I18n:T("duration.hour", { count = extraHours })
        end
        local hourText = I18n:T("duration.hour", { count = hours })
        local extraMinutes = minutes % 60
        return if extraMinutes == 0 then hourText else hourText .. " " .. I18n:T("duration.minute", { count = extraMinutes })
    end

    local function summary(provider: Provider, snap: Snap?, view: View?): UiNode
        local w = headline(provider, snap)
        local providerName = if provider == "claude" then "Claude" else "Codex"
        local value = if w then tostring(leftShown(w)) .. "%" else "—"
        local parts = {
            ui.icon(if provider == "claude" then "claude" else "openai", { size = 13, color = LOGO_COLOR[provider] }),
            ui.text(if view then providerTitle(provider, snap) else providerName, { size = 12, color = "text-base" }),
        }
        if view then
            table.insert(parts, ui.spacer())
            if w then
                local countdown = resetIn(w)
                local window = windowName(provider, w)
                table.insert(parts, ui.text(if countdown then window .. " · " .. countdown else window, { size = 11, color = "text-weak" }))
                table.insert(parts, remainingBar(w, 32))
            else
                value = I18n:T(if snap then "left.unknown" else "noReading")
            end
        end
        local valueColor: Color = if w and leftShown(w) <= 25 then colorFor(leftShown(w)) else "text-base"
        table.insert(parts, ui.text(value, { key = "value", size = 12, weight = "medium", color = valueColor }))
        if not view or not snap then
            return ui.row({ key = provider, w = if view then "full" else nil, align = "center", gap = BADGE_GAP }, parts)
        end
        table.insert(parts, ui.icon(if expanded == provider then "chevron-down" else "chevron-right", { size = 12 }))
        return ui.row({
            key = provider .. "-summary", w = "full", align = "center", gap = BADGE_GAP,
            py = 4, hover = "surface-hover", cursor = "pointer", role = "button",
            label = providerTitle(provider, snap) .. " · " .. I18n:T("detailed"),
            onPress = view:Handler(function()
                expanded = if expanded == provider then nil else provider
                changed:Fire()
            end),
        }, parts)
    end

    local function infoCard(view: View?): UiNode
        local children: { UiNode } = {}
        local showAll = not view or detailed:Get()
        if view then
            local controls: { UiNode } = {}
            for _, mode in { "compact", "detailed" } do
                local full = mode == "detailed"
                table.insert(controls, ui.button({
                    key = mode, text = I18n:T(mode), size = "small",
                    variant = if full == showAll then "neutral" else "ghost", pressed = full == showAll,
                    onPress = view:Handler(function()
                        detailed:Set(full)
                        expanded = nil
                        changed:Fire()
                    end),
                }))
            end
            table.insert(controls, ui.spacer())
            if canLookupAll then
                local label = I18n:T("lookup.button")
                table.insert(controls, ui.iconButton({
                    key = "lookup-all", icon = "refresh", variant = "ghost", size = "small",
                    label = label, help = label, disabled = lookingUp, onPress = view:Handler(lookupAll),
                }))
            end
            table.insert(children, ui.row({ key = "card-actions", w = "full", align = "center", gap = 4 }, controls))
        end
        for _, provider in PROVIDERS do
            local snap = state[provider]
            if not showAll or not snap then
                table.insert(children, summary(provider, snap, view))
            end
            if showAll or expanded == provider then
                local block = section(provider, snap, provider .. "-windows", not showAll)
                if block then table.insert(children, block) end
                if provider == "chatgpt" then
                    local response = section(provider, state.openaiResponse, "openai-response")
                    if response then table.insert(children, response) end
                end
            end
        end
        table.insert(children, ui.row({ key = "antigravity", w = "full", align = "center", gap = 8 }, {
            ui.text("Antigravity", { size = 12, color = "text-weak" }), ui.spacer(),
            ui.text(I18n:T("notReported"), { size = 11, color = "text-weaker" }),
        }))
        if view and (claudeLookupFailed or codexLookupFailed) then
            local provider = if not claudeLookupFailed then "Codex" elseif not codexLookupFailed then "Claude" else "Claude / Codex"
            table.insert(children, ui.text(I18n:T("lookup.failed", { provider = provider }), {
                key = "lookup-error", size = 11, color = "status-warning",
            }))
        end
        if failed then
            local since = if lastOkMs > 0 then I18n:Date(lastOkMs, "time") else "?"
            table.insert(
                children,
                ui.text(I18n:T("error", { when = since }), { key = "error", size = 11, color = "status-warning" })
            )
        end
        return ui.col({
            key = "usage-info", w = if view then 336 else BAR_WIDTH + 24, maxH = 420, scrollY = true, pad = 12, gap = 10,
            fill = "bg-base", radius = 8, border = if view then "border-weak" else nil,
        }, children)
    end

    ctx:AddSetting({
        id = "show-in-footer", title = I18n:T("placement.footer"), description = I18n:T("placement.help"),
        render = function(view)
            return ui.switch({
                checked = inFooter:Get(), label = I18n:T("placement.footer"),
                onChange = view:Handler(function(event)
                    if event.checked ~= nil then inFooter:Set(event.checked) end
                end),
            })
        end,
    })
    inFooter.Changed:Connect(function()
        if Popover:IsOpen("details") then Popover:Close() end
        changed:Fire()
    end)

    -- Tooltip contents are inert in Rune. A click opens the interactive popover.
    ctx:AddPopover({
        id = "details",
        title = I18n:T("title"),
        width = 340,
        render = function(view)
            return view:Memo("details", `{changed:Version()}:{detailed:Version()}:{I18n:Locale().id}`, function()
                return infoCard(view)
            end)
        end,
    })

    local function toggleDetails(anchor: string, side: Side)
        if not Popover:IsOpen("details") then refresh(false) end
        Popover:Toggle({ id = "details", anchorKey = anchor, side = side, align = "start", gap = 6 })
        changed:Fire()
    end

    ctx:AddSlot({
        id = "footer", at = "window.bottom",
        render = function(view)
            if not inFooter:Get() or not isThisMachine(Servers:Current()) then return nil end
            local infoOpen = Popover:IsOpen("details")
            return view:Memo("usage-footer", `{changed:Version()}:{I18n:Locale().id}:{infoOpen}`, function()
                local groups = { ui.text(I18n:T("remaining"), { size = 11, color = "text-weak" }) }
                for _, provider in PROVIDERS do
                    table.insert(groups, summary(provider, state[provider], nil))
                end
                return ui.row({ key = "usage-footer-strip", w = "full", align = "center" }, {
                    ui.row({
                        key = "usage-footer", align = "center", gap = 10, px = 8, py = 2,
                        hover = "surface-hover", selected = infoOpen, role = "button", cursor = "pointer",
                        label = I18n:T("title"), onPress = view:Handler(function() toggleDetails("usage-footer", "top") end),
                    }, groups),
                })
            end)
        end,
    })

    local okSlot, slotError = pcall(function()
        ctx:AddSlot({
            id = "sidebar",
            at = "sidebar.section",
            order = 1000,
            render = function(view, props)
                -- The figures are this machine's accounts: hide them only for a server on another machine.
                -- (The app's own server is not always keyed "local", e.g. "sidecar".)
                if inFooter:Get() or not isThisMachine(props.server) then
                    return nil
                end
                if not state.claude and not state.chatgpt and not failed and not canLookupAll then
                    return nil -- nothing to show yet (a memo must return a node)
                end
                local ok, node = pcall(function()
                    local infoOpen = Popover:IsOpen("details")
                    local version = `{changed:Version()}:{I18n:Locale().id}:{infoOpen}`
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
                                ui.text(I18n:T(if failed then "pill.error" else "title"), { key = "empty", size = 12, color = "text-weak" })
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
                            onPress = view:Handler(function()
                                toggleDetails("usage-sidebar", "right")
                            end),
                        }, items)
                        return ui.tooltip(
                            { key = "usage-tip", side = "right", align = "start", gap = 8, disabled = infoOpen },
                            { line, infoCard(nil) }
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
