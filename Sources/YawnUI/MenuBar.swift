import AppKit
import Observation
import SwiftUI
import YawnCore

// Yawn's place in the menu bar: the icon, and the one window under it. The pop-up and the menu share that window, so
// there is never more than one of them, and one can turn into the other.

@MainActor enum YawnMenuBar {
    /// Call once. `popUps` decides when the pop-up shows.
    static func start(_ controller: any YawnControlling, _ popUps: PopUpKeeper?, openSetup: @escaping () -> Void, openSettings: @escaping () -> Void) {
        YawnPopUp.hanger.start(controller, popUps, openSetup, openSettings)
    }
}

@MainActor enum YawnPopUp {
    static let hanger = Hanger()

    /// The end of setup: only the pillow for a moment, then the menu.
    static func hello(on screen: NSScreen?) { hanger.hello(on: screen) }

    /// The middle of the icon on this screen. Nil before it is there, or if there is no room for it in the menu bar.
    static func iconMiddle(on screen: NSScreen?) -> CGPoint? {
        guard let icon = hanger.icon, let frame = icon.frame else { return nil }
        guard let screen, icon.window?.screen != screen else { return .init(x: frame.midX, y: frame.midY) }
        let place = screen.place(of: icon)
        return .init(x: place.x, y: place.y + frame.height / 2)
    }

    /// For the end of setup, where the menu opens without a click on the icon.
    static func openMenu() { hanger.openMenu(byItself: true) }

    /// Someone who is already typing in another app must not lose the next letters to a menu that opens by itself. A click
    /// still works in it. With VoiceOver it's only of use with the keyboard.
    static func takesKeyboard(byItself: Bool, yawnIsActive: Bool, voiceOver: Bool) -> Bool { !byItself || yawnIsActive || voiceOver }

    /// Yawn shuts its eyes and turns away, then `work` may open macOS's password window. After that it looks back.
    /// Only one pillow does that. `inWindow` is for a window that the user can see and whose own pillow looks away meanwhile.
    @discardableResult
    static func whileLookingAway<Result>(inWindow: Bool, for time: Duration = Motion.lookAway, worked: (Result) -> Bool,
                                         _ work: () async -> Result) async -> Result {
        await hanger.whileLookingAway(inWindow: inWindow, for: time, worked: worked, work)
    }
}

// MARK: - The icon

@MainActor final class MenuBarItem: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let pressed: () -> Void

    init(_ pressed: @escaping () -> Void) {
        self.pressed = pressed
        super.init()
        item.button?.target = self
        item.button?.action = #selector(press)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])  // menus open before the button is let go
    }

    @objc private func press() { pressed() }

    func show(_ image: NSImage, _ label: String) {
        item.button?.image = image
        item.button?.setAccessibilityLabel(label)
    }

    var window: NSWindow? { item.button?.window }

    var frame: NSRect? {
        guard let window, window.screen != nil, window.frame.width > 0 else { return nil }
        return window.frame
    }
}

extension NSScreen {
    /// The middle of the icon and the lower edge of the menu bar.
    @MainActor fileprivate func place(of icon: MenuBarItem?) -> CGPoint {
        // The icon is as far from the right edge on every screen. If it can't be found, the corner will do.
        var x: CGFloat = frame.maxX - PopUpStage.edge
        if let window = icon?.window, let its = window.screen, window.frame.width > 0 { x = Self.middle(of: window.frame, on: its.frame, seenOn: frame) }
        return .init(x: x, y: frame.maxY - (menuBarHeight ?? safeAreaInsets.top))
    }

    static func middle(of icon: CGRect, on its: CGRect, seenOn screen: CGRect) -> CGFloat { screen.maxX - (its.maxX - icon.midX) }

    /// Nil while there is no menu bar, for example over a full-screen app. Needs no permission.
    fileprivate var menuBarHeight: Double? { Self.menuBarHeight(on: frame, in: ScreenWindow.list()) }

