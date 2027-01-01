import Foundation
import YawnCore

/// Grok Build in Terminal. Written from its guide (docs.grok.com/build/features/hooks) and its public source, December 2026.
/// `GrokApp` is about its app.
/// It runs the hooks in every JSON file in its folder for hooks, without asking anybody. So Yawn's own file is all there is.
public struct GrokBuild: GrokPart {
    /// The first four begin a turn or say that it goes on. No event says that a question was answered, so the next one of these
    /// does. Its website leaves out StopCancelled (Ctrl+C, a refused question), which is in its source. Grok Build skips events
    /// that it doesn't know, and `sessions` does without that one.
    static let events = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionDenied",
                         "Notification", "Stop", "StopFailure", "StopCancelled", "SessionEnd"]

    /// YawnHook reads `file`, because Grok Build also runs the hooks in Claude Code's settings. While Yawn's own file is there,
    /// those say nothing about Grok Build.
    private struct Record: Codable, Equatable {
        var file: String
        /// The file as Yawn wrote it. A newer Yawn may write another one.
        var text: String
        /// The folder for hooks didn't exist before.
        var madeFolder: Bool
        /// See `AgentTools.makeFolder`. Nil in a note from an earlier Yawn.
        var madeHome: [String]?
    }

    /// `~/.grok`. Grok Build makes it at its first start.
    let home: URL
    let tools: AgentTools

    private var paths: AgentPaths { tools.paths }
    private var folder: URL { home.appending(path: "hooks") }
    var file: URL { folder.appending(path: Self.file) }
    var record: URL { paths.yawn.appending(path: "hooks-grok.json") }
    static let file = "yawn.json"

    var text: String {
        let entries = Self.events.map { "    \"\($0)\": [{ \"hooks\": [{ \"type\": \"command\", \"command\": \(JSONText.quoted(tools.command("grok \($0)"))), \"timeout\": 3 }] }]" }
        return "{\n  \"hooks\": {\n\(entries.joined(separator: ",\n"))\n  }\n}\n"
    }

    /// Whether it's on this Mac, or Yawn's file is left from when it was.
    public var isFound: Bool { tools.finder.hasGrok(home) || isOn }
    public var isOpened: Bool { exists(home) }

    /// Whether Yawn's file is there, as this Yawn or an earlier one wrote it. One that somebody changed is theirs.
    public var isOn: Bool { (try? read()).map(isOurs) ?? false }

    public var isThere: Bool { isOn }

    public func turnOn() throws {
        try explaining {
            let old = exists(file) || isLink ? try read() : nil
            if let old, !isOurs(old) { throw HookError.unreadable("") }
            let known = old == nil ? nil : note
            var made = Record(file: file.path, text: text, madeFolder: known?.madeFolder ?? !exists(folder), madeHome: known?.madeHome)
            try tools.installProgram()
            let madeHome = try tools.makeFolder(home)
            if !madeHome.isEmpty { made.madeHome = madeHome }
            do {
                // Its date says which Grok Builds were started before, see YawnHook. So it only changes together with the file.
                if known != made { try JSONEncoder().encode(made).write(to: record, options: .atomic) }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if old != text { try tools.save(Data(text.utf8), file, Data((old ?? "").utf8)) }
            } catch {
                if let known { try? JSONEncoder().encode(known).write(to: record, options: .atomic) } else { try? FileManager.default.removeItem(at: record) }
                if made.madeFolder { rmdir(folder.path) }        // only if it's empty
                tools.removeFolders(madeHome)
                tools.removeProgram()
                throw error
            }
        }
    }

    public func turnOff() throws {
        try explaining {
            defer { tools.removeProgram() }
            if isOn {
                try FileManager.default.removeItem(at: file)
                if note?.madeFolder == true { rmdir(folder.path) }
                tools.removeFolders(note?.madeHome)
            }
            try? FileManager.default.removeItem(at: record)
            tools.forgetEvents(of: "grok")
        }
    }

    public func refresh() { if isOn { try? turnOn() } }

    // MARK: Its file

    private var note: Record? { (try? Data(contentsOf: record)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } }
    private func isOurs(_ found: String) -> Bool { found == text || found == note?.text }
    private func read() throws -> String { String(decoding: try Data(contentsOf: file), as: UTF8.self) }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private var isLink: Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil }

    private func explaining(_ work: () throws -> Void) throws {
        do { try work() } catch {
            // A link that leads nowhere counts like a file that nobody can read.
            throw HookError(error).map { $0 == .unreadable("") ? .unreadable(Self.file) : $0 }
                ?? ((error as? CocoaError)?.code == .fileReadNoSuchFile ? HookError.unreadable(Self.file) : error)
        }
    }

    // MARK: What it does

    /// Each chat, by the last thing that YawnHook made of its events: "Works", "Asks", "Waits" or "Ended". A subagent has a session
    /// of its own that doesn't say whose it is. So its news counts for every chat of the same process that is at work, and it is
    /// never listed itself. `AgentLimits` end a turn whose end never comes. A minute after the end, Grok Build also says that it
    /// is idle. The app says less: neither that it asks something, nor what still runs, nor that it is idle.
    /// A workflow such as `/deep-research` runs without a turn, and Stop doesn't list it (the guide inside Grok Build 2.0.31). Only
    /// the steps of its subagents show it. So those that come after all turns count for the chat that ended last, or by themselves.
    static func sessions(_ events: [AgentEvent], _ clock: Clock, isRunning: (pid_t, TimeInterval) -> Bool = ProcessSnapshot.isRunning,
                         runsCommand: (_ pid: pid_t, _ since: TimeInterval, _ hard: Bool) -> Bool = { ProcessSnapshot.runsCommand($0, since: $1, hard: $2) }) -> [AgentSession] {
        let known = events.filter { $0.agent == .grok && $0.boot == clock.boot && clock.age(of: $0.moment) > -60 }
        // The app doesn't say either which chats are subagents, but nobody wrote a prompt in those. One counts for the chats of its
        // app, until one of them has ended after it. A chat in the cloud that uses this Mac has no prompt here, and counts by itself.
        func isHelper(_ one: AgentEvent) -> Bool {
            one.app == true && one.prompted != true && known.contains {
                $0.app == true && $0.prompted == true && $0.pid == one.pid && $0.started == one.started && ($0.event == "Works" || $0.awake > one.awake)
            }
        }
        func isSameProgram(_ one: AgentEvent, _ other: AgentEvent) -> Bool { one.app == other.app && one.pid == other.pid && one.started == other.started }
        let chats = known.filter { $0.by == nil && ["Works", "Asks", "Waits", "Ended"].contains($0.event) && !isHelper($0) }
        let alone = known.filter { one in
            one.by != nil && !chats.contains { isSameProgram($0, one) } && !known.contains { $0.by != nil && isSameProgram($0, one) && ($0.awake, $0.session) > (one.awake, one.session) }
        }
        return (chats + alone).compactMap { last in
            let id = "grok-\(last.by == nil ? last.session : "\(last.pid ?? 0)")", isGone = last.pid.map { !isRunning($0, last.started ?? 0) } ?? false
            let news = known.filter { ($0.by != nil || last.app == true && $0.event == "Works" && isHelper($0)) && isSameProgram($0, last) }.map(\.awake).reduce(last.awake, max)
            let age = clock.now.awake - news, goesOn = last.event == "Waits" && last.goesOn == true
            // How a tool of the turn went may be told some seconds after its end. And another chat may have the subagents.
            let hasWorkflow = last.event == "Waits" && !goesOn && news > last.awake + 10
                && !chats.contains { isSameProgram($0, last) && ($0.awake > last.awake || ["Works", "Asks"].contains($0.event) || $0.goesOn == true) }
            func runs(since: TimeInterval) -> Bool { last.pid.map { runsCommand($0, since, age >= AgentLimits.longest) } ?? false }
            let begun = last.goesOn == true ? last.goesOnSince ?? 0 : last.began ?? last.awake
            let works = switch last.event {
            case _ where isGone: false
            // What still runs after a reply. Grok Build doesn't say what it is, and it may have begun some turns ago. What was
            // there before those is no command but a helper.
            case "Waits" where goesOn: age < AgentLimits.longest || runs(since: last.goesOnSince ?? 0)
            case "Waits" where hasWorkflow: age < AgentLimits.patience || runs(since: last.awake)
            // It may be waiting for what an earlier turn left running.
            case "Works": age < AgentLimits.patience || runs(since: begun)
            // Nothing says that the user has allowed a command, but then it runs. Or a subagent goes on meanwhile, or what an
            // earlier turn left running.
            case "Asks": news > last.awake && age < AgentLimits.patience || runs(since: begun)
            default: false
            }
            // The time of the last event would look like news every time, so it's only there once the work is over.
            if works { return AgentSession(id: id, agent: .grok, state: .working, since: Date(timeIntervalSince1970: last.started ?? 0)) }
            if last.event == "Works", isGone { return nil }     // crashed in the middle
            return clock.age(of: last.moment) < 7200
                ? AgentSession(id: id, agent: .grok, state: .waitingForUser, since: clock.date(of: last.moment), hasEnded: isGone || last.event == "Ended") : nil
        }.sorted { $0.id < $1.id }
    }
}

extension AgentFinder {
    /// Its installer uses a folder of its own.
    func hasGrok(_ home: URL) -> Bool { (folders() + [home.appending(path: "bin")]).contains { isProgram($0.appending(path: "grok")) } }
}
