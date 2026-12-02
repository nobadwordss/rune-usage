// Read plan limits through each signed-in CLI; neither protocol sends a model prompt.
import { spawn } from "node:child_process"
import { randomUUID } from "node:crypto"
import { homedir } from "node:os"
import manifest from "./package.json" with { type: "json" }

function readReply(
  command: string,
  args: string[],
  first: object,
  receive: (message: any, send: (message: object) => void) => unknown,
): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { cwd: homedir(), stdio: ["pipe", "pipe", "ignore"], windowsHide: true })
    let result: unknown
    let buffer = ""
    const fail = () => {
      reject(new Error("Account lookup unavailable"))
      child.kill("SIGKILL")
    }
    let timer = setTimeout(fail, 10_000)
    const send = (message: object) => child.stdin.write(JSON.stringify(message) + "\n")
    child.once("error", fail)
    child.once("close", () => {
      clearTimeout(timer)
      if (result !== undefined) resolve(result)
      else reject(new Error("CLI closed before returning limits"))
    })
    child.stdin.on("error", fail)
    child.stdout.on("error", fail)
    child.stdout.setEncoding("utf8")
    child.stdout.on("data", (chunk: string) => {
      if (result !== undefined) return
      buffer += chunk
      if (buffer.length > 1024 * 1024) return fail()
      let end: number
      while ((end = buffer.indexOf("\n")) !== -1) {
        const line = buffer.slice(0, end)
        buffer = buffer.slice(end + 1)
        if (!line.trim()) continue
        try {
          result = receive(JSON.parse(line), send)
        } catch {
          return fail()
        }
        if (result !== undefined) {
          clearTimeout(timer)
          timer = setTimeout(() => child.kill("SIGKILL"), 1000)
          child.stdin.end()
          return
        }
      }
    })
    send(first)
  })
}

export function readCodexLimits(): Promise<unknown> {
  let expected = 1
  const initialize = { method: "initialize", id: 1, params: { clientInfo: { name: "plan_usage", version: manifest.version } } }
  return readReply("codex", ["app-server", "--listen", "stdio://"], initialize, (message, send) => {
    if (message?.id !== expected || message.method) return
    if (message.error || !message.result) throw new Error("Codex RPC failed")
    if (expected === 2) return message.result
    expected = 2
    send({ method: "initialized", params: {} })
    send({ method: "account/rateLimits/read", id: 2, params: {} })
  })
}

export function readClaudeLimits(): Promise<unknown> {
  const id = randomUUID()
  const request = { type: "control_request", request_id: id, request: { subtype: "get_usage", skip_behaviors: true } }
  const args = ["--print", "--safe-mode", "--no-session-persistence", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
  return readReply(process.env.OPENCODE_CLAUDE_PATH || "claude", args, request, (message) => {
    const reply = message?.response
    if (message?.type !== "control_response" || reply?.request_id !== id) return
    if (reply.subtype !== "success" || !reply.response) throw new Error("Claude usage unavailable")
    return reply.response
  })
}
