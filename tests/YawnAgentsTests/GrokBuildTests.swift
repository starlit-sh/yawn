import Foundation
import Testing
import YawnCore
@testable import YawnAgents

// Grok Build itself was never there for these. Its events have the fields that its guide and its public source give them
// (xai-grok-hooks/src/event.rs), with something private in every field that could hold it.

private struct Box {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)")
    var home: URL { root.appending(path: ".grok") }
    var folder: URL { home.appending(path: "hooks") }
    var paths: AgentPaths {
        AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "it's \"Yawn\""), newer: [.grok: home])
    }
    var hooks: HookInstaller {
        var hooks = HookInstaller(paths: paths, program: program) { _ in throw HookError.agentMissing(.codex) }
        hooks.claudeCode = { AgentVersion(3, 0, 0) }
        return hooks
    }
    var agent: GrokBuild { hooks.grokTerminal! }
    let program: URL

    init(program: URL? = nil, opened: Bool = true, hasHooks: Bool = false) throws {
        self.program = program ?? root.appending(path: "YawnHook")
        try FileManager.default.createDirectory(at: hasHooks ? root.appending(path: ".grok/hooks") : opened ? root.appending(path: ".grok") : root, withIntermediateDirectories: true)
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

    /// One event as Grok Build sends it. `shell` runs the command.
    func fire(_ event: String, _ more: String = "", chat: String = "019a-c", turn: String? = "1", shell: String = "/bin/sh") throws {
        let snake = event.replacing(/([a-z])([A-Z])/) { "\($0.1)_\($0.2)" }.lowercased()
        try send(#"{ \#(more.isEmpty ? "" : more + ",") \#(turn.map { "\"promptId\": \"\($0)\"," } ?? "") "hookEventName": "\#(snake)", "hook_event_name": "\#(event)", "#
            + #""sessionId": "\#(chat)", "session_id": "\#(chat)", "cwd": "/SECRET", "workspaceRoot": "/SECRET", "transcriptPath": "/SECRET", "timestamp": "2026-12-29T10:00:00Z", "permissionMode": "default" }"#,
                 as: event, shell)
    }
    func send(_ json: String, as event: String, _ shell: String = "/bin/sh") throws {
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: agent.file)) as! [String: [String: [[String: [[String: Any]]]]]]
        try run(all["hooks"]![event]![0]["hooks"]![0]["command"] as! String, json, shell)
    }
    /// Must print nothing and end with 0, because Grok Build could take anything else for a decision.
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
    /// As if everything had come that many seconds earlier.
    func pass(_ seconds: Double) throws {
        for (file, _) in AgentEvent.read(from: paths.events) {
            var all = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            for key in ["time", "total", "awake", "began", "goesOnSince"] { all[key] = (all[key] as? Double).map { $0 - seconds } }
            try JSONSerialization.data(withJSONObject: all).write(to: file)
        }
    }
    func look(runs: Bool = false) -> [AgentSession] {
        // YawnHook finds no Grok Build above a test.
        GrokBuild.sessions(AgentEvent.read(from: paths.events).map { var event = $0.event; event.pid = 7; event.started = 5; return event }, .read(), isRunning: { _, _ in true }, runsCommand: { _, _, hard in runs && !hard })
    }
    var states: [AgentSession.State] { look().map(\.state) }
    /// How long ago the wait began.
    var waited: Double { look().first.map { Date.now.timeIntervalSince($0.since) } ?? -1 }
}

@Suite struct GrokBuildFileTests {
    /// Somebody's own hooks and settings are none of its business.
    @Test(arguments: [false, true]) func addsOneFileAndTakesOutExactlyThat(hasHooks: Bool) throws {
        let box = try Box(hasHooks: hasHooks); defer { box.remove() }
        try Data("[ui]\n# mine\n".utf8).write(to: box.home.appending(path: "config.toml"))
        if hasHooks { try Data("{ \"hooks\": {} }".utf8).write(to: box.folder.appending(path: "mine.json")) }
        let before = try box.everything()
        #expect(!box.agent.isOn)
        try box.agent.turnOn()
        #expect(box.agent.isOn && box.agent.isFound && box.agent.isThere && box.hooks.status(of: .grok) == .installed)
        let on = try box.everything()
        #expect(Set(on.keys).subtracting(before.keys).filter { $0.hasPrefix(".grok") } == Set([".grok/hooks/yawn.json"] + (hasHooks ? [] : [".grok/hooks"])))
        #expect(before.allSatisfy { on[$0] == $1 })
        let noted = try FileManager.default.attributesOfItem(atPath: box.agent.record.path)[.modificationDate] as? Date
        try box.agent.turnOn(); box.hooks.refresh()
        #expect(try box.everything().filter { $0.key.hasPrefix(".grok") } == on.filter { $0.key.hasPrefix(".grok") }, "once is enough")
        #expect(try FileManager.default.attributesOfItem(atPath: box.agent.record.path)[.modificationDate] as? Date == noted, "YawnHook goes by this date")
        try box.agent.turnOff()
        #expect(try box.everything().filter { !["it's \"Yawn\"", "it's \"Yawn\"/bin"].contains($0.key) } == before)
        try box.agent.turnOff()
    }

