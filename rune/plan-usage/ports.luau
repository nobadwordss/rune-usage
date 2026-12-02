--!strict
local ui = require("@opencode/ui")
local PAGE_SIZE = 5

type Listener = {
    address: string,
    host: string,
    port: number,
    owners: { [string]: string },
}

local function parseListeners(output: string): { Listener }
    local listeners: { Listener } = {}
    local byAddress: { [string]: Listener } = {}
    for line in output:gmatch("[^\r\n]+") do
        local address, owners = line:match("^%s*LISTEN%s+%d+%s+%d+%s+(%S+)%s+%S+%s*(.*)$")
        local host, portText = (address or ""):match("^(.*):(%d+)$")
        local port = if portText then tonumber(portText) else nil
        if address and host and port and owners then
            local listener = byAddress[address]
            if not listener then
                listener = { address = address, host = host, port = port, owners = {} }
                byAddress[address] = listener
                table.insert(listeners, listener)
            end
            for name, pid in owners:gmatch('%("(.-)",pid=(%d+),fd=%d+%)') do
                listener.owners[pid] = name:gsub("%c", " ")
            end
        end
    end
    table.sort(listeners, function(a, b)
        if a.port == b.port then return a.address < b.address end
        return a.port < b.port
    end)
    return listeners
end

local function localAddress(listener: Listener): string
    local host = listener.host
    if host == "0.0.0.0" or host == "*" then return `127.0.0.1:{listener.port}` end
    if host == "[::]" or host == "::" then return `[::1]:{listener.port}` end
    if host:find(":", 1, true) and host:sub(1, 1) ~= "[" then return `[{host}]:{listener.port}` end
    return listener.address
end

return function(ctx: WindowContext): ((View) -> UiNode)?
    if ctx:GetService("App").Platform ~= "linux" then return nil end

    local I18n = ctx:GetService("I18n")
    local Popover = ctx:GetService("Popover")
    local Process = ctx:GetService("Process")
    local System = ctx:GetService("System")
    local Toast = ctx:GetService("Toast")
    local changed = ctx:CreateSignal()
    local listeners: { Listener }? = nil
    local page = 1
    local loading = false
    local failed = false

    local function refresh()
        if loading or not Popover:IsOpen("ports") then return end
        loading = true
        changed:Fire()
        task.spawn(function()
            local result = Process:RunAsync({
                program = "ss", args = { "-H", "-ltnp" },
                env = { LC_ALL = "C" }, timeout = 3,
            })
            loading = false
            failed = not result.ok
            if result.ok then
                local found = parseListeners(result.stdout)
                listeners = found
                page = math.min(page, math.max(1, math.ceil(#found / PAGE_SIZE)))
            end
            changed:Fire()
        end)
    end

    ctx:AddPopover({
        id = "ports",
        title = I18n:T("ports.title"),
        width = 340,
        render = function(view)
            return view:Memo("ports", `{changed:Version()}:{I18n:Locale().id}`, function()
                local refreshLabel = I18n:T("refresh")
                local children: { UiNode } = {
                    ui.row({ key = "header", w = "full", align = "center" }, {
                        ui.text(I18n:T("ports.listening"), { size = 12, weight = "semibold", color = "text-strong" }),
                        ui.spacer(),
                        ui.iconButton({
                            key = "refresh-ports", icon = "refresh", size = "small", variant = "ghost",
                            label = refreshLabel, help = refreshLabel, disabled = loading,
                            onPress = view:Handler(refresh),
                        }),
                    }),
                }
                local current = listeners or {}
                local first = (page - 1) * PAGE_SIZE + 1
                for index = first, math.min(first + PAGE_SIZE - 1, #current) do
                    local listener = current[index]
                    local labels: { string } = {}
                    for pid, name in listener.owners do
                        table.insert(labels, `{name} · PID {pid}`)
                    end
                    table.sort(labels)
                    local owners = if #labels > 0 then table.concat(labels, ", ") else I18n:T("ports.unknown")
                    local copyLabel = I18n:T("ports.copy")
                    table.insert(children, ui.row({ key = `listener-{index - first + 1}`, w = "full", align = "center", gap = 8 }, {
                        ui.col({ key = "details", w = 0, grow = 1, minW = 0, gap = 2 }, {
                            ui.row({ key = "address", w = "full", help = listener.address, align = "center" }, {
                                ui.text(listener.host, {
                                    key = "host", minW = 0, shrink = true, truncate = true,
                                    size = 12, color = "text-base", mono = true,
                                }),
                                ui.text(`:{listener.port}`, {
                                    key = "port", shrink = false, noWrap = true,
                                    size = 12, color = "text-base", mono = true,
                                }),
                            }),
                            ui.text(owners, { w = "full", size = 11, color = "text-weak", truncate = true, help = owners }),
                        }),
                        ui.iconButton({
                            key = "copy-address", icon = "copy", size = "small", variant = "ghost",
                            label = copyLabel .. " · " .. listener.address, help = copyLabel,
                            onPress = view:Handler(function()
                                System:CopyText(localAddress(listener))
                                Toast:Success(I18n:T("ports.copied"))
                            end),
                        }),
                    }))
                end
                local pages = math.ceil(#current / PAGE_SIZE)
                if pages > 1 then
                    local previous = I18n:T("ports.previous")
                    local next = I18n:T("ports.next")
                    table.insert(children, ui.row({ key = "pages", w = "full", align = "center", gap = 4 }, {
                        ui.spacer(),
                        ui.iconButton({
                            key = "previous-page", icon = "chevron-left", size = "small", disabled = page <= 1,
                            label = previous, help = previous,
                            onPress = view:Handler(function()
                                page -= 1
                                changed:Fire()
                            end),
                        }),
                        ui.text(`{page} / {pages}`, { key = "page", size = 11, color = "text-weak", tabular = true }),
                        ui.iconButton({
                            key = "next-page", icon = "chevron-right", size = "small", disabled = page >= pages,
                            label = next, help = next,
                            onPress = view:Handler(function()
                                page += 1
                                changed:Fire()
                            end),
                        }),
                        ui.spacer(),
                    }))
                end
                if failed then
                    table.insert(children, ui.text(I18n:T("ports.unavailable"), { key = "status", size = 12, color = "status-warning" }))
                elseif #current == 0 then
                    table.insert(children, ui.text(I18n:T(if loading or not listeners then "ports.loading" else "ports.empty"), {
                        key = "status", size = 12, color = "text-weak",
                    }))
                end
                return ui.col({
                    key = "port-list", w = 320,
                    pad = 12, gap = 8, fill = "bg-base", radius = 8, border = "border-weak",
                }, children)
            end)
        end,
    })

    return function(view)
        local label = I18n:T("ports.title")
        return ui.row({
            key = "ports-footer", align = "center", px = 8, py = 2,
            hover = "surface-hover", role = "button", cursor = "pointer",
            label = label, help = label, helpSide = "top",
            onPress = view:Handler(function()
                if Popover:IsOpen("ports") then
                    Popover:Close()
                else
                    Popover:Open({ id = "ports", anchorKey = "ports-footer", side = "top", align = "end", gap = 6 })
                    -- Wait for the host to commit the popover before scanning.
                    task.delay(0, refresh)
                end
            end),
        }, {
            ui.icon("resource-plug", { size = 14, color = "icon-weak" }),
        })
    end
end
