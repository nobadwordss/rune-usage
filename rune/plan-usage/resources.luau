--!strict
local ui = require("@opencode/ui")

local GROUPS = { "rune", "server", "browser", "terminal" }
local REFRESH_SECONDS = 2

type ProcessSample = { group: string, ticks: number, startedAt: number, rssKiB: number }
type Sample = {
    total: number,
    idle: number,
    ramKiB: number,
    availableKiB: number,
    processes: { [number]: ProcessSample },
}
type GroupUsage = { cpu: number?, rssKiB: number }

-- Scope process rows to this Rune instance and its local OpenCode server.
-- Emit only numeric counters and known group names; never emit command lines.
local SAMPLE_SCRIPT = [=[
export LC_ALL=C
exec awk -v rune="$PPID" -v sampler="$$" -v server="$1" '
function group(pid, inherited) {
    if (pid in groups) return groups[pid]
    if (pid <= 1 || pid == sampler || !(pid in parents)) return ""
    if (pid == rune) return groups[pid] = "rune"
    if (pid == server && names[pid] == "server") return groups[pid] = "server"
    groups[pid] = ""
    inherited = group(parents[pid])
    if (inherited != "") groups[pid] = names[pid] != "" ? names[pid] : inherited
    return groups[pid]
}

BEGIN {
    if ((getline < "/proc/stat") <= 0 || $1 != "cpu" || NF < 9) exit 1
    # Guest time is included in user/nice already.
    for (i = 2; i <= 9; i++) total += $i
    idle = $5 + $6
    close("/proc/stat")

    while ((getline < "/proc/meminfo") > 0) {
        if ($1 == "MemTotal:") ram = $2
        if ($1 == "MemAvailable:") available = $2
    }
    close("/proc/meminfo")
    if (total <= 0 || ram <= 0 || available == "") exit 1
    printf "%.0f %.0f %.0f %.0f\n", total, idle, ram, available

    command = "ps -eo pid=,ppid=,rss=,comm="
    while ((command | getline) > 0) {
        if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/) continue
        parents[$1] = $2
        rss[$1] = $3
        if (NF != 4) continue
        if ($4 == "opencode-cli" || $4 == "opencode") names[$1] = "server"
        if ($4 == "opencode-browse") names[$1] = "browser"
        if ($4 == "opencode-pty") names[$1] = "terminal"
    }
    if (close(command) != 0) exit 1

    for (pid in parents) {
        kind = group(pid)
        if (kind == "") continue
        path = "/proc/" pid "/stat"
        read = getline row < path
        close(path)
        if (read <= 0) continue
        # comm can contain spaces and parentheses. Fields after it begin with state.
        if (!sub(/^.*\) /, "", row) || split(row, fields) < 20 || fields[2] != parents[pid]) continue
        printf "%s %s %.0f %.0f %.0f\n", pid, kind, fields[12] + fields[13], fields[20], rss[pid]
    }
}'
]=]

local function parseSample(output: string): Sample?
    local total, idle, ram, available = output:match("^(%d+) (%d+) (%d+) (%d+)\n")
    if not total or not idle or not ram or not available then return nil end
    local sample: Sample = {
        total = tonumber(total) :: number,
        idle = tonumber(idle) :: number,
        ramKiB = tonumber(ram) :: number,
        availableKiB = tonumber(available) :: number,
        processes = {},
    }
    for pid, group, ticks, startedAt, rss in output:gmatch("\n(%d+) (%a+) (%d+) (%d+) (%d+)") do
        sample.processes[tonumber(pid) :: number] = {
            group = group,
            ticks = tonumber(ticks) :: number,
            startedAt = tonumber(startedAt) :: number,
            rssKiB = tonumber(rss) :: number,
        }
    end
    return sample
end

local function summarize(sample: Sample, previous: Sample?): (number?, { [string]: GroupUsage })
    local elapsed = if previous then sample.total - previous.total else 0
    local systemCpu = if previous and elapsed > 0
        then math.clamp(100 * (1 - (sample.idle - previous.idle) / elapsed), 0, 100)
        else nil
    local groups: { [string]: GroupUsage } = {}
    for pid, process in sample.processes do
        local usage = groups[process.group]
        if not usage then
            usage = { rssKiB = 0 }
            groups[process.group] = usage
        end
        usage.rssKiB += process.rssKiB
        local oldProcess = if previous then previous.processes[pid] else nil
        if elapsed > 0 and oldProcess and oldProcess.startedAt == process.startedAt and oldProcess.group == process.group then
            local ticks = math.max(0, process.ticks - oldProcess.ticks)
            usage.cpu = (usage.cpu or 0) + 100 * ticks / elapsed
        end
    end
    return systemCpu, groups
end

local function memory(kib: number): string
    if kib >= 1024 * 1024 then return string.format("%.1f GiB", kib / (1024 * 1024)) end
    return string.format("%.0f MiB", kib / 1024)
end

local function cpu(percent: number?): string
    if percent == nil then return "—" end
    if percent > 0 and percent < 0.1 then return "<0.1%" end
    return string.format("%.1f%%", percent)
end

local function summaryRow(key: string, label: string, value: string, primary: boolean?): UiNode
    local color = if primary then "text-strong" else "text-weak"
    local weight = if primary then "semibold" else nil
    return ui.row({ key = key, w = "full", align = "center", gap = 8 }, {
        ui.text(label, { size = 12, color = color, weight = weight }),
        ui.spacer(),
        ui.text(value, { size = 12, color = color, weight = weight, tabular = true }),
    })
end

