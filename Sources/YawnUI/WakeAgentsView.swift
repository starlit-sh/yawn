import SwiftUI
import YawnCore

// Agents in the cloud that may wake this Mac: their group in Settings, and the page that adds one.

enum WakeAgentWords {
    static let group = "Agents that can wake this Mac"

    /// The line below an agent's name.
    static func line(_ agent: WakeAgent, now: Date = Date(), in calendar: Calendar = .current, locale: Locale = .current) -> String {
        let rest = AgentLimits.rest(after: agent.wakes, now: now)
        if rest > 0 { return "It can wake your Mac again \(YawnStatus.when(now + rest, now: now, in: calendar, locale: locale))." }
        guard let last = agent.wakes.max() else { return "Added \(day(agent.added, now: now, in: calendar))." }
        return "Last wake: \(day(last, now: now, in: calendar)) \(time(last, in: calendar, locale: locale))."
    }

    /// "at 14:05", in the way this Mac shows the time.
    static func time(_ date: Date, in calendar: Calendar = .current, locale: Locale = .current) -> String {
        "at \(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)))"
    }

    /// "today" or "on 3 January".
    static func day(_ date: Date, now: Date, in calendar: Calendar) -> String {
        switch calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day {
        case 0: "today"
        case 1: "yesterday"
        default: "on \(date.formatted(Date.FormatStyle(locale: Locale(identifier: "en_GB"), calendar: calendar, timeZone: calendar.timeZone).day().month(.wide)))"
        }
    }

    static func stays(_ agent: WakePlatform) -> String { "Yawn couldn’t save this. \(agent.agent) may be back when you open Yawn again." }

    /// For before this Mac gets new keys. Nil if nobody loses anything.
    @MainActor static func addAgain(_ controller: any YawnControlling, too: Bool = true) -> String? {
        controller.wakeAgents.isEmpty ? nil : "You’ll have to add your agents again\(too ? " too" : "")."
    }

    /// The names of the buttons come from the makers' guides. `again`: Yawn has sent the user there before.
    static func steps(_ agent: WakePlatform, again: Bool = false) -> [String] {
        switch agent {
        // Claude takes each address only once, also after a no here. With an older server, it is always the same. Yawn ignores
        // the sign-in of an old Wake Mac. Whether the others mind isn't known.
        case .claude: ["Everything is filled in. Confirm it, then click Connect." + (again ? " Already there? Remove Wake Mac in Claude, then open it again." : ""),
                       "Let your browser open Yawn."]
        // The maker's guides don't agree on which plans have that button.
        case .chatgpt: ["Click the plus, then Add custom MCP server. Not there? Your plan can’t do this yet.", "Name it Wake Mac, paste the URL, pick OAuth.",
                        "Create it. Add it with the plus under Personal, connect it and let your browser open Yawn."]
        case .grok: ["Send the message in the box. If there is none, paste the one Yawn copied.", "Click the button that connects Wake Mac.", "Let your browser open Yawn."]
        }
    }

    static func numbered(_ agent: WakePlatform, again: Bool = false) -> [String] { numbered(steps(agent, again: again)) }
    static func numbered(_ steps: [String]) -> [String] { steps.enumerated().map { "\($0 + 1). \($1)" } }

    /// Where the first message goes. A Dot lives in ChatGPT.
    private static func home(_ agent: WakePlatform) -> String { agent == .chatgpt ? agent.name : agent.agent }
    static func open(_ agent: WakePlatform) -> String { "Open \(home(agent))" }
    static func goOn(_ agent: WakePlatform) -> String { "Go on in \(home(agent))" }

    /// The button there that lets the agent wake the Mac without asking each time. Duet shows it after the first wake,
    /// the others ask before it.
    static func always(_ agent: WakePlatform) -> String { agent == .claude ? "Add rule" : "Always allow" }

    /// The first message.
    static func trial(_ agent: WakePlatform) -> [String] {
        switch agent {
        case .claude: ["Paste the message Yawn copied and send it.", "Click \(always(agent))."]
        // Not every account has that button.
        case .chatgpt: ["Paste the message Yawn copied and send it.", "If it asks, choose \(always(agent)). Not there? In ChatGPT’s settings, open Plugins, then Wake Mac, and allow all tools."]
        case .grok: ["Send the message in the box. If there is none, paste the one Yawn copied.", "If it asks, choose \(always(agent))."]
        }
    }

    /// What setup's page with the list says. `isDone`: all of them are connected.
    static func choose(_ agents: [WakePlatform], isDone: Bool) -> (title: String, text: String) {
        if agents.count == 1 { return (isDone ? canWake(agents[0]) : "Let \(agents[0].agent) wake this Mac", "If you use it, it can wake your Mac when it needs it.") }
        return (isDone ? "Your agents can wake this Mac" : "Choose which agents can wake this Mac", "If you use one of these, it can wake your Mac when it needs it.")
    }

