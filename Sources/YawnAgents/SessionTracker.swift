import Foundation
import YawnCore

/// Works out what each session is doing, from hook events and running processes. The age of an event doesn't count time the Mac
/// was asleep.
/// "Grace period" in these comments is how long Yawn keeps the Mac awake after an agent stops, so the user can reply.
struct SessionTracker {
    /// An agent that takes more of a CPU core than this counts as busy. Measured: 0.00-0.11% when idle, 0.25% or more while an
    /// answer comes in. But an idle window of Claude Code takes 0.35-0.60% once it has written a file in a Git folder or shows
    /// the list of chats, see `AgentProcess.drew`.
    var busyAgent = 0.0018
    /// Below this, a command that listens on a port is a server waiting around, not a build or a test run.
    var busyServer = 0.1
    /// Below this, a command that also reads, writes and prints nothing isn't doing anything at all. Measured: `curl` takes less for
    /// a download at 1 MB/s, and so does a loop that asks once a minute whether something is done.
    var busyCommand = 0.001
    /// Below this, a `Command.isHelper` isn't asked for anything. Measured: 0.0005% when idle. One click or picture takes a few
    /// thousandths of a second, so one every 10 seconds is above it.
    var busyHelper = 0.00003
    /// Agents that don't tell when the user stops them in the middle of a turn.
    var silentAboutInterrupts: Set<AgentKind> = []
    /// Since when each agent's events should arrive. One that starts later and works must send some.
    var expected: [AgentKind: TimeInterval] = [:]
    /// Whether an agent without events may be at work, so the next look should come soon.
    private(set) var isUnsure = false
    /// Agents with processes that clearly work without sending events.
    private(set) var unheard: Set<AgentKind> = []
    /// For processes that send no events: when their commands started, by when the process itself started.
    private var silentWork: [AgentKind: [TimeInterval: Set<TimeInterval>]] = [:]

    /// How hard a process works, averaged over about a minute, and since when it has been above or below a limit.
    private struct Load { var cpu, at: TimeInterval; var average = 0.0; var above, below: TimeInterval? }
    private struct Limit: Hashable { var pid: pid_t, share: Double }
    private var loads: [Limit: Load] = [:]
    /// The time of each command's last output, and when that was first seen.
    private var outputs: [pid_t: (time: TimeInterval?, seen: TimeInterval)] = [:]
    /// The same for `Command.steps`.
    private var steps: [pid_t: (count: UInt64, seen: TimeInterval)] = [:]
    /// When each command was last seen with a connection.
    private var connected: [pid_t: TimeInterval] = [:]
    /// Seconds awake at this look.
    private var now = 0.0
    private var lastBusy: [AgentKind: Moment] = [:]
    /// The session that a command belongs to, by the command's process ID. `left` is true if the session that started it was
    /// closed since.
    private typealias Owner = (started: TimeInterval, session: String, left: Bool)
    private var owners: [pid_t: Owner] = [:]
    /// All `AgentEvent.left` of each Claude Code, by when it started. Kept here because the events of a subagent are deleted when it
    /// stops, which may be before its program is a second old and shows up.
    private var leaving: [TimeInterval: Set<[TimeInterval]>] = [:]
    /// For each process, by its start time: when its newest event came, and from which session, even if that has ended since.
    private var latest: [TimeInterval: (awake: TimeInterval, session: String)] = [:]
    /// The commands that counted at the last look, by session. One that was given up on is no longer in here.
    private var counted: [String: [AgentProcess.Command]] = [:]
    /// Claude Code's commands that counted, by process ID. When the Claude app restarts for an update, or Claude Code crashes, they go
    /// on without it, and then only this tells whose they are.
    private var known: [pid_t: (command: AgentProcess.Command, session: String)] = [:]
    /// The commands that count although their Claude Code is gone, by session. `since` is when it went, or when a command `ended`.
    private var alone: [String: (pids: Set<pid_t>, since: Moment, ended: Bool)] = [:]
    /// Looks at such a command. Nil if it has ended.
    var lookAgain: (AgentProcess.Command) -> AgentProcess.Command? = { ProcessSnapshot.again($0.pid, $0.started) }
    /// When a session's last command ended. `times` counts the looks that found an ended command since the event at `after`.
    private var ended: [String: (at: Moment, after: TimeInterval, times: Int)] = [:]
    /// Since when a session's requests to the model have been failing, if nothing has worked since.
    private var failing: [String: Moment] = [:]

