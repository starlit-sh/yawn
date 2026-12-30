import Foundation
import Testing
import YawnCore
@testable import YawnAgents

// Neither form of Grok Build was ever there for these. The app's events have the fields that its guide gives them
// (docs.grok.com/build/agents-window/hooks), with something private in every field that could hold it.

private struct Box {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)")
    var paths: AgentPaths {
        AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "it's \"Yawn\""),
                   newer: [.grok: root.appending(path: ".grok")], grokApp: root.appending(path: ".cursor"))
    }
    var hooks: HookInstaller {
        var hooks = HookInstaller(paths: paths, program: program) { _ in throw HookError.agentMissing(.codex) }
        hooks.claudeCode = { AgentVersion(3, 0, 0) }
        hooks.finder = AgentFinder(home: root, root: root, path: "", apps: { _ in [] })
        return hooks
    }
    var app: GrokApp { hooks.grokApp! }
    var both: GrokBoth { hooks.grok! }
    let program: URL

    /// `opened` are the folders of those that were opened before.
    init(_ text: String? = nil, program: URL? = nil, opened: [String] = [".cursor"]) throws {
        self.program = program ?? root.appending(path: "YawnHook")
        for folder in opened + [""] { try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true) }
        if program == nil { try Data("program".utf8).write(to: self.program) }
        if let text { try write(text) }
    }
    /// Turned on, with the real YawnHook and an app that is there.
    static func connected(_ opened: [String] = [".cursor"]) throws -> Box {
        let box = try Box(program: HookTests.hook, opened: opened)
        try box.both.turnOn()
        try Data(box.program.path.utf8).write(to: box.paths.app)
        return box
    }
    func write(_ text: String) throws { try Data(text.utf8).write(to: app.file) }
    func install(_ commands: [String]) throws {
        let folder = root.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for command in commands { #expect(FileManager.default.createFile(atPath: folder.appending(path: command).path, contents: nil, attributes: [.posixPermissions: 0o755])) }
    }
    func text() throws -> String { try String(contentsOf: app.file, encoding: .utf8) }
    func has(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    func everything() throws -> [String: Data?] {
        Dictionary(uniqueKeysWithValues: try FileManager.default.subpathsOfDirectory(atPath: root.path).map { ($0, FileManager.default.contents(atPath: "\(root.path)/\($0)")) })
    }
    func remove() { try? FileManager.default.removeItem(at: root) }

    /// One event as the app sends it, to Yawn's command in the app's file.
    func fire(_ event: String, _ more: String = "", chat: String? = "c", turn: String = "1") throws {
        try send(#"{ \#(more.isEmpty ? "" : more + ",") \#(chat.map { "\"conversation_id\": \"\($0)\"," } ?? "") "generation_id": "\#(turn)", "hook_event_name": "\#(event)", "#
            + #""cursor_version": "3.9.8", "model": "SECRET", "workspace_roots": ["/SECRET"], "user_email": "SECRET", "transcript_path": "/SECRET" }"#, as: event)
    }
    func send(_ json: String, as event: String, _ shell: String = "/bin/sh") throws {
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: app.file)) as! [String: Any]
        try run((all["hooks"] as! [String: [[String: Any]]])[event]!.last!["command"] as! String, json, shell)
    }
    /// For a tool, the app takes output for a decision. The guide's hook that only takes notes prints nothing and ends with 0.
    func run(_ command: String, _ json: String, _ shell: String = "/bin/sh") throws {
        let run = Process(), input = Pipe(), output = Pipe()
        run.executableURL = URL(filePath: shell); run.arguments = ["-c", command + "; exit $?"]       // so the shell stays there as the parent
        run.standardInput = input; run.standardOutput = output; run.standardError = output
        try run.run()
        input.fileHandleForWriting.write(Data(json.utf8)); try input.fileHandleForWriting.close()
        #expect(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
        run.waitUntilExit()
        #expect(run.terminationStatus == 0)
    }
    var events: [AgentEvent] { AgentEvent.read(from: paths.events).map(\.event) }
    func pass(_ minutes: Double) throws {
        for (file, _) in AgentEvent.read(from: paths.events) {
            var all = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            for key in ["time", "total", "awake", "began"] { all[key] = (all[key] as? Double).map { $0 - minutes * 60 } }
            try JSONSerialization.data(withJSONObject: all).write(to: file)
        }
    }
    /// The chats that are at work.
    func working(runs: Bool = false) -> [String] {
        let sessions = GrokBuild.sessions(events.map { var event = $0; event.pid = 7; event.started = 5; return event }, .read(), isRunning: { _, _ in true }, runsCommand: { _, _, hard in runs && !hard })
        return sessions.filter { $0.state == .working }.map { String($0.id.dropFirst(5)) }
    }
}

