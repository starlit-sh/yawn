import Foundation
import Testing
import YawnCore
@testable import YawnAgents

// Antigravity itself was never there for these. What it sends is copied from Google's guide, antigravity.google/docs/hooks.

private struct Box {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)")
    var gemini: URL { root.appending(path: ".gemini") }
    var paths: AgentPaths {
        AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "it's Yawn"), newer: [.antigravity: gemini])
    }
    var hooks: HookInstaller {
        var hooks = HookInstaller(paths: paths, program: program) { _ in throw HookError.agentMissing(.codex) }
        hooks.claudeCode = { AgentVersion(3, 0, 0) }
        return hooks
    }
    var agent: Antigravity { hooks.antigravity! }
    let program: URL

    init(_ text: String? = nil, program: URL? = nil, opened: Bool = true) throws {
        self.program = program ?? root.appending(path: "YawnHook")
        try FileManager.default.createDirectory(at: opened ? root.appending(path: ".gemini") : root, withIntermediateDirectories: true)
        if program == nil { try Data("program".utf8).write(to: self.program) }
        if let text { try write(text) }
    }
    func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: agent.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: agent.file)
    }
    func text() throws -> String { try String(contentsOf: agent.file, encoding: .utf8) }
    func has(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    func everything() throws -> Set<String> { Set(try FileManager.default.subpathsOfDirectory(atPath: root.path)) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

extension Process {
    /// For after an `await`, which may go on on another thread. There, `waitUntilExit` can miss that the program has ended, and then it
    /// waits forever. On the thread that started the program it doesn't.
    func waitOnAnyThread() { while isRunning { usleep(10_000) } }
}

@Suite struct AntigravitySettingsTests {
    static let files = [
        "{}\n",
        "{\n  \"my-linter-hook\": {\n    \"PostToolUse\": [\n      { \"matcher\": \"run_command\", \"hooks\": [{ \"type\": \"command\", \"command\": \"./scripts/lint.sh\", \"timeout\": 10 }] }\n    ]\n  }\n}\n",
        "{\"safety-gate\":{\"enabled\":false,\"PreToolUse\":[{\"matcher\":\"run_command\",\"hooks\":[{\"command\":\"./a.sh\"}]}]},\"reminder\":{\"Stop\":[{\"command\":\"say \\u00e9 done\"}]}}",
    ]

    @Test(arguments: files) func takesOutExactlyWhatItPutIn(before: String) throws {
        let box = try Box(before); defer { box.remove() }
        #expect(!box.agent.isOn && !box.agent.isThere)
        try box.agent.turnOn()
        #expect(box.agent.isOn && box.hooks.status(of: .antigravity) == .installed)
        let on = try box.text()
        try box.agent.turnOn()
        #expect(try box.text() == on, "once is enough")
        box.hooks.refresh()
        #expect(try box.text() == on)
        try box.agent.turnOff()
        #expect(try box.text() == before)
        #expect(!box.has(box.paths.hook) && !box.has(box.paths.events) && !box.has(box.agent.record))
    }

    /// Antigravity is said to ignore the whole file if an entry has another shape: these three have no "hooks" around the command.
    @Test func looksLikeInTheGuide() throws {
        let box = try Box(Self.files[1]); defer { box.remove() }
        try box.agent.turnOn()
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.file)) as? [String: [String: [[String: Any]]]]
        #expect(all?.keys.sorted() == ["my-linter-hook", "yawn"])
        #expect(all?["yawn"]?.keys.sorted() == ["PostInvocation", "PreInvocation", "Stop"], "nothing that decides about a tool")
        for handlers in (all?["yawn"] ?? [:]).values {
            #expect(handlers.count == 1 && handlers[0].keys.sorted() == ["command", "timeout", "type"] && handlers[0]["type"] as? String == "command")
        }
    }

    @Test func makesTheFileAndItsFolderAndRemovesBoth() throws {
        let box = try Box(); defer { box.remove() }
        let before = try box.everything()
        try box.agent.turnOn()
        #expect(box.agent.isOn)
        try box.agent.turnOff()
        #expect(try box.everything().subtracting(["it's Yawn", "it's Yawn/bin"]) == before)
    }

    /// Antigravity saves the file too, in its own way, and somebody may have added more.
    @Test func leavesAFileThatIsInUseByNow() throws {
        let box = try Box(); defer { box.remove() }
        try box.agent.turnOn()
        var all = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.file)) as! [String: Any]
        all["mine"] = ["Stop": [["command": "say done"]]]
        try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]).write(to: box.agent.file)
        #expect(box.agent.isOn)
        try box.agent.turnOff()
        let left = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.file)) as? NSDictionary
        #expect(left == ["mine": ["Stop": [["command": "say done"]]]])
    }

    @Test func switchedOffInAntigravityIsOff() throws {
        let box = try Box("{ \"mine\": {} }"); defer { box.remove() }
        try box.agent.turnOn()
        try box.write(try box.text().replacing("\"yawn\": {", with: "\"yawn\": { \"enabled\": false,"))
        #expect(!box.agent.isOn && box.agent.isThere)
        try box.agent.turnOn()
        #expect(box.agent.isOn)
        try box.write(try box.text().replacing("\"yawn\": {", with: "\"yawn\": { \"enabled\": false,"))
        try box.agent.turnOff()
        #expect(try box.text() == "{ \"mine\": {} }")
    }

    @Test func aCommandSomebodyChangedIsTheirs() throws {
        let box = try Box("{}"); defer { box.remove() }
        try box.agent.turnOn()
        let changed = try box.text().replacing("antigravity ", with: "antigravity --mine ")
        try box.write(changed)
        #expect(!box.agent.isOn)
        #expect(throws: HookError.unreadable("antigravity")) { try box.agent.turnOn() }
        try box.agent.turnOff()
        #expect(try box.text() == changed)
    }

    /// As in Claude Code's settings: there is nothing in it, so nothing can get lost.
    @Test func anEmptyFileHasNoEntries() throws {
        let box = try Box(""); defer { box.remove() }
        try box.agent.turnOn()
        #expect(box.agent.isOn)
        try box.agent.turnOff()
        #expect(try box.text() == "{}\n" && !box.agent.isThere)
    }

    @Test(arguments: [
        "[]", "{", "{} // mine", "{ \"version\": 1, \"hooks\": { \"Stop\": [] } }", "{ \"a\": {}, \"a\": {} }",
        "{ \"yawn\": { \"Stop\": [{ \"command\": \"theirs\" }] } }",
    ]) func neverChangesWhatItCannotRead(text: String) throws {
        let box = try Box(text); defer { box.remove() }
        let before = try box.everything()
        #expect(throws: HookError.unreadable("antigravity")) { try box.agent.turnOn() }
        #expect(!box.agent.isOn && !box.agent.isThere)
        box.hooks.refresh()
        try box.agent.turnOff()      // removing Yawn, although nobody ever turned it on
        #expect(try box.text() == text && box.everything() == before)
    }

    /// With an extra comma Antigravity may read none of it. Yawn can still take its own out.
    @Test func anExtraComma() throws {
        let theirs = "{ \"mine\": { \"Stop\": [{ \"command\": \"say done\" }], }, }", box = try Box(theirs); defer { box.remove() }
        #expect(throws: HookError.unreadable("antigravity")) { try box.agent.turnOn() }
        #expect(try box.text() == theirs && !box.agent.isThere && !box.has(box.agent.record) && !box.has(box.paths.hook))
        try box.write("{ \"mine\": {} }")
        try box.agent.turnOn()
        try box.write(try box.text().replacing("\"mine\": {}", with: "\"mine\": { \"enabled\": true, }"))
        try box.agent.turnOff()
        #expect(try box.text() == "{ \"mine\": { \"enabled\": true, } }")
    }

    @Test func aFileThatBrokeLaterStaysAsItIs() throws {
        let box = try Box("{}"); defer { box.remove() }
        try box.agent.turnOn()
        let broken = try box.text() + "x"
        try box.write(broken)
        #expect(!box.agent.isOn && box.agent.isThere)
        #expect(throws: HookError.unreadable("antigravity")) { try box.agent.turnOff() }
        #expect(try box.text() == broken && box.has(box.paths.hook), "it may still run that")
    }

    @Test func readOnlyLinksAndOtherSaves() throws {
        let box = try Box("{}"), files = FileManager.default; defer { box.remove() }
        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: box.agent.file.path)
        #expect(throws: HookError.readOnly("antigravity")) { try box.agent.turnOn() }
        #expect(try box.text() == "{}" && !box.has(box.agent.record) && !box.has(box.paths.hook))
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: box.agent.file.path)

        var hooks = box.hooks
        let file = box.agent.file
        hooks.beforeSaving = { try? Data("{ \"new\": {} }".utf8).write(to: file) }
        #expect(throws: HookError.changedMeanwhile("antigravity")) { try hooks.antigravity!.turnOn() }
        #expect(try box.text() == "{ \"new\": {} }")

        let real = box.root.appending(path: "dotfiles.json")
        try files.moveItem(at: file, to: real)
        try files.createSymbolicLink(at: file, withDestinationURL: real)
        try box.agent.turnOn()
        #expect(try files.destinationOfSymbolicLink(atPath: file.path) == real.path && box.agent.isOn)
        try box.agent.turnOff()
        #expect(try String(contentsOf: real, encoding: .utf8) == "{ \"new\": {} }")
        try files.removeItem(at: real)
        #expect(throws: HookError.unreadable("antigravity")) { try box.agent.turnOn() }
        #expect(try files.destinationOfSymbolicLink(atPath: file.path) == real.path && !box.has(real))
    }

    /// Someone may set up Yawn before the first start. Nobody else may read the folder, because the agent keeps its sign-in there.
    @Test(arguments: [false, true]) func itWasNeverOpened(isUsedLater: Bool) throws {
        let box = try Box(opened: false), files = FileManager.default; defer { box.remove() }
        #expect(box.hooks.status(of: .antigravity) == .agentMissing)
        try box.agent.turnOn()
        #expect(box.agent.isOn && box.hooks.status(of: .antigravity) == .installed)
        #expect(try files.attributesOfItem(atPath: box.gemini.path)[.posixPermissions] as? Int == 0o700)
        try box.agent.turnOn(); box.hooks.refresh()        // it still knows who made the folder
        let own = box.gemini.appending(path: "settings.json")
        if isUsedLater { try Data("mine".utf8).write(to: own) }
        try box.agent.turnOff()
        #expect(box.has(box.gemini) == isUsedLater && box.has(own) == isUsedLater && !box.has(box.agent.file))
        #expect(HookError.unreadable("antigravity").errorDescription?.contains("Antigravity's settings (hooks.json)") == true)
    }

    @Test func aFailureLeavesNoFolder() throws {
        let box = try Box(opened: false); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.agent.record, withIntermediateDirectories: true)       // so its note can't be written
        #expect(throws: (any Error).self) { try box.agent.turnOn() }
        #expect(!box.has(box.gemini))
    }

    /// All agents run the same program.
    @Test func turningOneOffLeavesTheOthers() throws {
        let box = try Box("{}"); defer { box.remove() }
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
        func filesOf(_ antigravity: Bool) throws -> [String: Data] {
            let box = try Box(opened: false); defer { box.remove() }
            try FileManager.default.createDirectory(at: box.paths.claude, withIntermediateDirectories: true)
            var hooks = box.hooks
            if !antigravity { hooks = HookInstaller(paths: AgentPaths(claude: box.paths.claude, codex: box.paths.codex, yawn: box.paths.yawn), program: box.program) { _ in } }
            hooks.claudeCode = { AgentVersion(3, 0, 0) }
            try hooks.install(for: .claude)
            hooks.refresh()
            let root = box.root.path
            // Yawn's own note has no fixed order.
            return Dictionary(uniqueKeysWithValues: try box.everything().subtracting(["it's Yawn/hooks-claude.json"]).map { path in
                (path, Data(String(decoding: FileManager.default.contents(atPath: "\(root)/\(path)") ?? Data(), as: UTF8.self).replacing(root, with: "").utf8))
            })
        }
        let with = try filesOf(true)
        #expect(with.keys.contains("claude/settings.json") && !with.keys.contains { $0.contains("gemini") || $0.contains("antigravity") })
        #expect(try filesOf(false) == with)
        #expect(AgentKind.main == [.claude, .codex], "setup and the pop-ups only know these")
    }

    /// Its extension for VS Code puts `agy` into a folder of its own (antigravity.google/docs/ide/extensions/vscode).
    @Test(arguments: [".local/bin/agy", ".gemini/bin/agy"]) func isOnlyFoundWhereItIs(place: String) throws {
        let box = try Box(); defer { box.remove() }
        let app = box.root.appending(path: "Applications/Antigravity.app")
        func finder(_ id: String? = nil) -> AgentFinder {
            AgentFinder(home: box.root, root: box.root, path: "", apps: { $0 == id ? [app] : [] })
        }
        #expect(!finder().hasAntigravity, "its folder alone may be from Gemini CLI")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        #expect(finder("com.google.antigravity").hasAntigravity && finder("com.google.antigravity-ide").hasAntigravity)
        #expect(!finder("com.google.chrome").hasAntigravity)
        let command = box.root.appending(path: place)
        try FileManager.default.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: command.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        #expect(finder().hasAntigravity && finder().installed().isEmpty)
    }

    /// Yawn's own path never changes, but what it writes may, with a new version.
    @Test func anUpdateBringsItsOldEntriesUpToDate() throws {
        let box = try Box("{}"); defer { box.remove() }
        try box.agent.turnOn()
        let new = try box.text(), old = new.replacing("antigravity ", with: "antigravity --old ")
        func write(_ text: String) throws {
            try box.write(text)
            var note = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.record)) as! [String: Any]
            note["commands"] = (note["commands"] as! [String]).map { $0.replacing("antigravity ", with: "antigravity --old ") }
            try JSONSerialization.data(withJSONObject: note).write(to: box.agent.record)
        }
        try write(old)
        #expect(!box.agent.isOn)
        box.hooks.refresh()
        #expect(try box.text() == new && box.agent.isOn)
        let off = old.replacing("\"yawn\": {", with: "\"yawn\": { \"enabled\": false,")
        try write(off)
        box.hooks.refresh()
        #expect(try box.text() == off, "somebody switched it off in Antigravity")
    }
}

