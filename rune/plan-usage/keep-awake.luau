--!strict
local ui = require("@opencode/ui")
local MODES = { "always", "agent", "off" }

return function(ctx: WindowContext): ((View) -> UiNode)?
    if ctx:GetService("App").Platform ~= "linux" then return nil end

    local I18n = ctx:GetService("I18n")
    local Popover = ctx:GetService("Popover")
    local Store = ctx:GetService("Store")
    local Sessions = ctx:GetService("Sessions")
    local Server = ctx:GetService("Server")
    local Servers = ctx:GetService("Servers")
    local controller = ctx:GetService("Contracts"):Use("plan-usage.keep-awake")
    local mode = Store:Value("keepAwakeMode", "off")
    local status = Store:Memory("keepAwakeStatus", "off")

    local function reconcile()
        local api = controller:Get()
        if api then api.reconcile() end
    end

    local function sessionChanged()
        if mode:Get() == "agent" then task.defer(reconcile) end
    end

    Sessions.Changed:Connect(sessionChanged)
    Server:OnEvent("session.execution.", { server = "*" }):Connect(sessionChanged)
    Servers.Changed:Connect(sessionChanged)

    ctx:AddPopover({
        id = "keep-awake",
        title = I18n:T("awake.title"),
        width = 340,
        render = function(view)
            local current = mode:Get()
            local state = status:Get()
            local rows: { UiNode } = {
                ui.row({ key = "header", w = "full", align = "center", gap = 8 }, {
                    ui.text(I18n:T("awake.title"), { w = 0, grow = 1, size = 12, weight = "semibold", color = "text-strong" }),
                    ui.text(I18n:T("awake.status." .. state), {
                        size = 11, color = if state == "unavailable" then "status-warning" else "text-weak",
                    }),
                }),
                ui.divider({ key = "awake-divider" }),
            }
            for _, choice in MODES do
                local title = I18n:T("awake.mode." .. choice)
                local detail = I18n:T("awake.help." .. choice)
                local selected = current == choice
                table.insert(rows, ui.row({
                    key = "awake-" .. choice, w = "full", align = "center", gap = 8, px = 6, py = 5,
                    hover = "surface-hover", selected = selected, cursor = "pointer", role = "radio",
                    label = title, help = detail,
                    onPress = view:Handler(function()
                        mode:Set(choice)
                        reconcile()
                    end),
                }, {
                    ui.text(if selected then "●" else "○", { w = 14, textAlign = "center", size = 11, color = "icon-base" }),
                    ui.col({ key = "description", w = 0, grow = 1, gap = 2 }, {
                        ui.text(title, { size = 12, color = "text-strong" }),
                        ui.text(detail, { w = "full", wrap = true, size = 11, color = "text-weak" }),
                    }),
                }))
            end
            return ui.col({
                key = "keep-awake-panel", w = 320, pad = 12, gap = 6,
                fill = "bg-base", radius = 8, border = "border-weak",
            }, rows)
        end,
    })

    return function(view)
        local state = status:Get()
        local title = I18n:T("awake.title")
        local label = title .. " · " .. I18n:T("awake.status." .. state)
        return ui.row({
            key = "keep-awake-footer", align = "center", px = 8, py = 2,
            hover = "surface-hover", selected = Popover:IsOpen("keep-awake"), role = "button", cursor = "pointer",
            label = label, help = label, helpSide = "top",
            onPress = view:Handler(function()
                Popover:Toggle({ id = "keep-awake", anchorKey = "keep-awake-footer", side = "top", align = "end", gap = 6 })
            end),
        }, {
            ui.icon("resource-coffee", {
                size = 14,
                color = if state == "active" then "status-success" elseif state == "unavailable" then "status-warning" else "icon-weak",
            }),
        })
    end
end
