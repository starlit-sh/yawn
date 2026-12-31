import AppKit
import SwiftUI
import YawnCore
import YawnPower
import YawnUI

// In this target, only this file uses YawnUI, where the windows and the menu are.

/// How this copy was started. Anything unexpected, like a test or `swift run`, never gets near the real Mac.
enum Launch: Equatable {
    case real, demo, refused
    /// The demo with everything set up, except perhaps the iPhone, and the last page of setup open.
    case lastPage(iPhone: Bool)

    static let bundleID = "sh.starlit.yawn"

    init(environment: [String: String], bundleID: String?, bundlePath: String) {
        if environment["YAWN_DEMO"] == "1" { self = .demo }
        else if environment["YAWN_DEMO"] == "last-page" { self = .lastPage(iPhone: false) }
        else if environment["YAWN_DEMO"] == "last-page-iphone" { self = .lastPage(iPhone: true) }
        else if bundleID == Self.bundleID, bundlePath.hasSuffix(".app") { self = .real }
        else { self = .refused }
    }

    static let current = Launch(environment: ProcessInfo.processInfo.environment, bundleID: Bundle.main.bundleIdentifier,
                                bundlePath: Bundle.main.bundlePath)
}

@main enum Main {
    static func main() {
        PasswordChild.runIfAsked()
        guard Launch.current != .refused else {
            fputs("Open Yawn.app, or set YAWN_DEMO=1 for a pretend version that changes nothing.\n", stderr)
            exit(1)
        }
        YawnApp.main()
    }
}

struct YawnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene { YawnKeys(controller: delegate.controller) }
}

/// Runs `work` when another process asks this one to stop (SIGTERM). Not from the main queue: `terminate` waits inside
/// the call for tasks that need the main queue, so called from there it would wait forever.
@MainActor func onTerminateSignal(_ work: @escaping @MainActor () -> Void) -> any DispatchSourceSignal {
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
    source.setEventHandler { @Sendable in outsideMainQueue(work) }
    source.activate()
    return source
}

/// Runs `work` soon, on the main thread but not as part of the main queue.
func outsideMainQueue(_ work: @escaping @MainActor () -> Void) {
    RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(work) }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// Removing Yawn ends inside a task, where `terminate` alone would wait forever. See `onTerminateSignal`.
