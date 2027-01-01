import AppKit
import SwiftUI
import YawnCore

// What the app uses from this module: `YawnKeys` in its `App` body, `YawnMenu` for the icon, and `YawnWindows`.
//
// The controller must be `@Observable`, or the screens won't notice changes. It should also:
// - mark steps this Mac doesn't need as `.notNeeded` before setup opens, so they never show
// - keep checking a step while it's `.needsYou`, and set `.done` only once that's confirmed
// - stop waiting when `run` is cancelled, which happens when the user leaves the step

@MainActor public enum YawnMenu {
    /// Call once, when the app is ready. Puts the icon in the menu bar.
    public static func start(_ controller: any YawnControlling, _ popUps: PopUpKeeper?) {
        YawnMenuBar.start(controller, popUps, openSetup: { YawnWindows.showSetup(controller) },
                          openSettings: { YawnWindows.showSettings(controller) })
    }
}

/// The app's body. SwiftUI wants a scene, and with one it also makes the menus at the top of the screen, so Copy, Close
/// and Quit work in Yawn's windows. macOS's own settings window is never opened.
public struct YawnKeys: Scene {
    private let controller: any YawnControlling

    public init(controller: any YawnControlling) { self.controller = controller }

    public var body: some Scene {
        // An app needs a scene. This one shows nothing: `Settings` would open an empty window at launch.
        MenuBarExtra("Yawn", isInserted: .constant(false)) { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { YawnWindows.showSettings(controller) }.keyboardShortcut(",")
                }
                // SwiftUI's own would end the app without asking the controller.
                CommandGroup(replacing: .appTermination) {
                    Button("Quit Yawn") { controller.quit() }.keyboardShortcut("q")
                }
                CommandGroup(replacing: .saveItem) {
                    Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
                }
            }
    }
}

@MainActor public enum YawnWindows {
    private static var setup: HostWindow?
    private static weak var flow: SetupFlow?
    private static var settings: HostWindow?
    private static var phoneSteps: PhoneSteps?
    private static var mover: BesideMover?
    private static var guide: DotsGuideWindow?

    /// Call this right before macOS asks for the password, and what it returns right after.
    public static func aroundPassword() -> () -> Void { AroundPassword.begin([setup, settings].compactMap { $0 }) }

    /// Whether setup is open and something is left to do. On the last page, that is only so if the password is missing
    /// or no agent is connected. Yawn has no icon in the Dock, and Command-Tab leaves it out. So if another window covers
    /// setup, the menu and opening Yawn again bring it back.
    /// The steps for the iPhone in Settings count too.
    public static var setupIsOpen: Bool { setup != nil && flow.map(isUnfinished) ?? false || phoneSteps?.isOpen == true }
    static func isUnfinished(_ flow: SetupFlow) -> Bool { flow.page != .finish || flow.ending != .ready }

    /// `only`: the agents to connect, while the others stay as they are. `again`: the user was through setup before
    /// and doesn't need the welcome.
    public static func showSetup(_ controller: any YawnControlling, only: [AgentKind]? = nil, again: Bool = false) {
        showSetup(controller, lastPage: false, only: only, again: again)
    }

    /// Only the demo uses this. Otherwise the user gets there through setup.
    public static func showLastPage(_ controller: any YawnControlling) { showSetup(controller, lastPage: true) }

    /// Whether the open setup window can't show what is wanted now, so that a new one has to replace it. The last page
    /// is in the way if nothing is left to do there, or if the user wants to set up the iPhone from Settings. So is the page about
    /// agents in the cloud then, because it comes after the iPhone. And every page if the iPhone gets a new key, because setup only
    /// makes one if there is none. Any other page is in the way if this setup doesn't come to the
    /// agents in `only` any more.
    static func isInTheWay(_ flow: SetupFlow?, phoneAgain: Bool, newKey: Bool = false, only: [AgentKind]? = nil) -> Bool {
        guard let flow else { return false }
        if newKey || phoneAgain && flow.page == .alwaysOn { return true }
        return flow.page == .finish ? phoneAgain || !isUnfinished(flow) : only.map { !flow.connects($0) } ?? false
    }

