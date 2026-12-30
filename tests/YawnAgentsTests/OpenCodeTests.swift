import Foundation
import JavaScriptCore
import Testing
import YawnCore
@testable import YawnAgents

// OpenCode itself was never there for these. Its events are made up, in the shape that its guide and its public source give them.

private struct Box {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)")
    var home: URL { root.appending(path: ".config/opencode") }
    var plugins: URL { home.appending(path: "plugins") }
    var paths: AgentPaths {
        AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "it's \"Yawn\""), newer: [.opencode: home])
    }
    var hooks: HookInstaller {
        var hooks = HookInstaller(paths: paths, program: program) { _ in throw HookError.agentMissing(.codex) }
        hooks.claudeCode = { AgentVersion(3, 0, 0) }
        return hooks
    }
    var agent: OpenCode { hooks.opencode! }
    let program: URL

    init(program: URL? = nil, opened: Bool = true, plugins hasPlugins: Bool = false) throws {
        self.program = program ?? root.appending(path: "YawnHook")
        try FileManager.default.createDirectory(at: hasPlugins ? root.appending(path: ".config/opencode/plugins") : opened ? root.appending(path: ".config/opencode") : root,
                                                withIntermediateDirectories: true)
        if program == nil { try Data("program".utf8).write(to: self.program) }
    }
    /// Turned on, with the real YawnHook and an app that is there.
    static func connected() throws -> Box {
        let box = try Box(program: HookTests.hook)
        try box.agent.turnOn()
        try Data(box.program.path.utf8).write(to: box.paths.app)
        return box
    }
    func text(_ file: URL? = nil) throws -> String { try String(contentsOf: file ?? agent.file, encoding: .utf8) }
    func has(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    func everything() throws -> [String: Data?] {
        Dictionary(uniqueKeysWithValues: try FileManager.default.subpathsOfDirectory(atPath: root.path).map { ($0, FileManager.default.contents(atPath: "\(root.path)/\($0)")) })
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct OpenCodeFileTests {
    /// Somebody else's settings and plugins are none of its business.
    @Test(arguments: [false, true]) func addsOneFileAndTakesOutExactlyThat(hasPlugins: Bool) throws {
        let box = try Box(plugins: hasPlugins); defer { box.remove() }
        try Data("{ \"model\": \"a\", // mine\n \"plugins\": [\"-*\"] }".utf8).write(to: box.home.appending(path: "opencode.jsonc"))
        if hasPlugins { try Data("export default {}".utf8).write(to: box.plugins.appending(path: "mine.ts")) }
        let before = try box.everything()
        #expect(!box.agent.isOn)
        try box.agent.turnOn()
        #expect(box.agent.isOn && box.agent.isFound && box.hooks.status(of: .opencode) == .installed)
        let on = try box.everything()
        #expect(Set(on.keys).subtracting(before.keys).filter { $0.hasPrefix(".config") } == Set([".config/opencode/plugins/yawn.js"] + (hasPlugins ? [] : [".config/opencode/plugins"])))
        #expect(before.allSatisfy { on[$0] == $1 })
        try box.agent.turnOn(); box.hooks.refresh()
        #expect(try box.everything().filter { $0.key.hasPrefix(".config") } == on.filter { $0.key.hasPrefix(".config") }, "once is enough")
        try box.agent.turnOff()
        #expect(try box.everything().filter { !["it's \"Yawn\"", "it's \"Yawn\"/bin"].contains($0.key) } == before)
        try box.agent.turnOff()
    }

    /// Yawn's Settings has no switch for one agent, so the file says what works: `whatTheUserDeletedStaysAway`.
    @Test func saysHowToGetRidOfIt() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        #expect(try box.text().contains("\n// To remove it, delete this file.\n") && !box.text().contains("Settings"))
    }

    @Test func leavesAFolderThatIsInUseByNow() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        try Data("1".utf8).write(to: box.plugins.appending(path: "mine.ts"))
        try box.agent.turnOff()
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.plugins.path) == ["mine.ts"])
    }

    @Test(arguments: ["", "export default { id: \"yawn\" }"]) func neverTouchesAFileThatIsNotItsOwn(text: String) throws {
        let box = try Box(plugins: true); defer { box.remove() }
        try Data(text.utf8).write(to: box.agent.file)
        let before = try box.everything()
        #expect(throws: HookError.unreadable("yawn.js")) { try box.agent.turnOn() }
        #expect(!box.agent.isOn)
        box.hooks.refresh()
        try box.agent.turnOff()      // removing Yawn, although nobody ever turned it on
        #expect(try box.everything() == before)
        #expect(HookError.unreadable("yawn.js").errorDescription == "Yawn couldn't read a file that OpenCode uses (yawn.js), so nothing was changed. Fix that file, then try again.")
    }

    @Test func oneThatSomebodyChangedIsTheirs() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        let changed = try box.text() + "// mine"
        try Data(changed.utf8).write(to: box.agent.file)
        #expect(!box.agent.isOn)
        #expect(throws: HookError.unreadable("yawn.js")) { try box.agent.turnOn() }
        box.hooks.refresh()
        try box.agent.turnOff()
        #expect(try box.text() == changed)
    }

    /// A newer Yawn knows the file of the one before.
    @Test func anUpdateBringsTheNewOne() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        let new = try box.text(), old = new.replacing("5000", with: "4000")
        var note = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.record)) as! [String: Any]
        note["plugin"] = old
        try JSONSerialization.data(withJSONObject: note).write(to: box.agent.record)
        try Data(old.utf8).write(to: box.agent.file)
        #expect(box.agent.isOn)
        box.hooks.refresh()
        #expect(try box.text() == new && box.agent.isOn)
        try box.agent.turnOff()
        #expect(!box.has(box.plugins), "it still knows who made the folder")
    }

    /// Deleted by hand. The next start must not bring it back.
    @Test func whatTheUserDeletedStaysAway() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        try FileManager.default.removeItem(at: box.agent.file)
        box.hooks.refresh()
        #expect(!box.agent.isOn && !box.has(box.agent.file))
        try box.agent.turnOff()
        #expect(!box.has(box.agent.record) && !box.has(box.paths.hook))
    }

    @Test func aFolderItMayNotChangeAndALinkToNowhere() throws {
        let box = try Box(plugins: true), files = FileManager.default; defer { box.remove() }
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: box.plugins.path)
        #expect(throws: HookError.notAllowed(box.plugins.path)) { try box.agent.turnOn() }
        #expect(!box.has(box.agent.record) && !box.has(box.paths.hook) && !box.has(box.agent.file))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: box.plugins.path)
        try files.createSymbolicLink(at: box.agent.file, withDestinationURL: box.root.appending(path: "gone.js"))
        #expect(throws: HookError.unreadable("yawn.js")) { try box.agent.turnOn() }
        #expect(!box.has(box.root.appending(path: "gone.js")) && !box.has(box.agent.record))
    }

    /// Someone may set up Yawn before the first start. Nobody else may read the folder, because the agent keeps its sign-in there.
    @Test(arguments: [false, true]) func itWasNeverOpened(isUsedLater: Bool) throws {
        let box = try Box(opened: false), files = FileManager.default; defer { box.remove() }
        #expect(box.hooks.status(of: .opencode) == .agentMissing)
        try box.agent.turnOn()
        #expect(box.agent.isOn && box.hooks.status(of: .opencode) == .installed)
        #expect(try files.attributesOfItem(atPath: box.home.path)[.posixPermissions] as? Int == 0o700)
        try box.agent.turnOn(); box.hooks.refresh()        // it still knows who made the folder
        let own = box.home.appending(path: "settings.json")
        if isUsedLater { try Data("mine".utf8).write(to: own) }
        try box.agent.turnOff()
        #expect(box.has(box.home) == isUsedLater && box.has(own) == isUsedLater && !box.has(box.agent.file))
    }

    @Test func aFailureLeavesNoFolder() throws {
        let box = try Box(opened: false); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.agent.record, withIntermediateDirectories: true)       // so its note can't be written
        #expect(throws: (any Error).self) { try box.agent.turnOn() }
        #expect(!box.has(box.home))
    }

    /// All agents run the same program.
    @Test func turningOneOffLeavesTheOthers() throws {
        let box = try Box(); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.paths.claude, withIntermediateDirectories: true)
        try box.hooks.install(for: .claude)
        let claude = try Data(contentsOf: box.paths.settings(.claude))
        try box.agent.turnOn()
        #expect(try Data(contentsOf: box.paths.settings(.claude)) == claude)
        try box.agent.turnOff()
        #expect(box.hooks.status(of: .claude) == .installed && box.has(box.paths.hook))
        try box.agent.turnOn()
        try box.hooks.uninstall(for: .claude)
        #expect(box.agent.isOn && box.has(box.paths.hook))
        try box.agent.turnOff()
        #expect(!box.has(box.paths.hook))
    }

    /// Whoever doesn't have it gets not one byte more, whatever Yawn does for the others.
    @Test func nothingHappensWithoutIt() throws {
        func filesOf(_ opencode: Bool) throws -> [String: String] {
            let box = try Box(opened: false); defer { box.remove() }
            try FileManager.default.createDirectory(at: box.paths.claude, withIntermediateDirectories: true)
            var hooks = box.hooks
            if !opencode { hooks = HookInstaller(paths: AgentPaths(claude: box.paths.claude, codex: box.paths.codex, yawn: box.paths.yawn), program: box.program) { _ in } }
            hooks.claudeCode = { AgentVersion(3, 0, 0) }
            try hooks.install(for: .claude)
            hooks.refresh()
            // Yawn's own note has no fixed order.
            return try box.everything().filter { !$0.key.hasSuffix("hooks-claude.json") }
                .mapValues { String(decoding: ($0 ?? nil) ?? Data(), as: UTF8.self).replacing(box.root.path, with: "") }
        }
        let with = try filesOf(true)
        #expect(with.keys.contains("claude/settings.json") && !with.keys.contains { $0.contains("opencode") })
        #expect(try filesOf(false) == with)
        #expect(AgentKind.main == [.claude, .codex], "setup and the pop-ups only know these")
    }

    @Test func isOnlyFoundWhereItIs() throws {
        let box = try Box(); defer { box.remove() }
        let app = box.root.appending(path: "Applications/OpenCode.app")
        func finder(_ id: String? = nil) -> AgentFinder { AgentFinder(home: box.root, root: box.root, path: "", apps: { $0 == id ? [app] : [] }) }
        #expect(!finder().hasOpenCode, "its folder may be left over")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        #expect(finder("ai.opencode.desktop").hasOpenCode && !finder("com.google.chrome").hasOpenCode)
        for place in [".opencode/bin", "opt/homebrew/bin"] {
            let command = box.root.appending(path: "\(place)/opencode")
            try FileManager.default.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
            #expect(FileManager.default.createFile(atPath: command.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
            #expect(finder().hasOpenCode && finder().installed().isEmpty)
            try FileManager.default.removeItem(at: command)
        }
        #expect(!finder().hasOpenCode)
    }

    @Test func followsAMovedFolderForSettings() {
        #expect(AgentPaths.standard(environment: ["XDG_CONFIG_HOME": "/other"]).newer[.opencode]?.path == "/other/opencode")
        #expect(AgentPaths.standard(environment: [:]).newer[.opencode]?.path == FileManager.default.homeDirectoryForCurrentUser.path + "/.config/opencode")
    }
}

