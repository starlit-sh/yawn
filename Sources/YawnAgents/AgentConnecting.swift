import Foundation

/// An agent whose connection is a type of its own. Everything here reads or changes files.
///
/// To add one, write a type like `OpenCode`. Then add it to `AgentKind`, to `SetupStep`, to `AgentPaths.standard`, to
/// `HookInstaller.newer`, and its sessions to `AgentMonitor`. YawnHook has to understand what it sends.
public protocol AgentConnecting: Sendable {
    /// Whether it's on this Mac, or something of Yawn's is left from when it was.
    var isFound: Bool { get }
    /// Whether it was opened on this Mac before. Until then it has no folder, and `turnOn` makes that.
    var isOpened: Bool { get }
    /// Whether Yawn is connected to it.
    var isOn: Bool { get }
    /// Whether anything of Yawn's is in its settings, even if that doesn't work.
    var isThere: Bool { get }
    func turnOn() throws
    func turnOff() throws
    /// Brings what an earlier Yawn wrote up to date. Changes nothing if it isn't on.
    func refresh()
}

/// How long one of the newer agents counts as working if nothing says that it's done.
enum AgentLimits {
    /// A chat without news. The agent may hang, or the last event got lost. Nothing tells that apart from a long answer.
    static let patience: TimeInterval = 900
    /// A command that the chat waits for, and what goes on in the background after a reply. Longer only if it keeps the
    /// processor busy, because a forgotten server can look just the same.
    static let longest: TimeInterval = 3600
}

/// What the newer agents share with the other agents.
struct AgentTools: Sendable {
    let paths: AgentPaths
    let finder: AgentFinder
    let installProgram: @Sendable () throws -> Void
    /// Deletes YawnHook if no agent needs it any more.
    let removeProgram: @Sendable () -> Void
    let save: @Sendable (_ new: Data, _ file: URL, _ old: Data) throws -> Void

    /// Runs YawnHook with these words, and prints nothing. If YawnHook is gone, the agent must not notice.
    func command(_ words: String) -> String {
        func quote(_ text: String) -> String { "'" + text.replacing("'", with: "'\\''") + "'" }
        let hook = quote(paths.hook.path), events = paths.yawn == AgentPaths.usualYawn ? "" : " " + quote(paths.events.path)
        return "if [ -x \(hook) ]; then \(hook) \(words)\(events); else cat >/dev/null; fi"
    }

    /// Makes a folder that the agent would make at its first start, and returns what wasn't there before, the innermost first.
    /// Agents keep their sign-in in there, so nobody else may look inside.
    func makeFolder(_ folder: URL) throws -> [String] {
        var missing: [URL] = [], next = folder
        while !FileManager.default.fileExists(atPath: next.path), next.path != "/" { missing.append(next); next.deleteLastPathComponent() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return missing.map(\.path)
    }

    /// Only those that are empty. By now the agent may use them.
    func removeFolders(_ made: [String]?) { made?.forEach { rmdir($0) } }

    /// What it did last no longer counts.
    func forgetEvents(of agent: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: paths.events.path)) ?? [] where name.hasPrefix("\(agent)_") {
            try? FileManager.default.removeItem(at: paths.events.appending(path: name))
        }
    }
}