    /// Other windows can lie as high as the menu bar. macOS's Screenshot covers the whole screen there while its bar is
    /// open, so only a flat one counts.
    static func menuBarHeight(on screen: CGRect, in windows: [[String: Any]]) -> Double? {
        for window in windows where window[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.mainMenuWindow)) {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds),
                  abs(rect.minX - screen.minX) < 1, abs(rect.width - screen.width) < 1, rect.height < 100 else { continue }
            return rect.height
        }
        return nil
    }
}

extension PopUpKeeper {
    /// Shows the pop-up or takes it away. If it can't be shown now, this may put it off, or close it because the
    /// open menu says the same. `isAsking`: macOS asks for the password, is about to, or has just done so. `menu`:
    /// the title of the open menu, or nil. `waiting`: the title the menu has while an agent waits. `show` returns
    /// false if there is no screen.
    func follow(isAsking: Bool, menu: String?, waiting: String?, show: (PopUp) -> Bool, hide: () -> Void) {
        if isAsking {
            if case .yawn = popUp { putOff() }      // macOS's window may stay open for long
            return
        }
        guard let popUp else { return hide() }
        guard let menu else {
            if !show(popUp) { putOff() }
            return
        }
        // The open menu usually says the same already. If not, the pop-up may still come after it.
        if case .agents = popUp, menu != waiting { return }
        switch popUp {
        // The menu doesn't name the agent, and this is said only once.
        case .yawn(.connection): putOff()
        // Once an agent works again, the menu only says that.
        case .yawn(.cutOff): if menu == MenuWords.early { close() } else { putOff() }
        default: close(unseen: true)
        }
    }
}

// MARK: - The window

@MainActor final class Hanger: NSObject {
    private(set) var icon: MenuBarItem?
    var controller: (any YawnControlling)?
    var keeper: PopUpKeeper?
    private var openSetup: () -> Void = {}, openSettings: () -> Void = {}

    private final class Panel: NSPanel {
        /// Only the menu needs the keyboard. The pop-up lets typing go on where it was.
        var isMenu = false
        var pressed: (NSEvent) -> Bool = { _ in false }
        var staysHidden = false
        override func orderFrontRegardless() { if !staysHidden { super.orderFrontRegardless() } }
        override func makeKeyAndOrderFront(_ sender: Any?) { if !staysHidden { super.makeKeyAndOrderFront(sender) } }
        override var canBecomeKey: Bool { isMenu }
        override var canBecomeMain: Bool { false }
        /// It may reach over the edge of the screen, where the empty part of the window is.
        override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
        override func sendEvent(_ event: NSEvent) { if event.type != .keyDown || !pressed(event) { super.sendEvent(event) } }
        override func performKeyEquivalent(with event: NSEvent) -> Bool { pressed(event) || super.performKeyEquivalent(with: event) }
    }

    private final class Host: NSHostingView<PopUpView> {
        /// One click is enough, although another app is in front.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    let stage = PopUpStage()
    /// Tells VoiceOver. Tests listen here.
    var say: @MainActor (String) -> Void = VoiceOver.say
    /// For tests: everything as usual, but nothing comes on the screen, and nothing outside closes the menu.
    var staysHidden = false
    var hangs: Bool { panel != nil }
    private var panel: Panel?
    /// For tests.
    var window: NSWindow? { panel }
    private var link: CADisplayLink?
    private var last = 0.0, nextLook = 0.0
    /// How many times macOS is about to ask for the password, or asks. The pop-ups wait until that is over.
    private var questions = 0
    /// The pillow turns back, and is still there for a moment.
    private var looksBack = false
    var isAsking: Bool { questions > 0 || looksBack }
    /// What closes the menu from outside, while it is open.
    private var monitors: [Any] = []
    private var closedAt = 0.0
    /// When the icon opened the menu. Nil if it opened by itself.
    private var openedAt: Double?
    /// Keeps the menu from closing right after it was opened, if macOS reports only then that another app came to the
    /// front. See `outsideChanged`.
    private var holding: Task<Void, Never>?
    enum Keyboard { case menu, window, elsewhere }
    /// Who has the keyboard: the menu, another window of Yawn, or another app. Tests have their own.
    lazy var keyboard: () -> Keyboard = { [weak self] in
        if self?.panel?.isKeyWindow == true { return .menu }
        return NSApp.windows.contains { $0.isKeyWindow } ? .window : .elsewhere
    }
    lazy var takeKeyboard: () -> Void = { [weak self] in self?.panel?.makeKeyAndOrderFront(nil) }
    var pressed: (Double) -> Bool = { Pressed.since($0) }
    var now = { ProcessInfo.processInfo.systemUptime }, pause: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    private var voiceOver: NSKeyValueObservation?