/// Runs the plugin as OpenCode does, with a clock and a YawnHook that the test moves.
private final class Pretend {
    let js = JSContext()!
    private var number = 0
    private let plugin: String

    init(_ plugin: String) {
        self.plugin = plugin
        js.evaluateScript("""
        var now = 1e12, said = [], calls = [], open = [], timers = [], there = true, breaks = "", streams = [], copies = [], errors = []
        Date.now = () => now
        function setTimeout(work, wait) { timers.push({ work, at: now + wait }); return { unref() {} } }
        function pass(ms) { now += ms; const due = timers.filter((one) => one.at <= now); timers = timers.filter((one) => one.at > now); due.forEach((one) => one.work()) }
        class AbortController { constructor() { this.signal = { aborted: false } } abort() { this.signal.aborted = true } }
        function spawn(...call) {
          if (breaks === "throws") throw new Error("no more programs")
          const on = {}; calls.push(call)
          const run = { on(name, work) { on[name] = work }, unref() {}, stdin: { on() {}, end(text) { said.push(text) } } }
          open.push(() => { if (breaks === "missing") on.error(new Error("ENOENT")); on.close(0) })
          return run
        }
        function close() { open.splice(0).forEach((one) => one()) }
        const existsSync = () => there
        function subscribe({ types, signal }) {
          const waiting = [], wake = []
          streams.push({ types, signal, push(event) { wake.length ? wake.shift()({ value: event, done: false }) : waiting.push(event) } })
          return { [Symbol.asyncIterator]: () => ({ next: () => waiting.length ? Promise.resolve({ value: waiting.shift(), done: false }) : new Promise((go) => wake.push(go)) }) }
        }
        """)
        load()
    }