local function processRow(key: string, name: string, cpuText: string, rssText: string, header: boolean?): UiNode
    local color = if header then "text-weak" else "text-base"
    return ui.row({ key = key, w = "full", align = "center", gap = 10, py = 2 }, {
        ui.text(name, { w = 0, grow = 1, size = 12, color = color, truncate = true }),
        ui.text(cpuText, { w = 52, textAlign = "end", size = 12, color = color, tabular = true }),
        ui.text(rssText, { w = 96, textAlign = "end", size = 12, color = color, tabular = true }),
    })
end

return function(ctx: WindowContext): ((View) -> UiNode)?
    local App = ctx:GetService("App")
    if App.Platform ~= "linux" then return nil end

    local I18n = ctx:GetService("I18n")
    local Popover = ctx:GetService("Popover")
    local Process = ctx:GetService("Process")
    local Server = ctx:GetService("Server")
    local changed = ctx:CreateSignal()
    local visible = true
    local polling = false
    local nextPoll: thread? = nil
    local failed = false
    local generation = 0
    local serverPid = ""
    local sample: Sample? = nil
    local systemCpu: number? = nil
    local groupUsage: { [string]: GroupUsage } = {}

    local function poll()
        if nextPoll then
            task.cancel(nextPoll)
            nextPoll = nil
        end
        if polling or not visible or not Popover:IsOpen("resources") then return end
        polling = true
        task.spawn(function()
            local requestGeneration = generation
            local output = Process:RunAsync({
                program = "sh", args = { "-c", SAMPLE_SCRIPT, "rune-usage-resources", serverPid },
                timeout = REFRESH_SECONDS,
            })
            polling = false
            if not visible or not Popover:IsOpen("resources") then return end
            if requestGeneration ~= generation then
                poll()
                return
            end
            local nextSample = if output.ok then parseSample(output.stdout) else nil
            failed = nextSample == nil
            if nextSample then
                systemCpu, groupUsage = summarize(nextSample, sample)
                sample = nextSample
            end
            changed:Fire()
            nextPoll = task.delay(REFRESH_SECONDS, function()
                nextPoll = nil
                poll()
            end)
        end)
    end

    local function open()
        if not visible or not Popover:IsOpen("resources") then return end
        generation += 1
        local requestGeneration = generation
        sample = nil
        failed = false
        serverPid = ""
        task.spawn(function()
            local result = Server:RequestAsync("GET", "/api/info", nil, { server = "local", timeout = 1 })
            local pid = if result.ok and type(result.json) == "table" then result.json.pid else nil
            if requestGeneration == generation and type(pid) == "number" and pid > 1 then
                serverPid = tostring(pid)
            end
        end)
        changed:Fire()
        poll()
    end

    App.VisibilityChanged:Connect(function(isVisible)
        visible = isVisible
        if visible and Popover:IsOpen("resources") then
            open()
        end
    end)

    ctx:AddPopover({
        id = "resources",
        title = I18n:T("resources.title"),
        width = 340,
        render = function(view)
            return view:Memo("resources", `{changed:Version()}:{I18n:Locale().id}`, function()
                local rows: { UiNode } = {}
                local current = sample
                if current then
                    local used = math.clamp(current.ramKiB - current.availableKiB, 0, current.ramKiB)
                    local share = used / current.ramKiB
                    table.insert(rows, summaryRow("ram", I18n:T("resources.ram"), `{memory(used)} / {memory(current.ramKiB)}`, true))
                    table.insert(rows, ui.row({
                        key = "ram-track", w = "full", h = 4, fill = "surface-3", radius = 2, clip = true,
                    }, {
                        ui.box({ key = "used", w = 0, h = 4, grow = share, fill = "icon-base" }),
                        ui.spacer({ key = "available", w = 0, grow = 1 - share }),
                    }))
                    table.insert(rows, summaryRow("system-cpu", I18n:T("resources.systemCpu"), cpu(systemCpu)))
                    table.insert(rows, ui.divider({ key = "process-divider" }))
                    local processes: { UiNode } = {
                        processRow("headings", I18n:T("resources.name"), "CPU", I18n:T("resources.rss"), true),
                    }
                    for _, group in GROUPS do
                        local usage = groupUsage[group]
                        table.insert(processes, processRow(
                            group, I18n:T("resources." .. group), cpu(if usage then usage.cpu else nil),
                            if usage then memory(usage.rssKiB) else "—"
                        ))
                    end
                    table.insert(rows, ui.col({ key = "process-table", w = "full", gap = 2 }, processes))
                elseif not failed then
                    table.insert(rows, ui.text(I18n:T("resources.loading"), { key = "loading", size = 12, color = "text-weak" }))
                end
                if failed then
                    table.insert(rows, ui.text(I18n:T("resources.unavailable"), { key = "error", size = 12, color = "status-warning" }))
                end
                return ui.col({ key = "resource-info", w = 320, pad = 12, gap = 8, fill = "bg-base", radius = 8, border = "border-weak" }, rows)
            end)
        end,
    })

    return function(view)
        local label = I18n:T("resources.title")
        return ui.row({
            key = "resources-footer", align = "center", px = 8, py = 2,
            hover = "surface-hover", role = "button", cursor = "pointer",
            label = label, help = label, helpSide = "top",
            onPress = view:Handler(function()
                if Popover:IsOpen("resources") then
                    Popover:Close()
                else
                    Popover:Open({ id = "resources", anchorKey = "resources-footer", side = "top", align = "end", gap = 6 })
                    -- The host commits the popover after this handler returns.
                    task.delay(0, open)
                end
            end),
        }, {
            ui.icon("resource-memory", { size = 14, color = "icon-weak" }),
        })
    end
end
