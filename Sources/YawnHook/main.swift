import Foundation

// Claude Code and Codex run this program from their hooks: `yawn-hook <agent> [events folder]`, with the hook's JSON on
// stdin. Antigravity runs `yawn-hook antigravity <event> [events folder]`, because its editor may not say in the JSON
// which event it is. Grok Build does the same with `grok`, and its app with
// `grok-app`. OpenCode runs it from Yawn's own plugin, which says "Works" or "Waits" for all of its chats
// together. It saves the latest event of each kind in each session to a small file, which Yawn reads. It never
// prints anything and always exits with 0, because the agents act on a hook's output and exit code.
//
// The JSON can contain prompts, code, commands and output. None of that is saved or sent anywhere: `saved` below has
// everything that goes into the file.

/// Deletes the session's other files once it has ended. Otherwise deletes the oldest files if there are more than 500:
/// Yawn clears old ones itself, but it may not have been opened for a long time.
func tidy(_ folder: URL, after event: String, prefix: String, keeping name: String) {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    if event == "SessionEnd" {
        for file in files where file.lastPathComponent.hasPrefix(prefix) && file.lastPathComponent != name { unlink(file.path) }
    } else if files.count > 500 {
        func age(_ file: URL) -> Date { (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for (file, _) in files.map({ ($0, age($0)) }).sorted(by: { $0.1 < $1.1 }).prefix(files.count - 400) { unlink(file.path) }
    }
}

/// Keeps only ASCII letters, digits, - and _, at most 80 of them, so that text from the agent is safe in a file name.
func clean(_ value: Any?) -> String? {
    guard let text = value as? String else { return nil }
    let kept = String(text.unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || "0123456789-_".unicodeScalars.contains($0)) }.prefix(80).map(Character.init))
    return kept.isEmpty ? nil : kept
}

func parse(_ data: Data) -> [String: Any]? {
    if let object = try? JSONSerialization.jsonObject(with: data) { return object as? [String: Any] }
    // Agents shorten long texts, sometimes in the middle of an emoji. The half that is left makes the JSON invalid.
    return (try? JSONSerialization.jsonObject(with: Data(mended(Array(String(decoding: data, as: UTF8.self).utf8))))) as? [String: Any]
}

/// Replaces half emoji (`\ud83d` without its `\ude00`) with `\ufffd`.
func mended(_ bytes: [UInt8]) -> [UInt8] {
    func unit(_ i: Int) -> UInt16? {   // the \uXXXX at i, if there is one
        guard i + 6 <= bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") else { return nil }
        return UInt16(String(decoding: bytes[i + 2..<i + 6], as: UTF8.self), radix: 16)
    }
    var result: [UInt8] = [], i = 0
    result.reserveCapacity(bytes.count)
    while i < bytes.count {
        guard bytes[i] == UInt8(ascii: "\\") else { result.append(bytes[i]); i += 1; continue }
        var length = 2, half = false
        if let first = unit(i) {
            length = 6
            if (0xD800...0xDBFF).contains(first), let second = unit(i + 6), (0xDC00...0xDFFF).contains(second) { length = 12 }
            else { half = (0xD800...0xDFFF).contains(first) }
        }
        result += half ? Array("\\ufffd".utf8) : Array(bytes[i..<min(i + length, bytes.count)])
        i += length
    }
    return result
}

/// The path that a program was started with. An update deletes the program's file while it runs, and then macOS knows
/// its path only from here. The same block of memory has the program's environment, which may hold passwords. So only
/// the path is read, and the whole block is wiped, as in ProcessSnapshot.
func startedPath(_ pid: pid_t) -> String {
    var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return "" }
    let block = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 8)
    defer { memset_s(block.baseAddress!, block.count, 0, block.count); block.deallocate() }
    guard sysctl(&name, 3, block.baseAddress!, &size, nil, 0) == 0, size > 4, let end = block[4..<size].firstIndex(of: 0) else { return "" }
    return String(decoding: block[4..<end], as: UTF8.self)
}

/// Nil if there is no such process.
func info(_ pid: pid_t) -> (parent: pid_t, started: Double)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return (pid_t(info.pbi_ppid), Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
}

