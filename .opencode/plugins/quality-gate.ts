import { Plugin } from "@opencode/plugin"
import { spawn } from "node:child_process"
import { join } from "node:path"

// OpenCode v2 plugin. The Git hooks remain the independent commit gate.
const COMMIT = /\bgit\s+(?:(?:-c\s+\S+|--git-dir(?:=|\s+)\S+|--work-tree(?:=|\s+)\S+| -C\s+\S+)\s+)*commit\b/i
const BYPASS = /\b(?:core\.hooksPath|HUSKY=0|SKIP=|GIT_CONFIG_|--no-verify|git\s+update-ref|git\s+write-tree|git\s+commit-tree)\b/i
const PROTECTED = /(?:^|[\s/'"])(?:\.githooks|quality-sensor|\.opencode\/plugins|\.golangci\.yml)(?:[\s/'"]|$)/i

function inspect(value: unknown): string {
  if (typeof value === "string") return value
  try { return JSON.stringify(value) ?? "" } catch { return "" }
}

function runSensor(root: string): Promise<{ ok: boolean; output: string }> {
  return new Promise((resolve) => {
    const child = spawn("bash", [join(root, "quality-sensor", "check.sh")], {
      cwd: root,
      env: process.env,
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 300_000,
    })
    let output = ""
    const collect = (chunk: Buffer) => { output = (output + chunk.toString()).slice(-20_000) }
    child.stdout.on("data", collect)
    child.stderr.on("data", collect)
    child.on("error", (error) => resolve({ ok: false, output: `Não foi possível executar o sensor: ${error.message}` }))
    child.on("close", (code) => resolve({ ok: code === 0, output: output.trim() || `Sensor terminou com código ${code}` }))
  })
}

export default Plugin.define({
  id: "fiber-quality-gate",
  async setup(ctx) {
    const root = ctx.location.directory

    async function check(command: string): Promise<string | undefined> {
      if (BYPASS.test(command) || (PROTECTED.test(command) && /\b(?:rm|mv|cp|sed|tee|chmod|git\s+add|git\s+config)\b/.test(command))) {
        return "BLOQUEADO: tentativa de alterar ou contornar os mecanismos de proteção."
      }
      if (!COMMIT.test(command)) return
      const result = await runSensor(root)
      if (result.ok) return
      return `COMMIT NEGADO PELO SENSOR (exit != 0).\n${result.output}\nCorrija os problemas indicados e tente novamente.`
    }

    // Permission denial is returned to the model as a tool error with the reason.
    await ctx.permission.hook("evaluate", async (event) => {
      if (!/bash|shell|exec|command/i.test(event.action)) return
      const reason = await check(event.resources.join(" ") + " " + inspect(event.metadata))
      if (reason) {
        event.effect = "deny"
        event.message = reason
      }
    })

    // Defense in depth: inspect tool input even if permission metadata differs.
    await ctx.tool.hook("execute.before", async (event) => {
      if (!/bash|shell|exec|command/i.test(event.tool)) return
      const reason = await check(inspect(event.input))
      if (reason) throw new Error(reason)
    })
  },
})
