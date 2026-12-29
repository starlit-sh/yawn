import Foundation
import os
import YawnCore

public enum HookError: LocalizedError, Equatable {
    case agentMissing(AgentKind), unreadable(String), readOnly(String), changedMeanwhile(String), hooksTurnedOff(String), hookProgramMissing, codexTooOld
    /// The path of a file or folder that this user may not read or change, for example because `sudo claude` created it.
    case notAllowed(String), diskFull

    /// What macOS says when it can't read or save a file. Nil if it's something else.
    init?(_ error: any Error) {
        if let error = error as? HookError { self = error; return }
        guard let error = error as? CocoaError else { return nil }
        switch error.code {
        case .fileWriteOutOfSpace: self = .diskFull
        case .fileReadNoPermission: self = .notAllowed(error.filePath ?? "")
        case .fileWriteNoPermission, .fileWriteVolumeReadOnly:
            // The folder that the file should be in, or the closest one above it that exists.
            var folder = URL(filePath: error.filePath ?? "/").deletingLastPathComponent()
            while !FileManager.default.fileExists(atPath: folder.path) { folder.deleteLastPathComponent() }
            self = .notAllowed(folder.path)
        default: return nil
        }
    }

    /// Shown to people, who needn't know what a hook is.
    public var errorDescription: String? {
        switch self {
        case .agentMissing(let agent): "Open \(agent.name) once so it can set itself up, then try again."
        case .unreadable(let file): "Yawn couldn't read \(Self.name(file)), so nothing was changed. Fix that file, then try again."
        case .readOnly(let file): "Yawn isn't allowed to change \(Self.name(file)). Unlock that file, then try again."
        case .changedMeanwhile(let file): "Another program changed \(Self.name(file)) at the same time, so Yawn left it alone. Try again."
        case .hooksTurnedOff(let file): "A setting in \(Self.name(file)) stops Yawn from knowing when \(file == "settings.json" ? "Claude Code" : "Codex") is working. Change it, then try again."
        case .hookProgramMissing: "Part of Yawn is missing. Download it again."
        case .codexTooOld: "Codex couldn't add Yawn. Update Codex, then try again."
        case .notAllowed(let path): "Yawn isn't allowed to change \((path as NSString).abbreviatingWithTildeInPath). Give yourself access to it, then try again."
        case .diskFull: DiskIsFull.text
        }
    }

    private static func name(_ file: String) -> String {
        switch file {
        case "settings.json": "Claude Code's settings (settings.json)"
        case "config.toml": "Codex's settings (config.toml)"
        case Antigravity.file: "Antigravity's settings (hooks.json)"
        case GrokApp.file: "Grok Build's settings (hooks.json)"
        case GrokBuild.file: "a file that Grok Build uses (yawn.json)"
        case OpenCode.file: "a file that OpenCode uses (yawn.js)"
        default: "a Codex settings file"
        }
    }
}

public struct HookInstaller: HookInstalling {
    private struct Entry: Hashable, Codable { var event: String, matcher: String?, command: String, timeout: Int }

    private struct Record: Codable {
        var entries: [Entry]
        /// Yawn created the settings file.
        var madeFile: Bool
        /// Yawn also created the folder it is in.
        var madeFolder: Bool?
    }

    /// With these events Codex says that a turn starts, goes on, waits, stops, fails or is interrupted, or that the session ends.
    /// Codex runs no Stop hook if a request to the model fails, so Yawn uses the two hooks for model requests. Codex runs no
    /// PermissionRequest hook if it asks the user a question, so Yawn uses PreToolUse for the two tools that do that.
    /// Codex ignores hooks for events it doesn't know. It knows all of these since `CodexPlugin.oldest`.
    private static let codexEvents: [(event: String, matcher: String?)] = [
        ("UserPromptSubmit", nil), ("PreModelRequest", nil), ("PostModelRequest", nil), ("PermissionRequest", nil),
        ("PreToolUse", "^request_user_input(_async)?$"), ("Stop", nil), ("SubagentStop", nil), ("Interrupt", nil), ("SessionEnd", nil),
    ]

