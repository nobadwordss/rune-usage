--!strict
-- Usage (plan-usage): Claude and Codex plan limits in the footer or sidebar.
-- Reads the server half's RPC (plan-usage.get) and redraws on its "updated" event.
-- Passive readings are cached; automatic and manual checks use both signed-in CLIs.

local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")
local mountResources = require("@self/resources")
local mountPorts = require("@self/ports")
local mountKeepAwake = require("@self/keep-awake")

type Win = { key: string, usedPercent: number, resetsAt: number?, windowMinutes: number?, observedAt: number? }
type Snap = { windows: { Win }, source: string, plan: string? }
type Provider = "claude" | "chatgpt"
type Credit = {
    kind: "balance" | "disabled" | "none" | "unlimited",
    amount: string?,
    currency: string?,
    observedAt: number?,
}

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
                observedAt = if type(w.observedAt) == "number" and w.observedAt > 0 then w.observedAt else nil,
            })
        end
    end
    if #wins == 0 then
        return nil
    end
    return {
        windows = wins,
        source = if type(v.source) == "string" then v.source else "",
        plan = if type(v.plan) == "string" then v.plan else nil,
    }
end

local function parseCredit(v: any): Credit?
    if type(v) ~= "table" then return nil end
    local kind = v.kind
    if kind == "balance" then
        if type(v.amount) ~= "string" then return nil end
    elseif kind ~= "disabled" and kind ~= "none" and kind ~= "unlimited" then
        return nil
    end
    return {
        kind = kind,
        amount = if type(v.amount) == "string" then v.amount else nil,
        currency = if type(v.currency) == "string" then v.currency else nil,
        observedAt = if type(v.observedAt) == "number" and v.observedAt > 0 then v.observedAt else nil,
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
    local renderResources = mountResources(ctx)
    local renderPorts = mountPorts(ctx)
    local renderKeepAwake = mountKeepAwake(ctx)
    local inFooter = Store:Value("showInFooter", true)
    local autoRefresh = Store:Value("autoRefresh", true)
    local detailed = Store:Value("showAllDetails", false)
    local showUsed = Store:Value("showUsed", false)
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
    showUsed.Changed:Connect(function()
        changed:Fire()
    end)

    local function modeLabel(): string
        return I18n:T(if showUsed:Get() then "used" else "remaining")
    end

    local function displayPercent(remaining: number): number
        return if showUsed:Get() then 100 - remaining else remaining
    end

    local function percentLabel(remaining: number): string
        local value = displayPercent(remaining)
        if value > 0 and value < 1 then return "<1" end
        if value > 99 and value < 100 then return ">99" end
        -- Keep ordinary used/remaining labels complementary, including at a half percent.
        return tostring(displayPercent(math.floor(remaining + 0.5)))
    end

    local state: { claude: Snap?, chatgpt: Snap?, openaiResponse: Snap? } = {}
    local credits: { [Provider]: Credit? } = {}
    local canLookupAll = false
    local autoRefreshIntervalMs = 0
    local nextAutoRefreshMs = 0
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
                local reportedCredits = if type(out.credits) == "table" then out.credits else {}
                for _, provider in PROVIDERS do
                    credits[provider] = parseCredit(reportedCredits[provider])
                end
                canLookupAll = out.canLookupAll == true
                autoRefreshIntervalMs = if type(out.autoRefreshIntervalMs) == "number" then out.autoRefreshIntervalMs else 0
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

    local function lookupAll(automatic: boolean)
        if lookingUp then return end
        lookingUp = true
        nextAutoRefreshMs = System:Now() + autoRefreshIntervalMs
        claudeLookupFailed = false
        codexLookupFailed = false
        changed:Fire()
        task.spawn(function()
            local out = request("lookupAll", if automatic then { automatic = true } else {})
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

    local function sourceText(source: string, observedAt: number?): string
        local key = `source.{source}`
        local label = if I18n:Has(key) then I18n:T(key) else source
        if not observedAt then return label end
        local recent = System:Now() - observedAt < 20 * 3600 * 1000
        local updated = I18n:Date(observedAt, if recent then "time" else "monthDayTime")
        return I18n:T("updated", { when = updated, source = label })
    end

    local function creditBlock(provider: Provider): UiNode
        local credit = credits[provider]
        local value = I18n:T("notReported")
        if credit then
            local amount = credit.amount
            if credit.kind == "balance" and amount then
                local whole = string.match(amount, "^[^.]+") or amount
                if whole == "-0" then whole = "0" end
                value = if credit.currency then `{whole} {credit.currency}` else I18n:T("credits.amount", { amount = whole })
            else
                value = I18n:T(`credits.{credit.kind}`)
            end
        end
        local children: { UiNode } = {
            ui.row({ key = "balance", w = "full", align = "center", gap = 8 }, {
                ui.text(I18n:T("credits.title"), { size = 12, color = "text-base" }),
                ui.spacer(),
                ui.text(value, { size = 12, color = if credit then "text-base" else "text-weaker" }),
            }),
        }
        if credit and credit.observedAt then
            local source = if provider == "claude" then "claude-account" else "codex-account"
            table.insert(children, ui.text(sourceText(source, credit.observedAt), { key = "source", size = 10, color = "text-weaker" }))
        end
        return ui.col({ key = provider .. "-credits", w = "full", gap = 3 }, children)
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

    local function usageBar(w: Win, width: number): UiNode
        return ui.box({ key = "track", w = width, h = 4, radius = 2, fill = "surface-3", clip = true }, {
            ui.box({ key = "fill", w = math.floor(width * displayPercent(leftExact(w)) / 100 + 0.5), h = 4, radius = 2, fill = colorFor(leftExact(w)) }),
        })
    end

    local function windowBlock(provider: Provider, w: Win, source: string, showObservation: boolean): UiNode
        local isExpired = expired(w)
        local remaining = leftExact(w)
        local valueText = if isExpired then I18n:T("left.unknown")
            else I18n:T(if showUsed:Get() then "used.percent" else "left", { percent = percentLabel(remaining) })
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
            table.insert(children, usageBar(w, BAR_WIDTH))
        end
        local reset = resetText(provider, w, source)
        if reset then
            table.insert(children, ui.text(reset, { key = "reset", size = 11, color = "text-weaker" }))
        end
        if showObservation then
            table.insert(children, ui.text(sourceText(source, w.observedAt), { key = "source", size = 10, color = "text-weaker" }))
        end
        return ui.col({ key = `{provider}.{w.key}`, w = "full", gap = 3 }, children)
    end

    local function section(provider: Provider, snap: Snap?, sectionKey: string?, hideTitle: boolean?): UiNode?
        if not snap then return nil end
        local children: { UiNode } = {}
        if not hideTitle then
            table.insert(children, ui.text(providerTitle(provider, snap), { key = "title", size = 12, weight = "semibold", color = "text-strong" }))
        end
        local observedAt = snap.windows[1].observedAt
        local sameTime = true
        for _, w in snap.windows do
            if w.observedAt ~= observedAt then
                sameTime = false
                break
            end
        end
        for _, w in snap.windows do
            table.insert(children, windowBlock(provider, w, snap.source, not sameTime))
        end
        if sameTime then
            table.insert(children, ui.text(sourceText(snap.source, observedAt), { key = "source", size = 10, color = "text-weaker" }))
        end
        return ui.col({ key = sectionKey or provider, w = "full", gap = 6 }, children)
    end

    Server:OnEvent("rpc.plan-usage.updated", { server = "*" }):Connect(function()
        refresh(false)
    end)
    I18n.Changed:Connect(function()
        changed:Fire()
    end)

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

    -- Show cached figures immediately. Check wall time at each countdown tick
    -- so waking from sleep triggers at most one check, not a backlog.
    local ticks = 0
    local function tick()
        ticks += 1
        if autoRefresh:Get() and autoRefreshIntervalMs > 0 and System:Now() >= nextAutoRefreshMs
            and not lookingUp and isThisMachine(Servers:Current()) then
            lookupAll(true)
        elseif ticks % 5 == 0 then
            refresh(false)
        else
            changed:Fire()
        end
        task.delay(60, tick)
    end
    task.delay(60, tick)
    refresh(false)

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
                    local remaining = leftExact(w)
                    table.insert(
                        windows,
                        ui.row({ key = kind, align = "center", gap = BADGE_GAP }, {
                            ui.text(I18n:T(`short.{kind}`), { key = "name", size = 12, color = "text-weak" }),
                            ui.text(if isExpired then "↻" else `{percentLabel(remaining)}%`, {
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
        local value = if w then `{percentLabel(leftExact(w))}%` else "—"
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
                table.insert(parts, usageBar(w, 32))
            else
                value = I18n:T(if snap then "left.unknown" else "noReading")
            end
        end
        local valueColor: Color = if w and leftExact(w) <= 25 then colorFor(leftExact(w)) else "text-base"
        table.insert(parts, ui.text(value, { key = "value", size = 12, weight = "medium", color = valueColor }))
        if not view or (not snap and not credits[provider]) then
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
            local function choice(key: string, selected: boolean, pick: () -> ())
                table.insert(controls, ui.button({
                    key = key, text = I18n:T(key), size = "small",
                    variant = if selected then "neutral" else "ghost", pressed = selected,
                    onPress = view:Handler(pick),
                }))
            end
            for _, mode in { "compact", "detailed" } do
                local full = mode == "detailed"
                choice(mode, full == showAll, function()
                    detailed:Set(full)
                    expanded = nil
                    changed:Fire()
                end)
            end
            table.insert(controls, ui.spacer())
            for _, mode in { "remaining", "used" } do
                local used = mode == "used"
                choice(mode, used == showUsed:Get(), function() showUsed:Set(used) end)
            end
            if canLookupAll then
                local label = I18n:T("lookup.button")
                table.insert(controls, ui.iconButton({
                    key = "lookup-all", icon = "refresh", variant = "ghost", size = "small",
                    label = label, help = label, disabled = lookingUp, onPress = view:Handler(function() lookupAll(false) end),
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
                table.insert(children, creditBlock(provider))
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
    ctx:AddSetting({
        id = "auto-refresh", title = I18n:T("autoRefresh.title"), description = I18n:T("autoRefresh.help"),
        render = function(view)
            return ui.switch({
                checked = autoRefresh:Get(), label = I18n:T("autoRefresh.title"),
                onChange = view:Handler(function(event)
                    if event.checked ~= nil then autoRefresh:Set(event.checked) end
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
            local showUsage = inFooter:Get() and isThisMachine(Servers:Current())
            if not showUsage and not renderResources and not renderPorts and not renderKeepAwake then return nil end
            local infoOpen = Popover:IsOpen("details")
            local keepAwakeButton = if renderKeepAwake then renderKeepAwake(view) else nil
            local children = view:Memo("usage-footer", `{changed:Version()}:{I18n:Locale().id}:{infoOpen}:{showUsage}`, function()
                local children: { UiNode } = {}
                if showUsage then
                    local groups: { UiNode } = {}
                    for _, provider in PROVIDERS do
                        table.insert(groups, summary(provider, state[provider], nil))
                    end
                    table.insert(children, ui.row({
                        key = "usage-mode", align = "center", px = 8, py = 2,
                        hover = "surface-hover", role = "button", cursor = "pointer",
                        label = I18n:T("mode.toggle") .. " · " .. modeLabel(),
                        onPress = view:Handler(function() showUsed:Set(not showUsed:Get()) end),
                    }, { ui.text(modeLabel(), { size = 11, color = "text-weak" }) }))
                    table.insert(children, ui.row({
                        key = "usage-footer", align = "center", gap = 10, px = 8, py = 2,
                        hover = "surface-hover", selected = infoOpen, role = "button", cursor = "pointer",
                        label = I18n:T("title"), onPress = view:Handler(function() toggleDetails("usage-footer", "top") end),
                    }, groups))
                end
                return ui.row({ key = "usage-footer-left", align = "center" }, children)
            end)
            local strip: { UiNode } = {}
            if children then table.insert(strip, children) end
            if keepAwakeButton or renderResources or renderPorts then
                table.insert(strip, ui.spacer())
                if keepAwakeButton then table.insert(strip, keepAwakeButton) end
                if renderResources then table.insert(strip, renderResources(view)) end
                if renderPorts then table.insert(strip, renderPorts(view)) end
            end
            return ui.row({ key = "usage-footer-strip", w = "full", align = "center" }, strip)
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
                        else
                            table.insert(items, 1, ui.text(modeLabel(), { key = "mode", size = 11, color = "text-weak" }))
                        end
                        local line = ui.row({
                            key = "usage-sidebar",
                            w = "full",
                            wrap = true,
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
