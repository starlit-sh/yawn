import AppKit
import SwiftUI
import YawnCore

// While a step happens in another app, setup's window gets small and stands beside that app's window, in front of
// everything, so the user still sees what to do. Afterwards it goes back to the middle.

/// Where the small window goes. All frames count up from the bottom of the main screen, like AppKit's.
enum Beside {
    struct Screen: Equatable {
        var frame: CGRect
        /// Without the menu bar and the Dock.
        var room: CGRect

        init(frame: CGRect, room: CGRect) { self.frame = frame; self.room = room }
        @MainActor init(_ screen: NSScreen) { self.init(frame: screen.frame, room: screen.visibleFrame) }
    }

    static let gap = 12.0, edge = 12.0

    /// Before the other window is there: at the right edge, where it covers the least of what will open. Or at the left one.
    static func waiting(_ size: CGSize, in room: CGRect, onLeft: Bool = false) -> CGRect {
        inside(room, .init(x: onLeft ? room.minX + edge : room.maxX - edge - size.width, y: room.midY - size.height / 2, width: size.width, height: size.height))
    }

    /// Beside `window` and level with it. It stays on the side where it is, if there is room. Without room on either side,
    /// it goes to the corner where it covers the least. That is never the middle, where apps have their buttons.
    /// With `onLeft`, it goes to the left edge of the screen, or to the right of `window` if only there it covers nothing.
    static func place(_ size: CGSize, beside window: CGRect, from now: CGRect, on screens: [Screen], onLeft: Bool = false) -> CGRect? {
        guard let screen = screens.max(by: { covered($0.frame, window) < covered($1.frame, window) }), covered(screen.frame, window) > 0 else { return nil }
        let room = screen.room, y = window.midY - size.height / 2
        let right = CGRect(x: window.maxX + gap, y: y, width: size.width, height: size.height)
        if onLeft {
            let atEdge = waiting(size, in: room, onLeft: true)
            return covered(atEdge, window) > 0 && right.maxX <= room.maxX ? inside(room, right) : atEdge
        }
        let left = CGRect(x: window.minX - gap - size.width, y: y, width: size.width, height: size.height)
        let isLeft = screen.frame.contains(CGPoint(x: now.midX, y: now.midY)) && now.midX < window.midX
        for (side, fits) in isLeft ? [(left, left.minX >= room.minX), (right, right.maxX <= room.maxX)]
            : [(right, right.maxX <= room.maxX), (left, left.minX >= room.minX)] where fits {
            return inside(room, side)
        }
        let area = room.insetBy(dx: edge, dy: edge)
        let corners = [(area.maxX - size.width, area.maxY - size.height), (area.maxX - size.width, area.minY),
                       (area.minX, area.minY), (area.minX, area.maxY - size.height)]
            .map { CGRect(origin: .init(x: $0.0, y: $0.1), size: size) }
        // The first one wins if several cover the same.
        return corners.reduce(corners[0]) { covered($1, window) < covered($0, window) - 1 ? $1 : $0 }
    }

    static func middle(_ size: CGSize, of room: CGRect) -> CGRect {
        .init(x: (room.midX - size.width / 2).rounded(), y: (room.midY - size.height / 2).rounded(), width: size.width, height: size.height)
    }

    static func inside(_ room: CGRect, _ frame: CGRect) -> CGRect {
        .init(x: clamp(frame.minX, room.minX, max(room.minX, room.maxX - frame.width)).rounded(),
              y: clamp(frame.minY, room.minY, max(room.minY, room.maxY - frame.height)).rounded(), width: frame.width, height: frame.height)
    }

    private static func covered(_ a: CGRect, _ b: CGRect) -> Double {
        let both = a.intersection(b)
        return both.isNull ? 0 : both.width * both.height
    }
}

/// Whoever sends the user to another app.
@MainActor protocol SendsElsewhere: AnyObject {
    var sentTo: SetupFlow.Elsewhere? { get }
    var endedQuietly: Bool { get }
}

extension SetupFlow: SendsElsewhere {}

extension SetupFlow.Elsewhere {
    /// ChatGPT has its list of chats on the left. The button and the form that the guide for Dots shows are in the middle and on the right.
    var isOnLeft: Bool { self == .cloud(.chatgpt) }
}

extension AgentAdding.Page {
    /// Where the user is now to connect an agent, or to send its first message.
    var elsewhere: SetupFlow.Elsewhere? {
        switch self {
        case .steps(let agent, _): .cloud(agent)
        case .trying(let agent): .chat(agent)
        default: nil
        }
    }
}