    /// As in the guide: events, groups, commands with seconds.
    @Test func looksLikeInTheGuide() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.file)) as? [String: [String: [[String: Any]]]]
        #expect(all?.keys.sorted() == ["hooks"] && all?["hooks"]?.keys.sorted() == GrokBuild.events.sorted())
        for (event, groups) in all?["hooks"] ?? [:] {
            let handlers = groups[0]["hooks"] as? [[String: Any]]
            #expect(groups.count == 1 && groups[0].count == 1 && handlers?.count == 1 && handlers?[0].keys.sorted() == ["command", "timeout", "type"])
            #expect(handlers?[0]["timeout"] as? Int == 3 && (handlers?[0]["command"] as? String)?.contains(" grok \(event) ") == true)
            #expect((handlers?[0]["command"] as? String)?.contains("$") == false, "Grok Build may put something in its place")
        }
    }

    @Test func leavesAFolderThatIsInUseByNow() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        try Data("{}".utf8).write(to: box.folder.appending(path: "mine.json"))
        try box.agent.turnOff()
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.folder.path) == ["mine.json"])
    }

    @Test(arguments: ["", "{ \"hooks\": {} }", "{"]) func neverTouchesAFileThatIsNotItsOwn(text: String) throws {
        let box = try Box(hasHooks: true); defer { box.remove() }
        try Data(text.utf8).write(to: box.agent.file)
        let before = try box.everything()
        #expect(throws: HookError.unreadable("yawn.json")) { try box.agent.turnOn() }
        #expect(!box.agent.isOn)
        box.hooks.refresh()
        try box.agent.turnOff()
        #expect(try box.everything() == before)
        // Somebody changed Yawn's own.
        try FileManager.default.removeItem(at: box.agent.file)
        try box.agent.turnOn()
        let changed = try box.text().replacing("\"timeout\": 3", with: "\"timeout\": 9")
        try Data(changed.utf8).write(to: box.agent.file)
        #expect(!box.agent.isOn)
        try box.agent.turnOff()
        #expect(try box.text() == changed)
    }

    @Test func linksAndFoldersItMayNotChange() throws {
        let box = try Box(hasHooks: true), files = FileManager.default; defer { box.remove() }
        let away = box.root.appending(path: "a drive that isn't there")
        try files.createSymbolicLink(at: box.agent.file, withDestinationURL: away)
        #expect(throws: HookError.unreadable("yawn.json")) { try box.agent.turnOn() }
        #expect(try files.destinationOfSymbolicLink(atPath: box.agent.file.path) == away.path && !box.has(away))
        try files.removeItem(at: box.agent.file)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: box.folder.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: box.folder.path) }
        #expect(throws: HookError.self) { try box.agent.turnOn() }
        #expect(!box.agent.isOn && !box.has(box.agent.record) && !box.has(box.paths.hook))
    }

    /// Someone may set up Yawn before the first start. Nobody else may read the folder, because the agent keeps its sign-in there.
    @Test(arguments: [false, true]) func itWasNeverOpened(isUsedLater: Bool) throws {
        let box = try Box(opened: false), files = FileManager.default; defer { box.remove() }
        #expect(box.hooks.status(of: .grok) == .agentMissing)
        try box.agent.turnOn()
        #expect(box.agent.isOn && box.hooks.status(of: .grok) == .installed)
        #expect(try files.attributesOfItem(atPath: box.home.path)[.posixPermissions] as? Int == 0o700)
        try box.agent.turnOn(); box.hooks.refresh()        // it still knows who made the folder
        let own = box.home.appending(path: "settings.json")
        if isUsedLater { try Data("mine".utf8).write(to: own) }
        try box.agent.turnOff()
        #expect(box.has(box.home) == isUsedLater && box.has(own) == isUsedLater && !box.has(box.agent.file))
        #expect(HookError.unreadable("yawn.json").errorDescription?.contains("a file that Grok Build uses (yawn.json)") == true)
    }

    @Test func aFailureLeavesNoFolder() throws {
        let box = try Box(opened: false); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.agent.record, withIntermediateDirectories: true)       // so its note can't be written
        #expect(throws: (any Error).self) { try box.agent.turnOn() }
        #expect(!box.has(box.home))
    }

    @Test func anUpdateBringsItsOldFileUpToDate() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        let new = try box.text(), old = new.replacing("\"timeout\": 3", with: "\"timeout\": 5")
        try Data(old.utf8).write(to: box.agent.file)
        var note = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.record)) as! [String: Any]
        note["text"] = old
        try JSONSerialization.data(withJSONObject: note).write(to: box.agent.record)
        #expect(box.agent.isOn, "it still works")
        box.hooks.refresh()
        #expect(try box.text() == new)
        try FileManager.default.removeItem(at: box.agent.file)
        box.hooks.refresh()
        #expect(!box.has(box.agent.file), "somebody deleted it")
    }

    @Test func isOnlyFoundWhereItIs() throws {
        let box = try Box(); defer { box.remove() }
        let finder = AgentFinder(home: box.root, root: box.root, path: "", apps: { _ in [] })
        #expect(!finder.hasGrok(box.home), "its folder alone may be left from before")
        for place in [".grok/bin/grok", ".local/bin/grok"] {
            let command = box.root.appending(path: place)
            try FileManager.default.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
            #expect(FileManager.default.createFile(atPath: command.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
            #expect(finder.hasGrok(box.home) && finder.installed().isEmpty)
            try FileManager.default.removeItem(at: command)
        }
    }

    @Test func itsFolderCanBeElsewhere() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(AgentPaths.standard(environment: [:]).newer[.grok] == home.appending(path: ".grok"))
        #expect(AgentPaths.standard(environment: ["GROK_HOME": "/elsewhere"]).newer[.grok]?.path == "/elsewhere")
    }

    /// All agents run the same program.
    @Test func turningOneOffLeavesTheOthers() throws {
        let box = try Box(); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.paths.claude, withIntermediateDirectories: true)
        try box.hooks.install(for: .claude)
        try box.agent.turnOn()
        try box.agent.turnOff()
        #expect(box.hooks.status(of: .claude) == .installed && box.has(box.paths.hook))
        try box.agent.turnOn()
        try box.hooks.uninstall(for: .claude)
        #expect(box.agent.isOn && box.has(box.paths.hook))
        try box.agent.turnOff()
        #expect(!box.has(box.paths.hook))
    }
}