/// The agent that ran this hook, usually with a shell in between. Antigravity's app has programs of its own for parts of
/// the work, and nobody knows how long those stay, so there it is the last one on the way up. The same goes for the app of
/// Grok Build.
func findAgent(_ agent: String) -> (pid: pid_t, started: Double, file: String)? {
    var pid = getppid(), found: (pid: pid_t, started: Double, file: String)?
    for _ in 0..<6 where pid > 1 {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard let info = info(pid) else { return found }
        let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        let file = length > 0 ? String(decoding: path.prefix(length), as: UTF8.self) : startedPath(pid)
        if agent == "opencode" { return (pid, info.started, file) }     // no shell in between
        if agent == "antigravity" {     // its app and editor have its name in their path
            if file.hasSuffix("/agy") || file.lowercased().contains("antigravity") { found = (pid, info.started, file) }
        }
        else if agent == "grok-app" {        // the same test as ProcessSnapshot.isGrokApp
            if ["/Grok Build.app/", "/Cursor.app/", "/cursor-agent/"].contains(where: file.contains) { found = (pid, info.started, file) }
        }
        else if agent == "grok" {        // the same test as ProcessSnapshot.isGrok
            if file.split(separator: "/").last?.hasPrefix("grok") == true || ["/.grok/bin/", "/.grok/downloads/"].contains(where: file.contains) { return (pid, info.started, file) }
        }
        // The same test as ProcessSnapshot.agent(at:).
        else if ["/claude", "/claude.exe", "/.claude-wrapped", "/codex", "/.codex-wrapped"].contains(where: file.hasSuffix) || file.contains("/claude/versions/") {
            return (pid, info.started, file)
        }
        pid = info.parent
    }
    return found
}

/// The version of a Claude Code in Terminal, as it says itself: "claude-code_2-1-355_harness". Commands that a chat
/// runs get a different ending, so an old Claude Code started by one of them isn't taken for the new one. Returns
/// "unknown" if it says nothing, which means that it is an older version. Returns nil in apps and editors, which don't
/// count here.
func claudeVersion(_ file: String?) -> String? {
    if ["/Application Support/Claude/", "/extensions/", "/Xcode/"].contains(where: { file?.contains($0) ?? false }) { return nil }
    guard let said = getenv("AI_AGENT").map({ String(cString: $0) }), said.wholeMatch(of: /claude-code_\d{1,6}-\d{1,6}-\d{1,6}_harness/) != nil else { return "unknown" }
    return String(said.split(separator: "_")[1]).replacing("-", with: ".")
}