    /// `hooked` are the agents whose hooks can be relied on. The events of others are ignored.
    mutating func sessions(events: [AgentEvent], processes: [AgentProcess], hooked: Set<AgentKind>, clock: Clock) -> [AgentSession] {
        let usable = events.filter { hooked.contains($0.agent) && $0.boot == clock.boot }
        let processes = adopt(processes, usable)
        let children = Set(processes.flatMap(\.commands).map(\.pid))
        // The chat ends a moment before its Claude Code, so from then on its commands count as if they had no Claude Code any more. But if
        // the user quits it, Claude Code ends them itself, for which one may need a moment.
        let closed = Dictionary(grouping: usable, by: { "\($0.agent.rawValue)-\($0.session)" }).compactMapValues { $0.max { $0.awake < $1.awake } }.filter { $1.event == "SessionEnd" }
        let quit = Set(closed.filter { $1.byHand == true }.keys)
        alone = alone.filter { id, _ in !quit.contains(id) }
        let orphans = known.values.filter { (!children.contains($0.command.pid) || closed[$0.session] != nil) && !quit.contains($0.session) }
            .compactMap { old in lookAgain(old.command).map { (command: $0, session: old.session) } }
        measure(processes, orphans.map(\.command), clock)
        struct Live {
            var session: AgentSession, events: [AgentEvent], last: AgentEvent, state: State, process: AgentProcess?
            /// The time of the last event that commands can follow from. Events that may also come while a command runs don't
            /// count, see `late`.
            var asked: TimeInterval
        }
        let late: Set = ["ModelRequestDone", "ReviewRequestDone", "CompactionDone", "SubagentStop", "RequestReminder", "OpenQuestion"]
        var live: [Live] = [], finished: [AgentSession] = [], covered: Set<pid_t> = [], left: [(session: AgentSession, last: AgentEvent, process: AgentProcess)] = []
        for (id, group) in Dictionary(grouping: usable, by: { "\($0.agent.rawValue)-\($0.session)" }) {
            let sorted = group.sorted { $0.awake < $1.awake }
            guard let last = sorted.last else { continue }
            let process = processes.first(where: last.isFrom)
            if let process {
                covered.insert(process.pid)
                if last.awake > latest[process.started]?.awake ?? 0 { latest[process.started] = (last.awake, id) }
            }
            var state = Self.replay(sorted)
            // This turn should have begun with a message that the user sent ahead, but the user may have taken the message back.
            // Claude Code draws every second while it works, so after 15 seconds without that there is no turn.
            if state?.unannounced == true, let drew = process?.drew, clock.now.time - drew >= 15, state.map({ clock.age(of: $0.since) >= 15 }) == true {
                state?.working = false; state?.over = true
            }
            // The agent's program or the chat is gone. A script may start the next one in a moment, so the grace period goes on,
            // except if the program crashed in the middle of a turn or the user ended the chat, see `AgentEvent.byHand`. An hour
            // is longer than every grace period in Settings.
            guard let state, process != nil || last.pid == nil else {
                if let left = state.map({ $0.over ? $0.since : nil }) ?? last.leftSince, clock.age(of: left) < 3600 {
                    finished.append(AgentSession(id: id, agent: last.agent, state: .waitingForUser, since: clock.date(of: left), hasEnded: true))
                } else if let process, last.agent == .claude {
                    left.append((AgentSession(id: id, agent: last.agent, state: .waitingForUser, since: clock.date(of: last.moment)), last, process))
                }
                continue
            }
            // Without internet, Codex tries again every minute and never gives up, and Claude Code's `/loop` begins one turn
            // after another. The grace period must not start again each time, so it counts from the first failure.
            failing[id] = failing[id] ?? sorted.last { ["ModelRequestFailed", "StopFailure"].contains($0.event) }?.moment      // the next try may have begun already
            let worked = sorted.last { !Self.isAnotherTry($0, sorted) }?.awake ?? 0
            if failing[id].map({ $0.awake < worked }) ?? true { failing[id] = ["ModelRequestFailed", "StopFailure"].contains(last.event) ? last.moment : nil }
            let since = state.working ? state.since : failing[id] ?? state.since
            live.append(Live(session: AgentSession(id: id, agent: last.agent, state: state.working ? .working : .waitingForUser, since: clock.date(of: since),
                                                   runs: Self.runs(in: sorted, clock).map(Date.init(timeIntervalSince1970:))),
                             events: sorted, last: last, state: state, process: process,
                             asked: (sorted.last { !late.contains($0.event) } ?? last).awake))
        }

        // What Claude Code left running goes on after `/clear`, `/resume` and `/branch`. It counts here until the process sends
        // another event, and the new chat sends none before its first prompt. Events of subagents that the user has stopped since
        // are already gone, see `withoutStopped`.
        for (session, last, process) in left where !usable.contains(where: { $0.awake > last.awake && $0.isFrom(process) }) {
            var session = session
            let silent = clock.age(of: last.moment)
            session.runningCommands = worthwhile(process, silent: silent, unfinishedSince: nil, shared: false).count + (silent < 3600 ? last.tasks ?? 0 : 0)
            if session.runningCommands > 0 { finished.append(session) }
        }

        // One Codex process can hold many sessions, and nothing says which of them started a command or is busy.
        var newest: [pid_t: String] = [:], owned: [pid_t: Owner] = [:]
        for (pid, together) in Dictionary(grouping: live.filter { $0.process != nil }, by: { $0.process!.pid }) {
            newest[pid] = together.max { $0.last.awake < $1.last.awake }!.session.id
            for command in together[0].process!.commands {
                /// How likely it is that this session started the command. Sessions in the middle of a turn come first, and among
                /// them those that aren't asking the user something: a question that disappears unanswered is worse than one that
                /// stays a little longer. After that, the newest event decides.
                func sign(_ item: Live) -> (Int, TimeInterval) {
                    let before = item.events.filter { $0.awake < command.started }
                    guard let last = before.last, let state = Self.replay(before), !state.over else { return (0, item.last.awake) }
                    // Only the newest event of each kind is saved, so the one that answered a question may be gone. That is why
                    // the question must still be open now.
                    return (state.question == nil || item.state.question == nil ? 2 : 1, last.awake)
                }
                let known = owners[command.pid].flatMap { $0.started == command.started ? $0 : nil }
                if let known, together.contains(where: { $0.session.id == known.session }) { owned[command.pid] = known }
                else { owned[command.pid] = (command.started, known == nil ? together.max { sign($0) < sign($1) }!.session.id : newest[pid]!, known != nil) }
            }
        }
        owners = owned
        live = live.map { item in
            var item = item
            let commands = item.process?.commands ?? []
            item.process?.commands = commands.compactMap { command in
                var command = command
                let owner = owned[command.pid]!
                if owner.left { command.started = 0 }       // so it answers no question, and no turn waits for it
                return owner.session == item.session.id ? command : nil
            }
            return item
        }

        var sessions: [AgentSession] = [], counting: [String: [AgentProcess.Command]] = [:]
        defer {
            counted = counting
            ended = ended.filter { id, _ in live.contains { $0.session.id == id } }
            failing = failing.filter { id, _ in live.contains { $0.session.id == id } }
        }
        for item in live {
            var session = item.session, silent = clock.age(of: item.last.moment), last = item.last.moment
            var running: Int?, later = 0
            // The user's own Stop hooks start just before Yawn's, and one may run all the tests for minutes. So commands from the
            // last second before the reply count as started after it.
            let afterReply = (item.state.reply ?? 1) - 1
            if let process = item.process {
                // If several sessions share the process, the turn that waits for a command may be one of another session.
                let others = live.filter { $0.process?.pid == process.pid }, since = others.filter { !$0.state.over }.map(\.asked).min()
                let commands = worthwhile(process, silent: silent, unfinishedSince: since, shared: others.count > 1)
                running = commands.count
                later = commands.count { $0.started > afterReply || $0.isDetached }
                counting[session.id] = item.state.shells == 0 ? commands.filter { $0.started > afterReply || $0.isDetached } : commands
                noteEnds(of: process, session.id, item.state, item.asked, clock)
            }
            if let shells = item.state.shells {     // Claude Code knows which child processes are commands
                // But it counted them when a turn or a subagent ended. Another Stop hook, or `/goal`, can send the chat back to
                // work after a reply without a new prompt, so commands that started since the reply are added. It never counts
                // detached ones. Those that aren't worth staying awake for aren't in `later`, or another child process that is no
                // command would count in their place.
                // Without a known process, nothing shows whether they still do anything. Then they count for 3 hours.
                running = min(shells + later, running ?? (silent < 3 * 3600 ? shells : 0))
            }
            let approved = item.process?.commands.contains(where: item.state.isApproved) ?? false
            // The tasks include background subagents that wait for an answer, but those do nothing.
            let asking = approved ? 0 : item.state.open(clock).keys.count { !["", "?"].contains($0) && !item.state.tools.contains($0) }
            session.runningCommands = (running ?? 0) + max(0, (item.state.tasks ?? 0) - asking)
            // No answer of the model takes half an hour, so the event for its end got lost.
            session.runningCommands += item.state.thinking.values.count { clock.age(of: $0) < 1800 }
            if item.state.open(clock).isEmpty, !item.state.questions.isEmpty, !approved { session.state = .working }
            // A subagent asks something while the chat itself waits for the model. That counts as long as for a subagent.
            if session.state != .working, session.runningCommands == 0, !item.state.questions.isEmpty, item.process != nil,
               let request = item.state.request, clock.age(of: request) < 1800 { session.runningCommands = 1 }
            // If a network swallows everything, a turn of `/loop` fails so late that the next one begins at once, faster than the
            // user could write. After two such turns the session counts as waiting, until a request gets through. Without a loop
            // it was the user, who tried again at once or wrote the message while the last turn was still running.
            if item.last.event == "UserPromptSubmit", let first = failing[session.id], item.events.contains(where: { $0.event == "Stop" && $0.goesOn == true }),
               item.events.contains(where: { $0.event == "StopFailure" && $0.awake > first.awake && item.last.awake - $0.awake < 2 }) {
                session.state = .waitingForUser; session.since = clock.date(of: first)
            }
            // If a second long answer breaks off, the grace period since the first failure may be over already. Codex tries again
            // a few seconds later, so the session still counts as working for 5 seconds.
            if item.last.event == "ModelRequestFailed", silent < 5, let first = failing[session.id], first.awake < item.last.awake { session.state = .working }
            if let asked = item.state.open(clock).values.min(by: { $0.awake < $1.awake }), !approved {
                session.question = AgentQuestion(session: session.id, agent: session.agent, asked: asked.awake, pid: item.last.pid, started: item.last.started)
            }
            if session.question == nil, let asked = item.state.later {
                session.question = AgentQuestion(session: session.id, agent: session.agent, asked: asked.awake, pid: item.last.pid, started: item.last.started)
            }
            if running ?? 0 == 0, let ended = ended[session.id] {
                if item.state.over {        // Claude Code goes on by itself when a command ends, or the user looks at the result
                    if ended.at.awake > item.state.since.awake { session.since = clock.date(of: ended.at); silent = min(silent, clock.age(of: ended.at)) }
                } else if ended.after == item.asked, ended.times <= 30 {
                    if clock.age(of: ended.at) < 10 {
                        // The agent waited for the command or is told that it ended, so its next event is about to come.
                        session.state = .working; session.since = clock.date(of: ended.at)
                        sessions.append(session)
                        continue
                    }
                    last = ended.at
                }
            }
            // Some requests to the model never end. An agent that shows that it is busy takes enough CPU to look like work
            // forever, so Yawn gives the session up after 3 hours without news. While Claude Code asks whether it may use an MCP tool,
            // it keeps drawing, which can look like work too. The question stays, in case the user still answers it. The same
            // goes for a workflow that ends meanwhile: Claude Code doesn't say so before the question is answered.
            if running ?? 0 == 0, session.state == .working || session.question != nil && session.runningCommands > 0, min(silent, clock.age(of: last)) > 3 * 3600 {
                if session.question == nil { continue }
                session.state = .waitingForUser; session.since = clock.date(of: last); session.runningCommands = 0
            }
            var patience = item.state.reviewed || item.state.shortens || item.state.unannounced ? 600 : item.state.tools.isEmpty ? patience(session.agent) : 3600     // an MCP tool may be running, and the agent is quiet meanwhile
            // Codex uses a tool that Yawn can't see. It may be `clock.sleep`, with which it waits between two looks at something.
            // That gets as long as a silent command, except if the user has yet to answer a question.
            if item.state.usesTool, item.state.later == nil, item.state.tools.isEmpty, item.process != nil { patience = 3 * 3600 }
            // In a shared process, CPU use only counts for the session with the newest event, even if that one has been closed.
            // Otherwise it would keep a forgotten turn of another session. The session is compared too, because its own newest
            // event may have been taken out, see `withoutStopped`.
            if running ?? 0 == 0, item.process.map({ process in
                latest[process.started].map { $0.session != session.id && item.last.awake < $0.awake } ?? false || quietTime(process.pid, busyAgent) > patience }) ?? true {
                // A question is kept for a day while its agent runs. Otherwise Yawn would notice the answer late, and a closed
                // Mac might be asleep by then.
                if min(silent, clock.age(of: last)) > (session.question == nil || item.process == nil ? max(2 * 3600, patience) : 24 * 3600),
                   session.runs.isEmpty || item.process == nil { continue }     // a planned run may be days away
                // No event said that the turn ended. In some cases Claude Code has none, and hooks can fail.
                if silent > patience {
                    session.runningCommands = 0
                    if session.state == .working { session.state = .waitingForUser; session.since = clock.date(of: last) }
                }
            }
            sessions.append(session)
        }
        isUnsure = false
        for agent in AgentKind.main + [.grokBot] {
            // These count even if the hooks are installed, because hooks may be blocked and the agent may use another settings
            // folder. A `doorman` never works itself, but asking for news every 2 seconds is enough to look like it.
            let unknown = processes.filter { $0.agent == agent && $0.role != .doorman && !covered.contains($0.pid) && !covered.contains($0.parent) }
            // If events come from Codex's server, its windows are only busy with drawing and with what the user types. A window
            // from before Yawn was connected still counts, because its chat may send no events.
            let told = processes.contains { $0.agent == agent && $0.role == .server && covered.contains($0.pid) }
            let drawing = unknown.filter { told && $0.role == .window && $0.started > expected[agent] ?? .infinity }.map(\.pid)
            if let guess = guess(agent, unknown, isHooked: hooked.contains(agent) || agent == .grokBot, drawing: Set(drawing), clock) { sessions.append(guess) }
            lookForSilentWork(agent, unknown.filter { one in one.role != .hand && !processes.contains { $0.pid == one.parent } })
        }
        known = known.filter { pid, old in
            orphans.contains { $0.command.pid == pid } || children.contains(pid) && !live.contains { $0.session.id == old.session }
        }
        for item in live where item.session.agent == .claude {
            for command in counting[item.session.id] ?? [] where !command.isDetached { known[command.pid] = (command, item.session.id) }
        }
        var all = sessions + finished
        count(orphans, in: &all, clock)
        return all.sorted { $0.id < $1.id }
    }