    override init() {
        super.init()
        stage.pointerMoved = { [weak self] in self?.keeper?.pointer(inside: $0) }
        stage.closePressed = { [weak self] in self?.keeper?.close() }
        stage.gone = { [weak self] in self?.takeDown() }
        stage.chose = { [weak self] in self?.say($0) }
    }

    func start(_ controller: any YawnControlling, _ keeper: PopUpKeeper?, _ openSetup: @escaping () -> Void, _ openSettings: @escaping () -> Void) {
        self.controller = controller; self.keeper = keeper; self.openSetup = openSetup; self.openSettings = openSettings
        icon = MenuBarItem { [weak self] in self?.iconPressed() }
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.voiceOverChanged() }
        }
        followStatus()
        followPopUp()
    }

    /// With VoiceOver, it takes a while to hear the pop-up and to get to its buttons. So then it stays
    /// until it is closed or answered.
    private func voiceOverChanged() {
        stage.staysOpen = NSWorkspace.shared.isVoiceOverEnabled
        keeper?.staysOpen(stage.staysOpen)
    }

    // MARK: Icon and menu

    /// Keeps the icon up to date, and the menu while it is open.
    func followStatus() {
        guard let controller else { return }
        withObservationTracking {
            let look = controller.menuLook, motion = IconMotion.shared
            icon?.show(MenuBarArt.image(motion.isShowingWink ? .needs : look.face, left: motion.left, stretch: motion.stretch, room: 2),
                       "Yawn. \(look.words.title)")
            if stage.isMenu {
                let card = card(controller)
                if let old = stage.card, old.words != card.words { say("\(card.words.title). \(card.words.text)") }
                if stage.card != card { stage.show(.menu(card)) }
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.followStatus() }
        }
    }

    func card(_ controller: any YawnControlling) -> MenuCard {
        MenuCard(controller, enterPassword: { [weak self] in
            self?.letGo()
            Task { await self?.askForPassword(controller) }
        }, openSetup: { [weak self] in
            self?.closeMenu()
            self?.openSetup()
        }, openSettings: { [weak self] in
            self?.closeMenu()
            self?.openSettings()
        }, turnSleepOn: { [weak self] in
            if controller.steps[.keepAwake] != .done { self?.letGo() }
            Task { await self?.turnSleepBackOn(controller) }
        }, setupIsOpen: YawnWindows.setupIsOpen)
    }

    private func askForPassword(_ controller: any YawnControlling) async {
        await whileLookingAway(inWindow: false, worked: { $0 }) {
            await controller.run(.keepAwake)
            return controller.steps[.keepAwake] == .done
        }
        sayHowItEnded(controller)
    }

    /// For VoiceOver. Everyone else sees it in the pillow's face and in the icon. An open setup says it itself.
    private func sayHowItEnded(_ controller: any YawnControlling) {
        guard !YawnWindows.setupIsOpen else { return }
        switch controller.steps[.keepAwake] {
        case .done: say(SetupFlow.allowed)
        case .failed: say(controller.passwordProblem?.curly ?? SetupFlow.failed)
        default: break      // the user pressed Cancel
        }
    }

    private func turnSleepBackOn(_ controller: any YawnControlling) async {
        guard controller.steps[.keepAwake] != .done else { return await controller.turnSleepBackOn() }
        await whileLookingAway(inWindow: false, worked: { $0 }) {
            await controller.turnSleepBackOn()
            return controller.steps[.keepAwake] == .done
        }
        sayHowItEnded(controller)
        guard controller.sleepTrouble != nil else { return }
        looksBack = false       // no time for that: the menu says why
        openMenu()
    }

    private func iconPressed() {
        let event = NSApp.currentEvent, isClick = event?.type == .leftMouseDown || event?.type == .rightMouseDown
        if stage.isMenu { return closeMenu() }
        // This same click may already have closed the menu, by taking the keyboard away from it. Then it
        // must not open the menu again.
        if isClick, let event, event.timestamp <= closedAt, ProcessInfo.processInfo.systemUptime - closedAt < 0.3 { return }
        openMenu(on: isClick ? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } : nil, fromIcon: true)
    }

    func openMenu(on screen: NSScreen? = nil, byItself: Bool = false, fromIcon: Bool = false) {
        guard let controller, !stage.isMenu, !isAsking else { return }
        // A pop-up on this screen turns into the menu. One on another screen can't.
        if let panel, let screen, panel.screen != screen { drop() }
        guard putUp(on: screen ?? icon?.window?.screen), let panel else { return }
        IconMotion.shared.isShowingWink = false     // the end of setup may still show it
        stage.show(.menu(card(controller)))
        keeper?.close()
        panel.isMenu = true
        if YawnPopUp.takesKeyboard(byItself: byItself, yawnIsActive: NSApp.isActive, voiceOver: stage.staysOpen) { takeKeyboard() }
        openedAt = fromIcon ? now() : nil
        if !staysHidden { watchOutside() }
    }

    private func closeMenu() {
        guard stage.isMenu else { return }
        letGo()
        stage.hide()
    }

    /// The menu gives the keyboard back, and nothing outside matters any more.
    private func letGo() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        for center in [NotificationCenter.default, NSWorkspace.shared.notificationCenter] {
            for name in Self.reasonsToClose { center.removeObserver(self, name: name, object: nil) }
        }
        closedAt = ProcessInfo.processInfo.systemUptime
        holding?.cancel()
        holding = nil
        guard let panel else { return }
        panel.isMenu = false
        // Only a window that goes away gives the keyboard back. So the menu's window goes and comes right back without
        // it, and the animation can go on.
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    private static let reasonsToClose = [
        NSWindow.didResignKeyNotification, NSApplication.didChangeScreenParametersNotification,
        NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
    ]

    private func watchOutside() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // Clicks in other apps need no permission, unlike keys.
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in MainActor.assumeIsolated { self?.closeMenu() } },
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
                MainActor.assumeIsolated {
                    if let self, event.window !== self.panel, event.window !== self.icon?.window { self.closeMenu() }
                }
                return event
            },
        ].compactMap { $0 }
        for name in Self.reasonsToClose {
            let isAboutApps = name == NSWorkspace.didActivateApplicationNotification || name == NSWorkspace.activeSpaceDidChangeNotification
            (isAboutApps ? NSWorkspace.shared.notificationCenter : .default)
                .addObserver(self, selector: #selector(outsideChanged), name: name, object: name == NSWindow.didResignKeyNotification ? panel : nil)
        }
    }

    static let moment = 1.0

    /// Another app may come to the front because of a click just before the one on the icon, and macOS may only say so once the menu
    /// is open. That must not close it. Whoever really goes somewhere else has clicked or pressed a key like Command since.
    @objc func outsideChanged(_ news: Notification) {
        guard [NSWorkspace.didActivateApplicationNotification, NSWindow.didResignKeyNotification].contains(news.name),
              let openedAt, now() - openedAt < Self.moment, !pressed(openedAt) else { return closeMenu() }
        holding?.cancel()
        holding = Task { [weak self] in await self?.hold(since: openedAt) }
    }

    /// Takes the keyboard back if the other app got it. If that doesn't work, the menu closes after all.
    private func hold(since openedAt: Double) async {
        while !Task.isCancelled, stage.isMenu {
            let isOver = now() - openedAt >= Self.moment
            switch keyboard() {
            case .menu: break
            case .window: return closeMenu()
            case .elsewhere:
                if isOver || pressed(openedAt) { return closeMenu() }
                takeKeyboard()
            }
            if isOver { return }
            await pause(0.1)
        }
    }

    /// True if the key meant something to the menu.
    private func pressed(_ event: NSEvent) -> Bool {
        guard stage.isMenu else { return false }
        let command = event.modifierFlags.contains(.command)
        switch (event.keyCode, command) {
        case (53, _): closeMenu()                                                       // Escape
        case (125, false), (124, false): stage.select(1)                                // down, right
        case (126, false), (123, false): stage.select(-1)                               // up, left
        case (48, false): stage.select(event.modifierFlags.contains(.shift) ? -1 : 1)   // Tab
        case (36, false), (76, false), (49, false): stage.pressSelected()               // Return, Enter, Space
        default:
            guard command else { return false }
            switch event.charactersIgnoringModifiers {
            case ",": closeMenu(); openSettings()
            case "q": controller?.quit()
            case "w": closeMenu()
            default: return false
            }
        }
        return true
    }

    // MARK: Pop-up

    /// Call once. It goes on by itself, and a second one would say every pop-up twice.
    func followPopUp() {
        withObservationTracking { _ = keeper?.popUp } onChange: { [weak self] in
            Task { @MainActor in self?.followPopUp() }
        }
        showPopUp()
    }

    private func showPopUp() {
        keeper?.follow(isAsking: isAsking, menu: stage.isMenu ? stage.card?.words.title ?? "" : nil, waiting: controller?.status.waiting,
                       show: { show(.ask(ask($0))) }, hide: { if case .ask = stage.content { stage.hide() } })
    }

    func ask(_ popUp: PopUp) -> PopUpStage.Ask {
        switch popUp {
        case .yawn(.connection(let agents)):
            return .init(lost: agents) { [weak self] in self?.keeper?.open() }
        case .agents(let askers):
            return .init(askers) { [weak self] in self?.keeper?.open($0) }
        case .yawn(.password):
            let isUpdate = controller?.oldHelperWorks == true
            return .init(text: isUpdate ? MenuWords.update : Account.popUp(), buttons: [.init(title: "Enter password") { [weak self] in
                guard let self, let controller else { return }
                Task { await self.askForPassword(controller) }
            }], width: isUpdate ? 318 : Account.isAdmin ? 396 : 424)
        case .yawn(.sleep):
            return .init(turnSleepOn: { [weak self] in
                guard let self, let controller else { return }
                keeper?.close()
                Task {
                    await self.turnSleepBackOn(controller)
                    if controller.sleepTrouble != nil { self.openMenu() }       // it says why
                }
            }, leaveIt: { [weak self] in self?.keeper?.close() })
        case .yawn(.cutOff(let reason)):
            return .init(cutOff: reason)
        case .yawn(.setup):
            return .init(text: "Yawn isn’t fully set up", buttons: [.init(title: "Finish setup") { [weak self] in self?.keeper?.open() }], width: 318)
        }
    }

    func hello(on screen: NSScreen?) {
        guard !stage.isOpen, !isAsking else { return openMenu(byItself: true) }
        show(.hello, on: screen)
        stage.after(1.6) { [weak self] in
            guard let self, stage.content == .hello else { return }
            IconMotion.shared.isShowingWink = false
            openMenu(byItself: true)
        }
    }

    @discardableResult
    func whileLookingAway<Result>(inWindow: Bool, for time: Duration = Motion.lookAway, worked: (Result) -> Bool, _ work: () async -> Result) async -> Result {
        questions += 1
        var isHere = false
        if inWindow { await makeRoom(time) } else { isHere = await lookAway() }
        let result = await work()
        questions -= 1
        if isHere, hangs { lookBack(happy: worked(result)) } else if !isAsking, keeper?.popUp != nil { showPopUp() }
        return result
    }

    /// The pillow in Yawn's window looks away, and there should be only one. So a pop-up or menu under the icon closes,
    /// and is gone before macOS asks.
    private func makeRoom(_ time: Duration) async {
        keeper?.close()
        if stage.isMenu { letGo() }
        stage.hide(atOnce: true)
        try? await Task.sleep(for: time)
        if hangs { takeDown() }
    }

    /// Returns when the pillow has turned away. False if one already looks away.
    private func lookAway() async -> Bool {
        guard questions == 1 else { return false }
        looksBack = false
        let wasOpen = stage.isOpen
        if putUp(besideMiddle: true) { stage.lookAway() }
        keeper?.close()
        try? await Task.sleep(for: wasOpen || stage.isCalm ? Motion.lookAway : .milliseconds(500))
        return true
    }

    private func lookBack(happy: Bool) {
        looksBack = true
        stage.lookBack(happy: happy)
        stage.after(happy ? 1.1 : 0.6) { [weak self] in
            guard let self else { return }
            looksBack = false
            if keeper?.popUp != nil { showPopUp() } else { stage.hide() }
        }
    }

    /// False if there is no screen.
    @discardableResult private func show(_ content: PopUpStage.Content, on screen: NSScreen? = nil) -> Bool {
        guard putUp(on: screen) else { return false }
        IconMotion.shared.isShowingWink = content == .hello
        stage.show(content)
        if case .ask(let ask) = content { say(ask.text) }
        return true
    }

    // MARK: Putting it up

    /// Puts the empty window under the icon, on the screen someone is using. False if there is no screen.
    private func putUp(on screen: NSScreen? = nil, besideMiddle: Bool = false) -> Bool {
        if panel != nil { return true }
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return false }
        let place = screen.place(of: icon), size = PopUpStage.size
        stage.isCalm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        stage.hang(at: place.x, on: screen.frame, besideMiddle: besideMiddle)
        let panel = Panel(contentRect: .init(x: place.x - stage.iconX, y: place.y - size.height, width: size.width, height: size.height),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.staysHidden = staysHidden
        panel.title = "Yawn"
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = true
        panel.pressed = { [weak self] in self?.pressed($0) ?? false }
        if let controller { panel.followTheme(of: controller) }
        let host = Host(rootView: PopUpView(stage: stage))
        host.sizingOptions = []
        panel.contentView = host
        panel.orderFrontRegardless()
        self.panel = panel
        last = 0
        link = host.displayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
        return true
    }

    @objc private func tick(_ link: CADisplayLink) {
        let time = last == 0 ? 1 / 60 : min(0.05, link.timestamp - last)
        last = link.timestamp
        guard let frame = panel?.frame else { return }
        let mouse = NSEvent.mouseLocation, point = CGPoint(x: mouse.x - frame.minX, y: frame.maxY - mouse.y)
        stage.tick(time, mouse: point)
        guard let panel else { return }     // `stage.tick` may have taken it down
        // Around the shape the window is empty, and clicks belong to what is behind it.
        let ignores = !stage.takesClick(at: point)
        if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
        // Over a full-screen app the menu bar slides away under the pointer, and the menu goes with it.
        if stage.isMenu, last > nextLook, let screen = panel.screen {
            nextLook = last + 0.4
            let y = screen.frame.maxY - (screen.menuBarHeight ?? screen.safeAreaInsets.top) - frame.height
            if abs(y - frame.minY) > 0.5 { panel.setFrameOrigin(.init(x: frame.minX, y: y)) }
        }
    }

    private func takeDown() {
        drop()
        IconMotion.shared.isShowingWink = false
        if !isAsking, keeper?.popUp != nil { showPopUp() }     // something new came while it was leaving
    }

    private func drop() {
        link?.invalidate()
        link = nil
        panel?.orderOut(nil)
        panel = nil
        looksBack = false
        stage.reset()
    }
}
