import AppKit
import YawnCore

@MainActor enum VoiceOver {
    /// Reads this out at once and to the end. Without the priority, the title of a new page cuts it off.
    static func say(_ words: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

// Some of the texts on Yawn's screens. Short, plain, and never claiming more than has been checked.

extension AgentKind {
    var name: String { self == .claude ? "Claude Code" : "Codex" }
}

extension Array where Element == AgentKind {
    /// "Claude Code and Codex are working."
    var working: String {
        var names: [String] = []
        for agent in self where !names.contains(agent.name) { names.append(agent.name) }
        return switch names.count {
        case 0: "An agent is working."
        case 1: "\(names[0]) is working."
        default: "\(names.joined(separator: " and ")) are working."
        }
    }
}

func minutes(_ value: Double) -> String {
    value == 1 ? "1 minute" : "\(value.formatted(.number.precision(.fractionLength(0...1)))) minutes"
}

/// The settings with a time: their names, and the minutes to choose from.
enum Wait: CaseIterable {
    case agent, tap, open

    var title: String {
        switch self {
        case .agent: "After an agent stops, stay awake for"
        case .tap: "Awake after tapping Wake Mac"
        case .open: "Awake after opening an agent app"
        }
    }
    var choices: [Double] { self == .agent ? [0, 5, 10, 15, 30] : [5, 10, 15, 30] }
    var setting: WritableKeyPath<YawnSettings, Double> {
        switch self {
        case .agent: \.graceMinutes
        case .tap: \.tapMinutes
        case .open: \.openMinutes
        }
    }
}

extension PhoneTrouble {
    /// For the menu. Nil for a key that the iPhone may still have.
    var short: String? {
        switch self {
        case .network: "It doesn’t work on this network."
        case .vpnOrCable: "It’s on a VPN or network cable."
        case .helper: "Yawn’s helper isn’t running."
        case .macOS: "macOS doesn’t keep Yawn’s connection during sleep."
        case .noServer: "Yawn isn’t connected to its server."
        case .noKey: nil
        }
    }

    /// Shown near "Set up again", which asks for the password if the helper is missing.
    var text: String {
        switch self {
        case .noServer: "Your iPhone can’t wake this Mac now, because Yawn isn’t connected to its server."
        case .network: "Your iPhone can’t wake this Mac on this network."
        case .vpnOrCable: "Your iPhone can’t wake your Mac over a VPN or network cable. Connect your Mac to Wi-Fi without a VPN. Your iPhone can be anywhere."
        case .helper: "Your iPhone can’t wake this Mac, because Yawn’s helper isn’t running. Click “Set up again”."
        case .macOS: "Your iPhone can’t wake this Mac now, because macOS doesn’t keep Yawn’s connection during sleep."
        case .noKey: "Your iPhone might not wake this Mac, because Yawn can’t find its key in iCloud Drive. Click “Set up again”."
        }
    }
}

extension ServerProblem {
    var text: String {
        switch self {
        case .notAnAddress: "A server’s address looks like https://yawn-relay.example.workers.dev."
        case .noAnswer: "No Yawn server answers there. A\u{A0}new one can take a few minutes."
        case .offline: "Your Mac isn’t connected to the internet."
        case .setupIsOpen: "Close the window “Set up Yawn” first."
        case .notSaved: "macOS didn’t let Yawn save this. Restart your Mac, then try again."
        case .diskFull: DiskIsFull.text
        }
    }
}

extension SetupStep {
    /// For the steps about an agent.
    var agent: AgentKind { self == .claude ? .claude : .codex }
}