@Suite(.serialized) struct GrokBuildEventTests {
    private static let tool = #""toolName": "run_terminal_command", "toolUseId": "t", "toolInput": { "command": "SECRET" }, "toolInputTruncated": false"#
    private static func notice(_ type: String) -> String { #""notificationType": "\#(type)", "message": "SECRET", "title": "SECRET""# }
    private static func stop(_ background: String = "[]", reason: String = "end_turn") -> String {
        #""reason": "\#(reason)", "stopHookActive": false, "lastAssistantMessage": "SECRET", "backgroundTasks": \#(background), "sessionCrons": []"#
    }
    private static let cancelled = #""reason": "user_interrupt", "cancelledBy": "user", "cancelTrigger": "ctrl_c""#
    private static let server = #"[{ "id": "b1", "type": "shell", "status": "running", "command": "SECRET" }]"#

    @Test func aTurn() throws {
        let box = try Box.connected(); defer { box.remove() }
        #expect(box.look().isEmpty)
        for (event, more, state) in [("UserPromptSubmit", "\"prompt\": \"SECRET\"", AgentSession.State.working), ("PreToolUse", Self.tool, .working),
                                     ("PostToolUse", Self.tool + ", \"toolResult\": \"SECRET\"", .working), ("PostToolUseFailure", Self.tool + ", \"error\": \"SECRET\"", .working),
                                     ("PermissionDenied", Self.tool, .working), ("Stop", Self.stop(), .waitingForUser)] {
            try box.fire(event, more)
            #expect(box.states == [state], "\(event)")
        }
        let files = AgentEvent.read(from: box.paths.events)
        #expect(files.map(\.file.lastPathComponent) == ["grok_019a-c_last.json"])
        #expect(try !box.text(files[0].file).contains("SECRET"))
        #expect(box.look().allSatisfy { $0.agent == .grok && $0.id == "grok-019a-c" && $0.question == nil && $0.runningCommands == 0 && !$0.hasEnded })
    }

    /// A later version may leave out one of the two names that each field has.
    @Test(arguments: [#"{ "sessionId": "a", "promptId": "1" }"#, #"{ "session_id": "a", "prompt_id": "1" }"#]) func fieldsUnderEitherName(json: String) throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.send(json, as: "UserPromptSubmit"); #expect(box.states == [.working])
        try box.send(json, as: "Stop"); #expect(box.states == [.waitingForUser])
    }

    @Test(arguments: [("StopCancelled", cancelled), ("StopCancelled", #""reason": "permission_rejected", "reasonDetails": "SECRET""#), ("StopCancelled", ""),
                      ("StopFailure", #""error": "rate_limit", "errorDetails": "SECRET""#), ("Stop", stop(reason: "something_new"))])
    func everyWayToStopCounts(event: String, more: String) throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit"); try box.fire(event, more)
        #expect(box.states == [.waitingForUser])
    }

    /// Its website doesn't name an event for a turn that was stopped with Ctrl+C.
    @Test func aStoppedTurnThatNobodyTellsAbout() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit"); try box.pass(60)
        #expect(box.states == [.working])
        try box.fire("Notification", Self.notice("idle_prompt"), turn: nil)
        #expect(box.states == [.waitingForUser] && box.waited < 10)
        // Not even that comes.
        try box.fire("UserPromptSubmit", turn: "2"); try box.pass(890)
        #expect(box.states == [.working])
        try box.pass(20)
        #expect(box.states == [.waitingForUser] && box.waited > 900, "so the usual five minutes are over too")
    }

    /// It comes a minute after every end. That is no new end, and it says nothing about a turn that has just begun.
    @Test func beingIdleIsNoNews() throws {
        let box = try Box.connected(); defer { box.remove() }
        func idle() throws { try box.fire("Notification", Self.notice("idle_prompt")) }
        try idle(); #expect(box.look().isEmpty)
        try box.fire("UserPromptSubmit"); try idle(); #expect(box.states == [.working])
        try box.fire("Stop", Self.stop()); try box.pass(60); try idle()
        #expect(box.states == [.waitingForUser] && box.waited > 55)
        try box.fire("UserPromptSubmit", turn: "2"); try box.fire("Stop", Self.stop(Self.server), turn: "2"); try box.pass(60); try idle()
        #expect(box.states == [.working], "it still runs something")
        for other in ["task_complete", "something_new"] { try box.fire("Notification", Self.notice(other)) }
        #expect(box.states == [.working])
    }

    /// No event says that the user has answered.
    @Test func aQuestion() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit"); try box.fire("PreToolUse", Self.tool)
        try box.fire("Notification", Self.notice("permission_prompt"))
        #expect(box.states == [.waitingForUser] && box.look()[0].question == nil)
        #expect(box.look(runs: true).map(\.state) == [.working], "allowed, so the command runs")
        try box.pass(280); #expect(box.waited > 275)
        try box.fire("Notification", Self.notice("permission_prompt"))
        #expect(box.states == [.waitingForUser] && box.waited < 10, "the next question")
        let asked = try #require(AgentEvent.read(from: box.paths.events).first?.event)
        #expect(asked.awake - (asked.began ?? 0) > 275, "the command that the first one was about still counts")
        for event in ["PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionDenied"] {
            try box.fire(event, Self.tool); #expect(box.states == [.working], "\(event)")
            try box.fire("Notification", Self.notice("permission_prompt")); #expect(box.states == [.waitingForUser])
        }
        try box.fire("StopCancelled", Self.cancelled)
        try box.pass(100); try box.fire("Notification", Self.notice("permission_prompt"))
        #expect(box.waited > 95, "held up, and the turn is over")
    }

    /// Grok Build runs the tests in the background and asks whether it may do something else meanwhile.
    @Test func aQuestionWhileACommandOfThisTurnGoesOn() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit"); try box.pass(100)
        try box.fire("PostToolUse", Self.tool); try box.fire("Notification", Self.notice("permission_prompt"))
        let asked = try #require(AgentEvent.read(from: box.paths.events).first?.event)
        #expect(asked.event == "Asks" && asked.awake - (asked.began ?? asked.awake) > 95, "a program from the time before the question counts")
    }

    /// The tests still run from the turn before when the next one asks something.
    @Test(arguments: [(true, AgentSession.State.working), (false, .waitingForUser)]) func aQuestionWhileACommandOfAnEarlierTurnGoesOn(isListed: Bool, state: AgentSession.State) throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit"); try box.pass(100)
        try box.fire("Stop", Self.stop(isListed ? Self.server : "[]")); try box.pass(100)
        try box.fire("UserPromptSubmit", turn: "2"); try box.fire("Notification", Self.notice("permission_prompt"), turn: "2")
        for (wait, expected) in [(600.0, state), (3300, .waitingForUser)] {
            try box.pass(wait)
            let events = AgentEvent.read(from: box.paths.events).map { var event = $0.event; event.pid = 7; event.started = 5; return event }
            let asked = try #require(events.first).awake, command = asked - 150     // from the first turn, and not hard at work
            let sessions = GrokBuild.sessions(events, .read(), isRunning: { _, _ in true }, runsCommand: { _, since, hard in command > since && !hard })
            #expect(sessions.map(\.state) == [expected], "\(wait)")
        }
    }

    /// The user asks Grok Build to wait for the tests from the turn before, and it says nothing until they are done.
    @Test(arguments: [(true, AgentSession.State.working), (false, .waitingForUser)]) func aTurnThatWaitsForACommandOfAnEarlierTurn(isListed: Bool, state: AgentSession.State) throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit"); try box.pass(100)
        try box.fire("Stop", Self.stop(isListed ? Self.server : "[]")); try box.pass(100)
        try box.fire("UserPromptSubmit", turn: "2"); try box.fire("PreToolUse", Self.tool, turn: "2")
        for (wait, expected) in [(1000.0, state), (2700, .waitingForUser)] {
            try box.pass(wait)
            let events = AgentEvent.read(from: box.paths.events).map { var event = $0.event; event.pid = 7; event.started = 5; return event }
            let asked = try #require(events.first).awake, command = asked - 150     // from the first turn, and not hard at work
            let sessions = GrokBuild.sessions(events, .read(), isRunning: { _, _ in true }, runsCommand: { _, since, hard in command > since && !hard })
            #expect(sessions.map(\.state) == [expected], "\(wait)")
        }
    }