    /// "Set up" beside the iPhone in Settings. True if an open setup window is enough for that. Otherwise Settings shows the steps itself.
    static func goesOnInSetup(newKey: Bool) -> Bool {
        if isInTheWay(flow, phoneAgain: true, newKey: newKey) { setup?.window.close() }
        setup?.show()
        return setup != nil
    }

    /// One setup window is enough, so the one that is already open stays, unless it `isInTheWay`. The same goes for the steps in Settings.
    private static func showSetup(_ controller: any YawnControlling, lastPage: Bool, only: [AgentKind]? = nil, again: Bool = false) {
        if let phoneSteps, phoneSteps.isOpen {
            if !isInTheWay(phoneSteps.flow, phoneAgain: false, only: only) { return settings?.show() ?? () }
            phoneSteps.end(comes: false)
        }
        if isInTheWay(flow, phoneAgain: false, only: only) { setup?.window.close() }
        if setup == nil {
            let flow = SetupFlow(controller: controller, only: only)
            // Coming back to finish: the welcome was already read.
            if lastPage { flow.start(at: .finish) } else if again || controller.steps.values.contains(.done) { flow.start() }
            let window = HostWindow(title: "Set up Yawn", resizes: true) { close in
                SetupWindow(flow: flow, fit: { mover?.fit($0) }, onClose: { flyOut(flow, close) })
            }
            mover = BesideMover(window, flow)
            window.window.followTheme(of: controller)
            // Steps happen in other windows, macOS's own or ChatGPT's. After each one, setup is in front again.
            window.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            flow.cameBack = { [weak window] in window?.show() }
            flow.whileLookingAway = { await YawnPopUp.whileLookingAway(inWindow: $0, for: $1, worked: { $0 }, $2) }
            flow.end = { [weak window] in window?.window.close() }
            window.onClose = { mover?.stop(); mover = nil; flow.close(); setup = nil }
            setup = window
            self.flow = flow
        }
        setup?.show()
    }

    enum Goodbye { case close, menu, flight }
    /// The end of setup shows where Yawn is from now on.
    static func goodbye(_ ending: SetupFlow.Ending, still: Bool) -> Goodbye { ending == .notAllowed ? .close : still ? .menu : .flight }

    /// The pillow goes to its place in the menu bar. The little pop-up comes down there and turns into the menu. With Reduce
    /// Motion only the menu opens. Without an icon to fly to, the window just closes.
    private static func flyOut(_ flow: SetupFlow, _ close: @escaping () -> Void) {
        // The pillow stays on the screen that setup is on. With two screens, macOS shows a window on only one of them,
        // so the pillow would vanish on its way to the other.
        let screen = setup?.window.screen, still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let window = setup?.window, let icon = YawnPopUp.iconMiddle(on: screen) else { return close() }
        switch goodbye(flow.ending, still: still) {
        case .close: close()
        case .menu:
            close()
            // The menu closes when another window or app comes to the front, and that happens as this window goes.
            Task {
                try? await Task.sleep(for: .seconds(0.3))
                YawnPopUp.openMenu()
            }
        case .flight:
            let pillow = Stage.inWindow?.pillow ?? Stage.pillow(in: flow.ending == .ready ? .ready(phone: nil) : .notConnected, textScale: EnvironmentValues().textScale)
            let start = CGPoint(x: window.frame.minX + pillow.x, y: window.frame.maxY - pillow.y)
            Flight.fly(pillow, from: start, to: icon) { YawnPopUp.hello(on: screen) }
            close()
        }
    }

    static var settingsAreOpen: Bool { settings != nil }

    /// After Yawn was removed, Settings shows a last page. Closing the window then quits Yawn, like the button "Done".
    static func settingsClosed(_ controller: any YawnControlling) {
        if controller.removal.isOver { controller.quit() }
        // How connecting an agent ended was read by now. Setup may show the same page.
        if !controller.agentAdding.isGoingOn, controller.agentAdding != .closed, flow?.page != .alwaysOn { controller.closeAddAgent() }
    }