    /// Adds the commands whose Claude Code is gone to the sessions that started them. They count until they were quiet for an hour. When one
    /// ends, the grace period begins again, because the Claude app may have opened the chat again, and then Claude Code goes on.
    private mutating func count(_ orphans: [(command: AgentProcess.Command, session: String)], in sessions: inout [AgentSession], _ clock: Clock) {
        let all = AgentProcess(agent: .claude, pid: 0, started: 0, commands: orphans.map(\.command)), running = Set(all.commands.map(\.pid))
        let counting = Set(worthwhile(all, silent: .greatestFiniteMagnitude, unfinishedSince: nil, shared: false).map(\.pid))
        for id in Set(orphans.map(\.session)).union(alone.keys) {
            let pids = Set(orphans.filter { $0.session == id }.map(\.command.pid)).intersection(counting), before = alone[id]
            let hasEnded = before.map { !$0.pids.isSubset(of: running) } ?? false
            let now = (pids: pids, since: hasEnded ? clock.now : before?.since ?? clock.now, ended: hasEnded || before?.ended ?? false)
            alone[id] = pids.isEmpty && (!now.ended || clock.age(of: now.since) >= 3600) ? nil : now
            guard alone[id] != nil else { continue }
            var session = AgentSession(id: id, agent: .claude, state: .waitingForUser, since: clock.date(of: now.since), hasEnded: true)
            if let index = sessions.firstIndex(where: { $0.id == id }) { session = sessions.remove(at: index) }
            if now.ended, session.state == .waitingForUser, session.question == nil { session.since = max(session.since, clock.date(of: now.since)) }
            session.runningCommands += pids.count
            if !pids.isEmpty { session.hasEnded = false }
            sessions.append(session)
        }
    }

