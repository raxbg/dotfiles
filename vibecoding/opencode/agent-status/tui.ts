import { randomUUID } from "node:crypto"
import { Plugin } from "@opencode/plugin/tui"
import { AgentStatus } from "./rpc.js"

export default Plugin.define({
  id: "agent-status",
  setup(ctx) {
    const id = randomUUID()
    const location = ctx.location ?? ctx.data.location.default()
    const status = ctx.client.rpc(AgentStatus)
    const report = (present: boolean) => status.presence({ id, present }, {
      location: { directory: location.directory },
      signal: AbortSignal.timeout(2000),
    }).catch(() => {})

    let pending: Promise<unknown> | undefined
    const heartbeat = () => {
      pending ??= report(true).finally(() => { pending = undefined })
    }
    heartbeat()
    const timer = setInterval(heartbeat, 5000)
    return async () => {
      clearInterval(timer)
      await pending
      await report(false)
    }
  },
})