    /// Claude Code shows a warning at every start if its settings name an event it doesn't know, and before 2.1.101 it
    /// ignores all of the settings then, also the user's own. So each comes with the version that added it.
    private static let claudeEvents: [(event: String, matcher: String?, since: AgentVersion?)] = [
        ("UserPromptSubmit", nil, nil), (afterTools, nil, AgentVersion(2, 1, 152)), ("PermissionRequest", nil, AgentVersion(2, 0, 45)),
        ("Notification", "permission_prompt|idle_prompt|elicitation_dialog|elicitation_url_dialog", nil),
        ("Stop", nil, nil), ("StopFailure", nil, AgentVersion(2, 1, 78)), ("SubagentStart", nil, AgentVersion(2, 0, 43)), ("SubagentStop", nil, nil),
        ("Interrupt", nil, AgentVersion(2, 1, 335)), ("SessionEnd", nil, nil), ("PreCompact", nil, AgentVersion(1, 0, 48)),
    ]
    /// Which version added PostToolBatch was never announced. It is in Claude Code's guide since April 2026, so Yawn counts on it
    /// from a version of the end of May. Older ones get a hook for PostToolUse instead, which runs after each tool. YawnHook
    /// treats both the same.
    private static let afterTools = "PostToolBatch", afterEachTool = "PostToolUse"

    /// How many hooks Codex asks the user to trust.
    public static let codexCount = codexEvents.count

    /// `paths.claude` is Claude Code's usual folder. `others` has the rest.
    private(set) var paths: AgentPaths
    /// Only one thread at a time may change Claude Code's or a newer agent's settings.
    private let lock = NSRecursiveLock()
    private let program: URL
    private let codex: @Sendable ([String]) throws -> Void
    /// Lets a test save the file at the worst possible moment.
    var beforeSaving: @Sendable () -> Void = {}
    /// The oldest Claude Code that must understand what Yawn writes into the settings. Nil if unknown.
    var claudeCode: @Sendable () -> AgentVersion? = { AgentFinder().oldestClaudeCode() }
    /// Finds the newer agents.
    var finder = AgentFinder()
    /// The version of the Codex that installs the plugin. Nil if unknown.
    var codexVersion: @Sendable () -> AgentVersion? = { nil }
    /// When Codex was last updated. Nil if unknown.
    var codexUpdated: @Sendable () -> Date? = { nil }

    /// `program` is the YawnHook inside the app.
    public init(paths: AgentPaths = .standard(), program: URL) {
        let chosen = OSAllocatedUnfairLock<URL?>(initialState: nil)
        self.init(paths: paths, program: program, findCodex: { AgentFinder().codex(chosen) })
    }

    init(paths: AgentPaths, program: URL, findCodex find: @escaping @Sendable () -> URL?) {
        self.init(paths: paths, program: program) { arguments in
            guard let codex = find() else { throw HookError.agentMissing(.codex) }
            try CodexPlugin.run(codex, arguments, home: paths.codex)
        }
        claudeCode = { AgentFinder().oldestClaudeCode(used: Self.used(paths)) }
        codexVersion = { find().flatMap(CodexPlugin.version) }
        codexUpdated = { AgentFinder().codexUpdated() }
    }

    init(paths: AgentPaths, program: URL, codex: @escaping @Sendable ([String]) throws -> Void) {
        self.paths = paths; self.program = program; self.codex = codex
    }

    /// For Codex, Yawn installs a plugin. Most of the rest of this file is about Claude Code's settings.
    private var plugin: CodexPlugin {
        CodexPlugin(paths: paths, hooks: codexEntries.map { .init(event: $0.event, matcher: $0.matcher, command: $0.command, timeout: $0.timeout) },
                    codex: codex, codexVersion: codexVersion, save: { try save($0, to: $1, replacing: $2) })
    }

    /// The newer agents on this Mac.
    public func foundNewer() -> [AgentKind] { AgentKind.offered.filter { newer[$0]?.isFound == true } }