@Suite struct AntigravityEventTests {
    /// The guide's examples, with something private in every field that could hold it.
    private static func json(_ event: String, chat: String = "ec33ebf9-0cba-4100-8142-c61503f6c587", _ more: String = "") -> String {
        """
        { \(more) "hookEventName": "\(event)", "cwd": "/SECRET", "conversationId": "\(chat)", "workspacePaths": ["/SECRET"],
          "transcriptPath": "~/.gemini/antigravity/SECRET.jsonl", "artifactDirectoryPath": "~/SECRET", "modelName": "SECRET", "lastUserInput": "SECRET", "rootConversationId": "root" }
        """
    }
    private static func stop(_ idle: String, reason: String = "NO_TOOL_CALL") -> String {
        json("Stop", #""executionNum": 0, "terminationReason": "\#(reason)", "error": "", \#(idle) "continuationActive": false,"#)
    }
    private static let before = json("PreInvocation", #""invocationNum": 3, "initialNumSteps": 10,"#), after = json("PostInvocation", #""invocationNum": 3, "initialNumSteps": 10,"#)

    /// Runs the event's command from the file as Antigravity does, and gives back what it says.
    private func fire(_ box: Box, _ json: String, as event: String? = nil, _ how: String = "") throws -> String {
        let event = event ?? ["PreInvocation", "PostInvocation", "Stop"].first { json.contains("\"\($0)\"") } ?? "PreInvocation"
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: box.agent.file)) as! [String: [String: [[String: Any]]]]
        let run = Process(), input = Pipe(), output = Pipe()
        run.executableURL = URL(filePath: "/bin/sh"); run.arguments = ["-c", how + (all["yawn"]![event]![0]["command"] as! String)]
        run.standardInput = input; run.standardOutput = output; run.standardError = output
        try run.run()
        input.fileHandleForWriting.write(Data(json.utf8)); try input.fileHandleForWriting.close()
        let said = output.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        #expect(run.terminationStatus == 0)
        return String(decoding: said, as: UTF8.self)
    }
    private func connected() throws -> Box {
        let box = try Box("{}", program: HookTests.hook)
        try box.agent.turnOn()
        try Data(box.program.path.utf8).write(to: box.paths.app)
        return box
    }
    private func sessions(_ box: Box, after seconds: Double = 0, isRunning: Bool = true) -> [AgentSession] {
        var clock = Clock.read()
        clock.now.awake += seconds; clock.now.total += seconds; clock.now.time += seconds
        return Antigravity.sessions(AgentEvent.read(from: box.paths.events).map(\.event), clock) { _, _ in isRunning }
    }

