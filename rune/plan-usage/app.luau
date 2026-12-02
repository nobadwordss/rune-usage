--!strict
local plugin = require("@opencode/plugin")

return plugin.defineApp(function(ctx)
    if ctx:GetService("App").Platform ~= "linux" then return end

    local Process = ctx:GetService("Process")
    local Sessions = ctx:GetService("Sessions")
    local Contracts = ctx:GetService("Contracts")
    local Store = ctx:GetService("Store")
    local mode = Store:Value("keepAwakeMode", "off")
    local status = Store:Memory("keepAwakeStatus", "off")
    local inhibitor: ProcessHandle? = nil
    local requested = false

    local function stop()
        local handle = inhibitor
        inhibitor = nil
        if handle and not handle:Write("", true) then handle:Kill() end
    end

    local function agentWorking(): boolean
        for _, session in Sessions:List({ server = "*" }) do
            if session.status == "busy" then return true end
        end
        return false
    end

    local function reconcile()
        local choice = mode:Get()
        local shouldHold = choice == "always" or (choice == "agent" and agentWorking())
        if not shouldHold then
            requested = false
            stop()
            status:Set(if choice == "agent" then "waiting" else "off")
            return
        end
        if requested then return end
        requested = true
        status:Set("starting")
        local handle = Process:Spawn({
            program = "systemd-inhibit",
            args = {
                "--no-ask-password", "--what=sleep:idle", "--who=Rune Usage",
                "--why=Keep the computer awake while using OpenCode Rune", "--mode=block",
                "sh", "-c", 'printf "ready\\n"; IFS= read -r _; exit 0',
            },
            -- The command starts after the lock is acquired and releases it when stdin closes.
            keepStdin = true,
        })
        inhibitor = handle
        handle.Output:Connect(function(stream, text)
            if inhibitor == handle and stream == "stdout" and text:match("ready") then
                status:Set("active")
            end
        end)
        handle.Exited:Connect(function()
            if inhibitor ~= handle then return end
            inhibitor = nil
            status:Set("unavailable")
        end)
    end

    -- Window halves observe session changes; this half owns one lock for the app.
    Contracts:Provide("plan-usage.keep-awake", { reconcile = reconcile })
    ctx.Disposing:Connect(stop)
    reconcile()
end)