    static func connecting(_ agent: WakePlatform) -> String { "Connecting \(agent.agent)…" }
    static func stopped(_ agent: WakePlatform) -> String { "\(agent.agent) isn’t connected" }
    static func canWake(_ agent: WakePlatform) -> String { "\(agent.agent) can wake this Mac" }
    /// Otherwise the question may come at night, when nobody can answer it.
    static func permission(_ agent: WakePlatform) -> String {
        let asks = switch agent {
        case .claude: "Duet still asks"
        case .chatgpt: "Your Dot may ask"
        case .grok: "Grok Bot may ask"
        }
        return "\(asks) before it wakes your Mac. Turn that off so it works while you’re away."
    }
    static func isConnected(_ agent: WakePlatform) -> String { "\(agent.agent) is connected" }
    /// After the first message. The Mac was awake for it, so this doesn't say that the agent woke it. If the network doesn't let
    /// anybody wake it from sleep, that matters more. Duet shows its button only now, when Yawn may be in front of it.
    @MainActor static func worked(_ agent: WakePlatform, _ controller: any YawnControlling) -> (title: String, text: String?) {
        controller.agentTrouble.map { (isConnected(agent), $0.agentText) } ?? (canWake(agent), agent == .claude ? "If you haven’t clicked \(always(agent)) in \(agent.agent) yet, do it now." : nil)
    }
}

extension AgentProblem {
    /// `ownServer`: the user has chosen another server than Yawn's.
    func text(_ agent: WakePlatform, ownServer: Bool) -> String {
        switch self {
        case .offline: "Your Mac isn’t connected to the internet."
        case .noServer: "Yawn isn’t connected to its server. Try again in a minute."
        case .serverTooOld: ownServer ? "Your own server is too old for this. Update it first." : "Yawn’s server can’t do this yet. Try again later."
        case .yawnTooOld: "Update Yawn, then try again."
        case .otherServer: "That address belongs to another server. Connect again."
        case .tooMany: "Yawn can keep \(AgentLimits.mostAgents) agents. Remove one first."
        case .notFinished: "\(agent.name) didn’t finish connecting."
        case .notSaved: "macOS didn’t let Yawn save this. Restart your Mac, then try again."
        case .diskFull: DiskIsFull.text
        }
    }
}

extension PhoneTrouble {
    /// The same as `text`, for agents in the cloud.
    var agentText: String {
        switch self {
        case .noServer, .noKey: "Your agents can’t wake this Mac now, because Yawn isn’t connected to its server."
        case .network: "Your agents can’t wake this Mac on this network."
        case .vpnOrCable: "Your agents can’t wake your Mac over a VPN or network cable. Turn off the VPN or unplug the cable, and use Wi-Fi."
        case .helper: "Your agents can’t wake this Mac, because Yawn’s helper isn’t running."
        case .macOS: "Your agents can’t wake this Mac now, because macOS doesn’t keep Yawn’s connection during sleep."
        }
    }
}

extension SettingsView {
    /// Hidden until one can be added. Whoever has one keeps the group.
    var hasWakeAgents: Bool { !controller.offeredAgents.isEmpty || !controller.wakeAgents.isEmpty }

    /// Beside each other where there is room, because one more group below the others would make the window too tall for small
    /// screens.
    func wakeAgentRows(_ spacing: Double, _ beside: Int, _ width: Double) -> some View {
        let between = 36.0, cell = (width - between * Double(beside - 1)) / Double(beside), all = wakeAgentCells
        return group(WakeAgentWords.group, spacing, width: width) {
            // The lines say when, and that changes with the time.
            TimelineView(.everyMinute) { time in
                VStack(alignment: .leading, spacing: spacing * u) {
                    ForEach(Array(stride(from: 0, to: all.count, by: beside)), id: \.self) { first in
                        HStack(alignment: .top, spacing: between) {
                            ForEach(all[first..<min(first + beside, all.count)]) { one in
                                with(one.agent.map { WakeAgentWords.line($0, now: max(time.date, Date())) }, width: cell) { row(one) }
                                    .frame(width: cell, alignment: .leading)
                                    .accessibilityElement(children: .contain)
                            }
                        }
                    }
                }
            }
            ForEach([controller.agentThatStays.map(WakeAgentWords.stays), controller.agentTrouble?.agentText].compactMap { $0 }, id: \.self) { sentence($0, width: width) }
        }
    }

    private struct Cell: Identifiable {
        let platform: WakePlatform, agent: WakeAgent?
        var id: String { agent?.id ?? platform.rawValue }
    }