    /// The rest of this file isn't about the newer agents. They only run the same YawnHook.
    public var newer: [AgentKind: any AgentConnecting] {
        var all: [AgentKind: any AgentConnecting] = [:]
        all[.antigravity] = antigravity
        all[.grok] = grok
        all[.opencode] = opencode
        return all
    }
    var antigravity: Antigravity? { paths.newer[.antigravity].map { Antigravity(home: $0, tools: agentTools) } }

    var grok: GrokBoth? {
        let both: [(any GrokPart)?] = [grokTerminal, grokApp], parts = both.compactMap { $0 }
        return parts.isEmpty ? nil : GrokBoth(parts: parts)
    }
    var grokTerminal: GrokBuild? { paths.newer[.grok].map { GrokBuild(home: $0, tools: agentTools) } }
    var grokApp: GrokApp? { paths.grokApp.map { GrokApp(home: $0, tools: agentTools) } }

    var opencode: OpenCode? { paths.newer[.opencode].map { OpenCode(home: $0, tools: agentTools) } }

    private var agentTools: AgentTools {
        AgentTools(paths: paths, finder: finder, installProgram: { try installProgram(); paths.noteApp(program) }, removeProgram: removeProgram,
                  save: { try save($0, to: $1, replacing: $2) })
    }

    // MARK: Status

    /// An agent that works without sending events doesn't count as connected, whatever its settings say.
    public func status(of agent: AgentKind) -> HookStatus {
        if AgentKind.newer.contains(agent) {
            guard let newer = newer[agent] else { return .agentMissing }
            return newer.isOn ? .installed : newer.isOpened ? .notInstalled : .agentMissing
        }
        let status = settingsStatus(of: agent)
        return status == .installed && heard(agent) == false ? .silent : status
    }

    private func heard(_ agent: AgentKind) -> Bool? { (try? String(contentsOf: paths.heard(agent), encoding: .utf8)).map { $0 == "yes" } }

    /// Saves whether events arrive from an agent, and returns true if that is new. `now` is false if the agent worked without
    /// sending any: it may use another settings folder, or its organization may only allow its own hooks. Once an event has
    /// arrived, a missing one can have other reasons, so `false` is ignored until the agent is `updated`. A new version may use
    /// other names for its events, or want a new approval.
    func note(_ agent: AgentKind, heard now: Bool, updated: Date? = nil) -> Bool {
        var known = heard(agent)
        if known == true, let updated, let noted = date(of: paths.heard(agent)), noted < updated { known = nil }
        guard known != true, known != now, now || settingsStatus(of: agent) == .installed else { return false }
        return (try? Data((now ? "yes" : "no").utf8).write(to: paths.heard(agent), options: .atomic)) != nil
    }

    /// An agent that was started after this date should send events. It is when Yawn's hooks were added or last changed, or when
    /// the agent was updated if that was later.
    func installed(_ agent: AgentKind) -> Date? {
        date(of: agent == .codex ? plugin.installedHooks : paths.record(agent)).map { max($0, updated(agent) ?? $0) }
    }

    /// Nil for Claude Code, because it keeps the names of its events and never asks for an approval.
    func updated(_ agent: AgentKind) -> Date? { agent == .codex ? codexUpdated() : nil }

    private func date(of file: URL) -> Date? { try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date }

    /// For Claude Code, the usual folder decides, or the others if that one was never connected or is gone.
    private func settingsStatus(of agent: AgentKind) -> HookStatus {
        let own = ownStatus(of: agent)
        if agent == .codex || own == .installed || own != .agentMissing && exists(paths.record(agent)) { return own }
        let all = others.map { $0.ownStatus(of: agent) }
        return all.contains(.installed) ? .installed : own == .agentMissing ? all.first ?? own : own
    }

    /// Whether Yawn can rely on an agent's events. For Claude Code, one connected folder is enough. The processes of a Claude
    /// Code that isn't connected are watched as well.
    func works(_ agent: AgentKind) -> Bool {
        status(of: agent) == .installed || agent == .claude && heard(agent) != false && others.contains { $0.ownStatus(of: agent) == .installed }
    }

