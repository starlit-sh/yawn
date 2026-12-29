import Foundation
import YawnCore

/// The folders of Claude Code, Codex and Yawn, in which this module writes. Tests use a temporary folder for all three.
public struct AgentPaths: Sendable, Equatable {
    public var claude, codex, yawn: URL
    /// Where Yawn looks for more folders of Claude Code, such as `~/.claude-work`. Nil if only `claude` counts.
    var home: URL?
    /// The folder of each of the newer agents. Yawn has nothing to do with one that is missing here.
    var newer: [AgentKind: URL]
    /// The folder of Grok Build's app. The one in `newer` is that of its Terminal program.
    var grokApp: URL?

    public init(claude: URL, codex: URL, yawn: URL, home: URL? = nil, newer: [AgentKind: URL] = [:], grokApp: URL? = nil) {
        self.claude = claude; self.codex = codex; self.yawn = yawn; self.home = home; self.newer = newer; self.grokApp = grokApp
    }

    /// Uses the folders set in CLAUDE_CONFIG_DIR, CODEX_HOME, GROK_HOME and XDG_CONFIG_HOME. Yawn doesn't see these variables if they are only set in a shell
    /// profile and Yawn was opened from Finder. Then this returns the usual folders.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        func folder(_ variable: String, _ usual: String) -> URL {
            guard let custom = environment[variable], custom.hasPrefix("/") else { return home.appending(path: usual) }
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return AgentPaths(claude: folder("CLAUDE_CONFIG_DIR", ".claude"), codex: folder("CODEX_HOME", ".codex"), yawn: usualYawn, home: home,
                          newer: [.antigravity: home.appending(path: ".gemini"), .grok: folder("GROK_HOME", ".grok"), .opencode: folder("XDG_CONFIG_HOME", ".config").appending(path: "opencode")],
                          grokApp: home.appending(path: ".cursor"))
    }

    /// Yawn's folder. YawnHook writes to `events` in it, unless the hook's command names another folder.
    static let usualYawn = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Yawn")

    var events: URL { yawn.appending(path: "events") }
    /// The copy of YawnHook that the agents run. It is outside the app, so the command in their settings stays the same if Yawn
    /// is moved or updated. Codex would ask the user to approve a changed command again.
    var hook: URL { yawn.appending(path: "bin/yawn-hook") }
    /// A file with the path of a program inside Yawn's app. If there is nothing at that path any more, YawnHook does nothing.
    var app: URL { yawn.appending(path: "app") }
    /// A file that lists the entries Yawn added to an agent's settings. The one for `~/.claude-work` is called
    /// hooks-claude.claude-work.json.
    func record(_ agent: AgentKind) -> URL {
        let name = folder(agent).lastPathComponent, isAnother = agent == .claude && name.hasPrefix(".claude") && name != ".claude"
        return yawn.appending(path: "hooks-\(agent.rawValue)\(isAnother ? name : "").json")
    }

    /// Whether an agent's events arrive: "yes" once one did, "no" if it works without any.
    func heard(_ agent: AgentKind) -> URL { yawn.appending(path: "heard-\(agent.rawValue)") }

    /// A file with the oldest version that a Claude Code in Terminal reported in the last days, or "unknown". See
    /// `HookInstaller.note`.
    var claudeVersion: URL { yawn.appending(path: "claude-version") }

    func noteApp(_ program: URL) {
        try? FileManager.default.createDirectory(at: yawn, withIntermediateDirectories: true)
        try? Data(program.path.utf8).write(to: app, options: .atomic)
    }

    func folder(_ agent: AgentKind) -> URL { agent == .claude ? claude : codex }
    func settings(_ agent: AgentKind) -> URL {
        folder(agent).appending(path: agent == .claude ? "settings.json" : "hooks.json")
    }
}
