import Foundation
import Testing
import YawnCore
@testable import Yawn
@testable import YawnAgents
@testable import YawnLink

/// Removing takes back everything in the home folder, byte for byte: connected to all agents, with the iPhone, and used.
/// Everything that writes there is the real thing, except Codex's own program and the helper.
@MainActor @Test func removingLeavesTheHomeFolderAsItWas() async throws {
    let files = FileManager.default, home = files.temporaryDirectory.appending(path: "yawn-remove-test-\(UUID())").resolvingSymlinksInPath()
    defer { try? files.removeItem(at: home) }
    let paths = AgentPaths(claude: home.appending(path: ".claude"), codex: home.appending(path: ".codex"),
                           yawn: home.appending(path: "Library/Application Support/Yawn"), home: home,
                           newer: [.antigravity: home.appending(path: ".gemini"), .grok: home.appending(path: ".grok"), .opencode: home.appending(path: ".config/opencode")],
                           grokApp: home.appending(path: ".cursor"))
    let shortcuts = home.appending(path: "Shortcuts"), program = home.appending(path: "YawnHook"), config = paths.codex.appending(path: "config.toml")
    func write(_ text: String, _ file: URL) throws {
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    try write("program", program)
    try write("{\n  \"model\": \"opus\",\n  \"hooks\": { \"Stop\": [ { \"hooks\": [ { \"type\": \"command\", \"command\": \"say done\" } ] } ] }\n}\n", paths.settings(.claude))
    try write("{ \"mine\": { \"Stop\": [{ \"command\": \"say done\" }] } }", home.appending(path: ".gemini/config/hooks.json"))
    try write("{ \"model\": \"a\" }", home.appending(path: ".config/opencode/opencode.json"))
    try write("[ui]\n", home.appending(path: ".grok/config.toml"))
    try write("{\n  \"version\": 1,\n  \"hooks\": {\n    \"stop\": [{ \"command\": \"say done\" }]\n  }\n}\n", home.appending(path: ".cursor/hooks.json"))
    try write("{}", home.appending(path: ".claude-work/settings.json"))      // a second account
    try write("{}", home.appending(path: ".claude-work/.claude.json"))
    try write("{}", home.appending(path: ".claude-work/projects/a.json"))
    try write("model = \"gpt\"\n", config)
    try write("mine", paths.codex.appending(path: "plugins/cache/other/file"))
    try write("mine", shortcuts.appending(path: "notes.txt"))
    try files.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)

    /// Every file and folder, with what is in it.
    func everything() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try files.subpathsOfDirectory(atPath: home.path) { found[path] = files.contents(atPath: home.appending(path: path).path) ?? Data() }
        return found
    }
    let before = try everything()

    // Adds what Codex's own program adds.
    var hooks = HookInstaller(paths: paths, program: program) { arguments in
        let copy = paths.codex.appending(path: "plugins/cache/yawn/yawn")
        var toml = try String(contentsOf: config, encoding: .utf8)
        switch arguments[1] {
        case "add":
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: paths.yawn.appending(path: "codex-plugin/yawn"), to: copy.appending(path: "1.0.0"))
            toml += "\n[plugins.\"yawn@yawn\"]\nenabled = true\n"
        case "marketplace" where arguments[2] == "add": toml += "\n[marketplaces.yawn]\nsource = \"\(arguments[3])\"\n"
        default: throw HookError.codexTooOld        // gone by now, so Yawn has to take out everything itself
        }
        try Data(toml.utf8).write(to: config)
    }
    hooks.claudeCode = { AgentVersion(3, 0, 0) }
    let link = try PhoneLink(relay: URL(string: "http://127.0.0.1:9")!, pairingFolder: shortcuts, supportFolder: paths.yawn)
    var forgot = false, trashed = false, quit = false
    let app = Controller(Pieces(agents: QuietMac(), hooks: hooks, installedAgents: { [.claude: .app, .codex: .app] }, sensors: QuietMac(), blocker: WorkingHelper(),
                                phone: (link, URL(filePath: "/")), login: PretendLogin(), folder: paths.yawn, sleepIsOff: { false }, open: { _ in },
                                forgetPreferences: { forgot = true }, trashYawn: { trashed = true }, quit: { quit = true }))
    await app.run(.claude)
    for agent in hooks.newer.values { try agent.turnOn() }
    try await link.pair()       // through setup, the keys would go again without a press
    let codex = Task { await app.run(.codex) }      // waits for the user
    let codexNote = paths.codex.appending(path: ".hook-trust/" + CodexPlugin.note(for: config.path))
    for _ in 0..<500 where !hooks.pluginIsThere(paths) {
        try await Task.sleep(for: .milliseconds(10))
    }
    codex.cancel()
    await codex.value
    // What comes later: events, the approval and Codex's note about it.
    try write("{}", paths.yawn.appending(path: "agents.json"))
    try write("{}", paths.events.appending(path: "claude_1_Stop.json"))
    try write(try String(contentsOf: config, encoding: .utf8) + "\n[hooks.state.\"yawn@yawn:hooks/hooks.json:stop:0:0\"]\ntrusted_hash = \"sha256:1\"\n", config)
    try write("{}", codexNote)
    app.finishSetup()
    app.settings.batteryFloor = 30
    app.settings.theme = .dark
    let during = try everything()
    for path in [".claude/settings.json", ".gemini/config/hooks.json", ".cursor/hooks.json", ".claude-work/settings.json", ".codex/config.toml"] { #expect(during[path] != before[path], "\(path)") }
    let added = ["state.json", "iphone.json", "app", "bin/yawn-hook", "events/claude_1_Stop.json"].map { "Library/Application Support/Yawn/" + $0 }
    for path in added + ["Shortcuts/yawn-pairing.json", ".config/opencode/plugins/yawn.js", ".grok/hooks/yawn.json"] { #expect(during[path] != nil, "\(path)") }
    #expect(String(decoding: during[added[0]] ?? Data(), as: UTF8.self).contains(#""theme":"dark""#))

    await app.remove()
    #expect(app.removal == .done("Now delete the Wake Mac shortcut on your iPhone.") && forgot && trashed && !quit)
    app.quit()
    await app.stop()
    #expect(quit)
    let after = try everything()
    #expect(Set(after.keys).symmetricDifference(before.keys).sorted() == [".codex/.hook-trust"], "only the folder that Codex makes itself")
    for (path, content) in before { #expect(after[path] == content, "\(path)") }
}

private extension HookInstaller {
    func pluginIsThere(_ paths: AgentPaths) -> Bool { FileManager.default.fileExists(atPath: paths.codex.appending(path: "plugins/cache/yawn/yawn/1.0.0/hooks/hooks.json").path) }
}