@Suite struct GrokAppFileTests {
    static let files = [
        "{\n  \"version\": 1,\n  \"hooks\": {\n    \"stop\": [\n      { \"command\": \"./mine.sh\", \"loop_limit\": 3 }\n    ],\n    \"afterFileEdit\": [{ \"command\": \"./format.sh\" }]\n  }\n}\n",
        "{\"version\":1,\"hooks\":{\"preToolUse\":[{\"command\":\"./a.sh\",\"matcher\":\"Shell\"}]}}",
        "{\n  \"version\": 1\n}\n",
    ]

    @Test(arguments: files) func takesOutExactlyWhatItPutIn(before: String) throws {
        let box = try Box(before); defer { box.remove() }
        #expect(!box.app.isOn && !box.app.isThere)
        try box.app.turnOn()
        #expect(box.app.isOn && box.app.isThere)
        let on = try box.text()
        try box.app.turnOn(); box.hooks.refresh()
        #expect(try box.text() == on, "once is enough")
        try box.app.turnOff()
        #expect(try box.text() == before)
        #expect(!box.has(box.paths.hook) && !box.has(box.paths.events) && !box.has(box.app.record))
    }

    @Test func looksLikeInTheGuide() throws {
        let box = try Box(); defer { box.remove() }
        try box.app.turnOn()
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: box.app.file)) as? [String: Any], hooks = all?["hooks"] as? [String: [[String: Any]]]
        #expect(all?.keys.sorted() == ["hooks", "version"] && all?["version"] as? Int == 1 && hooks?.keys.sorted() == GrokApp.events.sorted())
        for handlers in (hooks ?? [:]).values { #expect(handlers.count == 1 && handlers[0].keys.sorted() == ["command", "timeout"]) }
        try box.app.turnOff()
        #expect(!box.has(box.app.file), "Yawn made it")
    }

    @Test func leavesAFileThatIsInUseByNow() throws {
        let box = try Box(); defer { box.remove() }
        try box.app.turnOn()
        try box.write(try box.text().replacing("\"stop\": [", with: "\"stop\": [{ \"command\": \"mine\" }, "))
        #expect(box.app.isOn)
        try box.app.turnOff()
        let left = try JSONSerialization.jsonObject(with: Data(contentsOf: box.app.file)) as? NSDictionary
        #expect(left == ["version": 1, "hooks": ["stop": [["command": "mine"]]]])
    }

    /// The app may miss the list if it is gone.
    @Test func anEmptyListStays() throws {
        let box = try Box("{ \"version\": 1, \"hooks\": {} }"); defer { box.remove() }
        try box.app.turnOn(); try box.app.turnOff()
        #expect(try JSONSerialization.jsonObject(with: Data(contentsOf: box.app.file)) as? NSDictionary == ["version": 1, "hooks": [:] as NSDictionary])
    }

    @Test func aCommandSomebodyChangedIsTheirs() throws {
        let box = try Box(); defer { box.remove() }
        try box.app.turnOn()
        try box.write(try box.text().replacing("grok-app stop", with: "grok-app --mine stop"))
        #expect(!box.app.isOn && box.app.isThere)
        box.hooks.refresh()
        #expect(!box.app.isOn, "an update leaves it like that")
        try box.app.turnOff()
        #expect(try box.text().contains("--mine") && !box.text().contains("grok-app preToolUse"))
    }

    @Test(arguments: ["[]", "{", "{} // mine", "{ \"version\": 2, \"hooks\": {} }", "{ \"version\": 1, \"hooks\": [] }", "{ \"version\": 1, \"hooks\": { \"stop\": {} } }",
                      "{ \"version\": 1, \"hooks\": { \"stop\": [], \"stop\": [] } }", "{ \"version\": 1, \"hooks\": { \"stop\": [], } }"])
    func neverChangesWhatItCannotRead(text: String) throws {
        let box = try Box(text); defer { box.remove() }
        let before = try box.everything()
        #expect(throws: HookError.unreadable("grok-app")) { try box.app.turnOn() }
        #expect(!box.app.isOn)
        box.hooks.refresh()
        try box.app.turnOff()
        #expect(try box.everything() == before)
        #expect(HookError.unreadable("grok-app").errorDescription?.contains("Grok Build's settings (hooks.json)") == true)
    }

    @Test func aFileThatBrokeLaterStaysAsItIs() throws {
        let box = try Box(Self.files[0]); defer { box.remove() }
        try box.app.turnOn()
        let broken = try box.text() + "x"
        try box.write(broken)
        #expect(throws: HookError.unreadable("grok-app")) { try box.app.turnOff() }
        #expect(try box.text() == broken && box.has(box.paths.hook), "it may still run that")
    }

    @Test func readOnlyLinksAndOtherSaves() throws {
        let box = try Box(Self.files[1]), files = FileManager.default; defer { box.remove() }
        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: box.app.file.path)
        #expect(throws: HookError.readOnly("grok-app")) { try box.app.turnOn() }
        #expect(try box.text() == Self.files[1] && !box.has(box.app.record) && !box.has(box.paths.hook))
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: box.app.file.path)
        var hooks = box.hooks
        let file = box.app.file
        hooks.beforeSaving = { try? Data(Self.files[0].utf8).write(to: file) }
        #expect(throws: HookError.changedMeanwhile("grok-app")) { try hooks.grokApp!.turnOn() }
        #expect(try box.text() == Self.files[0])
        let real = box.root.appending(path: "dotfiles.json")
        try files.moveItem(at: file, to: real)
        try files.createSymbolicLink(at: file, withDestinationURL: real)
        try box.app.turnOn(); #expect(box.app.isOn)
        try box.app.turnOff()
        #expect(try files.destinationOfSymbolicLink(atPath: file.path) == real.path && String(contentsOf: real, encoding: .utf8) == Self.files[0])
        try files.removeItem(at: real)
        #expect(throws: HookError.unreadable("grok-app")) { try box.app.turnOn() }
    }

    @Test func isOnlyFoundWhereItIs() throws {
        let box = try Box(); defer { box.remove() }
        let app = box.root.appending(path: "Applications/Cursor.app")
        func finder(_ id: String? = nil) -> AgentFinder { AgentFinder(home: box.root, root: box.root, path: "", apps: { $0 == id ? [app] : [] }) }
        #expect(!finder().hasGrokApp, "its folder alone may be left from before")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        #expect(finder("com.todesktop.230313mzl4w4u92").hasGrokApp && !finder("com.microsoft.VSCode").hasGrokApp)
    }

    // MARK: One switch for both

    @Test(arguments: [[".grok"], [".cursor"], [".grok", ".cursor"]]) func connectsWhatWasOpened(opened: [String]) throws {
        let box = try Box(opened: opened); defer { box.remove() }
        let before = try box.everything()
        #expect(!box.both.isOn && !box.both.isThere)
        try box.both.turnOn()
        #expect(box.both.isOn && box.both.isFound && box.hooks.status(of: .grok) == .installed)
        #expect(box.has(box.root.appending(path: ".grok/hooks/yawn.json")) == opened.contains(".grok") && box.has(box.app.file) == opened.contains(".cursor"))
        try box.both.turnOff()
        #expect(!box.both.isOn && !box.both.isThere)
        #expect(try box.everything().filter { !["it's \"Yawn\"", "it's \"Yawn\"/bin"].contains($0.key) } == before)
    }

    /// Then it connects what is installed.
    @Test(arguments: [[], ["grok"], ["cursor-agent"], ["grok", "cursor-agent"]]) func neitherWasOpened(installed: [String]) throws {
        let box = try Box(opened: []); defer { box.remove() }
        let terminal = box.root.appending(path: ".grok"), app = box.root.appending(path: ".cursor")
        try box.install(installed)
        if installed.isEmpty { #expect(throws: HookError.agentMissing(.grok)) { try box.both.turnOn() } } else {
            try box.both.turnOn()
            #expect(box.both.isOn && box.hooks.status(of: .grok) == .installed)
        }
        #expect(box.has(terminal) == installed.contains("grok") && box.has(app) == installed.contains("cursor-agent"))
        for folder in [terminal, app] where box.has(folder) { #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700) }
        try box.both.turnOff()
        #expect(!box.has(terminal) && !box.has(app))
    }

    /// The sentence says that nothing was changed.
    @Test func allOrNothing() throws {
        let box = try Box("{", opened: [".grok", ".cursor"]); defer { box.remove() }
        let before = try box.everything()
        #expect(throws: HookError.unreadable("grok-app")) { try box.both.turnOn() }
        #expect(!box.both.isOn && !box.both.isThere)
        #expect(try box.everything().filter { !["it's \"Yawn\"", "it's \"Yawn\"/bin"].contains($0.key) } == before)
    }

    /// Yawn looks now and then, also when it is opened again. One that somebody took out stays out.
    @Test(arguments: [false, true]) func theOtherOneCameLater(whileYawnIsOpen: Bool) throws {
        let box = try Box(opened: [".grok"]); defer { box.remove() }
        func look() { if whileYawnIsOpen { box.hooks.connectNew() } else { box.hooks.refresh() } }
        try box.both.turnOn()
        try FileManager.default.createDirectory(at: box.root.appending(path: ".cursor"), withIntermediateDirectories: true)
        #expect(box.both.isOn && !box.app.isOn)
        look()
        #expect(box.both.isOn && box.app.isOn)
        try FileManager.default.removeItem(at: box.app.file)
        look()
        #expect(!box.app.isOn && !box.both.isOn && box.both.isThere, "the switch puts it back")
        try box.both.turnOn(); #expect(box.both.isOn && box.app.isOn)
        // Nobody turned it on.
        try box.both.turnOff(); look()
        #expect(!box.both.isThere)
    }
}