    /// `exec` only takes a program, like the one that runs it without a shell.
    @Test(arguments: ["", "exec "]) func aTurn(how: String) throws {
        let box = try connected(); defer { box.remove() }
        #expect(sessions(box).isEmpty)
        for (json, state) in [(Self.before, AgentSession.State.working), (Self.after, .working), (Self.before, .working), (Self.before, .working),
                              (Self.stop(#""fullyIdle": true,"#), .waitingForUser), (Self.stop(#""fullyIdle": true,"#), .waitingForUser)] {
            #expect(try fire(box, json, as: nil, how) == "{}\n", "anything else could change what Antigravity does")
            #expect(sessions(box).map(\.state) == [state])
        }
        let files = AgentEvent.read(from: box.paths.events)
        #expect(files.map(\.file.lastPathComponent) == ["antigravity_ec33ebf9-0cba-4100-8142-c61503f6c587_last.json"])
        #expect(try !String(contentsOf: files[0].file, encoding: .utf8).contains("SECRET"))
        #expect(sessions(box).allSatisfy { $0.agent == .antigravity && $0.question == nil && $0.runningCommands == 0 })
    }

    @Test(arguments: [("\"fullyIdle\": false,", true), ("\"fullyIdle\": true,", false), ("", false), ("\"fullyIdle\": \"no\",", false), ("\"fullyIdle\": null,", false)])
    func workThatOutlivesTheReply(idle: String, works: Bool) throws {
        let box = try connected(); defer { box.remove() }
        _ = try fire(box, Self.stop(idle))
        #expect(sessions(box).map(\.state) == [works ? .working : .waitingForUser])
    }

    @Test(arguments: ["USER_CANCELED", "ERROR", "SOMETHING_NEW"]) func everyWayToStopCounts(reason: String) throws {
        let box = try connected(); defer { box.remove() }
        _ = try fire(box, Self.before)
        _ = try fire(box, Self.stop(#""fullyIdle": true,"#, reason: reason))
        #expect(sessions(box).map(\.state) == [.waitingForUser])
    }

    /// The editor's events had no name in July 2026, and nobody knows if they do now. So the command has it.
    @Test func eventsWithoutTheirName() throws {
        let box = try connected(); defer { box.remove() }
        for (event, more, state) in [("PreInvocation", "", AgentSession.State.working), ("PostInvocation", "", .working), ("Stop", #""fullyIdle": false,"#, .working), ("Stop", #""fullyIdle": true,"#, .waitingForUser)] {
            #expect(try fire(box, #"{ \#(more) "conversationId": "a", "transcriptPath": "/x" }"#, as: event) == "{}\n")
            #expect(sessions(box).map(\.state) == [state])
        }
    }

    @Test(arguments: ["", "not json", "[]", "{}", #"{"hookEventName":"PreInvocation"}"#, #"{"conversationId":5,"hookEventName":"Stop"}"#,
                      #"{"conversationId":"//","hookEventName":"Stop"}"#, #"{"session_id":"a","hook_event_name":"UserPromptSubmit"}"#])
    func whatItDoesNotKnowKeepsNothingAwake(json: String) throws {
        let box = try connected(); defer { box.remove() }
        #expect(try fire(box, json) == "{}\n")
        #expect(AgentEvent.read(from: box.paths.events).isEmpty && sessions(box).isEmpty)
    }

    /// The end of a turn may never come: people report that for one that was stopped with Esc.
    @Test(arguments: [before, after]) func nothingHoldsTheMacForLong(json: String) throws {
        let box = try connected(); defer { box.remove() }
        _ = try fire(box, json)
        func isHeld(_ seconds: Double, isRunning: Bool = true, _ mac: MacState = .init(lidClosedSince: .distantPast, lidIsOpen: false, onBattery: true)) -> Bool {
            if case .hold = decide(sessions: sessions(box, after: seconds, isRunning: isRunning), phoneSeen: nil, mac: mac, settings: .init(), now: Date() + seconds) { true } else { false }
        }
        #expect(isHeld(0) && isHeld(890))
        #expect(!isHeld(905) && !isHeld(7300), "and the five minutes afterwards are over too")
        #expect(!isHeld(0, .init(lidClosedSince: .distantPast, lidIsOpen: false, onBattery: true, batteryPercent: 20)))
        #expect(!isHeld(0, .init(lidClosedSince: .distantPast, lidIsOpen: false, heat: .critical)))
    }

    @Test func sleepsFiveMinutesAfterTheReply() throws {
        let box = try connected(); defer { box.remove() }
        _ = try fire(box, Self.before)
        _ = try fire(box, Self.stop("\"fullyIdle\": true,"))
        func decision(_ seconds: Double) -> Decision {
            decide(sessions: sessions(box, after: seconds, isRunning: false), phoneSeen: nil, mac: .init(lidClosedSince: .distantPast, lidIsOpen: false), settings: .init(), now: Date() + seconds)
        }
        #expect(decision(280) == .hold(.waitingForYou))
        #expect(decision(310) == .allowSleep(.agentsDone))
    }

    /// In a bag for a night, after the worst that can happen: nothing ever says that the work is over, and the program stays open.
    @Test(arguments: [0.0, 5, 10, 15, 30], [("PreInvocation", 15.0), ("PostInvocation", 15), ("Stop", 60)]) func aNightInABag(grace: Double, last: (event: String, minutes: Double)) {
        let clock = Clock.read(), settings = { var settings = YawnSettings(); settings.graceMinutes = grace; return settings }()
        var held = 0.0
        for passed in stride(from: 0.0, through: 10 * 3600, by: 20) {
            var later = clock
            later.now.awake += passed; later.now.total += passed; later.now.time += passed
            var event = event(last.event); event.goesOn = last.event == "Stop"
            let sessions = Antigravity.sessions([event], later, isRunning: { _, _ in true }, runsCommand: { _, _, _ in false })
            let mac = MacState(lidClosedSince: .distantPast, lidIsOpen: false, onBattery: true)
            if case .hold = decide(sessions: sessions, phoneSeen: nil, mac: mac, settings: settings, now: Date(timeIntervalSince1970: later.now.time)) { held = passed }
        }
        #expect((max(last.minutes, grace) * 60 - 40...max(last.minutes, grace) * 60).contains(held), "the wait counts from the last event too, so it doesn't come on top")
    }

    /// The user stopped one with Esc, which says nothing. The others go on or are done, and none of them speaks for another.
    @Test func severalChatsAtOnce() throws {
        let box = try connected(); defer { box.remove() }
        for chat in ["a-stopped", "b-works", "c-done"] { _ = try fire(box, Self.json("PreInvocation", chat: chat)) }
        _ = try fire(box, Self.json("Stop", chat: "c-done", "\"fullyIdle\": true,"))
        #expect(sessions(box).map(\.state) == [.working, .working, .waitingForUser])
        #expect(sessions(box, after: 880).map(\.state) == [.working, .working, .waitingForUser])
        #expect(sessions(box, after: 920).allSatisfy { $0.state == .waitingForUser })
        #expect(sessions(box, after: 8000).isEmpty)
    }

    /// Between two events nothing says that a command runs, but its program can be seen. After an hour it has to be hard at work.
    @Test func aLongCommandCounts() {
        let clock = Clock.read()
        func works(_ minutes: Double, _ name: String = "PreInvocation", runs: Bool = true, hard: Bool = false, pid: pid_t? = 7) -> Bool {
            var later = clock
            later.now.awake += minutes * 60; later.now.total += minutes * 60; later.now.time += minutes * 60
            return Antigravity.sessions([event(name, pid: pid)], later, isRunning: { _, _ in true },
                                        runsCommand: { $0 == 7 && abs($1 - clock.now.awake + 1) < 1 && ($2 ? hard : runs) }).contains { $0.state == .working }
        }
        #expect(works(14, runs: false) && !works(16, runs: false))
        #expect(works(16) && works(59) && !works(61) && works(59, "PostInvocation"))
        #expect(works(61, hard: true) && works(300, hard: true), "a long build")
        #expect(!works(16, pid: nil) && !works(1, "Stop"))
    }

    @Test func seesAProgramAtWorkBelowTheAgent() async throws {
        let since = Clock.read().now.awake, end = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)").path
        // They run until the test is over, however slow this Mac is. Without the test they end by themselves after two minutes.
        func run(_ script: String) throws -> Process {
            let run = Process()
            run.executableURL = URL(filePath: "/bin/sh"); run.arguments = ["-c", script]; run.standardOutput = FileHandle.nullDevice
            run.environment = ["END": end, "GOES": "[ ! -e \"$END\" ] && [ $SECONDS -lt 120 ]"]
            try run.run()
            return run
        }
        func sees(_ one: Process, _ since: TimeInterval, hard: Bool = false) -> Bool { ProcessSnapshot.runsCommand(one.processIdentifier, since: since, hard: hard) }
        // Each has the program that counts below it. A shell stands for the agent.
        // The first one starts nothing while it rests: on a slow Mac even a short sleep is work.
        let rests = try run("trap 'kill $!' TERM; sleep 120 & wait")
        let waits = try run("/bin/sh -c 'while eval \"$GOES\"; do sleep 1; done' & wait")
        let works = try run("while eval \"$GOES\"; do :; done & wait")
        defer {
            _ = FileManager.default.createFile(atPath: end, contents: nil)
            rests.terminate()
            for one in [rests, waits, works] { one.waitOnAnyThread() }
            try? FileManager.default.removeItem(atPath: end)
        }
        try await Task.sleep(for: .seconds(3))
        #expect(await comesToRest { sees(rests, since) }, "a helper that only waits to be asked")
        // Between two sleeps it has nothing to wait for, and on a busy Mac that can be just when the test looks.
        #expect(await comesTrue { sees(waits, since) && !sees(waits, since, hard: true) }, "waits for something, and that is why the chat does")
        // On a busy Mac it may get too little of the processor to count at every look.
        #expect(await comesTrue { sees(works, since) && sees(works, since, hard: true) })
        #expect(!sees(works, Clock.read().now.awake), "was there before")
    }

    /// Antigravity runs commands in its terminal, whose shell stays there when the user presses Stop.
    @Test func anEmptyTerminalIsNoCommand() async throws {
        let since = Clock.read().now.awake, line = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)").path
        #expect(mkfifo(line, 0o600) == 0)
        defer { unlink(line) }
        // The outer shell stands for the agent. The inner one waits for somebody to type.
        let agent = Process()
        agent.executableURL = URL(filePath: "/bin/sh"); agent.arguments = ["-c", "/bin/sh -c 'read words < \"$0\"; true' \"$0\" & wait", line]
        try agent.run()
        defer { kill(-agent.processIdentifier, SIGKILL); agent.waitOnAnyThread() }          // both shells
        try await Task.sleep(for: .seconds(2))
        #expect(await comesToRest { ProcessSnapshot.runsCommand(agent.processIdentifier, since: since) } && agent.isRunning)
    }

    /// Starting a program is work too, and on a slow Mac it takes a while until that no longer counts.
    private func comesToRest(_ works: () -> Bool) async -> Bool { await comesTrue { !works() } }

    /// Looks once a second, for a minute at most.
    private func comesTrue(_ check: () -> Bool) async -> Bool {
        for _ in 0..<60 {
            if check() { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    /// As if the last event had come that many minutes ago.
    private func pass(_ box: Box, _ minutes: Double) throws {
        for (file, _) in AgentEvent.read(from: box.paths.events) {
            var all = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            for key in ["time", "total", "awake", "goesOnSince", "woken"] { all[key] = (all[key] as? Double).map { $0 - minutes * 60 } }
            try JSONSerialization.data(withJSONObject: all).write(to: file)
        }
    }
    private static let ends = stop("\"fullyIdle\": false,")

    /// Antigravity wakes a chat every half hour as long as something runs in the background, also for a server that somebody forgot.
    @Test func aForgottenServerDoesNotHoldTheMacForGood() throws {
        let box = try connected(); defer { box.remove() }
        func isHeld() -> Bool { sessions(box).contains { $0.state == .working } }
        _ = try fire(box, Self.ends)
        try pass(box, 30); #expect(isHeld())
        for event in [Self.before, Self.after, Self.ends] { _ = try fire(box, event); #expect(isHeld()) }
        try pass(box, 29); #expect(isHeld())
        try pass(box, 1.1)
        for _ in 0..<5 {
            for event in [Self.before, Self.after, Self.ends] { _ = try fire(box, event); #expect(!isHeld(), "an hour is over") }
            try pass(box, 30)
        }
        // Anything the user writes at another time is work again. What runs after the reply may be new, so it gets its hour too.
        try pass(box, 20); _ = try fire(box, Self.before); #expect(isHeld())
        try pass(box, 10); _ = try fire(box, Self.after); #expect(isHeld())
        _ = try fire(box, Self.ends); #expect(isHeld())
        try pass(box, 59); #expect(isHeld())
        try pass(box, 2); #expect(!isHeld(), "an hour is over, also if Antigravity never wakes it")
        _ = try fire(box, Self.before); _ = try fire(box, Self.stop("\"fullyIdle\": true,")); #expect(!isHeld())
    }

    /// The half hour may bring real work: the build is done, and Antigravity goes on with the next step.
    @Test func aWokenChatThatGoesOnWorks() throws {
        let box = try connected(); defer { box.remove() }
        func isHeld() -> Bool { sessions(box).contains { $0.state == .working } }
        _ = try fire(box, Self.ends)
        for _ in 0..<2 { try pass(box, 30); for event in [Self.before, Self.ends] { _ = try fire(box, event) } }
        try pass(box, 30); _ = try fire(box, Self.before); #expect(!isHeld())
        try pass(box, 4); _ = try fire(box, Self.after); #expect(!isHeld())
        try pass(box, 2); _ = try fire(box, Self.before); #expect(isHeld())
        _ = try fire(box, Self.ends); #expect(isHeld())
    }

    /// Someone chose to keep the Mac awake for 30 minutes after a reply. Each wake must not begin them again.
    @Test(arguments: [5.0, 30]) func theWaitAfterAForgottenServerEnds(grace: Double) throws {
        let box = try connected(); defer { box.remove() }
        var settings = YawnSettings(); settings.graceMinutes = grace
        func isHeld(_ minutes: Double) -> Bool {
            if case .hold = decide(sessions: sessions(box, after: minutes * 60), phoneSeen: nil, mac: .init(lidClosedSince: .distantPast, lidIsOpen: false, onBattery: true),
                                   settings: settings, now: Date() + minutes * 60) { true } else { false }
        }
        _ = try fire(box, Self.ends)
        for _ in 0..<2 { try pass(box, 30); for event in [Self.before, Self.ends] { _ = try fire(box, event) } }
        #expect(isHeld(grace - 1) && !isHeld(grace + 1))
        for _ in 0..<6 {
            try pass(box, 30)
            for event in [Self.before, Self.after, Self.ends] { _ = try fire(box, event); #expect(!isHeld(0.1)) }
        }
    }

    /// Nobody forgot a training that has the processor busy after an hour.
    @Test func hardWorkInTheBackgroundGoesOn() {
        let clock = Clock.read()
        func works(_ minutes: Double, hard: Bool) -> Bool {
            var last = event("Stop"); last.goesOn = true; last.goesOnSince = last.awake - minutes * 60
            return Antigravity.sessions([last], clock, isRunning: { _, _ in true }, runsCommand: { _, _, isHard in isHard && hard }).map(\.state) == [.working]
        }
        #expect(works(50, hard: false) && !works(70, hard: false) && works(70, hard: true))
    }

    /// Since 1.5.26 Antigravity no longer wakes such a chat every half hour, so nothing is heard until the build is done.
    @Test func aBuildInTheBackgroundCountsWithoutNews() throws {
        let box = try connected(); defer { box.remove() }
        _ = try fire(box, Self.ends)
        var last = try #require(AgentEvent.read(from: box.paths.events).first?.event)
        last.pid = 7; last.started = 5
        func works(_ minutes: Double, hard: Bool, isRunning: Bool = true) -> Bool {
            var later = Clock.read()
            later.now.awake += minutes * 60; later.now.total += minutes * 60; later.now.time += minutes * 60
            return Antigravity.sessions([last], later, isRunning: { _, _ in isRunning }, runsCommand: { _, _, isHard in isHard && hard }).contains { $0.state == .working }
        }
        #expect(works(34, hard: false) && works(36, hard: false) && works(59, hard: false))
        #expect(!works(61, hard: false) && !works(600, hard: false), "a forgotten server")
        #expect(works(36, hard: true) && works(61, hard: true) && works(300, hard: true), "a long build")
        #expect(!works(36, hard: true, isRunning: false))
    }

    /// `agy` ends with its window, and the usual wait goes on. Nobody can answer it any more.
    @Test func closedAfterTheReply() {
        let clock = Clock.read(), left = Antigravity.sessions([event("Stop")], clock) { _, _ in false }
        #expect(left.map(\.hasEnded) == [true])
        #expect(decide(sessions: left, phoneSeen: nil, mac: .init(lidClosedSince: .distantPast), settings: .init(), now: Date()) == .hold(.agentEnded))
        #expect(Antigravity.sessions([event("Stop")], clock) { _, _ in true }.map(\.hasEnded) == [false])
        var goesOn = event("Stop"); goesOn.goesOn = true
        #expect(Antigravity.sessions([goesOn], clock) { _, _ in false }.isEmpty, "what it left running ended with it")
    }

    /// Each subagent is a chat of its own, and one that is done says nothing about the others.
    @Test func subagentsCountEach() throws {
        let box = try connected(); defer { box.remove() }
        _ = try fire(box, Self.json("PreInvocation", chat: "sub"))
        _ = try fire(box, Self.stop("\"fullyIdle\": false,"))
        #expect(sessions(box).map(\.state) == [.working, .working])
        _ = try fire(box, Self.json("Stop", chat: "sub", "\"fullyIdle\": true,"))
        #expect(sessions(box).map(\.state) == [.working, .waitingForUser])
    }

    private func event(_ name: String, boot: String = Clock.read().boot, pid: pid_t? = 7) -> AgentEvent {
        let now = Clock.read().now
        return AgentEvent(agent: .antigravity, session: "a", event: name, time: now.time - 1, total: now.total - 1, awake: now.awake - 1, boot: boot, pid: pid, started: pid.map { _ in 5 })
    }

    @Test func aProgramThatIsGoneDoesNothing() {
        let clock = Clock.read()
        #expect(Antigravity.sessions([event("PreInvocation")], clock) { _, _ in false }.isEmpty)
        #expect(Antigravity.sessions([event("PreInvocation")], clock) { pid, started in pid == 7 && started == 5 }.count == 1)
        #expect(Antigravity.sessions([event("PreInvocation", pid: nil)], clock) { _, _ in false }.count == 1, "nobody knows, so only the time counts")
        #expect(Antigravity.sessions([event("PreInvocation", boot: "before the restart")], clock) { _, _ in true }.isEmpty)
        let me = getpid()
        #expect(!ProcessSnapshot.isRunning(me, 5) && !ProcessSnapshot.isRunning(-1, 5))
    }

    /// The monitor reads the clock, then the list of programs, and then the events. One that comes in between is a little newer.
    @Test func newsDuringALookIsNotLost() {
        var clock = Clock.read()
        clock.now.awake -= 1.2; clock.now.total -= 1.2; clock.now.time -= 1.2
        #expect(Antigravity.sessions([event("PreInvocation")], clock) { _, _ in true }.map(\.state) == [.working])
        #expect(Antigravity.sessions([event("Stop")], clock) { _, _ in true }.map(\.state) == [.waitingForUser])
    }

    /// The other two agents don't notice it, and it leaves nothing but its event.
    @Test func reportsItBesideTheOthers() async throws {
        let box = try connected(); defer { box.remove() }
        func save(_ event: AgentEvent, _ name: String) throws { try JSONEncoder().encode(event).write(to: box.paths.events.appending(path: name)) }
        for folder in [box.paths.events, box.paths.claude] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try box.hooks.install(for: .claude)
        try save(event("PreInvocation", pid: nil), "antigravity_a_last.json")
        var claude = event("UserPromptSubmit"); claude.agent = .claude
        try save(claude, "claude_a_UserPromptSubmit.json")
        var monitor = AgentMonitor(paths: box.paths, pace: .init(report: 9999), hooksWork: { _ in true }, processes: { [AgentProcess(agent: .claude, pid: 7, started: 5)] })
        monitor.note = box.hooks.note
        var updates = monitor.sessions().makeAsyncIterator()
        #expect(await updates.next()?.map(\.id) == ["claude-a", "antigravity-a"])
        #expect(!box.has(box.paths.heard(.antigravity)))
        try box.agent.turnOff()
        #expect(await updates.next()?.map(\.id) == ["claude-a"], "off is off at once")
    }
}