    /// Always in the same order, so that nothing moves when one is connected. One of each is enough, so there is either "Connect" or "Remove".
    private var wakeAgentCells: [Cell] {
        WakePlatform.allCases.flatMap { platform in
            let there = controller.wakeAgents.filter { $0.platform == platform }.map { Cell(platform: platform, agent: $0) }
            return there.isEmpty && controller.offeredAgents.contains(platform) ? [Cell(platform: platform, agent: nil)] : there
        }
    }

    private func row(_ one: Cell) -> some View {
        HStack(spacing: 10) {
            WakeAgentSign(agent: one.platform)
            RowTitle(one.platform.agent).frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(one.agent == nil)
            if let agent = one.agent {
                Button("Remove") { controller.removeAgent(agent.id) }.buttonStyle(QuietButton(size: 14)).padding(.trailing, -4)
                    .accessibilityLabel("Remove \(one.platform.agent)")
            } else {
                PillButton(words: "Connect") { controller.addAgent(one.platform) }.accessibilityLabel("Connect \(one.platform.agent)")
            }
        }
        .frame(height: 34 * u)      // the same with either button
    }
}

/// Adds an agent, from the click on its button to the end.
struct AddAgentPage: View {
    let controller: any YawnControlling
    let title: (String) -> AnyView, paragraphs: ([String]) -> AnyView
    /// Another one waits, so this leads on to it instead of closing the page.
    var next: (() -> Void)?
    /// A click in the first second may have been meant for a web page.
    @State var mayAllow = false
    @Environment(\.textScale) private var u

    private var page: AgentAdding.Page { controller.agentAdding }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch page {
            case .closed: EmptyView()
            case .preparing: waiting("One moment…")
            case .steps(let agent, _):
                title("Go on in \(agent.name)")
                paragraphs(WakeAgentWords.numbered(agent, again: controller.agentWasOpened))
                buttons {
                    Button("Open it again", action: controller.openAgentPage).buttonStyle(FatButton())
                    cancel
                }
            case .asking(let request):
                title("Let \(request.platform.agent) wake this Mac?")
                paragraphs(["Only allow this if you just connected Wake Mac in \(request.platform.name)."])
                buttons {
                    Button("Allow") { controller.answerAgent(allow: true) }.buttonStyle(FatButton()).disabled(!mayAllow)
                    Button("Don’t Allow") { controller.answerAgent(allow: false) }.buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
                        // Return says no too. A button can only have one shortcut.
                        .background(Button("") { controller.answerAgent(allow: false) }.keyboardShortcut(.defaultAction).opacity(0).accessibilityHidden(true))
                }
                .task {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { mayAllow = true }
                }
                .onDisappear { mayAllow = false }
            case .finishing: waiting("Connecting…")
            case .added(let agent):
                title(WakeAgentWords.isConnected(agent))
                paragraphs([WakeAgentWords.permission(agent)])
                buttons {
                    Button(WakeAgentWords.open(agent), action: controller.tryAgent).buttonStyle(FatButton()).keyboardShortcut(.defaultAction)
                    Button("Not now", action: controller.closeAddAgent).buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
                }
            case .trying(let agent):
                title(WakeAgentWords.goOn(agent))
                paragraphs(WakeAgentWords.numbered(WakeAgentWords.trial(agent)))
                buttons {
                    Button("Open it again", action: controller.tryAgent).buttonStyle(FatButton())
                    Button("Done", action: controller.closeAddAgent).buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
                }
            case .worked(let agent):
                let words = WakeAgentWords.worked(agent, controller)
                title(words.title)
                if let text = words.text { paragraphs([text]) }
                buttons { Button("Done", action: controller.closeAddAgent).buttonStyle(FatButton()).keyboardShortcut(.defaultAction) }
            case .failed(let problem, let agent):
                title("This didn’t work")
                paragraphs([problem.text(agent, ownServer: controller.ownServer?.isEmpty == false)])
                buttons {
                    if problem != .tooMany, problem != .yawnTooOld { Button("Try again") { controller.addAgent(agent) }.buttonStyle(FatButton()) }
                    if let next { Button("Next", action: next).buttonStyle(QuietButton()) } else { cancel }
                }
            }
        }
    }

    private var cancel: some View { Button("Cancel", action: controller.closeAddAgent).buttonStyle(QuietButton()).keyboardShortcut(.cancelAction) }

    private func buttons(@ViewBuilder _ all: () -> some View) -> some View { HStack(spacing: 16, content: all).padding(.top, 20) }

    @ViewBuilder private func waiting(_ words: String) -> some View {
        title(words)
        buttons { cancel }
    }
}