    /// `over` is whether the turn has ended, as opposed to waiting for an answer in the middle of it.
    private struct State {
        var working = true, over = false
        var since: Moment
        var tasks: Int? = nil, shells: Int? = nil
        /// Whether subagents were among the tasks. `tasks` itself doesn't count those that are over by now, see `withoutStopped`.
        var hadSubagents = false
        /// When the chat itself last said that its turn is over. It may go on without a new prompt.
        var reply: TimeInterval?
        /// Open questions by who asks: a subagent's ID, "" for the chat itself, or "?" if a reminder didn't say who.
        var questions: [String: Moment] = [:]
        /// A question for which Codex doesn't stop working. It stays open until the next prompt, Esc or the end of the session.
        var later: Moment?
        /// Who asked for an MCP tool. Nothing says when one is approved, so it may well be running.
        var tools: Set<String> = []
        /// Whose question Codex may answer itself. It asks another model first, and doesn't say who has to decide.
        var unsure: Set<String> = []
        /// Codex's reviewer got an answer, which may have been its last. If not, a command follows, or the next request.
        var reviewed = false
        /// The model has answered, but Codex's turn isn't over and nothing else came since.
        var usesTool = false
        /// No event said that this turn began. Yawn only knows it from the end of the turn before, see `AgentEvent.begins`.
        var unannounced = false
        /// The user asked Claude Code to shorten the chat (`/compact`). No event says if that fails or is stopped.
        var shortens = false
        /// Since when each of Codex's subagents waits for the model. They outlast the chat's turn, and Codex sends no list of
        /// them.
        var thinking: [String: Moment] = [:]
        /// The same for the chat itself. Whatever else it does ends it.
        var request: Moment?
        /// When each subagent that is still there started or last finished a step, by its ID ("" for the chat itself).
        var steps: [String: TimeInterval] = [:]

