// Usage (plan-usage): server half.
// Records what is left of the Claude and ChatGPT plans from local observations and official CLI account checks.
// It never reads a login token or credential file, never keeps raw payloads, and never
// changes a request, response or frame.
// - Claude: native.rateLimit that OpenCode attaches to session.step.ended (Claude Code's rate_limit_event).
// - ChatGPT: the Codex CLI's own session logs (~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl,
//   token_count events). Live x-codex-* rate-limit headers and codex.rate_limits WebSocket
//   frames on OpenCode's own OpenAI responses are also read when present.
// State is shared across plugin instances (one per location) through one JSON file under a lock.
import { readClaudeLimits, readCodexLimits } from "./account-clis.ts"
import { constants } from "node:fs"
import { lstat, mkdir, open, readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises"
import { randomUUID } from "node:crypto"
import { homedir } from "node:os"
import { join } from "node:path"

const ID = "plan-usage"
// Per-platform data folder: XDG on Linux, Application Support on macOS, LOCALAPPDATA on Windows.
function dataDir(): string {
  if (process.platform === "darwin") return join(homedir(), "Library/Application Support/opencode-plan-usage")
  if (process.platform === "win32")
    return join(process.env.LOCALAPPDATA ?? join(homedir(), "AppData/Local"), "opencode-plan-usage")
  return join(process.env.XDG_DATA_HOME || join(homedir(), ".local/share"), "opencode-plan-usage")
}
const DIR = dataDir()
const FILE = join(DIR, "state.json")
const LOCK = join(DIR, "state.lock")
const LOCK_STALE_MS = 10_000
const UI_LOG = join(DIR, "ui-errors.log")
const UI_LOG_MAX = 64 * 1024
// The Codex CLI keeps its files in CODEX_HOME, ~/.codex by default.
const CODEX_ROOT = join(process.env.CODEX_HOME || join(homedir(), ".codex"), "sessions")
const CODEX_RESCAN_MS = 60_000
const AUTO_REFRESH_MS = 3 * 60_000
const CODEX_FILES = 6
const TAIL_BLOCK = 256 * 1024
const TAIL_MAX = 4 * 1024 * 1024

type Win = { key: string; usedPercent: number; resetsAt?: number; windowMinutes?: number; observedAt: number }
type Snap = { plan?: string; windows: Win[]; updatedAt: number; source: string }
type Credits =
  | { kind: "balance"; amount: string; currency?: string }
  | { kind: "disabled" | "none" | "unlimited" }
type CreditReading = Credits & { observedAt: number }
type AccountReading = { snapshot?: Snap; credits?: Credits }
type Provider = "claude" | "chatgpt" | "codexLog"
type Lookup = { id: string; startedAt: number; ok?: boolean }
type State = Partial<Record<Provider, Snap>> & {
  codexAccount?: Snap
  claudeAccount?: Snap
  codexCredits?: CreditReading
  claudeCredits?: CreditReading
  lookup?: Lookup
  claudeLookup?: Lookup
}
// "replace": the report lists every window (missing = none). "merge": it may list only some.
type Update = { provider: Provider; snap: Snap; mode: "replace" | "merge" }

const RPC = {
  id: ID,
  methods: {
    get: {
      input: { type: "object", properties: { rescan: { type: "boolean" } } },
      output: { type: "object" },
    },
    lookup: {
      input: { type: "object", properties: {}, additionalProperties: false },
      output: { type: "object" },
    },
    lookupAll: {
      input: { type: "object", properties: { automatic: { type: "boolean" } }, additionalProperties: false },
      output: { type: "object" },
    },
    // The desktop half reports its own Luau errors here so they can be read from a file.
    report: {
      input: { type: "object", properties: { where: { type: "string" }, message: { type: "string" } } },
      output: { type: "object" },
    },
  },
  events: {
    updated: { schema: { type: "object" } },
  },
}

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms))

function num(v: unknown): number | undefined {
  if (typeof v === "number" && Number.isFinite(v)) return v
  if (typeof v === "string" && v.trim() !== "" && Number.isFinite(Number(v))) return Number(v)
  return undefined
}

