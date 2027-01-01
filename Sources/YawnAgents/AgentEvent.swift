import Foundation
import YawnCore

/// A point in time that stays correct if the Mac sleeps or its clock is changed.
struct Moment: Equatable {
    /// What the Mac's clock showed, in seconds since 1970.
    var time: TimeInterval
    /// Seconds since the Mac started, with and without the time it was asleep.
    var total: TimeInterval, awake: TimeInterval
}

struct Clock {
    var now: Moment
    /// Changes each time the Mac starts.
    var boot: String

    static func read() -> Clock {
        var buffer = [UInt8](repeating: 0, count: 64), size = 64
        let boot = sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 ? String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self) : ""
        return Clock(now: Moment(time: Date().timeIntervalSince1970, total: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9,
                                 awake: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9), boot: boot)
    }

    /// The date of a moment by the clock as it is set now. A change of the clock is rounded to whole minutes, so tiny corrections
    /// make no difference.
    func date(of moment: Moment) -> Date {
        let changed = (now.time - now.total) - (moment.time - moment.total)
        return Date(timeIntervalSince1970: moment.time + (changed / 60).rounded() * 60)
    }

    /// How long ago, not counting sleep.
    func age(of moment: Moment) -> TimeInterval { now.awake - moment.awake }
}

/// The latest hook event of one kind, from a chat or from one of its subagents. YawnHook writes these files, so keep the keys the
/// same in both.
struct AgentEvent: Codable, Equatable {
    var agent: AgentKind
    var session: String
    var event: String
    var time, total, awake: TimeInterval
    var boot: String
    /// The agent's process. Missing if YawnHook didn't recognise it.
    var pid: pid_t?
    var started: TimeInterval?
    /// Only for a Claude Code in Terminal: the version it reports, or "unknown" if it reports none.
    var version: String?
    /// The subagent it came from, or nil for the chat itself. Both have the chat's session.
    var by: String?
    /// True if the subagent has just handed over its report, which is usually its last step. It can still go on after one of the
    /// user's own hooks or a message.
    var handedOver: Bool?
    /// The ID of the turn. If the user sends a message while Claude Code works, the event for it has the ID of the turn that is
    /// still running.
    var turn: String?
    /// Set when a turn ended and the next one begins at once, with a message that the user sent meanwhile. No event says that it
    /// begins. Only for Claude Code.
    var begins: Bool?
    /// What still ran in the background when a turn or a subagent ended: the number of shell commands, and of everything else
    /// that needs this Mac. Only Claude Code reports this.
    var shells, tasks: Int?
    /// The IDs of the subagents among those tasks. Claude Code sends no list after Esc, after a failed request and when it asks
    /// for permission. Then these are the subagents that started and sent no event when they stopped. `chat` is the folder where
    /// Claude Code keeps the files of the chat. A subagent's own events have it too.
    var subagents: [String]?
    var chat: String?
    /// Only when a session ends and `subagents` is set. `listed` is when that list was made. `begun` are all subagents that had
    /// started by the end of the session and sent no event when they stopped.
    var listed: TimeInterval?
    var begun: [String]?
    /// Only when a session ends after Esc or a failed request, because those come without a list of tasks: how many tasks in the
    /// last list weren't subagents.
    var others: Int?
    /// Set when a turn ended: whether the next one may begin without the user, because a run is planned (for example with
    /// `/loop`) or something still runs in the background. Not for Codex and OpenCode.
    var goesOn: Bool?
    /// Since when that has been so without a break, in seconds awake. For Grok Build, when the turn began that may have
    /// left the first of it running. Only for these two.
    var goesOnSince: TimeInterval?
    /// Since when, in seconds awake, a command that runs was started by this turn, or answers its question. Only for Grok Build.
    var began: TimeInterval?
    /// Whether it is from Grok Build's app, and whether the user has written a prompt in that chat.
    var app, prompted: Bool?
    /// The commands that run in the background or for long. Only OpenCode says.
    var commands: [pid_t]?
    /// When Claude Code will go on by itself, as known when a turn ended or failed. Seconds since 1970, by the Mac's clock.
    var runs: [TimeInterval]?
    /// The end of a used-up limit that ended the turn. Claude Code goes on after it.
    var limitEnds: TimeInterval?
    /// When commands ran that may have left a program running, for example with `nohup … &`: from when to when, in seconds
    /// awake. Only for Claude Code.
    var left: [[TimeInterval]]?

