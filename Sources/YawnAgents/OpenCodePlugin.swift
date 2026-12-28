import Foundation

extension OpenCode {
    /// The plugin, which is the only thing that Yawn gives OpenCode. Plain JavaScript that needs nothing but what OpenCode brings.
    /// `setup` is for OpenCode 2 and `server` for the last versions before it. Never throws, and never holds OpenCode up.
    ///
    /// Written from OpenCode's guide (opencode.ai/docs, December 2026) and its public source, versions 1.18 to 2.6.7:
    /// - The guide's example waits for `session.idle`, but version 2 never sends that. `session.execution…` comes in pairs, also
    ///   for a turn that the user stopped.
    /// - One OpenCode in the background does the work for all windows. It runs a copy of this for each folder, every copy hears
    ///   of every chat, and one from before a change may stay. So they all share what they know.
    /// - A subagent is a chat of its own, with a parent.
    /// - A command that takes long goes on in the background while the turn ends, and its end begins a new one. A `persistent` one
    ///   is meant to stay, like a server. Some commands hold up the turn instead, and no event comes until they are done. They
    ///   don't run below OpenCode, so Yawn needs their numbers during a turn too.
    static func plugin(at file: URL, hook: URL, events: URL?) -> String {
        func quote(_ text: String) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
        }
        return #"""
        // Yawn wrote this. It tells Yawn, an app on this Mac, whether OpenCode works, so that the Mac stays awake until it's done.
        // Yawn only gets one word and the numbers of the commands that take long. No chats, code or names.
        // To remove it, switch OpenCode off in Yawn's Settings.
        import { spawn } from "node:child_process"
        import { existsSync } from "node:fs"

        const me = \#(quote(file.path)), hook = \#(quote(hook.path))
        const args = [\#((["opencode"] + (events.map { [$0.path] } ?? [])).map(quote).joined(separator: ", "))]

        const all = (globalThis[Symbol.for("yawn.1")] ??= {
          seen: new Set(), works: new Map(), parents: new Map(), asks: new Map(), blocked: new Set(), commands: new Map(), said: "", at: 0, busy: false,
        })

        function begin(chat) {
          if (typeof chat !== "string") return
          all.works.set(chat, Date.now())
          all.blocked.delete(chat)
        }

        function end(chat) {
          all.works.delete(chat)
          all.blocked.delete(chat)
          for (const [ask, asker] of all.asks) if (asker === chat) all.asks.delete(ask)
        }

        /** The chat and those that may wait for it. */
        function line(chat) {
          const found = []
          for (let one = chat; one && found.length < 20; one = all.parents.get(one)) found.push(one)
          return found
        }

        function heard(event, data) {
          try {
            if (event.id) {
              if (all.seen.has(event.id)) return
              all.seen.add(event.id)
              if (all.seen.size > 1000) all.seen.delete(all.seen.values().next().value)
            }
            const chat = data.sessionID ?? data.form?.sessionID ?? data.info?.id
            switch (event.type) {
              case "session.execution.started":
              case "session.step.started":
                begin(chat)
                break
              case "session.step.ended":
              case "session.tool.called":
              case "session.tool.success":
              case "session.tool.failed":
              case "message.part.updated":
                if (all.works.has(chat)) begin(chat)
                break
              case "session.execution.succeeded":
              case "session.execution.failed":
              case "session.execution.interrupted":
              case "session.idle":
                end(chat)
                break
              case "session.status":
                if (data.status.type === "idle") end(chat)
                else begin(chat)
                break
              case "session.created": {
                const parent = data.parentID ?? data.info?.parentID
                if (parent) all.parents.set(chat, parent)
                break
              }
              case "session.deleted":
                end(chat)
                all.parents.delete(chat)
                break
              case "permission.asked":
              case "question.asked":
              case "form.created":
                all.asks.set(data.id ?? data.form.id, chat)
                for (const one of line(chat)) all.blocked.add(one)
                break
              case "permission.replied":
              case "question.replied":
              case "question.rejected":
              case "form.replied":
              case "form.cancelled":
                all.asks.delete(data.requestID ?? data.id)
                for (const one of line(chat)) if (all.works.has(one)) begin(one)
                break
              case "shell.created":
                if (data.info.pid > 1 && data.info.metadata?.persistent !== true) {
                  all.commands.set(data.info.id, { pid: data.info.pid, at: Date.now() })
                  setTimeout(tell, 60000).unref?.()
                }
                break
              case "shell.exited":
              case "shell.deleted":
                // The new turn begins a moment later. Until then Yawn takes the command that is gone for work.
                if (all.commands.delete(data.id)) setTimeout(tell, 5000).unref?.()
                return
              default:
                return
            }
            tell()
          } catch {}
        }

        function tell() {
          try {
            const now = Date.now(), asking = new Set(all.asks.values())
            const isStuck = (chat) => asking.has(chat) || all.blocked.has(chat) // for a whole night, maybe
            for (const [chat, last] of all.works) if (now - last > 3600000 && !isStuck(chat)) end(chat)
            const works = [...all.works.keys()].some((chat) => !isStuck(chat))
            const long = [...all.commands.values()].filter((one) => !works || now - one.at > 55000).map((one) => one.pid).slice(-20)
            const text = JSON.stringify({ event: works ? "Works" : "Waits", commands: long })
            if (all.busy || (text === all.said && !(works && now - all.at > 60000))) return
            if (!all.said && !works && !all.commands.size) return
            if (!existsSync(me)) return // switched off, but OpenCode still has it
            all.said = text
            all.at = now
            all.busy = true
            const done = () => {
              if (!all.busy) return
              all.busy = false
              tell() // more may have happened
            }
            const run = spawn(hook, args, { stdio: ["pipe", "ignore", "ignore"] })
            run.on("error", done)
            run.on("close", done)
            run.stdin.on("error", () => {})
            run.stdin.end(text)
            run.unref()
          } catch {
            all.busy = false
          }
        }

        const types = [
          "session.execution.started", "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted",
          "session.step.started", "session.step.ended", "session.tool.called", "session.tool.success", "session.tool.failed",
          "session.created", "session.deleted",
          "permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled", "shell.created", "shell.exited", "shell.deleted",
        ]

        export default {
          id: "yawn",
          setup(ctx) {
            const stop = new AbortController()
            void (async () => {
              try {
                for await (const event of ctx.event.subscribe({ types, signal: stop.signal })) heard(event, event?.data)
              } catch {}
            })()
            return () => stop.abort()
          },
          server: async () => ({ event: async ({ event }) => heard(event, event?.properties) }),
        }

        """#
    }
}