    private func ownStatus(of agent: AgentKind) -> HookStatus {
        guard exists(paths.folder(agent)) else { return .agentMissing }
        if agent == .codex {
            if !plugin.isInstalled || plugin.isTurnedOff { return .notInstalled }
            if !plugin.isCurrent || !programIsCurrent { return .outdated }
            return plugin.isTrusted ? .installed : .needsTrust
        }
        guard let text = try? read(agent), !hooksTurnedOff else { return .notInstalled }
        let found = ours(in: text, agent).map(\.entry)
        if found.isEmpty { return .notInstalled }
        // Entries for an older Claude Code also work in a newer one. `followClaudeCode` adds the missing ones later.
        let fits = ([nil] + Self.claudeEvents.map(\.since)).contains { same(found, claudeEntries($0)) }
        return fits && programIsCurrent ? .installed : .outdated
    }

    /// Whether an agent tells Yawn that the user stopped it. Claude Code before 2.1.335 doesn't.
    public func tellsInterrupts(_ agent: AgentKind) -> Bool {
        guard agent == .claude else { return true }
        return ([self] + others).compactMap { try? $0.read(agent) }.map { ours(in: $0, agent) }.allSatisfy { found in
            found.isEmpty || found.contains { $0.entry.event == "Interrupt" }
        }
    }

    private var programIsCurrent: Bool {
        let wanted = try? Data(contentsOf: program), copy = try? Data(contentsOf: paths.hook)
        return copy != nil && (wanted == nil || copy == wanted)
    }

    private var hooksTurnedOff: Bool {
        let settings = (try? Data(contentsOf: paths.settings(.claude))).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return settings?["disableAllHooks"] as? Bool == true
    }

    // MARK: Install and uninstall

    public func install(for agent: AgentKind) throws {
        if AgentKind.newer.contains(agent) {
            guard let newer = newer[agent] else { throw HookError.agentMissing(agent) }
            return try lock.withLock { do { try newer.turnOn() } catch { throw HookError(error) ?? error } }
        }
        do {
            if heard(agent) == false {      // the user tries again
                if agent == .codex { try plugin.forgetApproval() }
                try? FileManager.default.removeItem(at: paths.heard(agent))
            }
            try add(to: agent)
        } catch { throw HookError(error) ?? error }
    }

    private func add(to agent: AgentKind) throws {
        guard agent == .claude else { return try addToNew(agent) }
        try lock.withLock {
            let connected = others.filter { (try? $0.addHere(to: agent)) != nil }
            if exists(paths.claude) || connected.isEmpty { try addToNew(agent) }
        }
    }

    /// The user may have installed the agent a moment ago and not opened it yet. Only some installers create its folder, so Yawn
    /// creates it if it is missing. Both agents use what they find in there at their first start: Claude Code's guide says to
    /// make settings.json yourself, and Codex reads a missing config.toml like an empty one (codex-rs/config/src/loader/mod.rs).
    private func addToNew(_ agent: AgentKind) throws {
        let folder = paths.folder(agent)
        if exists(folder) { return try addHere(to: agent) }
        // This fails if the folder above is missing too, or if the folder is a link to a drive that isn't there. Then the user
        // has to open the agent first.
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch {
            throw HookError(error) ?? HookError.agentMissing(agent)
        }
        do { try addHere(to: agent, madeFolder: true) } catch {
            rmdir(folder.path)      // only if it's empty
            throw error
        }
    }

    private func addHere(to agent: AgentKind, madeFolder: Bool = false) throws {
        guard exists(paths.folder(agent)) else { throw HookError.agentMissing(agent) }
        if agent == .codex {
            if plugin.isTurnedOff { throw HookError.hooksTurnedOff("config.toml") }
            try installProgram()
            paths.noteApp(program)
            return try plugin.install()
        }
        let original = try read(agent)
        if hooksTurnedOff { throw HookError.hooksTurnedOff("settings.json") }
        try installProgram()
        paths.noteApp(program)
        let found = ours(in: original, agent).map(\.entry), wanted = claudeEntries(claudeCode())
        let madeFile = found.isEmpty ? !exists(paths.settings(agent)) : record(agent)?.madeFile ?? false
        if !same(found, wanted) {
            let text = try addingOurs(wanted, to: original, agent), file = paths.settings(agent)
            guard JSONText(text.data) != nil else { throw HookError.unreadable(file.lastPathComponent) }
            try save(text.data, to: file, replacing: original.source)
        }
        let made = Record(entries: wanted, madeFile: madeFile, madeFolder: madeFolder || record(agent)?.madeFolder == true)
        try write(try JSONEncoder().encode(made), to: paths.record(agent), mode: 0o600)
    }