function percentFromUtilization(u: number): number {
  // Claude reports a fraction (0.61 = 61 % used).
  return u <= 1 ? u * 100 : u
}

// Seconds since the epoch, from an absolute time (s or ms) or a relative "after seconds".
function resetFrom(o: Record<string, unknown>, nowMs: number): number | undefined {
  const abs = num(o.resets_at ?? o.reset_at)
  if (abs !== undefined) return abs > 1e12 ? Math.round(abs / 1000) : abs
  const after = num(o.reset_after_seconds ?? o.resets_in_seconds)
  if (after !== undefined) return Math.round(nowMs / 1000 + after)
  return undefined
}

// ---- state file -----------------------------------------------------------------------

async function withLock<T>(fn: () => Promise<T>): Promise<T> {
  await mkdir(DIR, { recursive: true, mode: 0o700 })
  const deadline = Date.now() + 5_000
  for (;;) {
    try {
      await mkdir(LOCK)
      break
    } catch (error: any) {
      if (error?.code !== "EEXIST") throw error
      try {
        const s = await stat(LOCK)
        if (Date.now() - s.mtimeMs > LOCK_STALE_MS) {
          await rm(LOCK, { recursive: true, force: true })
          continue
        }
      } catch {}
      if (Date.now() > deadline) throw new Error("plan-usage: state lock timeout")
      await sleep(25 + Math.random() * 50)
    }
  }
  try {
    return await fn()
  } finally {
    await rm(LOCK, { recursive: true, force: true }).catch(() => {})
  }
}

async function readState(): Promise<State> {
  try {
    const state = JSON.parse(await readFile(FILE, "utf8")) as State
    // Earlier releases kept either the CLI log or OpenCode response under chatgpt.
    if (state.chatgpt?.source === "codex-cli") {
      state.codexLog = state.chatgpt
      delete state.chatgpt
    }
    return state
  } catch (error: any) {
    if (error?.code === "ENOENT") return {}
    if (error instanceof SyntaxError) return {}
    throw error
  }
}

async function writeState(state: State) {
  const tmp = `${FILE}.${randomUUID()}.tmp`
  await writeFile(tmp, JSON.stringify(state), { flag: "wx", mode: 0o600 })
  await rename(tmp, FILE)
}

function merge(prev: Snap | undefined, update: Update): Snap | undefined {
  const { snap, mode } = update
  if (prev && prev.updatedAt > snap.updatedAt) return undefined // older than what we hold
  const windows = new Map<string, Win>()
  if (prev && mode === "merge") for (const w of prev.windows) windows.set(w.key, w)
  for (const w of snap.windows) windows.set(w.key, w)
  return { ...snap, plan: snap.plan ?? prev?.plan, windows: [...windows.values()] }
}

// ---- Claude ---------------------------------------------------------------------------

function claudeRateLimit(event: any): any {
  for (const native of [event?.data?.native, event?.properties?.native, event?.native, event?.data?.data?.native]) {
    if (!native || typeof native !== "object") continue
    if (native.rateLimit) return native.rateLimit
    for (const v of Object.values(native)) if (v && typeof v === "object" && (v as any).rateLimit) return (v as any).rateLimit
  }
  return undefined
}

function parseClaude(rl: any): Snap | undefined {
  if (!rl || typeof rl !== "object") return undefined
  const now = Date.now()
  const windows: Win[] = []
  const uw = rl.unifiedWindows
  if (uw && typeof uw === "object") {
    for (const [key, v] of Object.entries<any>(uw)) {
      const u = num(v?.utilization)
      if (u === undefined) continue
      windows.push({ key, usedPercent: percentFromUtilization(u), resetsAt: num(v?.resetsAt), observedAt: now })
    }
  } else {
    const u = num(rl.utilization)
    if (u !== undefined && typeof rl.rateLimitType === "string")
      windows.push({ key: rl.rateLimitType, usedPercent: percentFromUtilization(u), resetsAt: num(rl.resetsAt), observedAt: now })
  }
  if (windows.length === 0) return undefined
  return { windows, updatedAt: now, source: "claude-code" }
}

