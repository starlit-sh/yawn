import Foundation
import YawnCore

/// OpenCode. Written from its guide and its public source, and never tried with OpenCode itself.
/// It runs every file in its folder for plugins, without asking anybody and without a line in its settings. So Yawn's own
/// file is all there is. Its Terminal command, app and web page share one program in the background, which has the plugin.
public struct OpenCode: AgentConnecting {
    private struct Record: Codable {
        /// The file as Yawn wrote it. A newer Yawn may write another one.
        var plugin: String
        /// The folder for plugins didn't exist before.
        var madeFolder: Bool
        /// See `AgentTools.makeFolder`. Nil in a note from an earlier Yawn.
        var madeHome: [String]?
    }

    /// `~/.config/opencode`. OpenCode makes it at its first start.
    let home: URL
    let tools: AgentTools

    private var paths: AgentPaths { tools.paths }
    private var folder: URL { home.appending(path: "plugins") }
    var file: URL { folder.appending(path: Self.file) }
    var record: URL { paths.yawn.appending(path: "hooks-opencode.json") }
    var plugin: String { Self.plugin(at: file, hook: paths.hook, events: paths.yawn == AgentPaths.usualYawn ? nil : paths.events) }
    static let file = "yawn.js"

    /// Whether it's on this Mac, or Yawn's file is left from when it was.
    public var isFound: Bool { tools.finder.hasOpenCode || isOn }
    public var isOpened: Bool { exists(home) }

    /// Whether Yawn's file is there, as this Yawn or an earlier one wrote it. One that somebody changed is theirs.
    public var isOn: Bool { (try? text()).map(isOurs) ?? false }

    public var isThere: Bool { isOn }

    public func turnOn() throws {
        try explaining {
            let old = exists(file) || isLink ? try text() : nil
            if let old, !isOurs(old) { throw HookError.unreadable("") }
            let known = old == nil ? nil : note
            var made = Record(plugin: plugin, madeFolder: known?.madeFolder ?? !exists(folder), madeHome: known?.madeHome)
            try tools.installProgram()
            let madeHome = try tools.makeFolder(home)
            if !madeHome.isEmpty { made.madeHome = madeHome }
            do {
                try JSONEncoder().encode(made).write(to: record, options: .atomic)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if old != plugin { try tools.save(Data(plugin.utf8), file, Data((old ?? "").utf8)) }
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
            tools.forgetEvents(of: "opencode")
        }
    }

    public func refresh() { if isOn { try? turnOn() } }

    // MARK: Its file

    private var note: Record? { (try? Data(contentsOf: record)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } }
    private func isOurs(_ text: String) -> Bool { text == plugin || text == note?.plugin }
    private func text() throws -> String { String(decoding: try Data(contentsOf: file), as: UTF8.self) }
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

    /// Each OpenCode, by the last thing it said. It says when it begins, and when it is done or waits for an answer, whichever
    /// way that came about. It also says every minute or so that it goes on. Only a crash, a long command or a tool that hangs
    /// says nothing, and for those there are `AgentLimits`.
    static func sessions(_ events: [AgentEvent], _ clock: Clock, isRunning: (pid_t, TimeInterval) -> Bool = ProcessSnapshot.isRunning,
                         runsCommand: (_ pid: pid_t, _ since: TimeInterval, _ hard: Bool) -> Bool = { ProcessSnapshot.runsCommand($0, since: $1, hard: $2) },
                         isWorking: (_ command: pid_t, _ toldAt: TimeInterval, _ hard: Bool) -> Bool = { ProcessSnapshot.isWorking($0, toldAt: $1, hard: $2) }) -> [AgentSession] {
        events.compactMap { last in
            let age = clock.age(of: last.moment), id = "opencode-\(last.session)"
            guard last.agent == .opencode, last.boot == clock.boot, age > -60, ["Works", "Waits"].contains(last.event) else { return nil }
            let isGone = last.pid.map { !isRunning($0, last.started ?? 0) } ?? false, isOpen = last.event == "Works", hard = age >= AgentLimits.longest
            if isOpen, isGone { return nil }        // closed or crashed in the middle
            // Before version 2, commands ran below OpenCode itself, and nothing told their numbers.
            let works = isOpen && (age < AgentLimits.patience || last.pid.map { runsCommand($0, last.awake, hard) } ?? false)
                || !isGone && (last.commands ?? []).contains { isWorking($0, last.awake, hard) }
            // The time of the last event would look like news every time, so it's only there once the work is over.
            if works { return AgentSession(id: id, agent: .opencode, state: .working, since: Date(timeIntervalSince1970: last.started ?? 0)) }
            return age < 7200 ? AgentSession(id: id, agent: .opencode, state: .waitingForUser, since: clock.date(of: last.moment), hasEnded: isGone) : nil
        }.sorted { $0.id < $1.id }
    }
}

extension AgentFinder {
    /// Its own installer has a folder that nobody else uses.
    var hasOpenCode: Bool {
        (folders() + expand("~/.opencode/bin")).contains { isProgram($0.appending(path: "opencode")) } || has(app: "ai.opencode.desktop")
    }
}
