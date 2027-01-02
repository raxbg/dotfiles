import { execFile } from "node:child_process"
import { randomUUID } from "node:crypto"
import { createConnection, type Socket } from "node:net"
import { hostname } from "node:os"
import { basename, isAbsolute, join } from "node:path"
import { Plugin } from "@opencode/plugin"
import { AgentStatus } from "./rpc.js"

type Session = {
  title: string
  state: "running" | "ready"
  todo?: { current: number; total: number }
}

const escape = (text: string) => text.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;")
const subscribe = '{"subscribe":true}\n'

async function setup(ctx: Plugin.Context) {
  const runtime = process.env.XDG_RUNTIME_DIR
  const local = runtime ? { path: join(runtime, "waybar-agent-status", "socket") } : undefined
  const upstreamAddress = process.env.AGENT_STATUS_UPSTREAM?.trim() ?? ""
  const tcp = upstreamAddress.match(/^(?:\[([^\]]+)\]|([^:[\]\s]+)):(\d+)$/)
  const upstreamPort = Number(tcp?.[3])
  const upstream = isAbsolute(upstreamAddress) ? { path: upstreamAddress }
    : tcp && upstreamPort > 0 && upstreamPort <= 65535 ? { host: tcp[1] ?? tcp[2], port: upstreamPort }
    : undefined
  if (!local && !upstream) return

  const workspace = (process.env.OPENCODE_WORKSPACE ?? basename(ctx.location.directory)).slice(0, 200)
  const containerName = process.env.OPENCODE_CONTAINER_NAME || undefined
  const configuredPort = Number(process.env.AGENT_STATUS_PORT)
  const advertisedPort = Number.isInteger(configuredPort) && configuredPort > 0 && configuredPort <= 65535
    ? configuredPort : undefined
  const host = hostname()
  const id = randomUUID()
  const sessions = new Map<string, Session>()
  const terminals = new Map<string, ReturnType<typeof setTimeout>>()
  let socket: Socket | undefined
  let connected = false
  let direct = false
  let port: number | undefined
  let retry: ReturnType<typeof setTimeout> | undefined

  const publish = () => {
    if (!connected) return
    const active = [...sessions.values()].filter((session) => session.state === "running")
    if (!active.length && !terminals.size && !advertisedPort) {
      socket?.write(`${JSON.stringify({ id, state: "gone" })}\n`)
      return
    }
    const todos = active.filter((session) => session.todo?.total)
    const todo = todos.length ? { current: todos.reduce((sum, session) => sum + session.todo!.current, 0), total: todos.reduce((sum, session) => sum + session.todo!.total, 0) } : undefined
    const tooltip = [...sessions.values()].slice(-10).map((session) => {
      const progress = session.todo?.total ? ` ${session.todo.current}/${session.todo.total}` : ""
      const color = session.state === "running" ? "#d97706" : "#16a34a"
      const icon = session.state === "running" ? "●" : "✓"
      return `<span color="${color}">${icon} ${escape(session.title)}${progress}</span>`
    }).join("\n")
    const state = active.length ? "running" : "ready"
    socket?.write(`${JSON.stringify({ id, state, todo, tooltip, workspace, containerName, directory: ctx.location.directory, port: advertisedPort ?? port, ...(direct ? { host } : {}) })}\n`)
  }

  const touch = (id: string, session: Session) => {
    sessions.delete(id)
    sessions.set(id, session)
    if (sessions.size > 10) {
      const oldestReady = [...sessions].find(([, tracked]) => tracked.state === "ready")
      if (oldestReady) sessions.delete(oldestReady[0])
    }
    publish()
  }

  const connect = (fallback = !local) => {
    const target = fallback ? upstream : local
    if (!target) return
    const connection = createConnection(target)
    socket = connection
    direct = fallback
    port = undefined
    connection.setTimeout(5000, () => connection.destroy())
    const ready = () => {
      connection.setTimeout(0)
      connected = true
      publish()
      if (fallback && !containerName && !advertisedPort) {
        execFile("opencode", ["service", "status"], { timeout: 2000 }, (error, output) => {
          if (error || socket !== connection) return
          const value = Number(output.trim().match(/^http:\/\/\S+:(\d+)$/)?.[1])
          if (value > 0 && value <= 65535) {
            port = value
            publish()
          }
        })
      }
    }
    if (fallback) {
      let reply = ""
      const readHandshake = (chunk: Buffer) => {
        reply += chunk.toString("utf8", 0, subscribe.length - reply.length)
        if (!subscribe.startsWith(reply)) connection.destroy()
        else if (reply === subscribe) {
          connection.off("data", readHandshake)
          connection.resume()
          ready()
        }
      }
      connection.on("data", readHandshake)
      connection.once("connect", () => connection.write(subscribe))
    } else {
      connection.once("connect", ready)
    }
    connection.on("error", () => {})
    connection.on("close", () => {
      if (socket !== connection) return
      socket = undefined
      connected = false
      if (!fallback && upstream) connect(true)
      else retry = setTimeout(connect, 1000).unref()
    })
  }

  await ctx.rpc.register(AgentStatus, {
    async presence(input) {
      const { id, present } = input as { id: string; present: boolean }
      const previous = terminals.get(id)
      clearTimeout(previous)
      if (present) {
        // Expire clients that close without a chance to send their final update.
        terminals.set(id, setTimeout(() => {
          terminals.delete(id)
          publish()
        }, 15_000).unref())
        if (!previous) publish()
      } else if (terminals.delete(id)) {
        publish()
      }
      return {}
    },
  })

  // V2 has no public todo.updated event.
  await ctx.tool.hook("execute.after", ({ tool, status, sessionID, input }) => {
    if (tool !== "todowrite" || status !== "completed") return
    const todos = (input as { todos?: { status: string }[] } | undefined)?.todos
    if (!Array.isArray(todos)) return
    const session = sessions.get(sessionID) ?? { title: "Untitled session", state: "running" as const }
    const inProgress = todos.findIndex((item) => item.status === "in_progress")
    const complete = todos.every((item) => item.status === "completed" || item.status === "cancelled")
    touch(sessionID, { ...session, todo: { current: inProgress >= 0 ? inProgress + 1 : complete ? todos.length : 0, total: todos.length } })
  })

  const controller = new AbortController()
  connect()
  void (async () => {
    for await (const event of ctx.event.subscribe({
      types: ["session.created", "session.renamed", "session.deleted", "session.execution.started", "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"],
      signal: controller.signal,
    })) {
      const { sessionID } = event.data
      const tracked = sessions.get(sessionID)
      let location = event.location ?? (event.type === "session.created" ? event.data.location : undefined)
      let title = tracked?.title
      if (event.type === "session.execution.started" && (!location || !title)) {
        const session = await ctx.session.get({ sessionID }, { signal: controller.signal }).catch(() => undefined)
        location ??= session?.location
        title ??= session?.title?.slice(0, 200)
      }
      if (location ? location.directory !== ctx.location.directory || location.workspaceID !== ctx.location.workspaceID : !tracked) continue
      const session = tracked ?? { title: title || "Untitled session", state: "ready" as const }
      if (event.type === "session.created" || event.type === "session.renamed") {
        touch(sessionID, { ...session, title: event.data.title?.slice(0, 200) || "Untitled session" })
      } else if (event.type === "session.deleted") {
        if (sessions.delete(sessionID)) publish()
      } else {
        touch(sessionID, { ...session, state: event.type === "session.execution.started" ? "running" : "ready" })
      }
    }
  })().catch((error) => { if (!controller.signal.aborted) console.error("agent-status event stream failed", error) })

  return () => {
    controller.abort()
    clearTimeout(retry)
    for (const timeout of terminals.values()) clearTimeout(timeout)
    socket?.destroy()
    socket = undefined
  }
}

export default Plugin.define({ id: "agent-status", setup })
