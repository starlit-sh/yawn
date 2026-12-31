import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// For people who go from button to button with Tab.
@MainActor @Suite(.serialized) struct KeyboardTests {
    private final class Key: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    private static func wait(_ seconds: Double) { RunLoop.main.run(until: .now + seconds) }

    /// System Settings > Keyboard > Keyboard navigation, only pretended, and only in the tests' own process.
    private static func withKeyboardNavigation(_ work: () throws -> Void) rethrows {
        let method = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isFullKeyboardAccessEnabled))!
        let yes: @convention(block) (NSObject) -> Bool = { _ in true }
        let usual = method_setImplementation(method, imp_implementationWithBlock(yes))
        defer { method_setImplementation(method, usual) }
        try work()
    }

    private static func stops(_ view: NSView) -> [NSView] { ("\(type(of: view))".contains("KeyViewProxy") ? [view] : []) + view.subviews.flatMap(stops) }

    private static func picture(_ host: NSView) throws -> CFData {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.cgImage?.dataProvider?.data)
    }

    nonisolated private static let isNew = ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0))

    /// macOS 15 gives the keyboard to no button in a window that is never on the screen. On the screen it does, and the line shows.
    @Test(.enabled(if: isNew),
          arguments: ["welcome", "password", "password27", "none", "phonecode", "readyskipped", "alwayson", "Settings: removing", "Settings: everything", "Settings: server"]) func everyButtonShowsThatItHasTheKeyboard(name: String) throws {
        _ = NSApplication.shared
        try Self.withKeyboardNavigation {
            let view = try #require(Shots.moments().first { $0.picture == name }?.view ?? Shots.smallShots.first { $0.name == name }?.view)
            let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
            let window = Key(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            window.recalculateKeyViewLoop()
            Self.wait(0.2)
            window.makeFirstResponder(host)
            Self.wait(0.2)
            let without = try Self.picture(host), stops = Self.stops(host)
            #expect(!stops.isEmpty)
            for stop in stops {
                window.makeFirstResponder(stop)
                Self.wait(0.3)
                #expect(try Self.picture(host) != without, "the button at \(stop.frame)")
            }
        }
    }

    /// Settings in a window that is never shown, with real key presses.
    @MainActor private final class Typed {
        let window: Key, host: NSView
        init(_ view: some View) {
            _ = NSApplication.shared
            host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).environment(\.accessibilityEnabled, true))
            window = Key(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            KeyboardTests.wait(0.3)
        }

        func press(_ code: UInt16, _ letters: String) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, characters: letters, charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code)!
                // As an app does it: a key goes to buttons with a shortcut only if nothing else wants it.
                window.sendEvent(event)
            }
            KeyboardTests.wait(0.3)
        }
        func escape() { press(53, "\u{1B}") }

        func wait(_ done: () -> Bool) async throws {
            for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(20)) }
            #expect(done())
        }
        /// The way that Tab goes, once around. A window that is never shown gives the keyboard to nothing with a real Tab.
        var way: [String] {
            window.recalculateKeyViewLoop()
            guard let first = KeyboardTests.stops(host).first else { return [] }
            var names = name(first).map { [$0] } ?? [], view = first.nextKeyView
            while let next = view, next !== first, names.count < 100 { names += name(next).map { [$0] } ?? []; view = next.nextKeyView }
            return names
        }
        func stop(_ label: String) -> NSView? { KeyboardTests.stops(host).first { name($0) == label } }
        private func name(_ view: NSView) -> String? {
            guard "\(type(of: view))".contains("KeyViewProxy") else { return nil }
            let frame = view.convert(view.bounds, to: nil), middle = CGPoint(x: frame.midX, y: window.frame.height - frame.midY)
            return Accessible.elements(in: window).first { !$0.label.isEmpty && $0.frame.contains(middle) }?.label
        }
        var said: [String] { Accessible.elements(in: window).map(\.label).filter { !$0.isEmpty } }
    }

    /// Everything in one group, and then the next one.
    @Test(.enabled(if: isNew), arguments: [CGSize(width: 1430, height: 800), .init(width: 1014, height: 520), .init(width: 700, height: 2000)]) func tabGoesFromGroupToGroup(room: CGSize) {
        _ = NSApplication.shared
        Self.withKeyboardNavigation {
            let way = Typed(SettingsView(controller: SettingsTests.full(false), room: room)).way
            #expect(way == ["Keep my Mac awake while agents work", "After an agent stops, stay awake for", "Show when an agent needs you",
                            "Set up iPhone again", "Let my iPhone wake this Mac", Wait.tap.title, Wait.open.title, "Battery drops to", "The Mac gets",
                            "Open Yawn when your Mac starts", "Theme", "Update Yawn automatically", "Count this Mac"] + WakePlatform.offered.map { "Connect \($0.agent)" }
                            + ["Use your own server…", "Remove Yawn…"])
        }
    }

    /// Return also ticks the row that has the keyboard, although it presses the main button everywhere else. Then it is for "Connect".
    @Test(.enabled(if: isNew), arguments: [(UInt16(36), "\r"), (49, " ")]) func aRowOfTheListCanBePressed(key: UInt16, letter: String) throws {
        _ = NSApplication.shared
        try Self.withKeyboardNavigation {
            let fake = AlwaysOnTests.fake(.closed, [.claude]), flow = SetupFlow(controller: fake, page: .alwaysOn), typed = Typed(SetupView(flow: flow, settled: true) {})
            #expect(typed.way == ["Next", "Dots, not selected", "Grok Bot, not selected"])
            typed.window.recalculateKeyViewLoop()
            typed.window.makeFirstResponder(typed.host)
            Self.wait(0.3)
            typed.window.makeFirstResponder(try #require(typed.stop("Grok Bot, not selected")))
            Self.wait(0.3)
            typed.press(key, letter)
            #expect(flow.chosen == [.grok] && fake.agentClicks.isEmpty && flow.page == .alwaysOn)
            Self.wait(0.3)
            typed.press(key, letter)
            #expect(key == 49 ? flow.chosen.isEmpty && fake.agentClicks.isEmpty : fake.agentClicks == ["add grok"])
            flow.close()
        }
    }

    /// No theme is more than another, so after the last one comes the first.
    @Test(.enabled(if: isNew)) func theArrowKeysGoRoundTheThemes() throws {
        _ = NSApplication.shared
        try Self.withKeyboardNavigation {
            let fake = SettingsTests.full(false), typed = Typed(SettingsView(controller: fake))
            typed.window.recalculateKeyViewLoop()
            typed.window.makeFirstResponder(typed.host)
            Self.wait(0.3)
            typed.window.makeFirstResponder(try #require(typed.stop("Theme")))
            Self.wait(0.3)
            for (key, letter, theme) in [(UInt16(123), "\u{F702}", Theme.dark), (124, "\u{F703}", .system), (124, "\u{F703}", .light), (126, "\u{F700}", .dark), (125, "\u{F701}", .light)] {
                typed.press(key, letter)
                #expect(fake.settings.theme == theme)
            }
            typed.window.makeFirstResponder(try #require(typed.stop("The Mac gets")))
            Self.wait(0.2)
            typed.press(124, "\u{F703}")
            #expect(fake.settings.heatLimit == .critical, "but very hot is the most")
        }
    }

    /// Also while somebody types, although the field takes the key first.
    @Test(arguments: ["Use your own server…", "Remove Yawn…"]) func escapeLeadsBack(link: String) async throws {
        let typed = Typed(SettingsView(controller: SettingsTests.full(false)))
        Accessible.press(link, in: typed.window)
        try await typed.wait { typed.said.contains("Cancel") && (link == "Remove Yawn…" || typed.window.firstResponder is NSTextView) }
        typed.escape()
        try await typed.wait { !typed.said.contains("Cancel") && typed.said.contains(link) }
    }

    /// Whoever asks for the field wants to type there, and Return sends it.
    @Test func theFieldForTheServerHasTheKeyboard() async throws {
        let fake = SettingsTests.full(false)
        fake.serverProblem = .noAnswer
        let typed = Typed(SettingsView(controller: fake))
        Accessible.press("Use your own server…", in: typed.window)
        try await typed.wait { typed.window.firstResponder is NSTextView }
        let editor = try #require(typed.window.firstResponder as? NSTextView)
        editor.insertText("https://yawn.example.invalid", replacementRange: .init(location: 0, length: 0))
        typed.press(36, "\r")
        try await typed.wait { typed.said.contains(ServerProblem.noAnswer.text) }
    }
}