        /// The questions that the user has to answer. If Codex answers one itself, that takes a few seconds, so those in `unsure`
        /// only count after 20 seconds.
        func open(_ clock: Clock) -> [String: Moment] { questions.filter { !unsure.contains($0.key) || clock.age(of: $0.value) >= 20 } }

        var question: (by: String, asked: Moment)? { questions.min { $0.value.awake < $1.value.awake }.map { ($0.key, $0.value) } }

        /// No event says when the user approves a command, but then it starts. So a command that started after the question
        /// counts as approved, unless another subagent may have started it. One that has finished a step since the command
        /// started didn't. The chat itself only counts if it went on after the question.
        func isApproved(by command: AgentProcess.Command) -> Bool {
            // A detached command goes on after the step that started it, so it may well be another subagent's.
            guard !command.isDetached, let (by, asked) = question, command.started > asked.awake else { return false }
            return steps.allSatisfy { $0.key == by || $0.value > command.started || $0.key == "" && $0.value < asked.awake }
        }
    }

    /// Whether an event says no more than that an agent tries again, or gave up again.
    private static func isAnotherTry(_ event: AgentEvent, _ events: [AgentEvent]) -> Bool {
        switch event.event {
        case "PreModelRequest", "ModelRequestFailed", "StopFailure", "IdleReminder": return true
        case "UserPromptSubmit" where event.agent == .claude:
            // Claude Code doesn't say whether the user wrote a prompt. It was the user if nothing else could begin a turn when
            // the last one ended, and no tool was used since that could have changed that. More than half an hour after the last
            // failure the grace period is over anyway, so then any prompt counts as a new start.
            let isByUser = events.contains { stop in
                stop.event == "Stop" && stop.goesOn == false && (stop.pid, stop.started) == (event.pid, event.started)
                    && !events.contains { $0.event == "PostToolBatch" && $0.awake > stop.awake }
            }
            return !isByUser && !events.contains { $0.event == "StopFailure" && $0.awake < event.awake - 1800 }
        default: return false
        }
    }

    /// When a session will go on by itself: the runs that were planned when its last turn ended or failed, and the end of a
    /// used-up limit if that is less than a day away. Leaves out what an earlier process of the agent planned, and times more
    /// than an hour ago.
    static func runs(in events: [AgentEvent], _ clock: Clock) -> [TimeInterval] {
        guard let last = events.max(by: { $0.awake < $1.awake }) else { return [] }
        func latest(_ name: String) -> AgentEvent? {
            events.last { $0.event == name && $0.by == nil && ($0.pid == nil || last.pid == nil || ($0.pid, $0.started) == (last.pid, last.started)) }
        }
        let stop = latest("Stop"), failure = latest("StopFailure")
        // If a turn has ended normally since the failure, the limit is over. If the user has stopped one since, nothing waits for
        // the limit.
        let over = max(stop?.awake ?? 0, latest("Interrupt")?.awake ?? 0), waits = failure.map { $0.awake > over } ?? false
        // A planned run that has begun isn't planned any more. The list is from the end of the turn before, so it still has that
        // run while Claude Code asks something in it, and after the user stopped it with Esc.
        let begun = latest("UserPromptSubmit")?.time ?? 0
        var runs = (stop?.runs ?? []).filter { $0 > begun }
        if waits, let end = failure?.limitEnds, end < clock.now.time + 86_400 { runs.append(end) }
        if waits { runs += failure?.runs ?? [] }
        // The subagents of a workflow wait for the end of a limit too, until they send another event. Nothing waits any more
        // after Esc, or once a turn of the chat ended without any tasks: then the workflow is gone, or another kind of subagent
        // had failed.
        let left = max(latest("Interrupt")?.awake ?? 0, stop.map { $0.tasks == 0 ? $0.awake : 0 } ?? 0)
        runs += Set(events.compactMap { e in
            guard e.event == "StopFailure", let by = e.by, let end = e.limitEnds, end < clock.now.time + 86_400, e.awake > left, (e.pid, e.started) == (last.pid, last.started),
                  !events.contains(where: { $0.by == by && $0.awake > e.awake }) else { return nil }
            return end
        })
        return runs.filter { $0 > clock.now.time - 3600 }
    }

    static func turnIsOpen(_ events: [AgentEvent]) -> Bool { replay(events.sorted { $0.awake < $1.awake }).map { !$0.over } ?? false }

