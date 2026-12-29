import Foundation
import YawnCore

/// Grok Build's app, which was called Cursor. Written from its guide (docs.grok.com/build/agents-window/hooks, December 2026) and
/// never tried with the app itself. Its hooks are in one file that belongs to the user, so Yawn only ever changes its own entries
/// there. The app reads the file again by itself, and doesn't ask about it.
struct GrokApp: GrokPart {
    /// It has no event for a question. The guide's own example of a hook that only takes notes prints nothing, also before a tool.
    static let events = ["beforeSubmitPrompt", "preToolUse", "postToolUse", "postToolUseFailure", "stop", "sessionEnd"]

    /// YawnHook reads `file`, see `GrokBuild.Record`.
    private struct Record: Codable, Equatable {
        var file: String
        var commands: [String]
        /// The file didn't exist before, or it had no list of hooks.
        var madeFile, madeHooks: Bool
        /// See `AgentTools.makeFolder`. Nil in a note from an earlier Yawn.
        var madeHome: [String]?
    }

    /// `~/.cursor`. The app makes it at its first start.
    let home: URL
    let tools: AgentTools

    var file: URL { home.appending(path: "hooks.json") }
    var record: URL { tools.paths.yawn.appending(path: "hooks-grok-app.json") }
    static let file = "grok-app"
    static let empty = "{\n  \"version\": 1,\n  \"hooks\": {}\n}\n"

    var isFound: Bool { tools.finder.hasGrokApp || isThere }
    var isOpened: Bool { exists(home) }

    /// Whether all of Yawn's entries are there.
    var isOn: Bool {
        guard let text = try? read() else { return false }
        return Self.events.allSatisfy { event in ours(in: text).contains { $0[2].key == event && text.string($0[3]["command"]) == command(event) } }
    }

    /// If nobody can read the file, what Yawn noted counts.
    var isThere: Bool { exists(file) && (try? read()).map { !ours(in: $0).isEmpty } ?? exists(record) }

    func turnOn() throws {
        try explaining {
            let original = try read(), known = ours(in: original).isEmpty ? nil : note
            if original.hasExtraComma { throw HookError.unreadable("") }        // the app may not read it either
            var made = Record(file: file.path, commands: Self.events.map(command), madeFile: known?.madeFile ?? !exists(file), madeHooks: known?.madeHooks ?? (original.root["hooks"] == nil), madeHome: known?.madeHome)
            var text = original
            if !isOn {
                text = removingOurs(from: original)
                if text.root["hooks"] == nil { text.append("\"hooks\": {}", to: text.root, level: 1) }
                for event in Self.events {
                    if text.root["hooks"]![event] == nil { text.append("\"\(event)\": []", to: text.root["hooks"]!, level: 2) }
                    text.append("{ \"command\": \(JSONText.quoted(command(event))), \"timeout\": 3 }", to: text.root["hooks"]![event]!, level: 3)
                }
            }
            guard JSONText(text.data) != nil else { throw HookError.unreadable("") }
            try tools.installProgram()
            let madeHome = try tools.makeFolder(home)
            if !madeHome.isEmpty { made.madeHome = madeHome }
            do {
                if note != made { try JSONEncoder().encode(made).write(to: record, options: .atomic) }
                if text.bytes != original.bytes { try tools.save(text.data, file, exists(file) ? original.source : Data()) }
            } catch {
                if known == nil { try? FileManager.default.removeItem(at: record) }
                tools.removeFolders(madeHome)
                tools.removeProgram()
                throw error
            }
        }
    }

    func turnOff() throws {
        try explaining {
            defer { tools.removeProgram() }
            if isThere {
                let original = try read(), known = note
                var text = removingOurs(from: original)
                if text.bytes != original.bytes {
                    if known?.madeFile == true, !isLink, text.root.children.allSatisfy({ $0.key == "version" || $0.key == "hooks" && $0.children.isEmpty }) {
                        guard try Data(contentsOf: file) == original.source else { throw HookError.changedMeanwhile("") }
                        try FileManager.default.removeItem(at: file)
                        tools.removeFolders(known?.madeHome)
                    } else {
                        // Taking out the last entry also takes out the list, which the app may miss.
                        if text.root["hooks"] == nil, known?.madeHooks != true { text.append("\"hooks\": {}", to: text.root, level: 1) }
                        try tools.save(text.data, file, original.source)
                    }
                }
            }
            try? FileManager.default.removeItem(at: record)
            tools.forgetEvents(of: "grok")
        }
    }