    /// Call once when the app starts, before watching the agents. After an update of Yawn, this also updates the copy of YawnHook
    /// that the agents run. An agent's settings only change if this version, or the Claude Code that is installed now, needs
    /// different entries and the ones Yawn added before are all still there. Entries the user removed are never put back.
    public func refresh() {
        if plugin.isInstalled { try? add(to: .codex) }
        guard ([self] + others).contains(where: \.hasEntries) || hasNewer else { return }
        try? installProgram()
        lock.withLock { newer.values.forEach { $0.refresh() } }
        followClaudeCode()
    }

    /// Call now and then: Claude Code may have been updated and know more, or an older one may have been added.
    public func followClaudeCode() { lock.withLock { ([self] + others).forEach { $0.followHere() } } }

    /// Call this now and then with the version that a Claude Code in Terminal reports, or nil if it reports none. An older
    /// version counts at once. A newer one only counts after a week without the older one, because before 2.1.101 Claude Code
    /// ignores all settings if it doesn't know one of the events in them.
    func note(_ version: AgentVersion?) {
        lock.withLock {
            if let noted = (try? FileManager.default.attributesOfItem(atPath: paths.claudeVersion.path))?[.modificationDate] as? Date {
                let used = Self.used(paths), age = Date.now.timeIntervalSince(noted), none = AgentVersion(0, 0, 0)
                if used == version ? (0..<3600).contains(age) : used ?? none < version ?? none && (0..<7 * 86_400).contains(age) { return }
            }
            guard ([self] + others).contains(where: \.isKnown),
                  (try? write(Data((version?.text ?? "unknown").utf8), to: paths.claudeVersion, mode: 0o600)) != nil else { return }
            followClaudeCode()
        }
    }

    static func used(_ paths: AgentPaths) -> AgentVersion? { (try? String(contentsOf: paths.claudeVersion, encoding: .utf8)).flatMap { AgentVersion($0) } }

    private func followHere() {
        guard let record = record(.claude), !same(record.entries, claudeEntries(claudeCode())),
              let text = try? read(.claude), same(ours(in: text, .claude).map(\.entry), record.entries) else { return }
        try? addHere(to: .claude)
    }

    public func uninstall(for agent: AgentKind) throws {
        if AgentKind.newer.contains(agent) { return try lock.withLock { try newer[agent]?.turnOff() ?? () } }
        try? FileManager.default.removeItem(at: paths.heard(agent))
        defer { removeProgram() }
        if agent == .codex { return exists(paths.codex) ? try plugin.uninstall() : () }
        try lock.withLock {
            // If the settings in one folder can't be changed, the entries in the others are still removed. The records of all
            // folders stay then, or `connectNew` would take the folders for new ones and connect them again.
            let all = [self] + setups.filter(\.isKnown) + others.filter(\.hasEntries)
            for result in all.map({ one in Result { try one.removeHere() } }) { try result.get() }
            for file in records + [paths.claudeVersion] { try? FileManager.default.removeItem(at: file) }
        }
    }

    private func removeHere() throws {
        let agent = AgentKind.claude
        guard exists(paths.claude) else { return }
        let original = try read(agent, allowingExtraComma: true)
        let text = removingOurs(from: original, agent)
        if text.bytes != original.bytes {
            let file = paths.settings(agent)
            if record(agent)?.madeFile == true, text.data == Self.empty, !isLink(file) {
                guard try Data(contentsOf: file) == original.source else { throw HookError.changedMeanwhile(file.lastPathComponent) }
                try FileManager.default.removeItem(at: file)
                if record(agent)?.madeFolder == true { rmdir(paths.claude.path) }      // only if it's empty
            } else { try save(text.data, to: file, replacing: original.source) }
        }
    }