    /// What a session's events add up to. Nil if the session has ended, or if nothing says what it does.
    private static func replay(_ all: [AgentEvent]) -> State? {
        // If an agent was killed, its events are still there, and the chat may go on in a new process. So events of an earlier
        // process don't count. Not every event names its process.
        let last = all.last!, events = all.filter { $0.pid == nil || last.pid == nil || ($0.pid, $0.started) == (last.pid, last.started) }
        var working: Bool?, turnOver = false, now = State(since: events[0].moment)
        // `isAnswering`: the model has answered in the chat's current turn. `prompted` and `ended`: the IDs of the turns that the
        // user's last prompt began and that ended last. `begun`: the event of the last prompt. All but `begun` only matter for
        // Codex.
        var isAnswering = false, hasEnded = false, prompted: String?, ended: String?, begun: AgentEvent?
        func set(_ state: Bool?, _ e: AgentEvent) { working = state; now.since = e.moment; now.tasks = e.tasks; now.shells = e.shells; now.hadSubagents = e.subagents != nil }
        for e in events {
            let by = e.by ?? ""
            if e.by == nil { now.unannounced = false }
            let thought = now.thinking[by] != nil
            if e.by != nil { now.thinking[by] = e.event == "PreModelRequest" ? e.moment : nil }
            let hadRequest = now.request != nil
            if e.by == nil || e.event == "Interrupt" { now.request = e.event == "PreModelRequest" ? e.moment : nil }
            /// Whoever goes on has got an answer. A reminder doesn't say whose question it is about ("?"), so that one is
            /// answered as soon as anyone goes on.
            func answered() { now.questions[by] = nil; now.questions["?"] = nil; now.tools.remove(by); now.unsure.remove(by) }
            switch e.event {
            case "UserPromptSubmit" where e.by == nil:
                set(true, e); turnOver = false; answered(); prompted = e.turn; begun = e; now.later = nil
            // The news that a subagent is done can begin a turn in the same moment in which Esc ends the one before, and either
            // event may come first. So an Interrupt for another turn doesn't end one that has just begun.
            case "Interrupt" where e.agent == .claude && e.turn != nil && e.turn != begun?.turn && begun.map { e.awake - $0.awake < 0.5 } ?? false: break
            case "OpenQuestion":
                now.later = e.moment; if working == nil { set(true, e) }
            case "PostToolBatch", "PreModelRequest", "UserPromptSubmit", "SubagentStart":
                // With `/goal`, Codex begins the next turn itself, without a prompt. Only the new turn ID shows that.
                if e.by == nil, let turn = e.turn, let ended, turn != ended { turnOver = false }
                if working == true { now.tasks = nil; now.shells = nil } else { set(true, e) }
                if e.by == nil, e.event == "PostToolBatch" { turnOver = false }     // it was sent back to work, see `reply`
                answered()
                // A subagent that has handed over its report still counts as work, in case it goes on. But a command that starts
                // now isn't taken for its own until it takes another step.
                now.steps[by] = e.handedOver == true ? nil : e.awake
            // `/compact` has no prompt event, and SubagentStop says when it is done. In the middle of a turn, Claude Code
            // shortens the chat by itself and goes on, so nothing changes.
            case "PreCompact" where working != true:
                set(true, e); turnOver = true; answered()
            case "Stop" where e.by == nil, "StopFailure" where e.by == nil, "Interrupt":
                set(false, e); turnOver = true; now.reply = e.awake; answered(); isAnswering = false; ended = e.turn
                if e.event == "Interrupt" { now.later = nil }
                if e.begins == true { working = true; turnOver = false; now.unannounced = true }
                if e.tasks ?? (e.event == "Interrupt" ? 0 : 1) == 0 { now.questions = [:]; now.tools = []; now.steps = [:] }      // no subagent is left
            // Yawn only gets PreToolUse for the tools with which Codex asks the user something.
            case "PermissionRequest", "PreToolUse":
                answered(); set(!now.tools.isEmpty, e); now.questions[by] = e.moment
                if e.agent == .codex, e.event == "PermissionRequest" { now.unsure.insert(by) }
            // The turn isn't over, because Codex may try the request again.
            case "ModelRequestFailed":
                set(false, e); answered()
                if e.by == nil { isAnswering = false }
            case "ToolRequest":
                set(true, e); now.questions[by] = e.moment; now.tools.insert(by)
                if e.agent == .codex { now.unsure.insert(by) }
            case "RequestReminder" where !now.questions.isEmpty: break
            case "Notification", "RequestReminder", "IdleReminder":   // late reminders of a wait that usually started earlier
                guard working != false else { break }
                set(false, e); answered()
                if e.event != "IdleReminder" { now.questions[e.event == "RequestReminder" ? "?" : by] = e.moment }
            // 3 minutes after the user looked away, Claude Code writes a short summary of the chat. That also ends with
            // SubagentStop, although there was no subagent. It is no news if nothing was running.
            case "SubagentStop" where working == false && turnOver && now.tasks == 0 && !now.hadSubagents: break
            case "SubagentStop", "Stop", "StopFailure":
                if e.by != nil, working != nil {
                    // The subagent worked until now, but YawnHook has deleted its other events. What is left may be an old
                    // reminder of its question.
                    let waits = working == false && now.questions.isEmpty
                    answered(); now.steps[by] = nil
                    if waits { set(false, e) } else { working = true }
                }
                // The subagent may have been the last one to work after the turn, or while a question is open. Then the wait for
                // the user begins now.
                if working == true, turnOver { set(false, e) }
                else if working == true, !now.questions.isEmpty, now.tools.isEmpty { set(false, e); now.shells = nil }   // an approved command isn't in `shells`
            // If Codex shortens the chat during a turn, it goes on right after that. Otherwise the user asked for it with
            // `/compact`, and it is done now.
            case "CompactionDone" where e.by == nil && !isAnswering && e.turn != prompted:
                set(false, e); turnOver = true; ended = ""      // so any turn that comes next is a new one
            case "ModelRequestDone", "ReviewRequestDone", "CompactionDone":   // mostly matters for work that went on after the turn
                // No event said that this answer began, for example because the user approved Yawn's hooks while Codex was at
                // work. If it was the last answer of the turn, Stop comes at once.
                if working == nil, !hasEnded, e.event != "CompactionDone" { set(true, e) }
                if e.by == nil, e.event == "ModelRequestDone" { isAnswering = true }
                if turnOver, working == true || thought { set(false, e) }
                // A subagent's question was open meanwhile. The next step is about to come, so the wait begins now.
                else if e.by == nil, hadRequest, working == false { now.since = e.moment }
            case "SessionEnd":
                set(nil, e); hasEnded = true; now.later = nil; now.questions = [:]; now.tools = []; now.steps = [:]
            default: break
            }
            if e.by == nil { now.usesTool = e.event == "ModelRequestDone" && !turnOver }
        }
        guard let working else { return nil }
        now.working = working; now.over = turnOver && !working
        now.shortens = working && turnOver && last.event == "PreCompact"
        now.reviewed = last.event == "ReviewRequestDone" && !isAnswering && now.steps.keys.allSatisfy(\.isEmpty)
        return now
    }

