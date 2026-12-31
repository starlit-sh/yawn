import Foundation
import YawnCore

/// Google's Antigravity. Written from Google's guide (antigravity.google/docs/hooks, December 2026) and never tried with
/// Antigravity itself. Its app, editor and Terminal command all read the same file. That is a list of named entries, and Yawn's
/// is "yawn".
public struct Antigravity: AgentConnecting {
    /// Before and after each request to the model, and when it stops. It has no event for a question or an approval. One before
    /// each tool would come close, but Antigravity takes its answer for a decision about the tool.
    private static let events = ["PreInvocation", "PostInvocation", "Stop"]
    private static let name = "yawn"

    private struct Record: Codable {
        var commands: [String]
        /// Neither the file nor its folder existed before.
        var madeFile, madeFolder: Bool
        /// See `AgentTools.makeFolder`. Nil in a note from an earlier Yawn.
        var madeHome: [String]?
    }

    /// `~/.gemini`. Antigravity makes it at its first start.
    let home: URL
    let tools: AgentTools

    private var paths: AgentPaths { tools.paths }
    private var folder: URL { home.appending(path: "config") }
    var file: URL { folder.appending(path: "hooks.json") }
    var record: URL { paths.yawn.appending(path: "hooks-antigravity.json") }

    public var isFound: Bool { tools.finder.hasAntigravity || isThere }
    public var isOpened: Bool { exists(home) }

    /// Whether all of Yawn's entries are there, and nobody switched them off in Antigravity.
    public var isOn: Bool {
        guard let text = try? read(), let entry = text.root[Self.name], !isOff(entry, text) else { return false }
        return Self.events.allSatisfy { event in ours(in: text).contains { $0[2].key == event && text.string($0[3]["command"]) == command(event) } }
    }

    /// If nobody can read the file, what Yawn noted counts.
    public var isThere: Bool { exists(file) && (try? read()).map { !ours(in: $0).isEmpty } ?? exists(record) }

    public func turnOn() throws {
        try explaining {
            let original = try read(), known = ours(in: original).isEmpty ? nil : note
            if original.hasExtraComma { throw HookError.unreadable("") }        // Antigravity may not read it either
            let madeFile = known?.madeFile ?? !exists(file), madeFolder = known?.madeFolder ?? !exists(folder)
            var text = removingOurs(from: original)
            if text.root[Self.name] != nil { throw HookError.unreadable("") }       // somebody else's, with the same name
            text.append("\"\(Self.name)\": {}", to: text.root, level: 1)
            for event in Self.events {
                text.append("\"\(event)\": [{ \"type\": \"command\", \"command\": \(quoted(command(event))), \"timeout\": 3 }]", to: text.root[Self.name]!, level: 2)
            }
            guard JSONText(text.data) != nil else { throw HookError.unreadable("") }
            try tools.installProgram()
            let madeHome = try tools.makeFolder(home)
            let new = try JSONEncoder().encode(Record(commands: Self.events.map(command), madeFile: madeFile, madeFolder: madeFolder, madeHome: madeHome.isEmpty ? known?.madeHome : madeHome))
            do {
                try new.write(to: record, options: .atomic)
                if madeFolder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                if text.bytes != original.bytes { try tools.save(text.data, file, original.source) }
            } catch {
                if known == nil { try? FileManager.default.removeItem(at: record) }
                if madeFolder { rmdir(folder.path) }        // only if it's empty
                tools.removeFolders(madeHome)
                tools.removeProgram()
                throw error
            }
        }
    }

    public func turnOff() throws {
        try explaining {
            defer { tools.removeProgram() }
            if isThere {
                let original = try read(), text = removingOurs(from: original), known = note
                if text.bytes != original.bytes {
                    if known?.madeFile == true, text.root.children.isEmpty, !isLink {
                        guard try Data(contentsOf: file) == original.source else { throw HookError.changedMeanwhile("") }
                        try FileManager.default.removeItem(at: file)
                        if known?.madeFolder == true { rmdir(folder.path) }
                        tools.removeFolders(known?.madeHome)
                    } else { try tools.save(text.data, file, original.source) }
                }
            }
            try? FileManager.default.removeItem(at: record)
            tools.forgetEvents(of: "antigravity")
        }
    }

    /// Entries that somebody removed, changed or switched off stay like that.
    public func refresh() {
        guard !isOn, let old = note?.commands, let text = try? read(), let entry = text.root[Self.name], !isOff(entry, text),
              Set(ours(in: text).map { text.string($0[3]["command"]) }) == Set(old) else { return }
        try? turnOn()
    }

    // MARK: Yawn's own entries

    /// The guide says that a shell runs it, but Antigravity's program for other editors runs it without one. This works in both.
    /// Antigravity wants JSON back, and `{}` changes nothing. If YawnHook is gone, Antigravity must not notice.
    private func command(_ event: String) -> String {
        func quote(_ text: String) -> String { "'" + text.replacing("'", with: "'\\''") + "'" }
        let events = paths.yawn == AgentPaths.usualYawn ? "" : " " + quote(paths.events.path)
        let script = "if [ -x \"$0\" ]; then \"$0\" \"$@\"; else cat >/dev/null; fi; echo \"{}\""
        return "/bin/sh -c \(quote(script)) \(quote(paths.hook.path)) antigravity \(event)\(events)"
    }

    private var note: Record? { (try? Data(contentsOf: record)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } }

    /// The path to each command in the entry "yawn" that is exactly as Yawn wrote it. One that somebody changed is theirs.
    private func ours(in text: JSONText) -> [[JSONText.Node]] {
        guard let entry = text.root[Self.name], entry.isObject else { return [] }
        let commands = Self.events.map(command) + (note?.commands ?? [])
        return entry.children.flatMap { event in
            event.children.compactMap { handler in
                text.string(handler["command"]).flatMap { commands.contains($0) ? [text.root, entry, event, handler] : nil }
            }
        }
    }

    private func removingOurs(from original: JSONText) -> JSONText {
        var text = original, had = false
        while let next = ours(in: text).last { text.remove(next); had = true }
        // Antigravity's own switch for it may be all that is left.
        if had, let entry = text.root[Self.name], entry.children.allSatisfy({ $0.key == "enabled" }) { text.remove([text.root, entry]) }
        return text
    }

    private func isOff(_ entry: JSONText.Node, _ text: JSONText) -> Bool {
        entry["enabled"].map { String(decoding: text.bytes[$0.range], as: UTF8.self) != "true" } ?? false
    }

    // MARK: Its file

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private var isLink: Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil }

    private func quoted(_ text: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }

    /// Antigravity is said to ignore the whole file if one entry is wrong. So one that isn't as in the guide stays as it is.
    private func read() throws -> JSONText {
        guard exists(file) || !isLink else { throw HookError.unreadable("") }
        guard let text = JSONText(exists(file) ? try Data(contentsOf: file) : Data("{}\n".utf8)),
              text.root.children.allSatisfy(\.isObject), Set(text.root.children.map(\.key)).count == text.root.children.count else {
            throw HookError.unreadable("")
        }
        return text
    }

    /// Codex has a file with the same name, so the errors get a name of their own.
    private func explaining(_ work: () throws -> Void) throws {
        do { try work() } catch {
            switch HookError(error) {
            case .unreadable?: throw HookError.unreadable(Self.file)
            case .readOnly?: throw HookError.readOnly(Self.file)
            case .changedMeanwhile?: throw HookError.changedMeanwhile(Self.file)
            case let known: throw known ?? error
            }
        }
    }
    static let file = "antigravity"

    // MARK: What it does

    /// Google's guide has an event for a turn that the user stopped, but people report that it doesn't come. So `AgentLimits` end it.
    /// What runs in the background after a reply may be no news until it is done: Antigravity used to wake such a chat every 30
    /// minutes, and since 1.5.26 it is said to do that only if somebody asks for it.
    ///
    /// Each chat, by its last event. A subagent is a chat of its own. `runsCommand` says whether a command runs that the process
    /// started since then, and with `hard`, whether it is hard at work.
    static func sessions(_ events: [AgentEvent], _ clock: Clock, isRunning: (pid_t, TimeInterval) -> Bool = ProcessSnapshot.isRunning,
                         runsCommand: (_ pid: pid_t, _ since: TimeInterval, _ hard: Bool) -> Bool = { ProcessSnapshot.runsCommand($0, since: $1, hard: $2) }) -> [AgentSession] {
        events.compactMap { last in
            // An event may come between reading the clock and reading the files. Without it the chat would be gone for a moment,
            // and a closed Mac asleep.
            let age = clock.age(of: last.moment), id = "antigravity-\(last.session)"
            guard last.agent == .antigravity, last.boot == clock.boot, age > -60, Self.events.contains(last.event) else { return nil }
            func waits(_ since: Moment, hasEnded: Bool = false) -> AgentSession? {
                clock.age(of: since) < 7200 ? AgentSession(id: id, agent: .antigravity, state: .waitingForUser, since: clock.date(of: since), hasEnded: hasEnded) : nil
            }
            // After a reply, `goesOn` means that its commands or subagents still run. Before one, that only those woke the chat.
            let isGone = last.pid.map { !isRunning($0, last.started ?? 0) } ?? false
            if last.event == "Stop", last.goesOn != true { return waits(last.moment, hasEnded: isGone) }
            if isGone { return nil }        // closed or crashed in the middle
            func runs(since: TimeInterval, hard: Bool) -> Bool { last.pid.map { runsCommand($0, since, hard) } ?? false }
            let works: Bool, over: Moment
            if last.goesOn == true {
                let began = last.goesOnSince ?? last.awake
                works = clock.now.awake - began < AgentLimits.longest || runs(since: 0, hard: true)
                    || last.event != "Stop" && runs(since: last.awake, hard: age >= AgentLimits.longest)
                // Later events only say that the same thing still runs. The wait for the user must not begin again with each.
                let late = max(0, last.awake - (began + AgentLimits.longest))
                over = Moment(time: last.time - late, total: last.total - late, awake: last.awake - late)
            } else {
                works = age < AgentLimits.patience || runs(since: last.awake, hard: age >= AgentLimits.longest)
                over = last.moment
            }
            // The time of the last event would look like news every time, so it's only there once the work is over.
            return works ? AgentSession(id: id, agent: .antigravity, state: .working, since: Date(timeIntervalSince1970: last.started ?? 0)) : waits(over)
        }.sorted { $0.id < $1.id }
    }
}

extension AgentFinder {
    /// The app and the editor are two apps, and the Terminal command is a third way.
    var hasAntigravity: Bool {
        folders().contains { isProgram($0.appending(path: "agy")) } || ["com.google.antigravity", "com.google.antigravity-ide"].contains { has(app: $0) }
    }
}