/// Whether one of these commands may leave a program running that Claude Code doesn't list as background work, as
/// `nohup … &` does. It only says that Yawn should look for one, so it doesn't matter if a `&` turns out to be in a text.
func leavesPrograms(_ calls: Any?) -> Bool {
    (calls as? [[String: Any]] ?? []).contains { call in
        guard call["tool_name"] as? String == "Bash", let command = (call["tool_input"] as? [String: Any])?["command"] as? String else { return false }
        // Not `&&`, `>&`, `<&` or `&>`.
        return command.range(of: #"(?<![&<>\\])&(?![&>])|\b(nohup|disown)\b"#, options: .regularExpression) != nil
    }
}

/// When the used-up limit of a Claude plan ends. Only the text says it: "You've hit your 5-hour limit · resets 3:45pm
/// (Europe/Berlin)". If the user pays for extra usage and that is used up too, the text can be "You've hit your monthly
/// spend limit · raise it at ... · your 5-hour limit resets 3:45pm (Europe/Berlin)" or "You're out of usage credits ·
/// resets 3:45pm (Europe/Berlin)". So the words before "resets" don't matter.
///
/// The text has no seconds, so the result can be up to a minute too early. If the limit ends more than a day later, a
/// date comes after "resets". Then this returns nil, because Claude Code doesn't wait for that.
func limitEnds(_ text: Any?, now: Date) -> Date? {
    guard let text = text as? String,
          let found = text.range(of: #"resets [0-9]{1,2}(:[0-9]{2})?[ap]m \([\w+/-]+\)"#, options: .regularExpression) else { return nil }
    let parts = text[found].dropFirst("resets ".count).split(separator: " "), time = parts[0].dropLast(2).split(separator: ":").compactMap { Int($0) }
    guard let zone = TimeZone(identifier: String(parts[1].dropFirst().dropLast())), (1...12).contains(time[0]) else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let at = DateComponents(hour: time[0] % 12 + (parts[0].hasSuffix("pm") ? 12 : 0), minute: time.count > 1 ? time[1] : 0, second: 0)
    // Looks from a minute ago. Otherwise, during the minute in which the limit ends, this would find the same time
    // tomorrow.
    return calendar.nextDate(after: now - 60, matching: at, matchingPolicy: .nextTime).flatMap { $0 > now ? $0 : nil }
}

func bootID() -> String {
    var buffer = [UInt8](repeating: 0, count: 64), size = 64
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
    return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
}

// MARK: The hook itself

signal(SIGALRM) { _ in _exit(0) }   // never hold an agent up, even if stdin stays open
alarm(2)

let args = CommandLine.arguments
let time = Date().timeIntervalSince1970
let awake = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9       // stands still while the Mac sleeps
let total = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9    // includes the time asleep. Neither follows clock changes
let input = FileHandle.standardInput.readDataToEndOfFile()

let isAntigravity = args.count > 2 && args[1] == "antigravity", isGrokBuild = args.count > 2 && ["grok", "grok-app"].contains(args[1])
let place = isAntigravity || isGrokBuild ? 3 : 2     // for these two, the event's name comes first
let folder = args.count > place ? URL(fileURLWithPath: args[place])
    : FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Yawn/events")

// Yawn writes down where its app is. If there is no app at that place any more, Yawn was removed and nothing may be
// saved.
guard let app = try? String(contentsOf: folder.deletingLastPathComponent().appending(path: "app"), encoding: .utf8),
      access(app, F_OK) == 0 else { exit(0) }

guard args.count > 1, let agent = isGrokBuild ? "grok" : clean(args[1]), var hook = parse(input) else { exit(0) }
var stillRuns = false
if isAntigravity {
    // Google's names for the same. After a turn its commands or subagents may still run.
    guard let chat = hook["conversationId"] as? String else { exit(0) }
    if args[2] == "Stop" { stillRuns = hook["fullyIdle"] as? Bool == false }
    hook = ["session_id": chat, "hook_event_name": args[2]]
}
if agent == "opencode" {
    // By the program, because it runs all of its chats. If that is gone by now, there is nothing to say.
    guard getppid() > 1 else { exit(0) }
    hook["session_id"] = "\(getppid())"; hook["hook_event_name"] = hook["event"]
}
/// Whether what Yawn wrote for Grok Build in Terminal, or for its app, is still where Yawn put it, and when that was.
func grokFile(ofApp: Bool = false) -> Date? {
    let note = folder.deletingLastPathComponent().appending(path: ofApp ? "hooks-grok-app.json" : "hooks-grok.json")
    guard let path = parse((try? Data(contentsOf: note)) ?? Data())?["file"] as? String,
          let text = try? String(contentsOfFile: path, encoding: .utf8), text.contains("yawn-hook") else { return nil }
    return (try? FileManager.default.attributesOfItem(atPath: note.path))?[.modificationDate] as? Date
}
// Claude Code has neither of these.
let isGrokApp = hook["cursor_version"] != nil || hook["conversation_id"] != nil
/// The turn of a Grok Build event, and whether the event only says how a tool went.
var grokTurn: String?, isAfterTool = false
if isGrokBuild {
    // `grok` in Terminal also runs what is in the app's file. With a file of its own it would count twice, except in one that
    // was started before that file was there.
    let isInAppsFile = args[1] == "grok-app"
    if isInAppsFile, !isGrokApp, let since = grokFile(), findAgent("grok").map({ $0.started > since.timeIntervalSince1970 }) ?? true { exit(0) }
    // One that is still open runs its hooks after the switch was turned off. An older `cursor-agent` leaves out which chat it is.
    guard let chat = hook["conversation_id"] ?? hook["sessionId"] ?? hook["session_id"] ?? (isGrokApp ? "app" : nil), grokFile(ofApp: isInAppsFile) != nil else { exit(0) }
    let kind = (hook["notificationType"] ?? hook["notification_type"]) as? String, subagent = clean(hook["subagentType"] ?? hook["subagent_type"])
    // The app writes them small.
    let name = args[2] == "beforeSubmitPrompt" ? "UserPromptSubmit" : args[2].prefix(1).uppercased() + args[2].dropFirst()
    let says: String? = switch name {
    case "UserPromptSubmit": "Begins"
    case "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionDenied": "Works"
    case "Notification": ["permission_prompt": "Asks", "idle_prompt": "Idle"][kind ?? ""]
    // When it is closed, it sends one more Stop, before or after SessionEnd.
    case "Stop" where !["shutdown", "channel_closed"].contains(hook["reason"] as? String), "StopFailure", "StopCancelled": "Waits"
    case "Stop", "SessionEnd": "Ended"
    default: nil
    }
    // Only the steps of a subagent matter. Its end is a step of its chat.
    guard let says, subagent == nil || ["Begins", "Works"].contains(says) else { exit(0) }
    grokTurn = clean(hook["promptId"] ?? hook["prompt_id"] ?? hook["generation_id"])
    isAfterTool = says == "Works" && name != "PreToolUse"
    let over: Set = ["completed", "failed", "cancelled", "canceled", "killed", "stopped", "exited", "done"]
    stillRuns = name == "Stop" && ((hook["backgroundTasks"] ?? hook["background_tasks"]) as? [Any] ?? [])
        .contains { !over.contains((($0 as? [String: Any])?["status"] as? String ?? "").lowercased()) }
    hook = ["session_id": chat, "hook_event_name": subagent == nil ? says : "Works"]
    hook["agent_id"] = subagent
}
let onlyLast = isAntigravity || isGrokBuild || agent == "opencode"        // of all their events, only the last one counts
guard let session = clean(hook["session_id"]), var event = clean(hook["hook_event_name"]) else { exit(0) }
// Codex sometimes shortens a chat ahead of time, in the background. That is no step of a turn and nobody waits for it.
if hook["kind"] as? String == "background_compaction" { exit(0) }
if event == "PostModelRequest" {
    // Codex has no event for the end of a review or of `/compact`, so Yawn tells it from the end of the model request.
    // A review runs in a second thread of the chat, but it is no subagent.
    let isReview = clean(hook["agent_id"]) == nil && (hook["thread_id"] as? String).map { $0 != hook["session_id"] as? String } ?? false
    event = hook["status"] as? String == "failed" ? "ModelRequestFailed" : isReview ? "ReviewRequestDone"
        : hook["kind"] as? String == "foreground_compaction" ? "CompactionDone" : "ModelRequestDone"
}
// An approved command shows up as a process. An approved MCP tool doesn't, so Yawn must know that one may be running.
if event == "PermissionRequest", (hook["tool_name"] as? String)?.hasPrefix("mcp__") == true { event = "ToolRequest" }
// Codex goes on working while this question is open. The user's answer arrives as a prompt.
if event == "PreToolUse", hook["tool_name"] as? String == "request_user_input_async" { event = "OpenQuestion" }
if event == "PostToolUse" { event = "PostToolBatch" }    // only sent by a Claude Code that is too old for PostToolBatch
if event == "Notification", hook["notification_type"] as? String == "permission_prompt" { event = "RequestReminder" }

if event == "Notification", hook["notification_type"] as? String == "idle_prompt" { event = "IdleReminder" }   // Claude Code only says that it is idle, this is not a question
// Grok Build also runs the hooks in Claude Code's settings, `grok` in Terminal with fields of its own beside Claude Code's.
// It counts as work too. But it never says that a question was answered, so one would stay open until the end of the turn.
// It doesn't tell Yawn about a stopped turn either, only that it has been idle for a minute.
let isGrok = hook["hookEventName"] != nil
// With Yawn's own file there it would count twice, except in one that was started before that file was there.
if agent == "claude", isGrok, let since = grokFile(), findAgent("grok").map({ $0.started > since.timeIntervalSince1970 }) ?? true { exit(0) }
if agent == "claude", isGrokApp, grokFile(ofApp: true) != nil { exit(0) }       // the app reads its file again by itself
if isGrok, ["Notification", "RequestReminder"].contains(event) {
    guard hook["notificationType"] as? String == "idle_prompt" else { exit(0) }
    event = "IdleReminder"
}

// Only these fields and those added below are saved, and nothing is sent. Prompts, code, commands and output are never
// saved. The only path is that of the chat's folder (`chat` below), and its name shows where the project is.
var saved: [String: Any] = ["agent": agent, "session": session, "event": event,
                            "time": time, "awake": awake, "total": total, "boot": bootID()]
let owner = findAgent(isGrokBuild && isGrokApp ? "grok-app" : agent)
if let owner { saved["pid"] = Int(owner.pid); saved["started"] = owner.started }
if agent == "claude", !isGrok, !isGrokApp { saved["version"] = claudeVersion(owner?.file) }
// Subagents have the same session as their chat. The latest events of each subagent get files of their own until it
// stops.
let subagent = clean(hook["agent_id"]), own = event != "SubagentStop" ? subagent.map { "_\($0)" } ?? "" : ""
saved["by"] = subagent
// A subagent of Claude Code hands over its report with a tool. The event for that tool usually comes after the subagent
// has stopped.
if event == "PostToolBatch", subagent != nil, let calls = hook["tool_calls"] as? [[String: Any]] {
    saved["handedOver"] = calls.contains { $0["tool_name"] as? String == "SubagentHandback" } ? true : nil
}
saved["turn"] = clean(hook[agent == "codex" ? "turn_id" : "prompt_id"])
// When Claude Code will go on by itself, for example with `/loop`. Only the time is saved, not what it will do. Claude
// Code gives the time in milliseconds since 1970.
if event == "Stop", subagent == nil, let planned = hook["session_crons"] as? [[String: Any]] {
    let now = Date().timeIntervalSince1970
    saved["runs"] = planned.prefix(50).compactMap { $0["next_fire_at"] as? Double }.map { $0 / 1000 }.filter { $0 > now && $0 <= now + 7 * 86_400 }
}
/// What runs in the background. Claude Code also watches each page it has published until the chat ends. That is no
/// work, so it doesn't count.
let background = (hook["background_tasks"] as? [Any])?.filter {
    guard let task = $0 as? [String: Any], task["type"] as? String == "monitor", task["command"] == nil, let about = task["description"] as? String else { return true }
    return !["live updates for artifact ", "presence on artifact "].contains { about.hasPrefix($0) }
}
if let tasks = background as? [[String: Any]] {
    let shells = tasks.filter { $0["command"] != nil || $0["type"] as? String == "shell" }.count
    saved["shells"] = shells
    // Cloud sessions run on other computers, so they don't need this Mac. A subagent that has just stopped is still in
    // the list, so it is taken out.
    let ends = event == "SubagentStop" ? subagent : nil
    saved["tasks"] = tasks.count - shells - tasks.filter { $0["type"] as? String == "cloud session" || ends != nil && clean($0["id"]) == ends }.count
}
if event == "Stop", let planned = hook["session_crons"] as? [Any], let background {
    saved["goesOn"] = !planned.isEmpty || !background.isEmpty
}
if agent == "opencode" { saved["commands"] = (hook["commands"] as? [Int])?.filter { (2...Int(pid_t.max)).contains($0) }.prefix(20).map { $0 } }
if event == "StopFailure", hook["error"] as? String == "rate_limit" {
    saved["limitEnds"] = limitEnds(hook["last_assistant_message"], now: Date(timeIntervalSince1970: time))?.timeIntervalSince1970
}

/// The subagents that sent an event when they started and none when they stopped. The user may have stopped some of
/// them, which sends no event.
@MainActor func begun() -> [String] {
    let start = "\(agent)_\(session)_SubagentStart_", files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return Array(files.filter { $0.hasPrefix(start) && parse((try? Data(contentsOf: folder.appending(path: $0))) ?? Data())?["pid"] as? Int == saved["pid"] as? Int }
        .map { String($0.dropFirst(start.count).dropLast(5)) }.prefix(50))
}
// Claude Code sends no list of background work when the user presses Esc, a request fails or a command needs an answer.
// So the subagents are taken from their own events.
if agent == "claude", event == "PermissionRequest" || subagent == nil && ["Interrupt", "StopFailure"].contains(event),
   let chat = hook["transcript_path"] as? String, chat.hasSuffix(".jsonl") {
    let subagents = begun()
    if !subagents.isEmpty { saved["subagents"] = subagents; saved["chat"] = String(chat.dropLast(6)) }
}

// When the user stops a subagent, Claude Code sends no event. It only notes that in a file in the chat's folder, so
// Yawn needs that folder and the IDs of the subagents.
if agent == "claude", let chat = hook["transcript_path"] as? String, chat.hasSuffix(".jsonl") {
    let tasks = hook["background_tasks"] as? [[String: Any]] ?? []
    let subagents = tasks.filter { $0["type"] as? String == "subagent" }.compactMap { clean($0["id"]) }.filter { event != "SubagentStop" || $0 != subagent }
    if !subagents.isEmpty { saved["subagents"] = Array(subagents.prefix(50)) }
    if !subagents.isEmpty || !own.isEmpty { saved["chat"] = String(chat.dropLast(6)) }      // `own` isn't empty for every event of a subagent except SubagentStop
}

/// How the names of this chat's files begin.
let prefix = "\(agent)_\(session)_"
/// The chat's latest event of this kind. Nil if it is from before the Mac was restarted, because the seconds awake
/// began at 0 again.
func before(_ event: String) -> [String: Any]? {
    parse((try? Data(contentsOf: folder.appending(path: "\(prefix)\(event).json"))) ?? Data()).flatMap { $0["boot"] as? String == bootID() ? $0 : nil }
}
/// When the last of these events was, in seconds awake.
func last(_ events: String...) -> Double { events.compactMap { before($0)?["awake"] as? Double }.max() ?? 0 }
// When it is closed, Grok Build sends one more Stop after SessionEnd. The usual wait would start again.
if isGrok, event == "Stop", last("SessionEnd") > last("UserPromptSubmit") { exit(0) }
// Claude Code doesn't list a program that a command started with `&`. So Yawn looks for programs that started between
// the step before and this one. Only these two times are saved, and never the command. A command in Claude Code's own
// background may start its programs a moment after this event, so the time ends 5 seconds later. The events of a subagent
// are deleted when it stops, maybe before Yawn has read them, so the event of its stop takes over the times.
if agent == "claude", event == "PostToolBatch" || event == "SubagentStop" {
    let steps = "PostToolBatch" + (subagent.map { "_\($0)" } ?? "")
    let earlier = (event == "SubagentStop" ? [event, steps] : [steps]).flatMap { before($0)?["left"] as? [[Double]] ?? [] }
    let began = subagent == nil ? before("UserPromptSubmit")?["began"] as? Double ?? last("UserPromptSubmit") : last("SubagentStart\(own)")
    let since = max(last(steps), began)
    let left = since > 0 && leavesPrograms(hook["tool_calls"]) ? earlier + [[since, awake + 5]] : earlier
    if !left.isEmpty { saved["left"] = Array(left.suffix(20)) }
}
// A prompt may also arrive while such a command runs. So `began` keeps when the first one of the turn came.
if agent == "claude", event == "UserPromptSubmit", let earlier = before(event), let at = earlier["awake"] as? Double, at > last("Stop", "StopFailure", "Interrupt") {
    saved["began"] = earlier["began"] as? Double ?? at
}
// If the user sends a message while Claude Code works, its event comes at once, with the ID of the turn that is still
// running. Claude Code reads such a message after its next tool. If the turn ends before that, the message starts the
// next turn, and no event says so. `ahead` counts the messages that still wait. `begins` says that one of them is
// starting the next turn. The news that a subagent or a command is done also comes with the ID of the running turn, but by
// then Claude Code has already read it. If it is too late for that, it starts a turn with an event of its own.
let isNews = (hook["prompt"] as? String)?.hasPrefix("<task-notification>") == true
if agent == "claude", subagent == nil, ["UserPromptSubmit", "Stop", "StopFailure", "Interrupt"].contains(event), let turn = saved["turn"] as? String {
    func latest(_ events: String...) -> [String: Any]? {
        events.compactMap(before).filter { $0["pid"] as? Int == saved["pid"] as? Int }.max { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }
    }
    let one = latest("UserPromptSubmit", "Stop", "StopFailure", "Interrupt"), tool = latest("PostToolBatch")
    let left = tool?["awake"] as? Double ?? 0 > one?["awake"] as? Double ?? 0 ? 0 : one?["ahead"] as? Int ?? 0
    if event != "UserPromptSubmit" { saved["ahead"] = max(0, left - 1); saved["begins"] = left > 0 ? true : nil }
    // The ID of a turn that began without an event is unknown. So a message that arrives before that turn ends counts
    // as waiting too. The exception is when Claude Code has said since then that it is idle: the user took the message
    // back, and no turn began.
    else {
        let isKnown = [before("UserPromptSubmit"), tool].contains { $0?["turn"] as? String == turn }
        // News with an unknown ID starts a turn of its own, before the message that should have started this one.
        if isKnown || one?["begins"] as? Bool == true && last("IdleReminder") < one?["awake"] as? Double ?? 0 { saved["ahead"] = isNews && isKnown ? left : left + 1 }
    }
}
// When a subagent or a command in the background is done, that starts a new turn. If the plan's limit is used up, this
// turn fails at once, and no event says that it ended. So the prompt isn't saved. If the turn works after all,
// `PostToolBatch` still shows it.
if event == "UserPromptSubmit", isNews, let failed = before("StopFailure"),
   let end = failed["limitEnds"] as? Double, end > time,
   failed["awake"] as? Double ?? 0 > last("UserPromptSubmit", "Stop", "Interrupt") { exit(0) }

// With `/goal`, Claude Code tries again by itself after a failed request: a minute later, then after 5 and after 15
// more minutes. The first try comes within Yawn's usual wait. Only the prompt of a try shows that there will be more,
// so the tries are counted.
if event == "UserPromptSubmit", (hook["prompt"] as? String)?.contains("<summary>Goal check-in: continuing after the last turn ended early<") == true {
    saved["tries"] = (last("StopFailure") > last("Stop", "Interrupt") ? before("UserPromptSubmit")?["tries"] as? Int ?? 0 : 0) + 1
}
if event == "StopFailure", subagent == nil, ["server_error", "overloaded", "unknown"].contains(hook["error"] as? String),
   let prompt = before("UserPromptSubmit"), prompt["awake"] as? Double ?? 0 > last("Stop", "StopFailure", "Interrupt"),
   let tries = prompt["tries"] as? Int, let wait = [1: 300.0, 2: 900][tries] {
    saved["runs"] = [time + wait]
}

// While something runs in the background, Antigravity wakes the chat every half hour. That alone must not keep a closed
// Mac awake for good. So a turn that begins just then counts like what runs in the background, for its first 5 minutes.
// One that goes on for longer is real work, and so is any other turn. After it, what runs in the background counts anew.
if isAntigravity, event != "Stop" || stillRuns {
    let last = before("last"), gap = awake - (last?["awake"] as? Double ?? 0)
    if let last, last["goesOn"] as? Bool == true {
        let hasReplied = last["event"] as? String == "Stop", woken = hasReplied ? awake : last["woken"] as? Double ?? 0
        if hasReplied ? event == "Stop" || (1700..<2100).contains(gap) : awake - woken < 300 {
            saved["goesOn"] = true; saved["goesOnSince"] = last["goesOnSince"]; saved["woken"] = woken
        }
    }
    if event == "Stop" { saved["goesOn"] = true; saved["goesOnSince"] = saved["goesOnSince"] ?? awake; saved["woken"] = nil }
}

if isGrokBuild, subagent == nil {
    let last = before("last"), was = last?["event"] as? String, at = last?["awake"] as? Double ?? 0, asked = last?["turn"] as? String
    let rests = ["Waits", "Ended"].contains(was)
    if isGrokApp { saved["app"] = true; saved["prompted"] = event == "Begins" ? true : last?["prompted"] }
    guard at <= awake else { exit(0) }      // this one was held up, and a later one is there already
    /// The program that a command belongs to may have begun before the last event.
    let began = rests ? nil : last?["began"] as? Double
    // The first prompt since Grok Build last said that nothing runs. 0 if nobody knows, as after an event from an earlier Yawn.
    let isFree = last == nil || was == "Ended" || rests && last?["goesOn"] as? Bool == false
    saved["goesOnSince"] = last?["goesOnSince"] as? Double
        ?? (isFree ? event == "Begins" ? awake : 0 : last?["goesOn"] as? Bool == true ? 0 : began ?? 0)
    switch event {
    case "Begins":
        event = "Works"
        saved["turn"] = grokTurn; saved["began"] = awake; saved["goesOn"] = last?["goesOn"]
    case "Works":
        // How a tool went may be told only after the user has stopped the turn.
        if isAfterTool, was == "Ended" || was == "Waits" && grokTurn != nil && grokTurn == last?["over"] as? String { exit(0) }
        saved["turn"] = rests ? nil : asked; saved["began"] = began ?? awake; saved["goesOn"] = last?["goesOn"]
    case "Asks":
        guard was == nil || was == "Works" || was == "Asks" else { exit(0) }
        // Another question may follow while the command that the first one was about runs, or one that this turn left running.
        saved["turn"] = asked; saved["began"] = began ?? awake; saved["goesOn"] = last?["goesOn"]
    case "Idle":
        // It comes a minute after the end of a turn, also if nothing else told that end.
        guard was == "Works", awake - at >= 30 else { exit(0) }
        event = "Waits"; saved["goesOn"] = last?["goesOn"]
    case "Waits":
        // The end of an older turn may come late, when the next one has begun.
        if was == "Ended" || !rests && asked != nil && grokTurn != nil && asked != grokTurn { exit(0) }
        // Only Stop lists what still runs. After Ctrl+C or an error it is what ran before.
        saved["goesOn"] = args[2].lowercased() == "stop" ? stillRuns : last?["goesOn"]
        if args[2].lowercased() == "stop", !stillRuns { saved["goesOnSince"] = nil }
        saved["over"] = grokTurn ?? asked; saved["turn"] = nil
    default:
        guard let last else { exit(0) }     // only opened and closed
        saved["goesOnSince"] = nil
        // Closing it starts no new wait.
        if was != "Works", last["goesOn"] as? Bool != true { for key in ["time", "total", "awake"] { saved[key] = last[key] } }
    }
    saved["event"] = event
}

if event == "SessionEnd" {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    // A chat can be open twice, for example after `claude --continue` in a second window. If one of them is closed
    // while the other works, the chat goes on, so this event is ignored.
    let latest = files.filter { $0.hasPrefix(prefix) }.compactMap { parse((try? Data(contentsOf: folder.appending(path: $0))) ?? Data()) }
        .filter { $0["boot"] as? String == bootID() }.max { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }
    if let pid = latest?["pid"] as? Int, pid != saved["pid"] as? Int, let started = latest?["started"] as? Double,
       let other = info(pid_t(pid)), abs(other.started - started) < 0.001 { exit(0) }
    // Claude Code gives "other" as the reason when a script's run is over. Codex always gives that reason.
    saved["byHand"] = ["clear", "resume", "logout", "prompt_input_exit"].contains(hook["reason"] as? String)
    // The session's other files are deleted below, so what Yawn still needs from them is copied here. Subagents go on
    // after `/clear`.
    let left = [before("Stop"), before("SubagentStop"), before("Interrupt"), before("StopFailure")].compactMap { $0 }.max { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }
    for key in ["tasks", "subagents", "chat"] { saved[key] = left?[key] }
    // Events for Esc and errors only list subagents. Other work from the last complete list, for example a workflow,
    // goes on as well, so it is counted here.
    if ["Interrupt", "StopFailure"].contains(left?["event"] as? String),
       let list = [before("Stop"), before("SubagentStop")].compactMap({ $0 }).max(by: { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }), let tasks = list["tasks"] as? Int {
        saved["others"] = tasks - ((list["subagents"] as? [Any])?.count ?? 0)
    }
    // The list may be much older than this event, and the user may have stopped some subagents since. So its time is
    // saved too, and `begun` adds the subagents that the list can lack, such as one started by another subagent.
    if left?["subagents"] != nil { saved["listed"] = left?["time"]; saved["begun"] = begun() }
    let done = last("Stop", "StopFailure", "Interrupt")
    // A message that the user sent ahead may have begun another turn since, see `begins` above. But no turn began if
    // Claude Code has said since then that it is idle.
    let turnBegan = last("UserPromptSubmit") > done || last("IdleReminder") < done
        && [before("Stop"), before("StopFailure"), before("Interrupt")].contains { $0?["begins"] as? Bool == true && $0?["awake"] as? Double == done }
    if !turnBegan, done > 0, done < awake { saved["idle"] = awake - done }
    // `/background` gives the same reason as `/exit`, but Claude Code goes on in a new chat. In the middle of a turn, that
    // chat sends no event before its next step. This event doesn't tell the two apart, so then both start the usual wait.
    if hook["reason"] as? String == "prompt_input_exit", turnBegan { saved["byHand"] = false }
    // A chat that was only opened and closed did no work, so there is nothing to wait for. Codex also ends a chat again
    // half an hour after the user looked at it. If that chat had ended before, Yawn goes on with the wait from back
    // then.
    if !files.contains(where: { $0.hasPrefix(prefix) && $0 != "\(prefix)SessionEnd.json" }) {
        let earlier = before("SessionEnd")
        if earlier?["byHand"] as? Bool == false, let ended = earlier?["awake"] as? Double, ended < awake {
            saved["idle"] = awake - ended + (earlier?["idle"] as? Double ?? 0)
        } else { saved["byHand"] = true }
    }
}

try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
let name = isGrokBuild && subagent != nil ? "\(prefix)sub.json" : onlyLast ? "\(prefix)last.json" : "\(prefix)\(event)\(own).json"
let temporary = folder.appending(path: ".\(getpid()).tmp").path
if let data = try? JSONSerialization.data(withJSONObject: saved) {
    let written = FileManager.default.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600])
    if !written || rename(temporary, folder.appending(path: name).path) != 0 { unlink(temporary) }
}
if event == "SubagentStop", let subagent {
    for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where file.hasPrefix(prefix) && file.hasSuffix("_\(subagent).json") {
        unlink(folder.appending(path: file).path)
    }
}
if ["SessionEnd", "UserPromptSubmit"].contains(event) || onlyLast && ["Stop", "Waits"].contains(event) { tidy(folder, after: event, prefix: prefix, keeping: name) }
exit(0)