    /// Without events: working while a command runs or the agent has been busy for 3 minutes, then waiting.
    private mutating func guess(_ agent: AgentKind, _ processes: [AgentProcess], isHooked: Bool, drawing: Set<pid_t>, _ clock: Clock) -> AgentSession? {
        guard !processes.isEmpty else { lastBusy[agent] = nil; return nil }
        let commands = processes.reduce(0) { count, process in
            // The events of a chat that was quiet for a day, or closed for an hour, are deleted while its process may still run.
            // It did send events, so a forgotten command must not start to count again.
            let heard = isHooked ? latest[process.started] : nil
            let silent = heard.map { clock.now.awake - $0.awake } ?? .infinity
            return count + worthwhile(process, silent: silent, unfinishedSince: nil, shared: false, isHooked: isHooked).count
        }
        let busy = processes.contains { one in
            guard !drawing.contains(one.pid), let above = loads[Limit(pid: one.pid, share: busyAgent)]?.above else { return false }
            isUnsure = true
            return clock.now.awake - above >= 180
        }
        if commands > 0 || busy { lastBusy[agent] = clock.now }
        guard let last = lastBusy[agent] else { return nil }
        let working = last == clock.now
        return AgentSession(id: AgentSession.guess(agent), agent: agent, state: working ? .working : .waitingForUser,
                            // Working has no known start, and a changing one would look like news every time.
                            since: working ? Date(timeIntervalSince1970: processes[0].started) : clock.date(of: last), runningCommands: commands,
                            // Nobody waits at this Mac for a reply to Grok Bot, whose chat is elsewhere.
                            hasEnded: agent == .grokBot && !working)
    }

    /// Finds agents that work although their events don't arrive. An agent that is busy itself and runs commands is in the middle
    /// of a turn, and each turn begins with an event. Two processes with three commands each are enough. A single one could be in
    /// a project whose settings turn hooks off. Codex often has all its chats in one process, so there 20 commands over half an
    /// hour are enough too.
    private mutating func lookForSilentWork(_ agent: AgentKind, _ processes: [AgentProcess]) {
        guard let expected = expected[agent] else { silentWork[agent] = nil; unheard.remove(agent); return }
        for process in processes where !process.hasOwnSettings && process.started > expected + 60 && loads[Limit(pid: process.pid, share: busyAgent)]?.above != nil {
            silentWork[agent, default: [:]][process.started, default: []].formUnion(process.commands.map(\.started))
        }
        let work = silentWork[agent, default: [:]].filter { $0.key > expected + 60 }.values     // the agent may have been updated since
        let isEnough = work.count { $0.count >= 3 } >= 2 || agent == .codex && work.contains { $0.count >= 20 && $0.max()! - $0.min()! >= 1800 }
        if isEnough { unheard.insert(agent) } else { unheard.remove(agent) }
    }

    /// Leaves each detached command only with the Claude Code that ran a command with `&` when it started.
    private mutating func adopt(_ processes: [AgentProcess], _ events: [AgentEvent]) -> [AgentProcess] {
        leaving = leaving.filter { started, _ in processes.contains { $0.started == started } }
        for event in events {
            guard let left = event.left, let process = processes.first(where: event.isFrom) else { continue }
            leaving[process.started, default: []].formUnion(left.filter { $0.count == 2 })
        }
        return processes.map { process in
            var process = process
            let times = leaving[process.started] ?? []
            process.commands.removeAll { command in command.isDetached && !times.contains { $0[0] <= command.started && command.started <= $0[1] } }
            return process
        }
    }