    private func removeProgram() {
        if !isUsed, !hasNewer { for file in [paths.hook, paths.app, paths.events] { try? FileManager.default.removeItem(at: file) } }
    }

    private var hasNewer: Bool { newer.values.contains(where: \.isThere) }

    private var isUsed: Bool {
        plugin.isInstalled || hasEntries || exists(paths.settings(.claude)) && (try? read(.claude, allowingExtraComma: true)) == nil || others.contains { $0.hasEntries || $0.isKnown }
    }

    private var hasEntries: Bool { (try? read(.claude, allowingExtraComma: true)).map { !ours(in: $0, .claude).isEmpty } ?? false }

    /// Writes a new file instead of a copy, which would also get the quarantine mark that macOS puts on downloads.
    private func installProgram() throws {
        guard let data = try? Data(contentsOf: program) else { throw HookError.hookProgramMissing }
        if (try? Data(contentsOf: paths.hook)) == data { return }
        try write(data, to: paths.hook, mode: 0o755)
    }

    // MARK: More than one Claude Code

    // A user with several accounts may have a folder with its own settings for each, such as `~/.claude-work`. The functions in
    // this file that aren't private are about all of them, except `installed`, which only looks at the usual one.

    /// The other folders that Yawn connects. Yawn leaves out a folder whose settings file is a link, because it could lead
    /// anywhere. If it leads to settings that are connected already, the events come anyway.
    private var others: [HookInstaller] { setups.filter { !isLink($0.paths.settings(.claude)) && ($0.isKnown || $0.isInUse) } }

    /// The folders that could belong to a Claude Code: everything in the home folder whose name begins with `.claude`, except
    /// links and the usual folder. Yawn doesn't search anywhere else.
    private var setups: [HookInstaller] {
        guard let home = paths.home else { return [] }
        let usual = paths.claude.resolvingSymlinksInPath().path
        return names(in: home).filter { $0.hasPrefix(".claude") }.map { home.appending(path: $0) }.compactMap { folder in
            if isLink(folder) || folder.resolvingSymlinksInPath().path == usual { return nil }
            var one = self
            one.paths.claude = folder
            return one
        }
    }

    /// Claude Code makes these at its first start.
    private var isInUse: Bool {
        exists(paths.claude.appending(path: ".claude.json")) && ["projects", "sessions"].contains { exists(paths.claude.appending(path: $0)) }
    }

    private var isKnown: Bool { exists(paths.record(.claude)) }

    private var records: [URL] { names(in: paths.yawn).filter { $0.hasPrefix("hooks-claude") }.map { paths.yawn.appending(path: $0) } }

