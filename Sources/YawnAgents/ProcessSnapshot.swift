import Foundation
import YawnCore

/// A running Claude Code or Codex.
struct AgentProcess: Equatable {
    struct Command: Equatable {
        var pid: pid_t
        /// Seconds the Mac had been awake, like `Moment.awake`, because the clock may be set between a prompt and its command.
        var started: TimeInterval
        /// For the command and everything it started: the CPU seconds, whether one of them listens on a port, and when one last
        /// wrote to its terminal or output file. The CPU seconds include programs that have ended, or a script that runs many
        /// short programs would look idle.
        var cpu: TimeInterval
        var listens: Bool
        var output: TimeInterval?
        /// Changes when one of them reads or writes a file, or a program it started ends. A copy, a script or a loop that asks
        /// for news does one of these, however little CPU it takes. A program that only looks for changed files does none.
        var steps: UInt64 = 0
        /// Whether one of them has a TCP connection, so it may be sending or receiving something.
        var isConnected = false
        /// Whether its shell is gone, as after `nohup … &`. macOS doesn't keep who started such a program, so it is listed with every
        /// Claude Code that may have, see `SessionTracker.adopt`.
        var isDetached = false
        /// Whether it is a part of the ChatGPT app that lets a chat in the cloud use this Mac's apps and browser. The app starts it as
        /// it starts a command, but keeps it running for as long as it is connected, also when no chat does anything. Its `steps`
        /// also change when any command of that chat ends, however short.
        var isHelper = false
    }
    var agent: AgentKind
    var pid: pid_t, parent: pid_t = 0
    var started: TimeInterval
    var cpu: TimeInterval = 0
    var commands: [Command] = []
    /// When Claude Code last wrote to its terminal. While it works it draws there every second, even if the model hasn't answered
    /// yet. Nil for Codex, without a terminal, and with `claude -p`, which only prints the answer at the end.
    var drew: TimeInterval?
    /// What the process does for its agent:
    /// - `worker` does the work itself: Claude Code, the Codex of the ChatGPT app, `codex exec` and `codex --no-daemon`.
    /// - `server` is what Codex in Terminal starts in the background. It does all the work.
    /// - `window` is the Codex in the Terminal window, which only shows that work.
    /// - `doorman` doesn't work itself. `claude remote-control` waits for the user's phone and starts a program of its own for
    ///   each chat. So does `claude daemon`, which keeps running after `claude --bg`. `claude agents` only shows a list of those
    ///   chats. All three keep asking for news, which takes enough CPU to look like work.
    /// - `hand` runs commands for ChatGPT or Grok Bot while they work in the cloud. No events come from that.
    /// Other programs of the agents may also stay open without a chat: MCP servers, sign-in, lists of old chats, Codex's servers.
    /// They only wait, and stay below `busyAgent` even on slow cores.
    enum Role { case worker, server, window, doorman, hand }
    var role = Role.worker
    /// Whether the process ignores the user's settings. Then it runs none of Yawn's hooks and sends no events.
    var hasOwnSettings = false
}