    /// Only when a session ends. `byHand` is true if the user ended it, and for most sessions that did nothing at all. But it is
    /// false after `/exit` in the middle of a turn, because that looks the same as `/background`, after which Claude Code goes on.
    /// `idle` is for how many seconds its last turn had been over by then.
    var byHand: Bool?
    var idle: TimeInterval?

    var moment: Moment { Moment(time: time, total: total, awake: awake) }

    /// When a session finished its last turn, or when it ended if that was in the middle of one. Nil if `byHand` is true or the
    /// session hasn't ended.
    var leftSince: Moment? {
        guard event == "SessionEnd", byHand != true else { return nil }
        let idle = idle ?? 0
        return Moment(time: time - idle, total: total - idle, awake: awake - idle)
    }

    /// Takes out the subagents that are over by now. If the user stops one with Ctrl-C, by going back to an older message or in
    /// the Claude app, Claude Code sends no event and only notes it in a file, see `SubagentNote`. Without such a note, a
    /// subagent from Claude Code's own list of tasks still counts.
    static func withoutStopped(_ events: [AgentEvent]) -> [AgentEvent] {
        // The events of a stopped subagent have to go too, or they would count as work for up to an hour.
        let left = events.filter { event in
            guard let by = event.by, event.event != "SubagentStop", let chat = event.chat else { return true }
            // Esc, and Stop in the Claude app, also end a subagent that the chat was waiting for. Claude Code makes no note of
            // that.
            if SubagentNote.isInFront(by, in: chat), events.contains(where: {
                $0.event == "Interrupt" && $0.by == nil && $0.agent == event.agent && $0.session == event.session && $0.awake > event.awake }) { return false }
            return SubagentNote.isOver(by, in: chat, since: event.time) != true
        }
        // If a subagent is stopped after `/clear`, Claude Code only notes that in the new chat's folder, and the closed chat
        // still lists it.
        let over = Set(events.compactMap(\.by)).subtracting(left.compactMap(\.by)).union(events.filter { $0.event == "SessionEnd" }.flatMap { closed in
            let later = Set(events.filter { $0.awake > closed.awake && $0.pid == closed.pid && $0.started == closed.started }.compactMap(\.chat))
            return ((closed.subagents ?? []) + (closed.begun ?? [])).filter { id in later.contains { SubagentNote.isOver(id, in: $0) == true } }
        })
        return left.map { event in
            // Claude Code sent no list with this event. So a subagent only counts if there is a note about it that doesn't say it
            // is over.
            if event.tasks == nil, event.subagents != nil || event.others != nil {
                let begun = event.subagents ?? [], chat = event.chat ?? ""
                var now = event
                now.tasks = (event.others ?? 0) + begun.count { !over.contains($0) && SubagentNote.isOver($0, in: chat) == false && !(event.event == "SessionEnd" && SubagentNote.isInFront($0, in: chat)) }
                return now
            }
            guard let subagents = event.subagents, let chat = event.chat, let tasks = event.tasks, tasks > 0 else { return event }
            let since = (event.listed ?? event.time) - 5, ended = subagents.count { over.contains($0) || SubagentNote.isOver($0, in: chat, since: since) == true }
            guard ended > 0 else { return event }
            // One of the subagents may have started another one too late for the list. The session's other events show that one.
            let others = events.filter { $0.agent == event.agent && $0.session == event.session && $0.awake > event.awake - 5 }
                .flatMap { ($0.subagents ?? []) + ($0.event == "SubagentStop" ? [] : [$0.by].compactMap { $0 }) }
            let late = Set(others + (event.begun ?? []).filter { !SubagentNote.isInFront($0, in: chat) }).subtracting(over.union(subagents)).count { SubagentNote.isOver($0, in: chat) != true }      // one may have ended long ago
            var now = event
            now.tasks = tasks - max(0, ended - late)
            return now
        }
    }