    /// Entries that somebody removed or changed stay like that.
    func refresh() {
        guard !isOn, let old = note?.commands, let text = try? read(), Set(ours(in: text).map { text.string($0[3]["command"]) }) == Set(old) else { return }
        try? turnOn()
    }

    // MARK: Yawn's own entries

    private func command(_ event: String) -> String { tools.command("grok-app \(event)") }
    private var note: Record? { (try? Data(contentsOf: record)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } }

    /// The path to each command that is exactly as Yawn wrote it. One that somebody changed is theirs.
    private func ours(in text: JSONText) -> [[JSONText.Node]] {
        guard let hooks = text.root["hooks"] else { return [] }
        let commands = Self.events.map(command) + (note?.commands ?? [])
        return hooks.children.flatMap { event in
            event.children.compactMap { handler in text.string(handler["command"]).flatMap { commands.contains($0) ? [text.root, hooks, event, handler] : nil } }
        }
    }

    private func removingOurs(from original: JSONText) -> JSONText {
        var text = original
        while let next = ours(in: text).last { text.remove(next) }
        return text
    }

    // MARK: Its file

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private var isLink: Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil }

    /// Only a file as in the guide: version 1, and a list for each event.
    private func read() throws -> JSONText {
        guard exists(file) || !isLink else { throw HookError.unreadable("") }
        guard let text = JSONText(exists(file) ? try Data(contentsOf: file) : Data(Self.empty.utf8)),
              text.root["version"].map({ String(decoding: text.bytes[$0.range], as: UTF8.self) == "1" }) ?? true,
              Set(text.root.children.map(\.key)).count == text.root.children.count,
              text.root["hooks"].map({ $0.isObject && $0.children.allSatisfy(\.isArray) && Set($0.children.map(\.key)).count == $0.children.count }) ?? true else {
            throw HookError.unreadable("")
        }
        return text
    }

    /// Other agents have a file with the same name, so the errors get a name of their own.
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
}

/// One of the two forms of Grok Build. Each has its own file for hooks.
protocol GrokPart: AgentConnecting {
    var home: URL { get }
    var record: URL { get }
}

/// Both have the same name, so they count as one agent. It connects those that have been opened on this Mac, all or none of them.
/// If none has been, it connects those that are installed.
public struct GrokBoth: AgentConnecting {
    let parts: [any GrokPart]

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private var here: [any GrokPart] { parts.filter(\.isOpened) }

    public var isFound: Bool { parts.contains(where: \.isFound) }
    public var isOpened: Bool { !here.isEmpty }
    /// Not if somebody took one of them out by hand. One that came later doesn't count until `connectNew` has connected it.
    public var isOn: Bool { here.contains(where: \.isOn) && here.allSatisfy { $0.isOn || !exists($0.record) } }
    public var isThere: Bool { parts.contains(where: \.isThere) }

    public func turnOn() throws {
        let parts = here.isEmpty ? parts.filter(\.isFound) : here
        if parts.isEmpty { throw HookError.agentMissing(.grok) }
        var new: [any GrokPart] = []
        do {
            for part in parts {
                let wasOn = part.isOn
                try part.turnOn()
                if !wasOn { new.append(part) }
            }
        } catch {
            for part in new { try? part.turnOff() }
            throw error
        }
    }

    public func turnOff() throws {
        for result in parts.map({ part in Result { try part.turnOff() } }) { try result.get() }
    }

    public func refresh() {
        let wasOn = isOn
        here.forEach { $0.refresh() }
        if wasOn { connectNew() }
    }

    /// Call now and then: the app may have come after the Terminal command, or the other way round.
    func connectNew() {
        guard isOn else { return }
        for part in here where !part.isOn && !exists(part.record) { try? part.turnOn() }
    }
}

extension AgentFinder {
    /// It kept its ID when it got the new name. `cursor-agent` is its command, which may do the app's work on this Mac.
    var hasGrokApp: Bool { has(app: "com.todesktop.230313mzl4w4u92") || folders().contains { isProgram($0.appending(path: "cursor-agent")) } }
}