function claudeCredits(limits: any): Credits | undefined {
  // The spending cap and amount used are separate from the prepaid balance.
  const balance = limits?.spend?.balance
  const minor = balance?.amount_minor
  const exponent = balance?.exponent
  const currency = balance?.currency
  if (Number.isSafeInteger(minor) && Number.isInteger(exponent) && exponent >= 0 && exponent <= 6
      && typeof currency === "string" && /^[a-z]{3}$/i.test(currency)) {
    const digits = String(Math.abs(minor)).padStart(exponent + 1, "0")
    const amount = exponent > 0 ? `${digits.slice(0, -exponent)}.${digits.slice(-exponent)}` : digits
    return { kind: "balance", amount: minor < 0 ? `-${amount}` : amount, currency: currency.toUpperCase() }
  }
  if ((limits?.spend?.enabled ?? limits?.extra_usage?.is_enabled) === false) return { kind: "disabled" }
}

// get_usage reports percentages (1 means 1%), unlike native.rateLimit's fractions.
function claudeAccountReading(result: any): AccountReading {
  const limits = result?.rate_limits
  const credits = claudeCredits(limits)
  if (!result?.rate_limits_available || !limits) return { credits }
  const now = Date.now()
  const windows: Win[] = []
  for (const key of ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "seven_day_oauth_apps"]) {
    const row = limits[key]
    const used = row?.utilization
    if (typeof used !== "number" || !Number.isFinite(used) || used < 0 || used > 100) continue
    const reset = typeof row.resets_at === "string" ? Date.parse(row.resets_at) : NaN
    windows.push({ key, usedPercent: used, resetsAt: Number.isFinite(reset) ? reset / 1000 : undefined, observedAt: now })
  }
  const snapshot = windows.length ? { windows, updatedAt: now, source: "claude-account" } : undefined
  return { snapshot, credits }
}

// ---- ChatGPT / Codex ------------------------------------------------------------------

function codexWindow(key: string, w: any, nowMs: number): Win | undefined {
  if (!w || typeof w !== "object") return undefined
  const used = num(w.used_percent)
  if (used === undefined) return undefined
  return { key, usedPercent: used, windowMinutes: num(w.window_minutes), resetsAt: resetFrom(w, nowMs), observedAt: nowMs }
}

// A full Codex rate-limit snapshot: { primary, secondary (null = none), plan_type, limit_id }.
function parseCodexSnapshot(rl: any, source: string, observedAt: number): Snap | undefined {
  if (!rl || typeof rl !== "object") return undefined
  if (typeof rl.limit_id === "string" && rl.limit_id !== "codex") return undefined // another limit pool
  const windows: Win[] = []
  for (const key of ["primary", "secondary"]) {
    const w = codexWindow(key, rl[key], observedAt)
    if (w) windows.push(w)
  }
  if (windows.length === 0) return undefined
  return { plan: typeof rl.plan_type === "string" ? rl.plan_type : undefined, windows, updatedAt: observedAt, source }
}

function codexCredits(credits: any): Credits | undefined {
  if (credits?.unlimited === true) return { kind: "unlimited" }
  const amount = credits?.balance
  if (typeof amount === "string" && /^-?\d+(?:\.\d+)?$/.test(amount)) return { kind: "balance", amount }
  if (credits?.hasCredits === false) return { kind: "none" }
}

function codexAccountReading(result: any): AccountReading {
  const pool = result?.rateLimitsByLimitId != null ? result.rateLimitsByLimitId.codex : result?.rateLimits
  if (!pool || (pool.limitId != null && pool.limitId !== "codex")) return {}
  const now = Date.now()
  const windows: Win[] = []
  for (const key of ["primary", "secondary"]) {
    const w = pool[key]
    if (!w || typeof w.usedPercent !== "number" || w.usedPercent < 0 || w.usedPercent > 100) continue
    const win = codexWindow(key, { used_percent: w.usedPercent, window_minutes: w.windowDurationMins, resets_at: w.resetsAt }, now)
    if (win) windows.push(win)
  }
  const plan = typeof pool.planType === "string" ? pool.planType : undefined
  const snapshot = windows.length ? { source: "codex-account", plan, windows, updatedAt: now } : undefined
  return { snapshot, credits: codexCredits(pool.credits) }
}