    /// One copy more, as for each folder and after a change.
    func load(two: Bool = true) {
        let lines = plugin.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("import ") }
        js.evaluateScript("(() => {" + lines.joined(separator: "\n").replacing("export default", with: "copies[copies.length] =") + "})()")
        js.evaluateScript(two ? "var stop = copies.at(-1).setup({ event: { subscribe } })" : "var old; copies.at(-1).server({}).then((hooks) => { old = hooks })")
        #expect(js.exception == nil, "\(js.exception?.toString() ?? "")")
    }
    /// To every copy, as version 2 does.
    func send(_ type: String, _ data: String = "{}", id: String? = nil) {
        number += 1
        js.evaluateScript("streams.filter((one) => !one.signal.aborted && one.types.includes('\(type)')).forEach((one) => one.push({ id: '\(id ?? "evt_\(number)")', type: '\(type)', data: \(data) }))")
        #expect(js.exception == nil)
    }
    func old(_ type: String, _ properties: String) {
        number += 1
        js.evaluateScript("old.event({ event: { id: 'evt_\(number)', type: '\(type)', properties: \(properties) } })")
        #expect(js.exception == nil)
    }
    func pass(_ seconds: Double) { js.evaluateScript("pass(\(seconds * 1000))") }
    /// What it said since the last time. YawnHook is done after each.
    var said: [String] {
        var all: [String] = []
        while let next = js.evaluateScript("said.splice(0)").toArray() as? [String], !next.isEmpty { all += next; js.evaluateScript("close()") }
        return all
    }
    var state: String { said.last ?? "nothing" }
}
private func works(_ commands: Int...) -> String { #"{"event":"Works","commands":[\#(commands.map(String.init).joined(separator: ","))]}"# }
private func waits(_ commands: Int...) -> String { #"{"event":"Waits","commands":[\#(commands.map(String.init).joined(separator: ","))]}"# }

@Suite struct OpenCodePluginTests {
    private func start() -> Pretend { Pretend(OpenCode.plugin(at: URL(filePath: "/a/yawn.js"), hook: URL(filePath: "/b/it's \"it\""), events: URL(filePath: "/c d"))) }
    private func chat(_ id: String, _ more: String = "") -> String { "{ sessionID: '\(id)', \(more) }" }

    @Test(arguments: ["succeeded", "failed", "interrupted"]) func aTurn(ends: String) {
        let pretend = start()
        pretend.send("session.created", chat("a", "title: 'SECRET', location: { directory: '/SECRET' }"))
        #expect(pretend.said == [], "nothing has happened yet")
        pretend.send("session.execution.started", chat("a"))
        for step in ["step.started", "step.ended", "tool.called", "tool.success", "tool.failed"] { pretend.send("session.\(step)", chat("a", "input: { command: 'SECRET' }")) }
        #expect(pretend.said == [works()])
        pretend.send("session.execution.\(ends)", chat("a", "error: { message: 'SECRET' }, reason: 'user'"))
        #expect(pretend.said == [waits()])
        #expect(pretend.js.evaluateScript("JSON.stringify(calls[0])").toString() == #"["/b/it's \"it\"",["opencode","/c d"],{"stdio":["pipe","ignore","ignore"]}]"#)
        pretend.send("session.execution.started", chat("a"))
        #expect(pretend.said == [works()])
    }

    /// Yawn hears from it as long as something goes on, but not more often than each minute.
    @Test func saysNowAndThenThatItGoesOn() {
        let pretend = start()
        pretend.send("session.execution.started", chat("a"))
        #expect(pretend.said.count == 1)
        var count = 0
        for _ in 0..<600 { pretend.pass(1); pretend.send("session.tool.called", chat("a")); count += pretend.said.count }
        #expect((9...10).contains(count))
        pretend.pass(3600)
        #expect(pretend.said == [], "nothing without an event")
    }

    @Test(arguments: [("permission.asked", "id: 'x', sessionID: 'a'", "permission.replied", "requestID: 'x', sessionID: 'a', reply: 'once'"),
                      ("form.created", "form: { id: 'x', sessionID: 'a' }", "form.replied", "id: 'x', sessionID: 'a', answer: {}"),
                      ("form.created", "form: { id: 'x', sessionID: 'a' }", "form.cancelled", "id: 'x', sessionID: 'a'")])
    func waitsForAnAnswer(asks: String, what: String, answers: String, how: String) {
        let pretend = start()
        pretend.send("session.execution.started", chat("a"))
        pretend.send(asks, "{ \(what) }")
        #expect(pretend.state == waits())
        pretend.send("session.tool.success", chat("a"))
        #expect(pretend.said == [], "another tool was done, but the question is still there")
        pretend.send(answers, "{ \(how) }")
        #expect(pretend.state == works())
        // The answer comes the next morning, and the command that was asked for takes long.
        pretend.send(asks, "{ \(what) }"); pretend.pass(8 * 3600); pretend.send("session.created", chat("b"))
        #expect(pretend.state == waits())
        pretend.send(answers, "{ \(how) }")
        #expect(pretend.state == works())
        // Stopped at the question, and nobody ever answers that one.
        pretend.send(asks, "{ \(what) }"); pretend.send("session.execution.interrupted", chat("a"))
        pretend.send("session.execution.started", chat("a"))
        #expect(pretend.state == works())
    }

    @Test func severalChatsAtOnce() {
        let pretend = start()
        for one in ["a", "b"] { pretend.send("session.execution.started", chat(one)) }
        #expect(pretend.said == [works()])
        pretend.send("session.execution.succeeded", chat("a"))
        pretend.send("permission.asked", "{ id: 'x', sessionID: 'c' }")
        #expect(pretend.said == [], "b still works")
        pretend.send("session.deleted", chat("b"))
        #expect(pretend.said == [waits()])
    }

    /// The chat above waits for it. If that one goes on by itself, it works after all.
    @Test func aSubagentThatAsks() {
        let pretend = start()
        pretend.send("session.created", chat("sub", "parentID: 'a'"))
        pretend.send("session.created", chat("below", "parentID: 'sub'"))
        for one in ["a", "sub", "below"] { pretend.send("session.execution.started", chat(one)) }
        pretend.send("permission.asked", "{ id: 'x', sessionID: 'below' }")
        #expect(pretend.said == [works(), waits()])
        pretend.send("session.tool.called", chat("a"))
        #expect(pretend.said == [works()])
        pretend.send("permission.replied", "{ requestID: 'x', sessionID: 'below' }")
        for one in ["below", "sub"] { pretend.send("session.execution.succeeded", chat(one)) }
        #expect(pretend.said == [])
        pretend.send("session.execution.succeeded", chat("a"))
        #expect(pretend.said == [waits()])
        // In a circle, which can't be.
        pretend.send("session.created", chat("a", "parentID: 'below'"))
        pretend.send("permission.asked", "{ id: 'y', sessionID: 'a' }")
    }

    /// The turn ends while it runs, and its end begins a new one.
    @Test func aCommandInTheBackground() {
        let pretend = start()
        func shell(_ id: String, _ pid: String, _ more: String = "") { pretend.send("shell.created", "{ info: { id: '\(id)', pid: \(pid), command: 'SECRET', metadata: { \(more) } } }") }
        pretend.send("session.execution.started", chat("a"))
        shell("sh_1", "4711"); shell("sh_2", "4712", "persistent: true"); shell("sh_3", "undefined"); shell("sh_4", "'rm'")
        #expect(pretend.said == [works()])
        pretend.send("session.execution.succeeded", chat("a"))
        #expect(pretend.said == [waits(4711)], "a server that is meant to stay is no work")
        pretend.send("shell.exited", "{ id: 'sh_1', status: 'exited' }"); pretend.send("shell.deleted", "{ id: 'sh_1' }")
        pretend.pass(4)
        #expect(pretend.said == [], "or a closed Mac would sleep just before it goes on")
        pretend.send("session.execution.started", chat("a"))
        pretend.pass(2)
        #expect(pretend.said == [works()])
        // It holds up the turn, and OpenCode says nothing until it's done.
        shell("sh_6", "4714"); pretend.pass(50)
        #expect(pretend.said == [])
        pretend.pass(11)
        #expect(pretend.said == [works(4714)], "Yawn has to know what to look at")
        pretend.send("shell.exited", "{ id: 'sh_6' }"); pretend.pass(6)
        #expect(pretend.said == [works()])
        shell("sh_5", "4713"); pretend.send("session.execution.succeeded", chat("a")); pretend.send("shell.exited", "{ id: 'sh_5' }"); pretend.pass(6)
        #expect(pretend.said == [waits(4713), waits()], "nothing began")
    }

    /// One runs for each folder. Each hears everything, and not at the same moment. Old ones may stay after a change.
    @Test func manyCopiesAreLikeOne() {
        let pretend = start()
        pretend.load(); pretend.load()
        for round in 0..<3 {
            pretend.send("session.execution.started", chat("a"), id: "start\(round)")
            pretend.send("session.execution.succeeded", chat("a"), id: "end\(round)")
            #expect(pretend.said.last == waits() && pretend.js.evaluateScript("calls.splice(0).length").toInt32() == 2)
            pretend.send("session.execution.started", chat("a"), id: "start\(round)")
            #expect(pretend.said == [])
        }
        // An old copy that nobody stopped, and one that was.
        pretend.js.evaluateScript("stop()")
        pretend.send("session.execution.started", chat("a"))
        #expect(pretend.said == [works()])
        #expect(pretend.js.evaluateScript("streams.filter((one) => one.signal.aborted).length").toInt32() == 1)
    }

    /// Changed in the middle of a turn: the copy that comes knows what the last one knew. One that knows nothing learns it.
    @Test func comesInTheMiddle() {
        let pretend = start()
        pretend.send("session.tool.success", chat("a"))
        #expect(pretend.said == [])
        pretend.send("session.step.started", chat("a"))
        #expect(pretend.said == [works()])
        pretend.js.evaluateScript("stop()"); pretend.load()
        pretend.send("session.execution.succeeded", chat("a"))
        #expect(pretend.said == [waits()])
    }

    /// A chat whose end got lost doesn't speak for the others for good.
    @Test func forgetsAChatThatSaysNothing() {
        let pretend = start()
        pretend.send("session.execution.started", chat("lost"))
        for _ in 0..<61 { pretend.pass(60); pretend.send("session.execution.started", chat("b")); pretend.send("session.execution.succeeded", chat("b")) }
        #expect(pretend.state == waits())
    }

    /// Two at the same time could finish in the wrong order.
    @Test func oneHookAtATime() {
        let pretend = start()
        pretend.send("session.execution.started", chat("a")); pretend.send("session.execution.succeeded", chat("a"))
        #expect(pretend.js.evaluateScript("calls.length").toInt32() == 1)
        #expect(pretend.said == [works(), waits()])
    }

    @Test(arguments: ["missing", "throws"]) func withoutYawnNothingHappens(breaks: String) {
        let pretend = start()
        pretend.js.evaluateScript("breaks = '\(breaks)'")
        for _ in 0..<50 { pretend.send("session.execution.started", chat("a")); _ = pretend.said; pretend.send("session.execution.succeeded", chat("a")); _ = pretend.said }
        #expect(pretend.js.evaluateScript("calls.length").toInt32() <= 100 && pretend.js.exception == nil)
        // Switched off, and OpenCode still has it.
        pretend.js.evaluateScript("breaks = ''; there = false")
        pretend.send("session.execution.started", chat("a"))
        #expect(pretend.said == [])
    }

    @Test func brokenEvents() {
        let pretend = start()
        for type in ["session.execution.started", "session.execution.succeeded", "session.created", "permission.asked", "permission.replied", "form.created", "shell.created", "shell.exited"] {
            for data in ["null", "undefined", "{}", "5", "{ sessionID: null, info: 7, form: [] }", "[]"] { pretend.send(type, data) }
        }
        pretend.js.evaluateScript("streams[0].push(null); streams[0].push({}); streams[0].push({ type: 'something.new', data: {} })")
        #expect(pretend.said == [])
        pretend.send("session.execution.started", chat("a"))
        #expect(pretend.said.allSatisfy { $0 == works() })
        pretend.send("session.execution.succeeded", chat("a"))
        #expect(pretend.state == waits())
    }

    /// The last versions before 2 give each event to a function, with other names.
    @Test func theVersionsBefore() {
        let pretend = start()
        pretend.load(two: false)
        pretend.old("session.created", "{ sessionID: 'sub', info: { id: 'sub', parentID: 'a' } }")
        pretend.old("session.status", "{ sessionID: 'a', status: { type: 'busy' } }")
        #expect(pretend.said == [works()])
        pretend.pass(61)
        pretend.old("message.part.updated", "{ sessionID: 'a', part: { text: 'SECRET' } }")
        #expect(pretend.said == [works()])
        pretend.old("session.status", "{ sessionID: 'sub', status: { type: 'busy' } }")
        pretend.old("question.asked", "{ id: 'q', sessionID: 'sub', questions: [] }")
        #expect(pretend.said == [waits()])
        pretend.old("question.rejected", "{ requestID: 'q', sessionID: 'sub' }")
        pretend.old("session.idle", "{ sessionID: 'sub' }")
        #expect(pretend.state == works())
        pretend.old("session.status", "{ sessionID: 'a', status: { type: 'idle' } }"); pretend.old("session.idle", "{ sessionID: 'a' }")
        pretend.old("message.part.updated", "{ sessionID: 'a', part: {} }")
        #expect(pretend.said == [waits()])
    }

    /// What it asks for exists in version 2. Unknown names give a warning in OpenCode's log each time.
    @Test func onlyAsksForWhatItNeeds() {
        let types = start().js.evaluateScript("streams[0].types").toArray() as? [String] ?? []
        #expect(types.count == 19 && !types.contains { $0.hasSuffix(".delta") || $0.hasPrefix("question") || ["session.idle", "session.status"].contains($0) })
    }
}

@Suite struct OpenCodeSessionTests {
    private func fire(_ box: Box, _ json: String) throws {
        let run = Process(), input = Pipe(), output = Pipe()
        run.executableURL = box.paths.hook; run.arguments = ["opencode", box.paths.events.path]
        run.standardInput = input; run.standardOutput = output; run.standardError = output
        try run.run()
        input.fileHandleForWriting.write(Data(json.utf8)); try input.fileHandleForWriting.close()
        #expect(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
        run.waitUntilExit()
        #expect(run.terminationStatus == 0)
    }
    private func event(_ name: String, commands: [pid_t]? = nil, pid: pid_t? = 7, boot: String = Clock.read().boot) -> AgentEvent {
        let now = Clock.read().now
        return AgentEvent(agent: .opencode, session: "7", event: name, time: now.time - 1, total: now.total - 1, awake: now.awake - 1, boot: boot, pid: pid,
                          started: pid.map { _ in 5 }, commands: commands)
    }
    private func after(_ minutes: Double) -> Clock {
        var clock = Clock.read()
        clock.now.awake += minutes * 60; clock.now.total += minutes * 60; clock.now.time += minutes * 60
        return clock
    }
    private func sees(_ event: AgentEvent, _ minutes: Double = 0, isRunning: Bool = true, runs: Bool = false, isWorking: Bool = false, hard: Bool = false) -> AgentSession.State? {
        OpenCode.sessions([event], after(minutes), isRunning: { _, _ in isRunning }, runsCommand: { $2 ? hard : runs }, isWorking: { $2 ? hard : isWorking }).first?.state
    }

    /// From the plugin through the real YawnHook to Yawn.
    @Test func allTheWay() throws {
        let box = try Box.connected(); defer { box.remove() }
        let pretend = Pretend(try box.text())
        func now() throws -> [AgentSession.State] {
            for text in pretend.said { try fire(box, text) }
            return OpenCode.sessions(AgentEvent.read(from: box.paths.events).map(\.event), .read()).map(\.state)
        }
        #expect(try now() == [])
        pretend.send("session.execution.started", "{ sessionID: 'ses_SECRET' }")
        #expect(try now() == [.working])
        pretend.send("permission.asked", "{ id: 'per_SECRET', sessionID: 'ses_SECRET' }")
        #expect(try now() == [.waitingForUser])
        pretend.send("permission.replied", "{ requestID: 'per_SECRET', sessionID: 'ses_SECRET' }")
        #expect(try now() == [.working])
        pretend.send("shell.created", "{ info: { id: 'sh_SECRET', pid: \(getpid()), command: 'SECRET' } }")
        pretend.send("session.execution.succeeded", "{ sessionID: 'ses_SECRET' }")
        _ = try now()
        let files = AgentEvent.read(from: box.paths.events)
        #expect(files.map(\.file.lastPathComponent) == ["opencode_\(getpid())_last.json"])
        #expect(files[0].event.pid == getpid() && files[0].event.commands == [getpid()] && files[0].event.event == "Waits")
        #expect(ProcessSnapshot.isRunning(getpid(), files[0].event.started ?? 0))
        #expect(try !box.text(files[0].file).contains("SECRET"))
        #expect(pretend.js.evaluateScript("JSON.stringify(calls[0].slice(0, 2))").toString()
                == String(decoding: try JSONSerialization.data(withJSONObject: [box.paths.hook.path, ["opencode", box.paths.events.path]], options: .withoutEscapingSlashes), as: UTF8.self))
        try box.agent.turnOff()
        #expect(!box.has(box.paths.events), "off is off at once")
    }

    @Test(arguments: ["", "not json", "[]", "{}", #"{"event":5}"#, #"{"event":"Stop"}"#, #"{"event":"//"}"#, #"{"session_id":"a","hook_event_name":"UserPromptSubmit"}"#])
    func whatItDoesNotKnowKeepsNothingAwake(json: String) throws {
        let box = try Box.connected(); defer { box.remove() }
        try fire(box, json)
        #expect(OpenCode.sessions(AgentEvent.read(from: box.paths.events).map(\.event), .read()).isEmpty)
    }

    @Test func strangeCommands() throws {
        let box = try Box.connected(); defer { box.remove() }
        for (json, commands) in [(#"{"event":"Waits","commands":[-5,0,1,99999999999,42]}"#, [42]), (#"{"event":"Waits","commands":["42"]}"#, nil),
                                 (#"{"event":"Waits","commands":7}"#, nil), (#"{"event":"Waits"}"#, nil)] as [(String, [pid_t]?)] {
            try fire(box, json)
            #expect(AgentEvent.read(from: box.paths.events).map(\.event.commands) == [commands])
        }
    }

    @Test func limits() {
        #expect(sees(event("Works")) == .working && sees(event("Works"), 14) == .working && sees(event("Works"), 16) == .waitingForUser)
        #expect(sees(event("Works"), 59, runs: true) == .working && sees(event("Works"), 61, runs: true) == .waitingForUser)
        #expect(sees(event("Waits")) == .waitingForUser && sees(event("Waits"), runs: true, isWorking: true) == .waitingForUser)
        #expect(sees(event("Waits", commands: [9]), 59, isWorking: true) == .working && sees(event("Waits", commands: [9]), 61, isWorking: true) == .waitingForUser)
        #expect(sees(event("Waits", commands: [9])) == .waitingForUser)
        #expect(sees(event("Works", commands: [9]), 59, isWorking: true) == .working && sees(event("Works", commands: [9]), 61, isWorking: true) == .waitingForUser, "a command holds up the turn")
        for minutes in [61.0, 300] {
            #expect(sees(event("Works", commands: [9]), minutes, hard: true) == .working && sees(event("Waits", commands: [9]), minutes, hard: true) == .working, "a long build")
        }
        #expect(sees(event("Works"), 121) == nil && sees(event("Waits"), 121) == nil)
        #expect(sees(event("Works", boot: "before the restart")) == nil)
    }

    @Test func aProgramThatIsGone() {
        #expect(sees(event("Works"), isRunning: false) == nil, "crashed")
        #expect(sees(event("Works", pid: nil), isRunning: false) == .working, "nobody knows, so only the time counts")
        for commands in [nil, [9]] as [[pid_t]?] {
            let left = OpenCode.sessions([event("Waits", commands: commands)], .read(), isRunning: { _, _ in false }, isWorking: { _, _, _ in true })
            #expect(left.map(\.hasEnded) == [true] && left.map(\.state) == [.waitingForUser], "closed after the reply, and its commands with it")
        }
    }

    /// In a bag for a night, after the worst that can happen: nothing ever says that the work is over, and the program stays open.
    @Test(arguments: [0.0, 5, 30], [("Works", false, 15.0), ("Works", true, 60), ("Waits", true, 60), ("Waits", false, 0)])
    func aNightInABag(grace: Double, last: (event: String, isBusy: Bool, minutes: Double)) {
        var settings = YawnSettings(); settings.graceMinutes = grace
        var held = 0.0
        for passed in stride(from: 0.0, through: 10 * 60, by: 0.5) {
            let clock = after(passed)
            let sessions = OpenCode.sessions([event(last.event, commands: [9])], clock, isRunning: { _, _ in true }, runsCommand: { last.isBusy && !$2 }, isWorking: { last.isBusy && !$2 })
            let mac = MacState(lidClosedSince: .distantPast, lidIsOpen: false, onBattery: true)
            if case .hold = decide(sessions: sessions, phoneSeen: nil, mac: mac, settings: settings, now: Date(timeIntervalSince1970: clock.now.time)) { held = passed }
        }
        #expect(abs(held - max(last.minutes, grace)) <= 1)
    }

    /// A command is known by its number, and that one is given out again.
    @Test func seesWhetherACommandWorks() async throws {
        let now = Clock.read().now.awake
        #expect(ProcessSnapshot.isWorking(pid_t.max, toldAt: now), "over, and OpenCode says so in a moment")
        let run = Process()
        run.executableURL = URL(filePath: "/bin/sleep"); run.arguments = ["900"]       // longer than a slow Mac needs for this
        try run.run()
        defer { run.terminate() }
        #expect(ProcessSnapshot.isWorking(run.processIdentifier, toldAt: Clock.read().now.awake), "too new to tell")
        try await Task.sleep(for: .seconds(4))
        #expect(ProcessSnapshot.isWorking(run.processIdentifier, toldAt: Clock.read().now.awake, isNew: 1), "it may wait for something, and OpenCode waits for it")
        #expect(!ProcessSnapshot.isWorking(run.processIdentifier, toldAt: Clock.read().now.awake, hard: true, isNew: 1), "not for good")
        let server = Process()      // as `npm run dev` stays there after a turn
        server.executableURL = URL(filePath: "/usr/bin/nc"); server.arguments = ["-l", "127.0.0.1", "0"]
        try server.run()
        defer { server.terminate() }
        try await Task.sleep(for: .seconds(2))
        #expect(!ProcessSnapshot.isWorking(server.processIdentifier, toldAt: Clock.read().now.awake, isNew: 1), "a server that nobody asks")
        #expect(ProcessSnapshot.isWorking(run.processIdentifier, toldAt: now - 100, isNew: 1), "a later one, so the command itself is over")
    }

    /// The other agents don't notice it, and it leaves nothing but its event.
    @Test func reportsItBesideTheOthers() async throws {
        let box = try Box.connected(); defer { box.remove() }
        for folder in [box.paths.events, box.paths.claude] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try box.hooks.install(for: .claude)
        var claude = event("UserPromptSubmit"); claude.agent = .claude; claude.session = "a"
        for (one, name) in [(event("Works", pid: nil), "opencode_7_last.json"), (claude, "claude_a_UserPromptSubmit.json")] {
            try JSONEncoder().encode(one).write(to: box.paths.events.appending(path: name))
        }
        var monitor = AgentMonitor(paths: box.paths, pace: .init(report: 9999), hooksWork: { _ in true }, processes: { [AgentProcess(agent: .claude, pid: 7, started: 5)] })
        monitor.note = box.hooks.note
        var updates = monitor.sessions().makeAsyncIterator()
        #expect(await updates.next()?.map(\.id) == ["claude-a", "opencode-7"])
        #expect(!box.has(box.paths.heard(.opencode)))
        try box.agent.turnOff()
        #expect(await updates.next()?.map(\.id) == ["claude-a"])
    }
}