@Suite(.serialized) struct GrokAppEventTests {
    private static let tool = #""tool_name": "Shell", "tool_input": { "command": "SECRET" }, "tool_use_id": "t", "cwd": "/SECRET""#

    @Test(arguments: ["completed", "aborted", "error"]) func aTurn(status: String) throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("beforeSubmitPrompt", "\"prompt\": \"SECRET\", \"attachments\": []"); #expect(box.working() == ["c"])
        for event in ["preToolUse", "postToolUse", "postToolUseFailure"] { try box.fire(event, Self.tool); #expect(box.working() == ["c"], "\(event)") }
        try box.fire("stop", "\"status\": \"\(status)\", \"loop_count\": 0"); #expect(box.working() == [] && box.events.count == 1)
        let files = AgentEvent.read(from: box.paths.events)
        #expect(files.map(\.file.lastPathComponent) == ["grok_c_last.json"])
        #expect(try !String(contentsOf: files[0].file, encoding: .utf8).contains("SECRET"))
        #expect(files[0].event.app == true && files[0].event.prompted == true && files[0].event.agent == .grok)
    }

    /// The new message ends the old turn, and that may be told later.
    @Test func aLateStop() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("beforeSubmitPrompt", turn: "1"); try box.fire("beforeSubmitPrompt", turn: "2"); try box.fire("stop", "\"status\": \"aborted\"", turn: "1")
        #expect(box.working() == ["c"])
        try box.fire("stop", "\"status\": \"completed\"", turn: "2"); #expect(box.working() == [])
        try box.fire("postToolUseFailure", Self.tool + ", \"is_interrupt\": true", turn: "2"); #expect(box.working() == [])
        try box.fire("sessionEnd", "\"reason\": \"window_close\""); #expect(box.working() == [] && box.events[0].event == "Ended")
    }

    /// Nothing says that it waits for an answer, and an end may never come.
    @Test func howLongItCountsWithoutNews() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("beforeSubmitPrompt"); try box.fire("preToolUse", Self.tool)
        try box.pass(14.8); #expect(box.working() == ["c"])
        try box.pass(0.4); #expect(box.working() == [] && box.working(runs: true) == ["c"], "a command runs")
        try box.pass(45); #expect(box.working(runs: true) == [])
    }

    /// During Remote Control the chat is in the cloud. Only its commands are here, and nobody wrote a prompt on this Mac.
    @Test(arguments: ["cloud", nil]) func onlyCommandsHere(chat: String?) throws {
        let box = try Box.connected(); defer { box.remove() }
        for _ in 0..<3 {
            try box.fire("preToolUse", Self.tool, chat: chat); try box.pass(5); #expect(box.working() == [chat ?? "app"])
            try box.fire("postToolUse", Self.tool, chat: chat); try box.pass(14); #expect(box.working() == [chat ?? "app"], "it thinks in the cloud until the next one")
        }
        try box.pass(2); #expect(box.working() == [])
    }

    /// Nothing says which chat is a subagent, but it has no prompt.
    @Test func subagentsCountForTheirChat() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("beforeSubmitPrompt"); try box.pass(14); try box.fire("postToolUse", Self.tool, chat: "sub"); try box.pass(14)
        #expect(box.working() == ["c"], "never listed itself")
        try box.fire("stop", "\"status\": \"completed\""); #expect(box.working() == [], "the chat is done, and so is its subagent")
        try box.fire("postToolUse", Self.tool, chat: "sub"); #expect(box.working() == ["sub"], "it goes on after the chat")
        try box.fire("beforeSubmitPrompt", chat: "d"); #expect(box.working() == ["d"])
        try box.fire("beforeSubmitPrompt", chat: "e"); #expect(box.working() == ["d", "e"])
    }

    /// `grok` reads the app's file too, and both read Claude Code's settings.
    @Test func neverCountsTwice() throws {
        let box = try Box.connected([".grok", ".cursor"]); defer { box.remove() }
        let quote = { (url: URL) in "'" + url.path.replacing("'", with: "'\\''") + "'" }
        func claude(_ json: String) throws { try box.run("\(quote(box.paths.hook)) claude \(quote(box.paths.events))", json) }
        let grok = #"{ "hookEventName": "user_prompt_submit", "hook_event_name": "UserPromptSubmit", "sessionId": "a", "session_id": "a" }"#
        try box.send(grok, as: "beforeSubmitPrompt"); try claude(grok)
        for name in ["beforeSubmitPrompt", "UserPromptSubmit"] {
            try claude(#"{ "hook_event_name": "\#(name)", "conversation_id": "c", "session_id": "c", "cursor_version": "3.9.8" }"#)
            try claude(#"{ "hook_event_name": "\#(name)", "conversation_id": "c", "session_id": "c" }"#)
        }
        #expect(box.events.isEmpty)
        try box.fire("beforeSubmitPrompt"); #expect(box.events.map(\.agent) == [.grok])
        try claude(#"{ "hook_event_name": "UserPromptSubmit", "session_id": "real" }"#); #expect(box.events.count == 2)
    }

    /// Its Terminal program was opened for the first time after the switch was turned on. Until Yawn is opened again, only the
    /// app's file speaks for it.
    @Test func theTerminalProgramThroughTheAppsFile() throws {
        let box = try Box.connected(); defer { box.remove() }
        let fields = #"{ "hookEventName": "x", "sessionId": "t", "promptId": "1" }"#
        try box.send(fields, as: "beforeSubmitPrompt"); #expect(box.working() == ["t"] && box.events[0].app == nil)
        try box.send(fields, as: "preToolUse"); try box.send(fields, as: "stop"); #expect(box.working() == [])
    }

    /// Yawn makes a file for the Terminal program half a minute after its first start. That one doesn't know the file yet.
    @Test func theTerminalProgramKeepsCountingAfterItGotAFile() throws {
        let box = try Box.connected(); defer { box.remove() }
        let fields = #"{ "hookEventName": "x", "sessionId": "t", "promptId": "1" }"#, grok = try HookTests.program(named: "grok-macos-aarch64", in: box.root)
        try box.send(fields, as: "beforeSubmitPrompt", grok); #expect(box.working() == ["t"])
        try FileManager.default.createDirectory(at: box.root.appending(path: ".grok"), withIntermediateDirectories: true)
        box.hooks.connectNew()
        let record = box.paths.yawn.appending(path: "hooks-grok.json")
        #expect(box.has(record))
        try FileManager.default.setAttributes([.modificationDate: Date.now + 60], ofItemAtPath: record.path)       // later than its start
        try box.send(fields, as: "stop", grok); #expect(box.working() == [], "its end arrives")
        try box.send(fields, as: "beforeSubmitPrompt", grok); #expect(box.working() == ["t"], "and its next turn")
        // The next one knows the file, and would count twice.
        try box.send(fields, as: "stop", grok)
        try FileManager.default.setAttributes([.modificationDate: Date.now - 60], ofItemAtPath: record.path)
        try box.send(fields, as: "beforeSubmitPrompt", grok); #expect(box.working() == [])
    }

    @Test(arguments: ["", "not json", "[]", "{}", #"{"conversation_id":5}"#, #"{"conversation_id":"//"}"#])
    func whatItDoesNotKnowKeepsNothingAwake(json: String) throws {
        let box = try Box.connected(); defer { box.remove() }
        for event in GrokApp.events { try box.send(json, as: event) }
        #expect(box.events.isEmpty)
    }

    @Test func offIsOff() throws {
        let box = try Box.connected(); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.paths.claude, withIntermediateDirectories: true)
        try box.hooks.install(for: .claude)     // so YawnHook stays
        let command = box.app.tools.command("grok-app beforeSubmitPrompt")
        try box.both.turnOff()
        try box.run(command, #"{ "conversation_id": "a", "cursor_version": "1" }"#)
        #expect(box.events.isEmpty)
    }

    @Test func knowsItsPrograms() {
        for path in ["/Applications/Grok Build.app/Contents/MacOS/Grok Build", "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)",
                     "/Users/a/.local/share/cursor-agent/versions/1/node"] { #expect(ProcessSnapshot.isGrokApp(path), "\(path)") }
        for path in ["/bin/zsh", "/Users/a/.cursor/extensions/x/server", "/Users/a/.grok/bin/grok", ""] { #expect(!ProcessSnapshot.isGrokApp(path), "\(path)") }
    }
}
