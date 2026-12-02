// node --test server/codex-account.test.mjs (Node 22.18+)
import test from "node:test"
import assert from "node:assert/strict"
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises"
import { join, delimiter } from "node:path"
import { tmpdir } from "node:os"
import { setTimeout as delay } from "node:timers/promises"

test("explicit lookup is coalesced; failures, absent windows and distinct logins keep their meaning", {
  skip: process.platform === "win32" ? "fixture uses a POSIX executable" : false,
}, async (t) => {
  const root = await mkdtemp(join(tmpdir(), "plan-usage-test-"))
  t.after(() => rm(root, { recursive: true, force: true }))
  const setEnv = (key, value) => {
    const saved = process.env[key]
    process.env[key] = value
    t.after(() => { if (saved == null) delete process.env[key]; else process.env[key] = saved })
  }
  setEnv("HOME", root)
  setEnv("XDG_DATA_HOME", root)
  setEnv("CODEX_HOME", join(root, "codex-home"))
  setEnv("PATH", root + delimiter + process.env.PATH)
  const data = process.platform === "darwin" ? join(root, "Library/Application Support/opencode-plan-usage") : join(root, "opencode-plan-usage")
  await mkdir(data, { recursive: true })
  const log = { source: "codex-cli", updatedAt: 10, windows: [{ key: "primary", usedPercent: 77, windowMinutes: 10080 }] }
  await writeFile(join(data, "state.json"), JSON.stringify({ chatgpt: log }))
  const fixture = join(root, "reply")
  const calls = join(root, "calls")
  const pool = {
    limitId: "codex", planType: "pro", primary: { usedPercent: 78, windowDurationMins: 10080, resetsAt: 1800000000 },
    credits: { balance: "0.00", hasCredits: false, unlimited: false },
  }
  await writeFile(fixture, JSON.stringify({ rateLimitsByLimitId: { codex: pool } }))
  await writeFile(join(root, "codex"), `#!/usr/bin/env node
const fs = require("node:fs")
const rl = require("node:readline").createInterface({ input: process.stdin })
rl.on("line", line => {
  const m = JSON.parse(line)
  fs.appendFileSync(${JSON.stringify(calls)}, m.method+"\\n")
  if (m.method === "initialize") console.log(JSON.stringify({id:1,result:{}}))
  if (m.method === "account/rateLimits/read") setTimeout(() => console.log(JSON.stringify({id:2,result:JSON.parse(fs.readFileSync(${JSON.stringify(fixture)}))})), 150)
})
`, { mode: 0o700 })
  const { default: plugin } = await import("./index.ts")
  async function location() {
    let rpc, headers
    const dispose = await plugin.setup({
      rpc: { register: async (_, methods) => { rpc = methods; return { events: { emit: async () => {} } } } },
      event: { subscribe: async function* () {} },
      session: { hook: (key, run) => { if (key === "http.response") headers = run } },
    })
    t.after(dispose)
    return { rpc, headers }
  }
  const a = await location(), b = await location()
  const legacy = await a.rpc.get({ rescan: true })
  assert.deepEqual(legacy.chatgpt, log)
  assert.deepEqual(legacy.credits, { claude: null, chatgpt: null })
  await assert.rejects(readFile(calls), { code: "ENOENT" })
  assert.deepEqual(await Promise.all([a.rpc.lookup({}), b.rpc.lookup({})]), [{ ok: true }, { ok: true }])
  assert.equal(await readFile(calls, "utf8"), "initialize\ninitialized\naccount/rateLimits/read\n")
  const firstCheck = await a.rpc.get({})
  const checked = firstCheck.chatgpt
  assert.equal(firstCheck.credits.chatgpt.kind, "balance")
  assert.equal(firstCheck.credits.chatgpt.amount, "0.00")
  assert.equal(checked.source, "codex-account")
  assert.equal(checked.windows.length, 1)
  assert.equal(checked.windows[0].usedPercent, 78)
  assert.equal(checked.windows[0].windowMinutes, 10080)
  b.headers({ response: { headers: new Headers({ "x-codex-primary-used-percent":"13", "x-codex-primary-window-minutes":"300" }) } })
  let state
  for (let i = 0; i < 50; i++) {
    state = await b.rpc.get({})
    if (state.openaiResponse) break
    await delay(10)
  }
  assert.deepEqual(state.chatgpt, checked)
  assert.deepEqual(state.credits.chatgpt, firstCheck.credits.chatgpt)
  assert.equal(state.openaiResponse.windows[0].usedPercent, 13)
  assert.equal(state.openaiResponse.windows[0].windowMinutes, 300)
  const claude = join(root, "claude")
  const claudeCalls = join(root, "claude-calls")
  const claudeFixture = join(root, "claude-reply")
  const claudeLimits = { five_hour: { utilization: 1, resets_at: "2027-01-01T00:00:00Z" }, seven_day: { utilization: 0 } }
  await writeFile(claudeFixture, JSON.stringify({
    rate_limits_available: true,
    rate_limits: {
      ...claudeLimits,
      spend: {
        enabled: true,
        balance: { amount_minor: 405, exponent: 2, currency: "usd" },
        limit: { amount_minor: 2000, exponent: 2, currency: "USD" },
      },
    },
  }))
  setEnv("OPENCODE_CLAUDE_PATH", claude)
  await writeFile(claude, `#!/usr/bin/env node
const fs = require("node:fs")
const rl = require("node:readline").createInterface({ input: process.stdin })
rl.on("line", line => {
  const m = JSON.parse(line)
  if (m.type !== "control_request" || m.request?.subtype !== "get_usage" || !m.request.skip_behaviors) process.exit(2)
  fs.appendFileSync(${JSON.stringify(claudeCalls)}, "usage\\n")
  setTimeout(() => console.log(JSON.stringify({ type:"control_response", response:{request_id:m.request_id, subtype:"success",
    response:JSON.parse(fs.readFileSync(${JSON.stringify(claudeFixture)}))
  } })), 200)
})
`, { mode: 0o700 })
  await assert.rejects(readFile(claudeCalls), { code: "ENOENT" })
  const both = { claude: true, codex: true }
  assert.deepEqual(await Promise.all([a.rpc.lookupAll({}), b.rpc.lookupAll({})]), [both, both])
  assert.equal(await readFile(claudeCalls, "utf8"), "usage\n")
  assert.equal((await readFile(calls, "utf8")).split("account/rateLimits/read").length - 1, 2)
  const afterBoth = await a.rpc.get({})
  assert.equal(afterBoth.claude.source, "claude-account")
  assert.deepEqual(afterBoth.claude.windows.map(w => w.usedPercent), [1, 0])
  assert.equal(afterBoth.claude.windows[0].resetsAt, 1798761600)
  assert.deepEqual(afterBoth.credits.claude, {
    kind: "balance", amount: "4.05", currency: "USD", observedAt: afterBoth.credits.claude.observedAt,
  })
  assert.ok(afterBoth.credits.claude.observedAt > 0)
  const automatic = { automatic: true }
  const counts = async () => [await readFile(claudeCalls, "utf8"), await readFile(calls, "utf8")]
  const beforeAuto = await counts()
  assert.equal(afterBoth.autoRefreshIntervalMs, 5 * 60_000)
  assert.deepEqual(await b.rpc.lookupAll(automatic), both)
  assert.deepEqual(await counts(), beforeAuto)
  // Only Claude is due. Two different workspaces hitting the timer still run it once.
  const file = join(data, "state.json")
  const saved = JSON.parse(await readFile(file, "utf8"))
  saved.claudeLookup.startedAt -= afterBoth.autoRefreshIntervalMs
  await writeFile(file, JSON.stringify(saved))
  assert.deepEqual(await Promise.all([a.rpc.lookupAll(automatic), b.rpc.lookupAll(automatic)]), [both, both])
  assert.deepEqual(await counts(), [beforeAuto[0] + "usage\n", beforeAuto[1]])
  await writeFile(fixture, JSON.stringify({ rateLimitsByLimitId: { other: pool } }))
  assert.deepEqual(await a.rpc.lookupAll({}), { claude: true, codex: false })
  const afterFailure = await counts()
  assert.deepEqual(await b.rpc.lookupAll(automatic), { claude: true, codex: false })
  assert.deepEqual(await counts(), afterFailure)
  const failedCodex = await a.rpc.get({})
  assert.deepEqual(failedCodex.chatgpt, afterBoth.chatgpt)
  assert.deepEqual(failedCodex.credits.chatgpt, afterBoth.credits.chatgpt)
  await writeFile(claudeFixture, JSON.stringify({
    rate_limits_available: true,
    rate_limits: { ...claudeLimits, extra_usage: { is_enabled: true, monthly_limit: 2000, used_credits: 405 } },
  }))
  await writeFile(fixture, JSON.stringify({ rateLimits: { limitId: "codex", credits: { unlimited: true } } }))
  assert.deepEqual(await a.rpc.lookupAll({}), both)
  const creditOnlyCodex = await a.rpc.get({})
  assert.equal(creditOnlyCodex.credits.claude, null)
  assert.equal(creditOnlyCodex.credits.chatgpt.kind, "unlimited")
  assert.deepEqual(creditOnlyCodex.chatgpt, afterBoth.chatgpt)
  await writeFile(claudeFixture, JSON.stringify({ rate_limits: { spend: { enabled: false, balance: null } } }))
  assert.deepEqual(await a.rpc.lookupAll({}), both)
  assert.equal((await a.rpc.get({})).credits.claude.kind, "disabled")
  await rm(claude)
  const lastClaude = await a.rpc.get({})
  await writeFile(fixture, JSON.stringify({ rateLimitsByLimitId: { codex: pool } }))
  assert.deepEqual(await a.rpc.lookupAll({}), { claude: false, codex: true })
  const failedClaude = await a.rpc.get({})
  assert.deepEqual(failedClaude.claude, lastClaude.claude)
  assert.deepEqual(failedClaude.credits.claude, lastClaude.credits.claude)
  const lastCodex = (await a.rpc.get({})).chatgpt
  await writeFile(fixture, JSON.stringify({ rateLimitsByLimitId: { other: pool } }))
  assert.deepEqual(await a.rpc.lookup({}), { ok: false })
  await rm(join(root, "codex"))
  setEnv("PATH", root)
  assert.deepEqual(await a.rpc.lookup({}), { ok: false })
  assert.deepEqual((await a.rpc.get({})).chatgpt, lastCodex)
})