    private func names(in folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    /// Call this now and then. If Claude Code is connected, this also connects folders that are new. If the user took Yawn's
    /// entries out of a folder, they stay out, unless the folder was deleted since.
    func connectNew() {
        lock.withLock { grok?.connectNew() }
        guard let home = paths.home else { return }
        lock.withLock {
            for file in records {
                let name = file.deletingPathExtension().lastPathComponent.dropFirst("hooks-claude".count)
                if !name.isEmpty, !exists(home.appending(path: String(name))) { try? FileManager.default.removeItem(at: file) }
            }
            // Settings that were copied from another Mac may already have Yawn's entries. That alone doesn't mean that the user
            // connected Claude Code here.
            let all = [self] + others
            guard all.contains(where: \.isKnown), [.installed, .outdated].contains(settingsStatus(of: .claude)) else { return }
            for one in all where !one.isKnown { try? one.addHere(to: .claude) }
        }
    }

    // MARK: Yawn's own entries

    func command(_ agent: AgentKind) -> String {
        func shell(_ path: String) -> String { "'" + path.replacing("'", with: "'\\''") + "'" }
        let hook = shell(paths.hook.path)
        let events = paths.yawn == AgentPaths.usualYawn ? "" : " " + shell(paths.events.path)
        // If YawnHook is gone, the command still reads its input, so the agent doesn't notice.
        return "if [ -x \(hook) ]; then \(hook) \(agent.rawValue)\(events); else cat >/dev/null; fi"
    }

    /// Codex allows Interrupt and SessionEnd hooks 3 seconds at most.
    private var codexEntries: [Entry] {
        Self.codexEvents.map { Entry(event: $0.event, matcher: $0.matcher, command: command(.codex), timeout: 3) }
    }

    /// The entries for this version of Claude Code. If the version is nil, only events that every version knows.
    private func claudeEntries(_ version: AgentVersion?) -> [Entry] {
        Self.claudeEvents.compactMap { event, matcher, since in
            let isKnown = since.map { since in version.map { $0 >= since } ?? false } ?? true
            guard isKnown || event == Self.afterTools else { return nil }
            return Entry(event: isKnown ? event : Self.afterEachTool, matcher: matcher, command: command(.claude), timeout: 3)
        }
    }

    private func record(_ agent: AgentKind) -> Record? {
        (try? Data(contentsOf: paths.record(agent))).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    private func same(_ a: [Entry], _ b: [Entry]) -> Bool { a.count == b.count && Set(a) == Set(b) }

    /// Yawn's entries in the settings. Their command must be exactly what this version of Yawn, or the one that added them,
    /// wrote. If the user changed it, the entry is the user's.
    private func ours(in text: JSONText, _ agent: AgentKind) -> [(entry: Entry, group: Int, handler: Int, path: [JSONText.Node])] {
        guard let hooks = text.root["hooks"] else { return [] }
        let commands = Set([command(agent)] + (record(agent)?.entries.map(\.command) ?? []))
        return hooks.children.flatMap { event in
            event.children.enumerated().flatMap { g, group in
                (group["hooks"]?.children ?? []).enumerated().compactMap { h, handler in
                    guard let command = text.string(handler["command"]), commands.contains(command) else { return nil }
                    let timeout = handler["timeout"].flatMap { Int(String(decoding: text.bytes[$0.range], as: UTF8.self)) } ?? 0
                    let list = group["hooks"]!, alone = list.children.count == 1   // then its whole group goes too
                    return (Entry(event: event.key ?? "", matcher: text.string(group["matcher"]), command: command, timeout: timeout),
                            g, h, [text.root, hooks, event, group] + (alone ? [] : [list, handler]))
                }
            }
        }
    }

    private func removingOurs(from original: JSONText, _ agent: AgentKind) -> JSONText {
        var text = original
        while let next = ours(in: text, agent).last { text.remove(next.path) }
        return text
    }

    private func addingOurs(_ entries: [Entry], to original: JSONText, _ agent: AgentKind) throws -> JSONText {
        var text = removingOurs(from: original, agent)
        let unreadable = HookError.unreadable(paths.settings(agent).lastPathComponent)
        for entry in entries {
            if text.root["hooks"] == nil { text.append("\"hooks\": {}", to: text.root, level: 1) }
            guard let hooks = text.root["hooks"], hooks.isObject else { throw unreadable }
            if hooks[entry.event] == nil { text.append("\"\(entry.event)\": []", to: hooks, level: 2) }
            guard let groups = text.root["hooks"]?[entry.event], groups.isArray else { throw unreadable }
            let matcher = entry.matcher.map { "\"matcher\": \(quoted($0)), " } ?? ""
            text.append("{ \(matcher)\"hooks\": [{ \"type\": \"command\", \"command\": \(quoted(entry.command)), \"timeout\": \(entry.timeout) }] }",
                        to: groups, level: 3)
        }
        return text
    }

    // MARK: Files

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func quoted(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    private static let empty = Data("{}\n".utf8)

    private func isLink(_ url: URL) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil }

    /// Claude Code ignores the whole file if it has an extra comma, so then Yawn's entries don't work. They can still be removed.
    private func read(_ agent: AgentKind, allowingExtraComma: Bool = false) throws -> JSONText {
        let file = paths.settings(agent)
        // A link to a missing file, perhaps on a drive that isn't there, is not the same as no file.
        guard exists(file) || !isLink(file) else { throw HookError.unreadable(file.lastPathComponent) }
        let data = exists(file) ? try Data(contentsOf: file) : Self.empty
        guard let text = JSONText(data), allowingExtraComma || !text.hasExtraComma else { throw HookError.unreadable(file.lastPathComponent) }
        return text
    }

    /// Puts the new text in place. If another program saves the file at the same moment, that text is kept and this throws
    /// `changedMeanwhile`. There is no such guarantee for hard links, see `overwrite`.
    private func save(_ new: Data, to place: URL, replacing old: Data) throws {
        let name = place.lastPathComponent, file = place.resolvingSymlinksInPath()   // changes the file behind a link, not the link
        let changed = HookError.changedMeanwhile(name)
        let temporary = file.deletingLastPathComponent().appending(path: ".yawn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        removeLeftovers(in: file.deletingLastPathComponent())
        guard exists(file) else {
            try write(new, to: temporary, mode: 0o600)
            guard renamex_np(temporary.path, file.path, UInt32(RENAME_EXCL)) == 0 else { throw changed }
            return
        }
        guard FileManager.default.isWritableFile(atPath: file.path) else { throw HookError.readOnly(name) }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path), mode = attributes[.posixPermissions] as? Int
        if attributes[.referenceCount] as? Int ?? 1 > 1 { return try overwrite(file, with: new, replacing: old, or: changed) }
        try write(new, to: temporary, mode: 0o600)
        // The access list is copied first and the permissions are set last, so nobody can read the new file who couldn't read the
        // old one.
        guard copyfile(file.path, temporary.path, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0,
              chmod(temporary.path, mode_t(mode ?? 0o600)) == 0 else { throw CocoaError(.fileWriteUnknown) }
        guard try Data(contentsOf: file) == old else { throw changed }
        beforeSaving()

        // Swapping, unlike replacing, hands back what was there, even if it was saved a moment ago.
        func swap() throws -> Data {
            guard renamex_np(temporary.path, file.path, UInt32(RENAME_SWAP)) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return try Data(contentsOf: temporary)
        }
        var mine = new, theirs = try swap()
        if theirs == old { return }
        while true {   // put the other program's text back, and again if it saved once more in between
            let out = try swap()
            if out == mine { throw changed }
            (mine, theirs) = (theirs, out)
        }
    }

    /// For a file with several names (hard links), which a new file would break apart. Not all or nothing like
    /// the swap, so only used here. The old text is put back if writing fails.
    private func overwrite(_ file: URL, with new: Data, replacing old: Data, or changed: HookError) throws {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        guard try handle.readToEnd() ?? Data() == old else { throw changed }
        func put(_ data: Data) throws {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: data)
            try handle.truncate(atOffset: UInt64(data.count))
            try handle.synchronize()
        }
        do { try put(new) } catch { try? put(old); throw error }
    }

    /// A crash while saving can leave a copy of the settings, which may hold API keys.
    private func removeLeftovers(in folder: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix(".yawn-") && UUID(uuidString: String(name.dropFirst(6))) != nil {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    /// All or nothing, so a crash never leaves half a file. The text may hold API keys, so the new file is private
    /// from the start: `createFile` lets everyone read it until it's written.
    private func write(_ data: Data, to file: URL, mode: Int) throws {
        let folder = file.deletingLastPathComponent(), temporary = folder.appending(path: ".yawn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        /// Says why, as far as people can do something about it.
        func failed(_ reason: Int32) -> CocoaError {
            let code: CocoaError.Code = switch reason {
            case EACCES, EPERM: .fileWriteNoPermission
            case EROFS: .fileWriteVolumeReadOnly
            case _ where DiskIsFull.isReason(reason): .fileWriteOutOfSpace
            default: .fileWriteUnknown
            }
            return CocoaError(code, userInfo: [NSFilePathErrorKey: file.path])
        }
        let new = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard new >= 0 else { throw failed(errno) }
        do {
            let handle = FileHandle(fileDescriptor: new, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            guard fchmod(new, mode_t(mode)) == 0, rename(temporary.path, file.path) == 0 else { throw failed(errno) }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }
}