@MainActor func quitYawn() { outsideMainQueue { NSApp.terminate(nil) } }

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    lazy var controller = Controller(Self.pieces(Launch.current))
    private var lock: InstanceLock?
    private var terminateSignal: (any DispatchSourceSignal)?
    var started = false
    /// A link opened Yawn, not the user.
    private var openedByLink = false
    private var quitting = false, answered = false
    /// install.sh asked Yawn to quit, and opens the new version in a moment.
    private var isBeingReplaced = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // macOS sends the link that opened Yawn right after this.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(opened(_:reply:)), forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    /// Any web page can open such a link, so nothing happens unless the user is adding an agent now, took too long for it or has just left it.
    @objc func opened(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard started else { openedByLink = true; return }
        guard let link = Self.link(event), controller.opened(link, from: Self.sender(event)) else { return }
        YawnWindows.showAgent(controller)
    }

    static func link(_ event: NSAppleEventDescriptor) -> URL? { event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue.flatMap { URL(string: $0) } }
    static func sender(_ event: NSAppleEventDescriptor) -> pid_t? {
        event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr)).map(\.int32Value).flatMap { $0 > 0 ? $0 : nil }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // no Dock icon, also outside an app bundle
        // install.sh asks an old copy to quit with this signal. Yawn must let the Mac sleep again first, as when it
        // quits in any other way. Before `started` there is nothing to let go of, and an open question could hold
        // everything up, so Yawn then just exits.
        terminateSignal = onTerminateSignal { [self] in quitForInstaller() }
        // macOS only provides this event while this method runs.
        let quietly = Self.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent)
        listen(to: .default, NSWorkspace.shared.notificationCenter)
        Task { await start(quietly: quietly) }
    }

    /// `workspace` is the center where macOS reports that the Mac woke up.
    func listen(to center: NotificationCenter, _ workspace: NotificationCenter) {
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            center.addObserver(self, selector: #selector(cameToFront), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(wokeUp), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func quitForInstaller() {
        guard started else { exit(0) }
        isBeingReplaced = true
        NSApp.terminate(nil)
        isBeingReplaced = false     // only reached if Yawn didn't quit, for example because the password window is open
    }

    private static func pieces(_ launch: Launch) -> Pieces {
        switch launch {
        case .demo: .demo()
        case .lastPage(let iPhone): .demo(lastPage: true, iPhone: iPhone)
        case .real, .refused: .real()
        }
    }

    @objc private func cameToFront() { if started { controller.cameToFront() } }
    @objc private func wokeUp() { if started { controller.wokeUp() } }

    /// macOS marks the "open" event it sends to login items.
    static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    /// `quietly` means that macOS opened Yawn at login. Then setup doesn't open, even if it isn't finished. The only
    /// exception is a lost helper: setup opens for that once.
    private func start(quietly: Bool) async {
        if Launch.current == .real {
            if quietly, MoveToApplications.isNeeded(bundlePath: Bundle.main.bundlePath) { return NSApp.terminate(nil) }
            if await MoveToApplications.offer() { return NSApp.terminate(nil) }
            do { lock = try InstanceLock(folder: SavedFiles.folder) } catch {
                if error == .noLock { InstanceLock.showProblem(folder: SavedFiles.folder) }
                return NSApp.terminate(nil)
            }
            if !MoveToApplications.isNeeded(bundlePath: Bundle.main.bundlePath) { Task { await OpenAgain().start() } }
        }
        started = true
        HelperSleepBlocker.aroundPassword { YawnWindows.aroundPassword() }
        controller.popUps?.showSetup = { [controller] in YawnWindows.showSetup(controller, only: $0) }
        YawnMenu.start(controller, controller.popUps)
        await controller.start()
        if case .lastPage = Launch.current {
            try? await Task.sleep(for: .seconds(0.5))       // the pretend iPhone needs a moment
            return YawnWindows.showLastPage(controller)
        }
        // Without the password Yawn can't do its job, so setup opens. Perhaps the user only just moved Yawn to
        // Applications, as setup had told them. Setup asks for nothing before a click. If something else stops working
        // later, the menu and a pop-up say so.
        if controller.opensSetup(quietly: quietly || openedByLink) { YawnWindows.showSetup(controller, again: !controller.neverHadPassword) }
    }

    /// Opening Yawn again while it runs, for people who can't find the menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard started, !hasVisibleWindows || YawnWindows.setupIsOpen else { return false }
        if controller.opensSettings, !YawnWindows.setupIsOpen { YawnWindows.showSettings(controller) } else { YawnWindows.showSetup(controller) }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Usually macOS's password window just closes when Yawn quits. But sometimes Yawn's main thread is blocked
        // while that window is open. Quitting would then wait forever for tasks that can't run. So the user has to
        // answer first, even if macOS is logging out.
        if HelperSleepBlocker.standsStill { return .terminateCancel }
        guard started else { return .terminateNow }
        guard !quitting else { return .terminateLater }
        // macOS gives a reason only when it is logging out, restarting or shutting down.
        let quitReason: AEKeyword = 0x7768_793F     // "why?"
        let macOSAsked = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: quitReason) != nil
        if controller.updateCameTooLate(macOSAsked: macOSAsked) { return .terminateCancel }
        quitting = true
        OpenAgain.stop()
        // In both cases `stop` must not put a closed Mac to sleep. During an installation that would cut off
        // install.sh, and perhaps the agent that runs it.
        let mayNotSleep = macOSAsked || isBeingReplaced
        Task { await controller.stop(macIsShuttingDown: mayNotSleep); answer() }
        // Yawn quits after 6 s even if this hangs, because the helper turns sleep back on by itself once Yawn is gone.
        // install.sh only waits 10 s.
        Task { try? await Task.sleep(for: .seconds(6)); answer() }
        return .terminateLater
    }

    private func answer() {
        guard !answered else { return }
        answered = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}