/// Moves setup's window between the middle and the other app. It never touches the other app's window.
@MainActor final class BesideMover: NSObject {
    private let host: HostWindow
    private let flow: any SendsElsewhere
    private var size = CGSize.zero
    private var app: pid_t?
    /// The windows that were there before macOS's one for AirDrop.
    private var old: Set<Int> = []
    private(set) var isBeside = false
    private var isOver = false
    /// In the window of Settings, it goes back to where the user had it. Setup goes to the middle.
    private let staysHere: Bool
    private var home: CGRect?
    private var looking: Task<Void, Never>?
    /// Where it was put last. If it is somewhere else, the user has moved it, and then it stays there.
    private var put: CGRect?
    private var isHeld = false
    private var isMovedByUser: Bool { isHeld || link == nil && put != nil && host.window.frame != put }
    private var link: CADisplayLink?
    private var last = 0.0
    private var springs: [Spring] = []
    private var before: NSWindow.CollectionBehavior = []
    /// With Reduce Motion, the window jumps to its place. In tests too, because their window isn't on the screen and so
    /// no clock ticks for it.
    var isCalm = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(_ host: HostWindow, _ flow: any SendsElsewhere, staysHere: Bool = false) {
        self.host = host; self.flow = flow; self.staysHere = staysHere
        super.init()
        watch()
        NotificationCenter.default.addObserver(self, selector: #selector(outOfTheDock), name: NSWindow.didDeminiaturizeNotification, object: host.window)
    }

    /// The window is closing.
    func stop() {
        isOver = true
        looking?.cancel()
        link?.invalidate()
        link = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    /// Another size around the same middle.
    func turn(to size: CGSize) { if size != host.window.frame.size { go(to: resized(host.window.frame, size)) } }

    /// The steps are over, and the window is Settings again with this size.
    func finish(as size: CGSize) {
        let place = isBeside ? home ?? host.window.frame : link == nil ? host.window.frame : put ?? host.window.frame
        if isBeside { stepAside() }
        go(to: resized(place, size))
        let moving = link
        link = nil
        stop()
        link = moving       // it runs to the end
    }

    private func resized(_ frame: CGRect, _ size: CGSize) -> CGRect {
        if frame.size == size { return frame }
        let new = CGRect(x: (frame.midX - size.width / 2).rounded(), y: (frame.midY - size.height / 2).rounded(), width: size.width, height: size.height)
        return (host.window.screen ?? NSScreen.main).map { Beside.inside($0.visibleFrame, new) } ?? new
    }

    /// The step may have gone to another app while the window was in the Dock.
    @objc private func outOfTheDock() { follow() }

    /// The words of the small window changed, and with them its height.
    func fit(_ new: CGSize) {
        let new = CGSize(width: new.width.rounded(.up), height: new.height.rounded(.up))
        guard new != size, new.width > 0 else { return }
        size = new
        guard isBeside else { return }
        let now = host.window.frame
        if isMovedByUser { go(to: .init(x: now.minX, y: now.maxY - new.height, width: new.width, height: new.height)); isHeld = true } else { place() }
    }

    private func watch() {
        withObservationTracking { _ = flow.sentTo } onChange: { [weak self] in
            Task { @MainActor in self?.watch(); self?.follow() }
        }
    }

    private func follow() {
        guard !isOver, isBeside != (flow.sentTo != nil) else { return }
        // Someone may have put the small one into the Dock. It comes out again as the big one, like after any other step.
        if isBeside { comeBack() } else if host.window.isVisible { goBeside() }
    }

    private func goBeside() {
        isBeside = true
        home = staysHere ? link == nil ? host.window.frame : put : nil
        app = nil
        put = nil
        isHeld = false
        let window = host.window
        before = window.collectionBehavior
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        // AirDrop's window is one of Yawn's too, so no other app gets between them. It opens later, and stays on top.
        let isAirDrop = flow.sentTo == .airDrop
        if isAirDrop { old = Set(ScreenWindow.all().map(\.number)) }
        host.front.stay(on: isAirDrop ? .normal : .floating)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(opened), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        place()
        looking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(0.25))
                guard !Task.isCancelled, let self else { return }
                place()
            }
        }
    }

    private func comeBack() {
        stepAside()
        let window = host.window
        if let home { go(to: home) } else if let room = (window.screen ?? NSScreen.main)?.visibleFrame { go(to: Beside.middle(SetupView.size, of: room)) }
        if flow.endedQuietly, !host.front.isActive() { host.front.stepBack() } else { host.show() }
    }

    /// No longer in front of the other app.
    private func stepAside() {
        isBeside = false
        looking?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        let window = host.window
        host.front.level = .normal
        window.collectionBehavior = before
    }

    /// The first app that comes to the front is the one the user was sent to. For Shortcuts the name is known.
    @objc private func opened(_ notification: Notification) {
        guard app == nil, ![nil, .shortcuts, .airDrop].contains(flow.sentTo), let new = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              new.processIdentifier != getpid() else { return }
        app = new.processIdentifier
        place()
    }

    private func place() {
        guard isBeside, size.width > 0 else { return }
        let window = host.window
        if isMovedByUser { return }
        if flow.sentTo == .shortcuts { app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.shortcuts").first?.processIdentifier }
        let now = put ?? window.frame, onLeft = flow.sentTo?.isOnLeft == true
        let other = flow.sentTo == .airDrop ? ScreenWindow.airDrop(in: ScreenWindow.all(), except: old) : app.flatMap { ScreenWindow.front(of: $0, in: ScreenWindow.all()) }
        if let other,
           let new = Beside.place(size, beside: other, from: now, on: NSScreen.screens.map(Beside.Screen.init), onLeft: onLeft) {
            go(to: new)
        } else if put == nil || put?.size != size, let room = (window.screen ?? NSScreen.main)?.visibleFrame {
            go(to: Beside.waiting(size, in: room, onLeft: onLeft))
        }
    }

    // MARK: Motion

    private func go(to new: CGRect) {
        guard new != put else { return }
        put = new
        let window = host.window, targets = [new.minX, new.minY, new.width, new.height]
        guard !isCalm(), let view = window.contentView else { return window.setFrame(new, display: true) }
        let now = window.frame
        if link == nil { springs = [now.minX, now.minY, now.width, now.height].map { Spring($0, 190, 23) } }
        for i in springs.indices { springs[i].target = targets[i] }
        guard link == nil else { return }
        last = 0
        link = view.displayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let time = last == 0 ? 1 / 60 : min(0.05, link.timestamp - last)
        last = link.timestamp
        inSteps(time) { step in for i in springs.indices { springs[i].step(step) } }
        guard !springs.allSatisfy({ $0.isDone(within: 0.4) }), host.window.isVisible, let put else {
            link.invalidate()
            self.link = nil
            if let put { host.window.setFrame(put, display: true) }
            return
        }
        // Its size may swing too, but never below that of the small window.
        let size = CGSize(width: max(springs[2].x, min(put.width, self.size.width)), height: max(springs[3].x, min(put.height, self.size.height)))
        host.window.setFrame(.init(origin: .init(x: springs[0].x, y: springs[1].x), size: size), display: true)
    }
}