// Each account has its own reservation so old Codex-only clients can share a combined check.
async function lookupAccount(provider: "claude" | "codex", automatic = false): Promise<boolean> {
  const marker = provider === "claude" ? "claudeLookup" : "lookup"
  const account = provider === "claude" ? "claudeAccount" : "codexAccount"
  const creditKey = provider === "claude" ? "claudeCredits" : "codexCredits"
  const id = randomUUID()
  const lookup = await withLock(async () => {
    const state = await readState()
    const previous = state[marker]
    if (previous) {
      const age = Date.now() - previous.startedAt
      if (age >= 0 && age < 15_000 && previous.ok === undefined) return previous
      if (automatic && age >= 0 && age < AUTO_REFRESH_MS && previous.ok !== undefined) return previous
    }
    state[marker] = { id, startedAt: Date.now() }
    await writeState(state)
    return state[marker]
  })
  if (lookup.id !== id) {
    if (lookup.ok !== undefined) return lookup.ok
    while (Date.now() - lookup.startedAt < 15_000) {
      const state = await readState()
      const current = state[marker]
      if (current?.id !== lookup.id) {
        return Math.max(state[account]?.updatedAt ?? 0, state[creditKey]?.observedAt ?? 0) >= lookup.startedAt
      }
      if (current.ok !== undefined) return current.ok
      await sleep(150)
    }
    return false
  }

  const read = provider === "claude" ? readClaudeLimits().then(claudeAccountReading) : readCodexLimits().then(codexAccountReading)
  const { snapshot, credits } = await read.catch((): AccountReading => ({}))
  const ok = !!(snapshot || credits)
  const observedAt = Date.now()
  return withLock(async () => {
    const state = await readState()
    const current = state[marker]
    if (current?.id !== id) return false
    if (snapshot) state[account] = snapshot
    if (ok) state[creditKey] = credits ? { ...credits, observedAt } : undefined
    current.ok = ok
    await writeState(state)
    return ok
  })
}

const HEADER_FIELDS = ["used-percent", "window-minutes", "reset-at", "reset-after-seconds"] as const

function parseCodexHeaders(headers: Headers): Snap | undefined {
  const now = Date.now()
  const windows: Win[] = []
  for (const key of ["primary", "secondary"]) {
    const raw: Record<string, unknown> = {}
    for (const field of HEADER_FIELDS) {
      const value = headers.get(`x-codex-${key}-${field}`)
      if (value !== null) raw[field.replace(/-/g, "_")] = value
    }
    const w = codexWindow(key, raw, now)
    if (w) windows.push(w)
  }
  if (windows.length === 0) return undefined
  const plan = headers.get("x-codex-plan-type") ?? undefined
  return { plan, windows, updatedAt: now, source: "chatgpt-response" }
}

// Plain, non-symlinked entries only: date folders and rollout-*.jsonl files.
async function plainEntries(dir: string, pattern: RegExp, kind: "dir" | "file"): Promise<string[]> {
  const out: string[] = []
  for (const name of await readdir(dir)) {
    if (!pattern.test(name)) continue
    const s = await lstat(join(dir, name))
    if (s.isSymbolicLink()) continue
    if (kind === "dir" ? s.isDirectory() : s.isFile()) out.push(name)
  }
  return out.sort().reverse()
}