    /// The commands worth staying awake for. `silent` is how long ago the session's last event was. If a turn isn't over,
    /// `unfinishedSince` is when it had its last event that commands can follow from. If several sessions share the process
    /// (`shared`), nobody knows for sure whose command it is.
    private func worthwhile(_ process: AgentProcess, silent: TimeInterval, unfinishedSince: TimeInterval?, shared: Bool, isHooked: Bool = true) -> [AgentProcess.Command] {
        process.commands.filter { command in
            let lastOutput = outputs[command.pid].map { now - $0.seen } ?? 0
            let still = steps[command.pid].map { now - $0.seen } ?? 0
            let quiet = min(quietTime(command.pid, busyCommand), lastOutput, still)
            // The command started after that event, so the agent is waiting for it. One that is quiet for 3 hours hangs.
            if let unfinishedSince, command.started > unfinishedSince, !command.isDetached, !(shared && command.listens) { return quiet < 3 * 3600 }
            // Between two clicks, or two commands, a chat in the cloud may think for minutes, and nothing on this Mac shows that.
            // But one that only keeps a connection or a timer going can also take more than `busyHelper`, so that alone counts for 3 hours.
            if command.isHelper { return min(quietTime(command.pid, busyHelper), lastOutput, still) < 300 && quiet < 3 * 3600 }
            // The others were most likely left running in the background. A server that takes little CPU for 5 minutes is one
            // that nobody uses.
            if command.listens, quietTime(command.pid, busyServer) >= 300 { return false }
            // They count until both the command and the session have been quiet for an hour. A command may be something like
            // `tail -f`, which does nothing, or a program that watches for changed files all day and takes more CPU than
            // `busyCommand`. So one that takes less than `busyServer` is quiet too, if it has no connection and reads, writes and
            // prints nothing. Codex's commands print into a pipe, which Yawn can't see, so there one that only prints counts as
            // quiet. Without hooks, nobody knows whether the agent waits for the command, so this second rule isn't used. If only
            // the events are missing, it was most likely forgotten more than a day ago, and Yawn was opened again since. In case
            // the agent waits for it after all, it gets the 3 hours of such a command.
            // A script that fetches one page after the other has no connection in between, so one from the last 15 minutes counts
            // too. With an hour, a forgotten program that looks for news now and then would hold the Mac without an end.
            let isConnecting = connected[command.pid].map { now - $0 < 900 } ?? false
            let idle = isConnecting ? 0 : min(quietTime(command.pid, busyServer), lastOutput, still)
            if silent == .infinity { return quiet < 3600 && (!isHooked || idle < 3 * 3600) }
            return min(silent, max(quiet, idle)) < 3600
        }
    }

    /// The grace period begins again when a command ends. After a reply, that only goes for one that started before the reply or
    /// ran for a minute. Otherwise the things that an idle agent starts now and then would keep the Mac awake forever.
    private mutating func noteEnds(of process: AgentProcess, _ session: String, _ state: State, _ asked: TimeInterval, _ clock: Clock) {
        let gone = counted[session, default: []].filter { old in !process.commands.contains { $0.pid == old.pid && $0.started == old.started } }
        guard gone.contains(where: { !state.over || $0.started <= state.since.awake || now - $0.started > 60 }) else { return }
        ended[session] = (clock.now, asked, ended[session].map { $0.after == asked ? $0.times + 1 : 1 } ?? 1)
    }

    /// How long an unfinished turn in which nothing happens still counts. A request to the model can take 10 minutes to answer.
    private func patience(_ agent: AgentKind) -> TimeInterval { silentAboutInterrupts.contains(agent) ? 900 : 3600 }

    /// For how long a process has stayed below a limit.
    private func quietTime(_ pid: pid_t, _ share: Double) -> TimeInterval {
        loads[Limit(pid: pid, share: share)]?.below.map { now - $0 } ?? 0
    }

    private mutating func measure(_ processes: [AgentProcess], _ orphans: [AgentProcess.Command], _ clock: Clock) {
        now = clock.now.awake
        let commands = processes.flatMap(\.commands) + orphans
        /// Claude Codes that rest, however busy they look. The list of chats draws once a minute, one that works every second.
        let still = Set(processes.filter { $0.drew.map { clock.now.time - $0 >= 15 } ?? false }.map(\.pid))
        // An agent seen for the first time may have been idle for hours before Yawn was opened. It gets 5 minutes to
        // show that it works, or each start of Yawn would give an old turn another hour.
        let all = processes.map { ($0.pid, $0.cpu, busyAgent, now - patience($0.agent) + 300) }
            + commands.flatMap { [($0.pid, $0.cpu, busyServer, now), ($0.pid, $0.cpu, busyCommand, now)] + ($0.isHelper ? [($0.pid, $0.cpu, busyHelper, now)] : []) }
        var next: [Limit: Load] = [:]
        for (pid, cpu, share, quietSince) in all {
            let limit = Limit(pid: pid, share: share)
            var load = loads[limit] ?? Load(cpu: cpu, at: now, below: quietSince)
            let passed = now - load.at
            if passed > 0 {
                let keep = exp(-passed / 60)
                load.average = load.average * keep + max(0, cpu - load.cpu) / passed * (1 - keep)
                load.cpu = cpu; load.at = now
                if load.average > share, share != busyAgent || !still.contains(pid) { load.above = load.above ?? load.at; load.below = nil }
                else { load.below = load.below ?? load.at; load.above = nil }
            }
            next[limit] = load
        }
        loads = next
        latest = latest.filter { started, _ in processes.contains { $0.started == started } }
        connected = Dictionary(commands.compactMap { command in (command.isConnected ? now : connected[command.pid]).map { (command.pid, $0) } }, uniquingKeysWith: { $1 })
        outputs = Dictionary(commands.map { command in
            (command.pid, outputs[command.pid].flatMap { $0.time == command.output ? $0 : nil } ?? (command.output, now))
        }, uniquingKeysWith: { $1 })
        steps = Dictionary(commands.map { command in
            (command.pid, steps[command.pid].flatMap { $0.count == command.steps ? $0 : nil } ?? (command.steps, now))
        }, uniquingKeysWith: { $1 })
    }
}