    static func read(from folder: URL) -> [(file: URL, event: AgentEvent)] {
        // A hidden file is one that YawnHook is still writing. It is renamed when it is complete.
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return files.compactMap { file in
            guard let data = try? Data(contentsOf: file), let event = try? JSONDecoder().decode(AgentEvent.self, from: data) else { return nil }
            return (file, event)
        }
    }

    /// Whether this is the process it came from, and not a later one with the same number.
    func isFrom(_ process: AgentProcess) -> Bool { process.pid == pid && abs(process.started - (started ?? 0)) < 0.001 }

    /// Reads all events, and deletes the files that Yawn doesn't need any more: of sessions that ended over an hour ago, of
    /// sessions without an event for a day or since the Mac was started, and unreadable ones that aren't new.
    static func readAndTidy(_ folder: URL, _ clock: Clock, _ processes: [AgentProcess]) -> [AgentEvent] {
        let found = read(from: folder), readable = Set(found.map(\.file.lastPathComponent))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !readable.contains(name) {
            let path = folder.appending(path: name).path
            if let changed = try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date,
               abs(changed.timeIntervalSince1970 - clock.now.time) > 60 { try? FileManager.default.removeItem(atPath: path) }
        }
        for group in Dictionary(grouping: found, by: { "\($0.event.agent) \($0.event.session)" }).values {
            guard let last = group.max(by: { $0.event.awake < $1.event.awake })?.event else { continue }
            // The grace period can go on after a session has ended, see `SessionTracker`.
            let keep: TimeInterval = last.event == "SessionEnd" ? 3600 : 24 * 3600
            // In the middle of a turn, the agent may be waiting for a command that runs for days.
            // Or a planned run is days away.
            var isWaiting: Bool {
                processes.contains(where: last.isFrom) && (SessionTracker.turnIsOpen(group.map(\.event)) || !SessionTracker.runs(in: group.map(\.event), clock).isEmpty)
            }
            if group.allSatisfy({ $0.event.boot != clock.boot }) || (last.boot == clock.boot && clock.age(of: last.moment) > keep && !isWaiting) {
                group.forEach { try? FileManager.default.removeItem(at: $0.file) }
            }
        }
        return found.map(\.event)
    }
}

/// The small file in which Claude Code notes the state of a subagent. The subagent's messages are in another file, which Yawn
/// doesn't open. This file also contains a title of the task, but Yawn only decodes the fields below.
private struct SubagentNote: Decodable {
    var finished, stoppedByUser: Bool?
    var requestShape: String?

    /// Whether Claude Code has noted that the subagent is over. Claude Code takes that back if the subagent goes on. Nil if there
    /// is no readable note, or if it was last changed before `since`.
    static func isOver(_ id: String, in chat: String, since: TimeInterval = 0) -> Bool? {
        read(id, in: chat, since: since).map { $0.finished == true || $0.stoppedByUser == true }
    }

    /// Whether the subagent runs in the foreground, so the chat or subagent that started it waits for it.
    static func isInFront(_ id: String, in chat: String) -> Bool { read(id, in: chat, since: 0)?.requestShape == "foreground" }

    private static func read(_ id: String, in chat: String, since: TimeInterval) -> SubagentNote? {
        let chat = URL(filePath: chat)
        // Claude Code's folder may be a link to another place, so links in the path of the project's folder are followed. There
        // should be none below that, so a file behind one isn't opened.
        guard let folder = realpath(chat.deletingLastPathComponent().path, nil) else { return nil }
        defer { free(folder) }
        let file = open("\(String(cString: folder))/\(chat.lastPathComponent)/subagents/agent-\(id).meta.json", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64 * 1024, TimeInterval(info.st_mtimespec.tv_sec) >= since.rounded(.down) else { return nil }
        var bytes = Data(count: Int(info.st_size))
        let count = bytes.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
        return count == bytes.count ? try? JSONDecoder().decode(SubagentNote.self, from: bytes) : nil
    }
}