async function recentCodexLogs(): Promise<string[]> {
  const files: string[] = []
  try {
    const root = await lstat(CODEX_ROOT)
    if (!root.isDirectory() || root.isSymbolicLink()) return files
    for (const y of await plainEntries(CODEX_ROOT, /^\d{4}$/, "dir"))
      for (const m of await plainEntries(join(CODEX_ROOT, y), /^\d{2}$/, "dir"))
        for (const d of await plainEntries(join(CODEX_ROOT, y, m), /^\d{2}$/, "dir")) {
          for (const f of await plainEntries(join(CODEX_ROOT, y, m, d), /^rollout-.*\.jsonl$/, "file")) {
            files.push(join(CODEX_ROOT, y, m, d, f))
            if (files.length >= CODEX_FILES) return files
          }
        }
  } catch {}
  return files
}

// Reads the file from the end in blocks and returns the newest token_count rate-limit snapshot.
async function newestInLog(path: string): Promise<Snap | undefined> {
  let handle
  try {
    handle = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW)
    const { size } = await handle.stat()
    let end = size
    let carry = ""
    let read = 0
    while (end > 0 && read < TAIL_MAX) {
      const start = Math.max(0, end - TAIL_BLOCK)
      const buf = Buffer.alloc(end - start)
      await handle.read(buf, 0, buf.length, start)
      read += buf.length
      const text = buf.toString("utf8") + carry
      const lines = text.split("\n")
      carry = start > 0 ? (lines.shift() ?? "") : ""
      for (let i = lines.length - 1; i >= 0; i--) {
        const line = lines[i]
        if (!line.includes('"token_count"') || !line.includes('"rate_limits"')) continue
        let j: any
        try {
          j = JSON.parse(line)
        } catch {
          continue // a line still being written
        }
        if (j?.type !== "event_msg" || j?.payload?.type !== "token_count") continue
        const at = Date.parse(j.timestamp)
        if (!Number.isFinite(at)) continue
        const snap = parseCodexSnapshot(j.payload.rate_limits, "codex-cli", at)
        if (snap) return snap
      }
      end = start
    }
  } catch {
  } finally {
    await handle?.close().catch(() => {})
  }
  return undefined
}

async function newestCodexSnapshot(): Promise<Snap | undefined> {
  let best: Snap | undefined
  for (const file of await recentCodexLogs()) {
    const snap = await newestInLog(file)
    if (snap && (!best || snap.updatedAt > best.updatedAt)) best = snap
  }
  return best
}

// ---- plugin ---------------------------------------------------------------------------