    /// Each case is when something started that still runs, in seconds after the first prompt. Helpers start before that one,
    /// and the tests may be from any turn since. `isOld` is for what an earlier Yawn saved, which doesn't know the turn.
    @Test(arguments: [("a helper", -5.0, false), ("the first turn", 50, false), ("the second turn", 250, false), ("an earlier Yawn", -5, true)], [false, true])
    func whatRunsSinceBeforeTheFirstPromptIsAHelper(one: (name: String, started: Double, isOld: Bool), isStopped: Bool) throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit", turn: "0"); try box.fire("Stop", Self.stop(), turn: "0"); try box.pass(1000)
        try box.fire("UserPromptSubmit"); try box.pass(100)
        // Ctrl+C gives no list, so only the next Stop tells that something has run since the first turn.
        if isStopped { try box.fire("StopCancelled", Self.cancelled) } else { try box.fire("Stop", Self.stop(Self.server)) }
        try box.pass(100)
        try box.fire("UserPromptSubmit", turn: "2"); try box.pass(100)
        try box.fire("Stop", Self.stop(Self.server), turn: "2"); try box.pass(100)
        if one.isOld {
            let file = try #require(AgentEvent.read(from: box.paths.events).first).file
            var all = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            all["goesOnSince"] = nil
            try JSONSerialization.data(withJSONObject: all).write(to: file)
        }
        func state(_ passed: Double) throws -> AgentSession.State? {
            let events = AgentEvent.read(from: box.paths.events).map { var event = $0.event; event.pid = 7; event.started = 5; return event }
            let started = Clock.read().now.awake - passed + one.started
            return GrokBuild.sessions(events, .read(), isRunning: { _, _ in true }, runsCommand: { _, since, _ in started > since }).first?.state
        }
        let expected = one.started > 0 || one.isOld ? AgentSession.State.working : .waitingForUser
        try box.pass(3600); #expect(try state(4000) == expected, "after the reply")
        try box.fire("UserPromptSubmit", turn: "3"); try box.fire("PreToolUse", Self.tool, turn: "3")
        try box.fire("Notification", Self.notice("permission_prompt"), turn: "3"); try box.pass(400)
        #expect(try state(4400) == expected, "while it asks something")
        try box.fire("PostToolUse", Self.tool, turn: "3"); try box.fire("Stop", Self.stop(), turn: "3")
        #expect(try state(4400) == .waitingForUser, "nothing runs any more")
    }

    @Test func workThatOutlivesTheReply() throws {
        let box = try Box.connected(); defer { box.remove() }
        for (list, state) in [("[]", AgentSession.State.waitingForUser), ("null", .waitingForUser), ("7", .waitingForUser), (Self.server, .working),
                              (#"[{ "id": "s", "type": "subagent", "agentType": "explore" }]"#, .working), (#"[{ "id": "b", "type": "shell", "status": "completed" }]"#, .waitingForUser)] {
            try box.fire("UserPromptSubmit"); try box.fire("Stop", Self.stop(list))
            #expect(box.states == [state], "\(list)")
        }
        // An hour, and longer only for hard work.
        try box.fire("UserPromptSubmit"); try box.fire("Stop", Self.stop(Self.server)); try box.pass(3500)
        #expect(box.states == [.working])
        try box.pass(200)
        #expect(box.states == [.waitingForUser])
        // The next turn is stopped, and that doesn't say whether it still runs.
        try box.fire("UserPromptSubmit", turn: "2"); try box.fire("PreToolUse", Self.tool, turn: "2"); try box.fire("StopCancelled", Self.cancelled, turn: "2")
        #expect(box.states == [.working])
        try box.fire("UserPromptSubmit", turn: "3"); try box.fire("Stop", Self.stop(), turn: "3")
        #expect(box.states == [.waitingForUser])
    }

    /// The end of a turn may arrive when the next one has begun.
    @Test func aLateEndIsNotTheEndOfTheNextTurn() throws {
        let box = try Box.connected(); defer { box.remove() }
        for event in ["Stop", "StopFailure", "StopCancelled"] {
            try box.fire("UserPromptSubmit", turn: "1"); try box.fire("UserPromptSubmit", turn: "2"); try box.fire(event, turn: "1")
            #expect(box.states == [.working], "\(event)")
            try box.fire("PreToolUse", Self.tool, turn: "2"); try box.fire("Stop", Self.stop(), turn: "1")
            #expect(box.states == [.working])
            try box.fire(event, turn: "2")
            #expect(box.states == [.waitingForUser])
        }
        try box.fire("UserPromptSubmit", turn: "3"); try box.fire("Stop", Self.stop(), turn: nil)
        #expect(box.states == [.waitingForUser], "nobody knows whose end, so it counts")
    }

    /// How a tool went may be told only after the turn was stopped.
    @Test func aLateToolBeginsNothing() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit"); try box.fire("PreToolUse", Self.tool); try box.fire("StopCancelled", Self.cancelled)
        try box.fire("PostToolUseFailure", Self.tool + ", \"isInterrupt\": true")
        #expect(box.states == [.waitingForUser])
        try box.fire("PreToolUse", Self.tool)
        #expect(box.states == [.working], "one of the user's own hooks sent it back to work")
        try box.fire("PostToolUse", Self.tool)
        #expect(box.states == [.working])
        try box.fire("Stop", Self.stop()); try box.fire("PostToolUse", Self.tool, turn: "2")
        #expect(box.states == [.working], "another turn")
    }

    /// When it is closed, it sends SessionEnd and one more Stop. The source doesn't say which one is first.
    @Test(arguments: [false, true]) func closingItStartsNoNewWait(stopFirst: Bool) throws {
        let box = try Box.connected(); defer { box.remove() }
        func close() throws {
            for isStop in [stopFirst, !stopFirst] {
                if isStop { try box.fire("Stop", Self.stop(reason: "shutdown"), turn: nil) } else { try box.fire("SessionEnd", #""reason": "shutdown""#, turn: nil) }
            }
        }
        try close(); #expect(box.look().isEmpty, "it did nothing")
        try box.fire("UserPromptSubmit"); try box.fire("Stop", Self.stop()); try box.pass(200); try close()
        #expect(box.look().map(\.hasEnded) == [true] && box.waited > 195)
        try box.fire("PostToolUse", Self.tool)
        #expect(box.states == [.waitingForUser])
        try box.fire("UserPromptSubmit", turn: "2")
        #expect(box.states == [.working], "opened again")
        try box.pass(200); try close()
        #expect(box.look().map(\.hasEnded) == [true] && box.waited < 10, "closed in the middle, perhaps by a script")
    }

    /// Each has a session of its own, and nothing says whose it is.
    @Test func subagentsCountForTheirChat() throws {
        let box = try Box.connected(); defer { box.remove() }
        let sub = #""subagentType": "explore""#
        try box.fire("UserPromptSubmit"); try box.fire("PreToolUse", Self.tool); try box.pass(800)
        try box.fire("UserPromptSubmit", sub, chat: "sub", turn: "s"); try box.fire("PreToolUse", Self.tool + "," + sub, chat: "sub", turn: "s")
        #expect(box.look().map(\.id) == ["grok-019a-c"], "never listed itself")
        try box.pass(800)
        #expect(box.states == [.working], "the chat has said nothing for 27 minutes, but its subagent has")
        for event in ["Stop", "StopFailure", "StopCancelled", "SessionEnd"] { try box.fire(event, sub, chat: "sub", turn: "s") }
        try box.fire("Notification", Self.notice("permission_prompt") + "," + sub, chat: "sub", turn: "s")
        #expect(box.states == [.working], "its end isn't the end of the chat")
        try box.fire("Stop", Self.stop())
        try box.fire("PostToolUse", Self.tool + "," + sub, chat: "sub", turn: "s")
        #expect(box.states == [.waitingForUser], "the chat is done")
        // It might also use the session of its chat.
        try box.fire("UserPromptSubmit", turn: "2"); try box.fire("Stop", Self.stop() + "," + sub, turn: "2")
        #expect(box.states == [.working])
    }

    /// `/deep-research` and other workflows go on without a turn. Stop doesn't list them, only their subagents say something.
    @Test(arguments: [false, true]) func aWorkflowAfterTheReply(isInAFreshWindow: Bool) throws {
        let box = try Box.connected(); defer { box.remove() }
        let sub = #""subagentType": "explore""#
        func step(_ chat: String = "sub") throws { try box.fire("PreToolUse", Self.tool + "," + sub, chat: chat, turn: "s") }
        if !isInAFreshWindow { try box.fire("UserPromptSubmit"); try box.fire("Stop", Self.stop()); try box.pass(60) }
        try step(); try step("sub-2")
        #expect(box.states == [.working])
        try box.pass(600); try step("sub-3"); try box.pass(600)
        #expect(box.states == [.working], "20 minutes, with a step in the middle")
        try box.pass(400)
        #expect(box.states == [.waitingForUser], "15 minutes without a step")
        #expect(box.look(runs: true).map(\.state) == [.working], "one of them runs a long command")
        try step()
        #expect(box.states == [.working])
        // The result may bring a turn of its own.
        try box.fire("UserPromptSubmit", turn: "2"); try box.fire("Stop", Self.stop(), turn: "2")
        #expect(box.look().map(\.state) == [.waitingForUser] && box.waited < 10)
    }

    /// The subagents of one chat don't hold another one that is done, and nothing holds when both are.
    @Test func subagentsOfTheOtherChat() throws {
        let box = try Box.connected(); defer { box.remove() }
        try box.fire("UserPromptSubmit", chat: "a"); try box.fire("UserPromptSubmit", chat: "b"); try box.fire("Stop", Self.stop(), chat: "b"); try box.pass(60)
        try box.fire("PreToolUse", Self.tool + #", "subagentType": "explore""#, chat: "sub", turn: "s")
        #expect(box.states == [.working, .waitingForUser])
        try box.fire("Stop", Self.stop(), chat: "a")
        #expect(box.states == [.waitingForUser, .waitingForUser])
    }

    @Test func severalChatsAtOnce() throws {
        let box = try Box.connected(); defer { box.remove() }
        for chat in ["a", "b", "c"] { try box.fire("UserPromptSubmit", chat: chat) }
        try box.fire("Stop", Self.stop(), chat: "b"); try box.fire("Notification", Self.notice("permission_prompt"), chat: "c")
        #expect(box.states == [.working, .waitingForUser, .waitingForUser])
    }

    @Test(arguments: ["", "not json", "[]", "{}", #"{"sessionId":5}"#, #"{"sessionId":"//"}"#, #"{"hookEventName":"stop"}"#])
    func whatItDoesNotKnowKeepsNothingAwake(json: String) throws {
        let box = try Box.connected(); defer { box.remove() }
        for event in GrokBuild.events { try box.send(json, as: event) }
        #expect(AgentEvent.read(from: box.paths.events).isEmpty)
    }

    /// An open Grok Build has read the file and goes on running what was in it.
    @Test func offIsOff() throws {
        let box = try Box.connected(); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.paths.claude, withIntermediateDirectories: true)
        try box.hooks.install(for: .claude)     // so YawnHook stays
        let command = box.agent.tools.command("grok UserPromptSubmit")
        try box.agent.turnOff()
        try Data(box.program.path.utf8).write(to: box.paths.app)
        try box.run(command, #"{ "sessionId": "a" }"#)
        #expect(AgentEvent.read(from: box.paths.events).isEmpty)
        try box.hooks.uninstall(for: .claude)
        #expect(!box.has(box.paths.hook))
        try box.run(command, #"{ "sessionId": "a" }"#)
    }

    /// It also runs the hooks in Claude Code's settings. Those count only as long as Yawn's own file isn't there.
    @Test func neverCountsTwice() throws {
        let box = try Box.connected(); defer { box.remove() }
        func claude(_ json: String) throws { try box.run("'\(box.paths.hook.path.replacing("'", with: "'\\''"))' claude '\(box.paths.events.path.replacing("'", with: "'\\''"))'", json) }
        func agents() -> [AgentKind] { AgentEvent.read(from: box.paths.events).map(\.event.agent) }
        let grok = #"{ "hookEventName": "user_prompt_submit", "hook_event_name": "UserPromptSubmit", "sessionId": "a", "session_id": "a" }"#
        try claude(grok)
        #expect(agents() == [])
        try box.fire("UserPromptSubmit", chat: "a")
        #expect(agents() == [.grok])
        try claude(#"{ "hook_event_name": "UserPromptSubmit", "session_id": "real" }"#)
        #expect(Set(agents()) == [.grok, .claude], "Claude Code itself")
        // Somebody deleted the file, or emptied it.
        try Data("{}".utf8).write(to: box.agent.file)
        try claude(grok)
        #expect(agents().filter { $0 == .claude }.count == 2)
    }

    /// The program is called something like grok-macos-aarch64. A shell with that name stands for it here.
    @Test func findsItsProgram() throws {
        let box = try Box.connected(); defer { box.remove() }
        let program = try HookTests.program(named: "grok-macos-aarch64", in: box.root)
        try box.fire("UserPromptSubmit", shell: program)
        let event = try #require(AgentEvent.read(from: box.paths.events).first?.event)
        #expect(event.pid != nil && event.pid != getpid() && event.started != nil)
        #expect(GrokBuild.sessions([event], .read()).isEmpty, "it is gone by now")
        // One that is older than Yawn's file never read it. So there Claude Code's entries still speak for it.
        let grok = #"{ "hookEventName": "stop", "hook_event_name": "Stop", "session_id": "a" }"#
        let hook = "'\(box.paths.hook.path.replacing("'", with: "'\\''"))' claude '\(box.paths.events.path.replacing("'", with: "'\\''"))'"
        try box.run(hook, grok, program)
        #expect(!AgentEvent.read(from: box.paths.events).contains { $0.event.agent == .claude })
        try FileManager.default.setAttributes([.modificationDate: Date.now + 60], ofItemAtPath: box.agent.record.path)
        try box.run(hook, grok, program)
        #expect(AgentEvent.read(from: box.paths.events).contains { $0.event.agent == .claude })
    }

    @Test func knowsItsPrograms() {
        for path in ["/Users/a/.grok/downloads/grok-macos-aarch64", "/Users/a/.grok/bin/agent", "/opt/homebrew/bin/grok"] { #expect(ProcessSnapshot.isGrok(path), "\(path)") }
        for path in ["/bin/zsh", "/Users/a/.grok/worktrees/app/build/server", "/Users/a/grok/server", ""] { #expect(!ProcessSnapshot.isGrok(path), "\(path)") }
        #expect(ProcessSnapshot.agent(at: "/Users/a/.grok/bin/grok") == nil, "the other two are watched in another way")
    }

    // MARK: Limits

    private func event(_ name: String, goesOn: Bool? = nil, pid: pid_t? = 7, boot: String = Clock.read().boot) -> AgentEvent {
        let now = Clock.read().now
        return AgentEvent(agent: .grok, session: "a", event: name, time: now.time - 1, total: now.total - 1, awake: now.awake - 1, boot: boot, pid: pid,
                          started: pid.map { _ in 5 }, goesOn: goesOn, began: now.awake - 1)
    }
    private func after(_ minutes: Double) -> Clock {
        var clock = Clock.read()
        clock.now.awake += minutes * 60; clock.now.total += minutes * 60; clock.now.time += minutes * 60
        return clock
    }
    private func sees(_ event: AgentEvent, _ minutes: Double = 0, isRunning: Bool = true, runs: Bool = false, hard: Bool = false) -> AgentSession.State? {
        GrokBuild.sessions([event], after(minutes), isRunning: { _, _ in isRunning }, runsCommand: { $2 ? hard : runs }).first?.state
    }

    @Test func limits() {
        #expect(sees(event("Works"), 14) == .working && sees(event("Works"), 16) == .waitingForUser)
        #expect(sees(event("Works"), 59, runs: true) == .working && sees(event("Works"), 61, runs: true) == .waitingForUser)
        #expect(sees(event("Waits"), runs: true, hard: true) == .waitingForUser && sees(event("Ended"), runs: true, hard: true) == .waitingForUser)
        #expect(sees(event("Waits", goesOn: true), 59) == .working && sees(event("Waits", goesOn: true), 61) == .waitingForUser)
        #expect(sees(event("Asks")) == .waitingForUser && sees(event("Asks"), 59, runs: true) == .working && sees(event("Asks"), 61, runs: true) == .waitingForUser)
        for one in [event("Works"), event("Waits", goesOn: true), event("Asks")] { #expect(sees(one, 300, hard: true) == .working, "a long build") }
        #expect(sees(event("Works"), 121) == nil && sees(event("Waits"), 121) == nil && sees(event("Works", boot: "before the restart")) == nil)
        #expect(sees(event("Something")) == nil)
    }

    @Test func aProgramThatIsGone() {
        #expect(sees(event("Works"), isRunning: false) == nil, "crashed")
        #expect(sees(event("Works", pid: nil), isRunning: false) == .working, "nobody knows, so only the time counts")
        #expect(sees(event("Waits", goesOn: true), isRunning: false) == .waitingForUser, "what it left running ended with it")
        #expect(GrokBuild.sessions([event("Waits")], .read(), isRunning: { _, _ in false }).map(\.hasEnded) == [true])
    }

    /// In a bag for a night, after the worst that can happen: nothing ever says that the work is over, and the program stays open.
    @Test(arguments: [0.0, 5, 30], [("Works", false, 15.0), ("Works", true, 60), ("Waits", false, 60), ("Asks", false, 0), ("Asks", true, 60)])
    func aNightInABag(grace: Double, last: (event: String, runs: Bool, minutes: Double)) {
        var settings = YawnSettings(); settings.graceMinutes = grace
        var held = 0.0
        for passed in stride(from: 0.0, through: 10 * 60, by: 0.5) {
            let clock = after(passed)
            let sessions = GrokBuild.sessions([event(last.event, goesOn: true)], clock, isRunning: { _, _ in true }, runsCommand: { last.runs && !$2 })
            let mac = MacState(lidClosedSince: .distantPast, lidIsOpen: false, onBattery: true)
            if case .hold = decide(sessions: sessions, phoneSeen: nil, mac: mac, settings: settings, now: Date(timeIntervalSince1970: clock.now.time)) { held = passed }
        }
        #expect(abs(held - max(last.minutes, grace)) <= 1)
    }

    /// The monitor reads the clock, then the list of programs, and then the events. One that comes in between is a little newer.
    @Test func newsDuringALookIsNotLost() {
        #expect(sees(event("Works"), -0.1) == .working && sees(event("Waits"), -0.1) == .waitingForUser)
    }

    /// The other agents don't notice it, and it leaves nothing but its event.
    @Test func reportsItBesideTheOthers() async throws {
        let box = try Box.connected(); defer { box.remove() }
        for folder in [box.paths.events, box.paths.claude] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try box.hooks.install(for: .claude)
        var claude = event("UserPromptSubmit"); claude.agent = .claude
        for (one, name) in [(event("Works", pid: nil), "grok_a_last.json"), (claude, "claude_a_UserPromptSubmit.json")] {
            try JSONEncoder().encode(one).write(to: box.paths.events.appending(path: name))
        }
        var monitor = AgentMonitor(paths: box.paths, pace: .init(report: 9999), hooksWork: { _ in true }, processes: { [AgentProcess(agent: .claude, pid: 7, started: 5)] })
        monitor.note = box.hooks.note
        var updates = monitor.sessions().makeAsyncIterator()
        #expect(await updates.next()?.map(\.id) == ["claude-a", "grok-a"])
        #expect(!box.has(box.paths.heard(.grok)))
        try box.agent.turnOff()
        #expect(await updates.next()?.map(\.id) == ["claude-a"], "off is off at once")
    }
}