enum ProcessSnapshot {
    static func now() -> [AgentProcess] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var agents: [AgentProcess] = [], children: [pid_t: [pid_t]] = [:]
        for pid in pids.prefix(Int(max(0, count))) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { continue }
            let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6, parent = pid_t(info.pbi_ppid)
            children[parent, default: []].append(pid)
            let path = path(of: pid)
            if let agent = agent(at: path) {
                agents.append(AgentProcess(agent: agent, pid: pid, parent: parent, started: started, cpu: cpu(of: pid),
                                           drew: agent == .claude ? drew(pid) : nil, role: agent == .codex ? codexRole(pid) : claudeRole(pid),
                                           hasOwnSettings: withArguments(of: pid) { hasOwnSettings(path, in: $0) } ?? false))
            } else if isGrokBot(path) {
                // The app's windows are busy without any work, so its CPU seconds stay out of this.
                agents.append(AgentProcess(agent: .grokBot, pid: pid, parent: parent, started: started, role: .hand))
            }
        }
        let known = Set(agents.map(\.pid)), now = Clock.read().now.awake
        for i in agents.indices {
            for child in children[agents[i].pid] ?? [] {
                // Both agents start each command in a process session of its own (`setsid`). MCP servers and helpers stay in the
                // agent's session. A child that is less than a second old is most likely a hook, not a command.
                guard getsid(child) == child, !known.contains(child), let started = started(child), now - started > 1,
                      // Claude Code keeps Git's file watcher running, which looks just like a command.
                      !hasArgument("fsmonitor--daemon", child),
                      agents[i].agent != .grokBot || isGrokBotCommand(path(of: child), child) else { continue }
                var command = command(child, started, children)
                if agents[i].agent == .codex, agents[i].role == .hand, isPart(path(of: child), ofAppWith: path(of: agents[i].pid)) {
                    command.isHelper = true
                    command.steps &+= ended(agents[i].pid)
                }
                agents[i].commands.append(command)
            }
        }
        // Codex ends such programs together with their shell, so this is only for Claude Code.
        let all = Set(pids.prefix(Int(max(0, count)))), claudes = agents.indices.filter { agents[$0].agent == .claude && agents[$0].role == .worker }
        for child in claudes.isEmpty ? [] : children[1] ?? [] {
            guard isDetached(child, living: all), !known.contains(child), let started = started(child), now - started > 1,
                  !hasArgument("fsmonitor--daemon", child) else { continue }
            let group = group(of: child)
            let possible = claudes.filter { Self.started(agents[$0].pid) ?? .infinity < started && Self.group(of: agents[$0].pid) == group }
            guard !possible.isEmpty else { continue }
            let command = command(child, started, children, isDetached: true)
            for i in possible { agents[i].commands.append(command) }
        }
        return agents
    }

    /// A command with everything it started.
    private static func command(_ pid: pid_t, _ started: TimeInterval, _ children: [pid_t: [pid_t]], isDetached: Bool = false) -> AgentProcess.Command {
        var family = [pid], next = 0
        while next < family.count { family += children[family[next]] ?? []; next += 1 }
        return .init(pid: pid, started: started, cpu: family.reduce(0) { $0 + cpu(of: $1, withEnded: true) },
                     listens: family.contains(where: listens), output: family.compactMap(output).max(),
                     steps: family.reduce(0) { $0 &+ steps(of: $1) }, isConnected: family.contains(where: isConnected), isDetached: isDetached)
    }

    /// A command that was seen before, whoever its parent is now. Nil if it has ended, also if its number belongs to another process.
    static func again(_ pid: pid_t, _ started: TimeInterval) -> AgentProcess.Command? {
        Self.started(pid) == started ? command(pid, started, children()) : nil
    }

    /// For a program whose parent is launchd. One that a shell started with `&` goes on when the shell ends, and stays in the shell's
    /// process session. `living` are all processes. macOS doesn't use a session's number for another process while the session
    /// has any.
    static func isDetached(_ pid: pid_t, living: Set<pid_t>) -> Bool {
        let session = getsid(pid)
        return session > 1 && session != pid && !living.contains(session)
    }

    /// macOS puts an app and everything it starts into one group, its coalition, also when a shell in between ends. So this tells a
    /// program that Claude Code left running from a part of another app that was opened in the meantime. The number 20 isn't in Apple's
    /// headers. If macOS ever stops answering, all programs have the same group, 0.
    static func group(of pid: pid_t) -> UInt64 {
        let coalitionInfo: Int32 = 20
        var ids = [UInt64](repeating: 0, count: 5)          // the group, one for its role, and three that are reserved
        let size = Int32(ids.count * MemoryLayout<UInt64>.size)
        return proc_pidinfo(pid, coalitionInfo, 0, &ids, size) == size ? ids[0] : 0
    }

    /// Whether a command runs that one of the newer agents has started since then. Nobody knows which programs below it are commands, so this
    /// leaves out the agents' own parts. `hard` is for one that has run for very long, see `isWorking`.
    static func runsCommand(_ pid: pid_t, since: TimeInterval, hard: Bool = false) -> Bool {
        let children = children()
        func hasCommand(_ pid: pid_t) -> Bool {
            (children[pid] ?? []).contains { child in
                let path = path(of: child)
                guard let started = started(child), started > since, !path.hasSuffix("/agy"), !path.lowercased().contains("antigravity"), !isGrok(path), !isGrokApp(path) else { return hasCommand(child) }
                return isWorking(child, since: started, children, hard: hard)
            }
        }
        return hasCommand(pid)
    }

    /// Whether a command that OpenCode told about still works. It started before that, so a later one is another with the same
    /// number. One that is over counts too, because OpenCode says so in a moment and goes on with what came out. Any that runs
    /// counts, and only a server has to be busy. At the start nobody can tell yet whether it is one.
    static func isWorking(_ pid: pid_t, toldAt: TimeInterval, hard: Bool = false, isNew: TimeInterval = 60) -> Bool {
        guard let started = started(pid), started < toldAt + 1 else { return !hard }
        return Clock.read().now.awake - started < isNew || isWorking(pid, since: started, children(), hard: hard, isCommand: true)
    }

    /// Everybody's children, as far as they are this user's.
    private static func children() -> [pid_t: [pid_t]] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64), children: [pid_t: [pid_t]] = [:]
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        for pid in pids.prefix(Int(max(0, count))) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() { children[pid_t(info.pbi_ppid), default: []].append(pid) }
        }
        return children
    }

    /// Whether a program and everything it started do something, judged by all the time since it started. One that waits for
    /// connections is a server, which has to be busy. So does one that should be `hard` at work. For any other it is enough that
    /// it has a connection, as a download does, or that it is a shell with a command, for which it waits. What is left are helpers
    /// that only wait to be asked and empty terminals, unless it surely `isCommand`.
    private static func isWorking(_ pid: pid_t, since started: TimeInterval, _ children: [pid_t: [pid_t]], hard: Bool, isCommand: Bool = false) -> Bool {
        var family = [pid], next = 0
        while next < family.count { family += children[family[next]] ?? []; next += 1 }
        let share = family.reduce(0) { $0 + cpu(of: $1, withEnded: true) } / max(1, Clock.read().now.awake - started)
        if hard || family.contains(where: listens) { return share > 0.1 }
        func waits(_ pid: pid_t) -> Bool { children[pid] != nil && ["/sh", "/bash", "/zsh", "/dash", "/fish"].contains(where: path(of: pid).hasSuffix) }
        return isCommand || share > 0.01 || family.contains { isConnected($0) || waits($0) }
    }

    /// Whether that process is still there, and not a later one with the same number.
    static func isRunning(_ pid: pid_t, _ started: TimeInterval) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size
            && abs(Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6 - started) < 0.001
    }

    /// Whether a program is inside the same app as an agent. An app may contain others, so the outermost one counts.
    static func isPart(_ program: String, ofAppWith agent: String) -> Bool {
        agent.range(of: ".app/").map { program.hasPrefix(agent[..<$0.upperBound]) } ?? false
    }

    /// Which agent the program at this path is, if any. YawnHook has the same test, so change both.
    static func agent(at path: String) -> AgentKind? {
        // The program of the Claude app is called "Claude", with a capital C, and doesn't count. Claude Code's own installer
        // names the program after its version, and npm names it claude.exe, on a Mac too. Nix puts a script in the program's
        // place and renames the program to .claude-wrapped or .codex-wrapped.
        if ["/claude", "/claude.exe", "/.claude-wrapped"].contains(where: path.hasSuffix) || path.contains("/claude/versions/") { return .claude }
        return ["/codex", "/.codex-wrapped"].contains(where: path.hasSuffix) ? .codex : nil
    }

    /// Its installer calls the program grok-macos-aarch64 or the like, and `grok` is only a link. YawnHook has the same test.
    static func isGrok(_ path: String) -> Bool {
        path.split(separator: "/").last?.hasPrefix("grok") == true || ["/.grok/bin/", "/.grok/downloads/"].contains(where: path.contains)
    }

    /// Its app, which updates may leave with the old name, and the program that works on this Mac for a chat in the cloud.
    static func isGrokApp(_ path: String) -> Bool { ["/Grok Build.app/", "/Cursor.app/", "/cursor-agent/"].contains(where: path.contains) }

    /// Any part of Grok Bot's app. Which one runs the commands has changed before.
    static func isGrokBot(_ path: String) -> Bool { path.contains("/Grok Bot.app/") && !path.hasSuffix("/cursorsandbox") }

    /// Whether what Grok Bot's app started is a command. Each gets a shell of its own, which ends with it. The app starts its helper and
    /// the user's MCP servers in the same way, but those only wait. It has a program that keeps a shell in a sandbox, and MCP servers too.
    /// `COMMAND_EXIT_CODE` is in the script that the app gives to every shell for a command.
    static func isGrokBotCommand(_ path: String, _ pid: pid_t) -> Bool {
        ["/zsh", "/bash", "/sh"].contains(where: path.hasSuffix) || path.hasSuffix("/cursorsandbox") && hasArgument("COMMAND_EXIT_CODE", pid)
    }

    private static func path(of pid: pid_t) -> String {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
        // An update may delete the program's file while it runs. Then macOS only has the path in the block with the program's
        // arguments.
        return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : withArguments(of: pid, path(in:)) ?? ""
    }

    /// If in doubt it is a worker, whose work always counts.
    private static func codexRole(_ pid: pid_t) -> AgentProcess.Role { withArguments(of: pid, codexRole(in:)) ?? .worker }

    /// The prompt may contain the same words: `codex "review my code"` is a window.
    static func codexRole(in block: UnsafeRawBufferPointer) -> AgentProcess.Role {
        // The user chooses the names of profiles and folders, so they may be the same as a command.
        func isCodex(_ commands: String...) -> Bool { isCommand(commands, in: block, notAfter: ["-p", "--profile", "-C", "--cd", "--add-dir"]) }
        if isCodex("app-server") { return hasArgument("--listen", in: block) ? .server : .worker }
        if isCodex("exec-server") { return .hand }
        let hasNoServer = hasArgument(in: block) { $1.elementsEqual("--no-daemon".utf8) }
        return hasNoServer || isCodex("exec", "e", "review", "mcp-server") ? .worker : .window      // `e` is short for `exec`
    }

    /// The first five are names of the same command, `claude remote-control`. The option `claude --remote-control` starts a
    /// normal chat.
    private static func claudeRole(_ pid: pid_t) -> AgentProcess.Role {
        withArguments(of: pid) { block in
            isCommand(["remote-control", "rc", "remote", "sync", "bridge", "daemon", "agents"], in: block) ? .doorman : .worker
        } ?? .worker
    }

    /// Xcode has its own copies of both agents, each with a settings folder of its own. Other programs, and scripts, can start
    /// Claude Code with options that leave out the user's settings.
    static func hasOwnSettings(_ path: String, in block: UnsafeRawBufferPointer) -> Bool {
        var next = false        // true right after `--setting-sources`: its value may come after a space or after `=`
        return path.contains("/Xcode/") || hasArgument(in: block) { _, one in
            let name = "--setting-sources", value = next ? one[...] : one.starts(with: (name + "=").utf8) ? one.dropFirst(name.utf8.count + 1) : nil
            next = one.elementsEqual(name.utf8)
            return ["--bare", "--safe-mode"].contains { one.elementsEqual($0.utf8) }
                || value.map { !$0.split(separator: UInt8(ascii: ",")).contains { $0.elementsEqual("user".utf8) } } ?? false
        }
    }

    /// `withEnded` adds the children it waited for until they ended.
    static func cpu(of pid: pid_t, withEnded: Bool = false) -> TimeInterval {
        guard let info = usage(of: pid) else { return 0 }
        return seconds(info.ri_user_time + info.ri_system_time + (withEnded ? info.ri_child_user_time + info.ri_child_system_time : 0))
    }

    /// See `Command.steps`. The position in each open file is part of the sum because macOS doesn't count it as reading from the
    /// disk if the content is still in memory.
    static func steps(of pid: pid_t) -> UInt64 {
        let places = files(of: pid).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }.reduce(UInt64(0)) { sum, file in
            var info = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size,
                  info.pvi.vi_stat.vst_mode & S_IFMT == S_IFREG else { return sum }     // only files, because a file watcher keeps opening folders
            return sum &+ UInt64(bitPattern: Int64(info.pfi.fi_offset))
        }
        guard let info = usage(of: pid) else { return places }
        return places &+ info.ri_logical_writes &+ info.ri_diskio_bytesread &+ info.ri_child_user_time &+ info.ri_child_system_time
    }

    /// Changes when a program that this one started ends.
    static func ended(_ pid: pid_t) -> UInt64 { usage(of: pid).map { $0.ri_child_user_time &+ $0.ri_child_system_time } ?? 0 }

    /// See `Command.started`. Nil if it is gone.
    static func started(_ pid: pid_t) -> TimeInterval? { usage(of: pid).map { seconds($0.ri_proc_start_abstime) } }

    private static func usage(of pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info : nil
    }

    /// From the unit macOS counts in, which stands still during sleep.
    private static func seconds(_ ticks: UInt64) -> TimeInterval {
        var base = mach_timebase_info()
        guard mach_timebase_info(&base) == KERN_SUCCESS else { return 0 }
        return Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9
    }

    /// Whether it waits for TCP connections, as a dev server does.
    static func listens(_ pid: pid_t) -> Bool { hasSocket(pid, in: TSI_S_LISTEN) }
    static func isConnected(_ pid: pid_t) -> Bool { hasSocket(pid, in: TSI_S_ESTABLISHED) }

    private static func hasSocket(_ pid: pid_t, in state: Int32) -> Bool {
        files(of: pid).contains { file in
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            return proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size
                && info.psi.soi_kind == Int32(SOCKINFO_TCP) && info.psi.soi_proto.pri_tcp.tcpsi_state == state
        }
    }

    private static func files(of pid: pid_t) -> ArraySlice<proc_fdinfo> {
        let entry = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(max(0, proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))) / entry)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * entry))
        return files.prefix(Int(max(0, used)) / entry)
    }

    /// When the process last wrote to the terminal or file its output goes to. Nil for anything else, such as a pipe.
    static func output(_ pid: pid_t) -> TimeInterval? { [1, 2].compactMap { written(pid, $0)?.time }.max() }

    private static func written(_ pid: pid_t, _ number: Int32) -> (time: TimeInterval, toTerminal: Bool)? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, number, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        let file = info.pvip.vip_vi.vi_stat
        let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        // Everybody shares /dev/null, so its time says nothing.
        let toTerminal = path.hasPrefix("/dev/ttys")
        return toTerminal || mode_t(file.vst_mode) & S_IFMT == S_IFREG ? (TimeInterval(file.vst_mtime), toTerminal) : nil
    }

    /// See `AgentProcess.drew`.
    static func drew(_ pid: pid_t) -> TimeInterval? {
        guard let last = written(pid, 1), last.toTerminal, withArguments(of: pid, onlyPrints) == false else { return nil }
        return last.time
    }

    /// Whether Claude Code was started with `-p` or `--print`, also as part of `-cp`. If in doubt, true. A text that begins with
    /// "- ", such as a list for `--append-system-prompt`, is no option.
    static func onlyPrints(in block: UnsafeRawBufferPointer) -> Bool {
        let dash = UInt8(ascii: "-"), space = UInt8(ascii: " ")
        return hasArgument(in: block) { number, text in
            number > 0 && text.first == dash && (text.starts(with: "--print".utf8) || ![dash, space].contains(text.dropFirst().first) && text.contains(UInt8(ascii: "p")))
        }
    }

    /// macOS only gives a program's arguments together with its environment variables, which may hold passwords. So only the path
    /// is ever turned into text, and all of the memory is overwritten right after. Nil if the program is gone.
    private static func withArguments<Result>(of pid: pid_t, _ look: (UnsafeRawBufferPointer) -> Result) -> Result? {
        var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        let block = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 8)
        defer { memset_s(block.baseAddress!, block.count, 0, block.count); block.deallocate() }
        guard sysctl(&name, 3, block.baseAddress!, &size, nil, 0) == 0 else { return nil }
        return look(UnsafeRawBufferPointer(rebasing: block.prefix(size)))
    }

    /// Whether one of a program's arguments contains `text`.
    static func hasArgument(_ text: String, _ pid: pid_t) -> Bool { withArguments(of: pid) { hasArgument(text, in: $0) } ?? false }

    /// The program's path, which comes after the number of arguments.
    static func path(in block: UnsafeRawBufferPointer) -> String {
        guard block.count > 4, let end = block[4...].firstIndex(of: 0) else { return "" }
        return String(decoding: block[4..<end], as: UTF8.self)
    }

    /// The block has the number of arguments, the program's path, zeros up to a multiple of 8, the arguments, and then the
    /// environment variables, which this never gets to. Each text ends with a zero.
    static func hasArgument(_ text: String, in block: UnsafeRawBufferPointer) -> Bool {
        // Much faster than Swift's `contains`. A command can be very long.
        hasArgument(in: block) { memmem($1.baseAddress!, $1.count, text, text.utf8.count) != nil }
    }

    /// Whether the command after `claude` or `codex`, such as `agents`, is one of `names`. Many people have an alias that puts
    /// options before it, as in `claude --model opus agents`. The word right after an option may be the option's value, so the
    /// search goes on after it unless it is one of `names`. The word right after one of `options` is always a value, never the
    /// command.
    static func isCommand(_ names: [String], in block: UnsafeRawBufferPointer, notAfter options: [String] = []) -> Bool {
        var found = false, isAfterOption = false, isValue = false
        _ = hasArgument(in: block) { number, text in
            if number == 0 { return false }
            if isValue { (isValue, isAfterOption) = (false, false); return false }
            found = names.contains { text.elementsEqual($0.utf8) }
            let isOption = text.first == UInt8(ascii: "-"), isLast = found || !isOption && !isAfterOption
            isAfterOption = isOption
            isValue = options.contains { text.elementsEqual($0.utf8) }
            return isLast
        }
        return found
    }

    private static func hasArgument(in block: UnsafeRawBufferPointer, _ isIt: (_ number: Int, UnsafeRawBufferPointer) -> Bool) -> Bool {
        guard block.count > 4, let path = block[4...].firstIndex(of: 0) else { return false }
        var next = 4 + ((path - 4) / 8 + 1) * 8, left = block.loadUnaligned(as: Int32.self), number = 0
        guard next < block.count, block[path..<next].allSatisfy({ $0 == 0 }) else { return false }
        while left > 0, let end = block[next...].firstIndex(of: 0) {
            if isIt(number, UnsafeRawBufferPointer(rebasing: block[next..<end])) { return true }
            next = end + 1; left -= 1; number += 1
        }
        return false
    }
}