export default {
  id: ID,
  async setup(ctx: any) {
    let registration: any
    let lastError: string | undefined
    let lastCodexScan = 0

    // Hooks only enqueue numbers; one worker coalesces and writes them, off the response path.
    const pending = new Map<Provider, Update>()
    let worker: Promise<void> | undefined

    const flush = async () => {
      while (pending.size > 0) {
        const batch = [...pending.values()]
        pending.clear()
        try {
          const changed = await withLock(async () => {
            const state = await readState()
            const providers: Provider[] = []
            for (const update of batch) {
              const next = merge(state[update.provider], update)
              if (next) {
                state[update.provider] = next
                providers.push(update.provider)
              }
            }
            if (providers.length) await writeState(state)
            return providers
          })
          lastError = undefined
          for (const provider of changed) await registration?.events?.emit("updated", { provider })
        } catch (error: any) {
          lastError = error?.code ?? error?.name ?? "error"
        }
      }
    }

    const enqueue = (update: Update) => {
      const prev = pending.get(update.provider)
      if (prev && prev.mode === "merge" && update.mode === "merge") {
        const windows = new Map(prev.snap.windows.map((w) => [w.key, w]))
        for (const w of update.snap.windows) windows.set(w.key, w)
        update = { ...update, snap: { ...update.snap, windows: [...windows.values()] } }
      }
      pending.set(update.provider, update)
      worker ??= flush().finally(() => {
        worker = undefined
        if (pending.size) enqueue(pending.values().next().value as Update)
      })
    }

    const scanCodex = async () => {
      lastCodexScan = Date.now()
      const snap = await newestCodexSnapshot()
      if (snap) enqueue({ provider: "codexLog", snap, mode: "replace" })
    }

    registration = await ctx.rpc.register(RPC, {
      get: async (input: any) => {
        if (input?.rescan || Date.now() - lastCodexScan > CODEX_RESCAN_MS) {
          await scanCodex()
          await worker
        }
        const state = await readState().catch(() => ({}) as State)
        const passive = (state.codexLog?.updatedAt ?? 0) > (state.chatgpt?.updatedAt ?? 0) ? state.codexLog : state.chatgpt
        return {
          claude: (state.claudeAccount?.updatedAt ?? 0) > (state.claude?.updatedAt ?? 0) ? state.claudeAccount : state.claude ?? null,
          chatgpt: state.codexAccount ?? passive ?? null,
          openaiResponse: state.codexAccount ? state.chatgpt ?? null : null,
          credits: { claude: state.claudeCredits ?? null, chatgpt: state.codexCredits ?? null },
          canLookup: true, canLookupAll: true, autoRefreshIntervalMs: AUTO_REFRESH_MS, now: Date.now(), error: lastError ?? null,
        }
      },
      lookup: async () => {
        const ok = await lookupAccount("codex")
        if (ok) await registration.events.emit("updated", { provider: "chatgpt" })
        return { ok }
      },
      lookupAll: async (input?: { automatic?: boolean }) => {
        const automatic = input?.automatic === true
        const [claude, codex] = await Promise.all([
          lookupAccount("claude", automatic).catch(() => false), lookupAccount("codex", automatic).catch(() => false),
        ])
        if (claude || codex) await registration.events.emit("updated", { provider: "all" })
        return { claude, codex }
      },
      report: async (input: any) => {
        const where = String(input?.where ?? "?").slice(0, 80)
        const message = String(input?.message ?? "").slice(0, 2000)
        try {
          await mkdir(DIR, { recursive: true, mode: 0o700 })
          const size = await stat(UI_LOG).then((s) => s.size).catch(() => 0)
          if (size > UI_LOG_MAX) await rm(UI_LOG, { force: true })
          await writeFile(UI_LOG, `${new Date().toISOString()} [${where}] ${message}\n`, { flag: "a", mode: 0o600 })
        } catch {}
        return {}
      },
    })

    void scanCodex()

    // Claude: native.rateLimit on session.step.ended.
    const controller = new AbortController()
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({ types: ["session.step.ended"], signal: controller.signal })) {
          const snap = parseClaude(claudeRateLimit(event))
          if (snap) enqueue({ provider: "claude", snap, mode: "merge" })
        }
      } catch (error: any) {
        if (!controller.signal.aborted) lastError = error?.name ?? "subscribe"
      }
    })()

    const registrations: any[] = []
    // ChatGPT over HTTP: read only the rate-limit headers; the response is left untouched.
    try {
      registrations.push(
        await ctx.session.hook(
          "http.response",
          (event: any) => {
            const headers: Headers | undefined = event?.response?.headers
            const snap = headers ? parseCodexHeaders(headers) : undefined
            if (snap) enqueue({ provider: "chatgpt", snap, mode: "merge" })
          },
          { providerID: "openai" },
        ),
      )
    } catch {}

    // ChatGPT over WebSocket: codex.rate_limits frames only; the frame is left untouched.
    try {
      registrations.push(
        await ctx.session.hook(
          "experimental.ws.receive",
          (event: any) => {
            const frame: unknown = event?.frame
            if (typeof frame !== "string" || !frame.includes('"codex.rate_limits"')) return
            let message: any
            try {
              message = JSON.parse(frame)
            } catch {
              return
            }
            if (message?.type !== "codex.rate_limits") return
            const snap = parseCodexSnapshot(
              { ...(message.rate_limits ?? {}), plan_type: message.plan_type ?? message.rate_limits?.plan_type },
              "chatgpt-response",
              Date.now(),
            )
            if (snap) enqueue({ provider: "chatgpt", snap, mode: "replace" })
          },
          { providerID: "openai" },
        ),
      )
    } catch {}

    return async () => {
      controller.abort()
      for (const r of registrations) await r?.dispose?.().catch?.(() => {})
      await worker?.catch(() => {})
      await registration?.dispose?.()?.catch?.(() => {})
    }
  },
}