    /// Where an agent in the cloud is being added. Call this when it has a question.
    public static func showAgent(_ controller: any YawnControlling) {
        if let setup, flow?.page == .alwaysOn { return setup.show() }
        phoneSteps?.end(comes: false)       // the question is in Settings
        showSettings(controller)
    }

    private static weak var followed: (any YawnControlling)?
    /// After Allow the browser is in front. Yawn comes back once it knows how that ended.
    private static func followAgent(of controller: any YawnControlling) {
        guard followed == nil else { return }
        followed = controller
        let before = controller.agentAdding
        // Settings is behind the browser now. Setup shows this guide in its own window.
        if before.elsewhere != nil, guide == nil, setup == nil || flow?.page != .alwaysOn {
            guide = DotsGuideWindow(controller, back: { showSettings(controller) }) { guide = nil }
        }
        withObservationTracking { _ = controller.agentAdding } onChange: {
            Task { @MainActor in
                guard let controller = followed else { return }
                followed = nil
                guard settings != nil else { return }
                if controller.agentAdding.isEnd(of: before) { showAgent(controller) }
                followAgent(of: controller)
            }
        }
    }

    public static func showSettings(_ controller: any YawnControlling) {
        if settings == nil {
            let steps = PhoneSteps()
            let window = HostWindow(title: "Yawn Settings", resizes: true) { _ in SettingsView(controller: controller, phoneSteps: steps) }
            steps.host = window
            window.window.followTheme(of: controller)
            window.onClose = { steps.close(); (settings, phoneSteps) = (nil, nil); settingsClosed(controller) }
            (settings, phoneSteps) = (window, steps)
            followAgent(of: controller)
        }
        settings?.show()
    }
}

/// A window that its content fills completely, also behind the title bar. It tells the content when it can't
/// be seen, so animations stop.
@MainActor final class HostWindow: NSObject, NSWindowDelegate {
    @MainActor @Observable final class Sight { var visible = false }

    let window: NSWindow
    let sight = Sight()
    let front: InFront
    var onClose: () -> Void = {}
    static let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]

    /// With `resizes`, the window takes the size of its content only when it opens. After that, `BesideMover` sets it.
    init<Content: View>(title: String, resizes: Bool = false, window: NSWindow? = nil, @ViewBuilder content: (@escaping () -> Void) -> Content) {
        let window = window ?? NSWindow(contentRect: .zero, styleMask: Self.style, backing: .buffered, defer: true)
        self.window = window
        front = InFront(window)
        super.init()
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        let view = content { [weak window] in window?.close() }
        let seen = Seen(sight: sight, content: view.ignoresSafeArea())
        if resizes {
            // A controller would pull the window back to the size it had.
            let host = NSHostingView(rootView: seen), size = host.fittingSize
            host.sizingOptions = []
            host.safeAreaRegions = []
            window.contentView = host
            window.setContentSize(size)
            return
        }
        let host = NSHostingController(rootView: seen)
        host.sizingOptions = .preferredContentSize
        // Once the window is up, room for the title bar would make it 28 taller than its content.
        host.safeAreaRegions = []
        window.contentViewController = host
        window.setContentSize(host.view.fittingSize)
    }

    func show() {
        if !window.isVisible, !window.isMiniaturized { center() }
        front.bring()
    }

    /// In the very middle. `NSWindow.center` puts it higher.
    private func center() {
        guard let room = NSScreen.main?.visibleFrame else { return window.center() }
        window.setFrame(Beside.middle(window.frame.size, of: room), display: false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        sight.visible = window.occlusionState.contains(.visible)
    }

    func windowWillClose(_ notification: Notification) {
        sight.visible = false
        onClose()
    }

    private struct Seen<Content: View>: View {
        let sight: Sight
        let content: Content
        var body: some View { content.environment(\.moving, sight.visible) }
    }
}