// MARK: - What the window shows

/// Setup, or only the sentence and the picture while the user is in another app.
struct SetupWindow: View {
    let flow: SetupFlow
    var fit: (CGSize) -> Void = { _ in }
    let onClose: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.overSettings) private var over

    var body: some View {
        ZStack {
            if flow.sentTo == nil {
                SetupView(flow: flow, onClose: onClose).transition(.opacity)
            } else if flow.sentTo == .cloud(.chatgpt) {
                DotsGuideView(controller: flow.controller, stop: flow.stopAdding).onGeometryChange(for: CGSize.self) { $0.size } action: { fit($0) }.transition(.opacity)
            } else {
                SmallSetup(flow: flow).environment(\.overSettings, nil).onGeometryChange(for: CGSize.self) { $0.size } action: { fit($0) }.transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(over == nil ? Sky(scheme).back : .clear)
        .animation(still ? .easeOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.9), value: flow.sentTo == nil)
    }
}

struct SmallSetup: View {
    let flow: SetupFlow
    var settled = false

    static let width = 300.0
    private static let side = 22.0, scale = 0.6

    @Environment(\.colorScheme) private var scheme
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Lines(words.title, 25, 900, line: 28, tracking: -0.3, width: Self.width - 2 * Self.side, most: 1.3)
                .accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
            if let text = words.text {
                // The iPhone's picture leaves less room.
                Lines(text, isAirDrop ? 14 : 15, 600, line: isAirDrop ? 18 : 20, width: Self.width - 2 * Self.side, most: isAirDrop ? 1.12 : 1.3).padding(.top, 8)
            }
            if case .remoteControl(let agent) = flow.sentTo { FindSetting(setting: RemoteStart.setting(agent), width: Self.width - 2 * Self.side).padding(.top, 10) }
            if let lines = cloudSteps {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in Lines(line, 15, 600, line: 20, width: Self.width - 2 * Self.side) }
                }
                .padding(EdgeInsets(top: 8, leading: 0, bottom: 6, trailing: 0))
            }
            drawing
            HStack(spacing: 14) {
                if hasNext { Button("Next") { flow.next() }.buttonStyle(FatButton(height: 40, side: 18, size: 15)).fixedSize() }
                if let openAgain, flow.isSlow || isCloud, !flow.movesOn { Button(PhoneWords.openAgain, action: openAgain).buttonStyle(QuietButton(size: 14)).fixedSize() }
                if case .remoteControl = flow.sentTo { Button("Back") { flow.comeBack() }.buttonStyle(QuietButton(size: 14)).fixedSize() } else if isCloud {
                    Button("Back", action: flow.stopAdding).buttonStyle(QuietButton(size: 14)).fixedSize()
                } else {
                    Button(flow.isPhoneAgain ? "Back" : "Not now") { flow.skip() }.buttonStyle(QuietButton(size: 14)).fixedSize()
                }
            }
            .environment(\.textScale, 1)        // three of them have to fit
            .frame(height: 42, alignment: .leading)
            .padding(.leading, hasNext ? 0 : -4)
        }
        .padding(EdgeInsets(top: 40, leading: Self.side, bottom: 14, trailing: Self.side))
        .frame(width: Self.width, alignment: .leading)
        .fixedSize()
        .background(Sky(scheme).back)
        .foregroundStyle(Sky(scheme).text)
        .onAppear { titleFocused = true }
    }

    private var openAgain: (() -> Void)? {
        switch flow.sentTo {
        case .shortcuts: flow.addShortcut
        case .agent: flow.openCodex
        case .remoteControl(let agent): { flow.openRemoteControl(for: agent) }
        case .cloud: flow.controller.openAgentPage
        case .chat: flow.controller.tryAgent
        case .airDrop, .browser, nil: nil
        }
    }
    private var isAdding: Bool { flow.sentTo == .shortcuts }
    private var isCloud: Bool { cloudSteps != nil }
    /// What to do on the page of an agent in the cloud, or in its chat.
    private var cloudSteps: [String]? {
        switch flow.sentTo {
        case .cloud(let agent): WakeAgentWords.numbered(agent, again: flow.controller.agentWasOpened)
        case .chat(let agent): WakeAgentWords.numbered(WakeAgentWords.trial(agent))
        default: nil
        }
    }
    private var isAirDrop: Bool { flow.sentTo == .airDrop }
    private var hasNext: Bool { flow.phonePart == (isAdding ? .add : .send) && flow.hasNext }

    private var words: (title: String, text: String?) {
        switch flow.sentTo {
        case .shortcuts, nil: (PhoneWords.long(.add, flow.phoneApp), PhoneWords.reason)
        case .airDrop: (PhoneWords.long(.send, flow.phoneApp), flow.help)
        case .agent: ("Approve Yawn", flow.request)
        case .browser(let agent): ("Install \(agent.name)", "Setup continues as soon as it’s installed.")
        case .remoteControl: ("Turn on Remote Control", nil)
        case .cloud(let agent): ("Go on in \(agent.name)", nil)
        case .chat(let agent): (WakeAgentWords.goOn(agent), nil)
        }
    }

    /// The right half of setup's own picture. Nil for steps with more words, because those need the room.
    private var picture: (SetupPicture, part: CGRect)? {
        switch flow.sentTo {
        case .shortcuts, nil: (.addShortcut, .init(x: 352, y: 0, width: 388, height: 506))        // room between the laptop and the button
        case .airDrop: (.send, .init(x: 338, y: 36, width: 422, height: 424))
        case .agent, .browser, .remoteControl, .cloud, .chat: nil
        }
    }

    @ViewBuilder private var drawing: some View {
        if let (picture, part) = picture {
            SetupScene(picture: picture, settled: settled)
                .offset(x: -part.minX, y: -part.minY)
                .frame(width: part.width, height: part.height, alignment: .topLeading)
                .clipped()
                .scaleEffect(Self.scale)
                .frame(width: part.width * Self.scale, height: part.height * Self.scale)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                .accessibilityHidden(true)
        }
    }
}

/// What the user has to look for in the settings of an agent's app. The names there are in heavier type.
struct FindSetting: View {
    let setting: RemoteStart.Setting, width: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            line("Find", 15, 600)
            line("“\(setting.name)”", 16, 900)
            line(setting.act, 15, 600).padding(.top, 7)
            line(setting.choices, 16, 900)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(setting.sentence)
        .accessibilityAddTraits(.isStaticText)
    }

    private func line(_ words: String, _ size: Double, _ weight: Int) -> some View { Lines(words, size, weight, line: 20, width: width) }
}
