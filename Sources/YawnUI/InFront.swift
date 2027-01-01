import AppKit

// Bringing Yawn's windows to the front. `NSApp.activate()` is only a request, and macOS answers it later or not at all. Until
// Yawn is the active app, `makeKeyAndOrderFront` may put a window behind the active app's. And after its password window macOS
// gives the screen back to the app from before, sometimes only after Yawn has already asked. So for a moment the window is on
// a higher level, where neither matters.

/// What the user pressed lately, and whether that means they went somewhere else. Reading this needs no permission.
enum Pressed {
    /// Whether the user has clicked since `start`, or pressed or let go of a key like Command,
    /// which is used to switch apps.
    static func since(_ start: Double) -> Bool {
        let ago = ProcessInfo.processInfo.systemUptime - start
        return [CGEventType.leftMouseDown, .rightMouseDown, .flagsChanged].contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < ago
        }
    }

    /// Whether a key like Command is down.
    static func holdsKey() -> Bool {
        !CGEventSource.flagsState(.combinedSessionState).isDisjoint(with: [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn])
    }
}

@MainActor final class InFront {
    private let window: NSWindow
    private var settling: Task<Void, Never>?
    /// Since when a click means that the user went somewhere else. Nil until the window came to the front once.
    private var since: Double?
    /// The level to go back to. Beside another app it stays high.
    var level = NSWindow.Level.normal

    init(_ window: NSWindow) { self.window = window }

    static let moment = 1.2
    /// Where the user is. Tests have their own.
    var pressed: (Double) -> Bool = { Pressed.since($0) }, holdsKey = { Pressed.holdsKey() }
    var isActive = { NSApp.isActive }, screen = { ScreenWindow.all() }, passwordWindow = { PasswordWatch.window() }
    var now = { ProcessInfo.processInfo.systemUptime }, pause: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    func bring() {
        settling?.cancel()
        if AroundPassword.waits(self) { return showBehind() }
        let start = now()
        since = start
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.level = .floating
        window.orderFrontRegardless()
        NSApp.activate()
        window.makeKey()        // without ordering, which could put it behind the active app's window
        settling = Task { [weak self] in
            // If Command and a comma opened this window, letting go of Command isn't going somewhere else.
            var asked = 0, since = start, holds = self?.holdsKey() == true
            defer { if !Task.isCancelled { self?.since = since } }
            while let self, now() - start < Self.moment {
                await pause(0.1)
                guard !Task.isCancelled else { return }
                if holds { (holds, since) = (holdsKey(), now()) }
                if pressed(since) {
                    // macOS only tells Yawn a little after the click which app is in front now, and on a busy Mac that
                    // takes longer. If the click was in Yawn, the window just stays where it is during this wait.
                    await pause(0.2)
                    let heard = now() + 0.8
                    while isActive(), now() < heard, !Task.isCancelled { await pause(0.1) }
                    guard !Task.isCancelled else { return }
                    break
                }
                asked += 1
                if !isActive(), asked % 3 == 0 { NSApp.activate() } else if isActive(), !window.isKeyWindow, NSApp.keyWindow == nil { window.makeKey() }
            }
            self?.settle(since)
        }
    }

    /// Whether the user has gone to another app since the window came to the front. Yawn may not be the active app without that.
    var isLeft: Bool { !isActive() && since.map(pressed) ?? true }

    /// Shows the window on this level from now on, without the keyboard. While macOS asks for the password, the window stays
    /// where it is, and gets its level afterwards.
    func stay(on new: NSWindow.Level) {
        level = new
        if AroundPassword.isAsking { return }
        window.level = new
        window.orderFrontRegardless()
    }

    /// Leaves the front to the app where the user is.
    func stepBack() {
        settling?.cancel()
        window.level = level
        if window.isVisible, let other = screen().first(where: { $0.level == 0 && $0.pid != getpid() }) { window.order(.below, relativeTo: other.number) }
    }

    /// While macOS asks for the password, its window keeps the front and the keyboard.
    private func showBehind() {
        guard isClosed else { return }
        window.level = .normal
        if let password = passwordWindow() { window.order(.below, relativeTo: password) } else { window.orderFrontRegardless() }
    }

    var isClosed: Bool { !window.isVisible && !window.isMiniaturized }

    /// Right before macOS asks for the password. A window that is still on the higher level could lie on macOS's until the user
    /// has answered.
    func makeWay() {
        settling?.cancel()
        window.level = .normal
    }

    /// Call this once macOS has its answer. It gives the window its own level back.
    func goOn() { window.level = level }

    private func settle(_ start: Double) {
        guard window.isVisible else { return window.level = level }
        let other = screen().first { $0.level == 0 && $0.pid != getpid() }
        window.level = level
        guard level == .normal else { return }
        // Someone who went to another app in this moment wants to see that one.
        if pressed(start), !isActive(), let other { window.order(.below, relativeTo: other.number) } else { window.orderFrontRegardless() }
    }
}

/// A window on the screen, of any app. macOS only asks the user about screen recording when a program wants the titles
/// or pictures of windows. This reads neither.
struct ScreenWindow: Equatable {
    var number: Int, pid: pid_t, frame: CGRect, level: Int

    /// What macOS says about all windows on the screen, the front one first.
    static func list() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    @MainActor static func all() -> [ScreenWindow] {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return list().compactMap { .init($0, mainHeight: height) }
    }

    init?(_ info: [String: Any], mainHeight: Double) {
        guard let number = info[kCGWindowNumber as String] as? Int, let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let level = info[kCGWindowLayer as String] as? Int, let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds), info[kCGWindowAlpha as String] as? Double != 0 else { return nil }
        self.init(number: number, pid: pid, frame: Self.flipped(frame, mainHeight: mainHeight), level: level)
    }

    init(number: Int, pid: pid_t, frame: CGRect, level: Int = 0) { self.number = number; self.pid = pid; self.frame = frame; self.level = level }

    /// The one of `app` that the user has to do something in. Tooltips and other small ones don't count.
    static func front(of app: pid_t, in all: [ScreenWindow]) -> CGRect? {
        all.first { $0.pid == app && $0.level == 0 && $0.frame.width >= 200 && $0.frame.height >= 120 }?.frame
    }

    /// macOS shows AirDrop in a window of the app that sends. It has no name here, but it is the only new big one, and not
    /// as high as a menu.
    static func airDrop(in all: [ScreenWindow], except old: Set<Int>, of app: pid_t = getpid()) -> CGRect? {
        all.first { $0.pid == app && !old.contains($0.number) && $0.level < CGWindowLevelForKey(.mainMenuWindow) && $0.frame.width >= 200 && $0.frame.height >= 120 }?.frame
    }

    /// Whether nothing of another app lies on it.
    static func isInFront(_ number: Int, in all: [ScreenWindow]) -> Bool {
        guard let place = all.firstIndex(where: { $0.number == number }) else { return false }
        return !all[..<place].contains { $0.level == 0 && $0.pid != all[place].pid && $0.frame.intersects(all[place].frame) }
    }

    /// CoreGraphics counts down from the top of the main screen.
    static func flipped(_ frame: CGRect, mainHeight: Double) -> CGRect {
        .init(x: frame.minX, y: mainHeight - frame.maxY, width: frame.width, height: frame.height)
    }
}

/// How often macOS's password window was answered, whatever the answer was.
@MainActor @Observable final class PasswordAnswers {
    static let shared = PasswordAnswers()
    fileprivate(set) var count = 0
}

/// Around macOS's password window. Yawn's windows that were in front before are in front again after it, unless the user
/// has gone to another app.
@MainActor enum AroundPassword {
    /// Windows that were to come to the front meanwhile, for example because Yawn was opened again. Nil if macOS isn't asking.
    private static var late: [InFront]?
    static var isAsking: Bool { late != nil }

    /// True if the window has to wait. It comes to the front afterwards.
    static func waits(_ window: InFront) -> Bool {
        guard let others = late else { return false }
        late = others.filter { $0 !== window } + [window]
        return true
    }

    /// Call this right before macOS asks, and what it returns right after.
    static func begin(_ windows: [HostWindow]) -> () -> Void {
        let all = ScreenWindow.all()
        let inFront = windows.filter { $0.window.isVisible && ScreenWindow.isInFront($0.window.windowNumber, in: all) }
            .sorted { a, b in place(a, all) > place(b, all) }.map(\.front)       // the front one comes last, and gets the keyboard
        late = []
        windows.forEach { $0.front.makeWay() }
        CATransaction.flush()       // a new level only counts from here on, and otherwise that would be after the password
        let watch = PasswordWatch()
        watch.start()
        return {
            let asked = late ?? []
            late = nil
            PasswordAnswers.shared.count += 1
            windows.forEach { $0.front.goOn() }
            let left = watch.stop()
            // The click may have been on Yawn itself.
            if left, NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() { return }
            for window in inFront.filter({ front in !asked.contains { $0 === front } }) + asked where !window.isClosed { window.bring() }
        }
    }

    private static func place(_ window: HostWindow, _ all: [ScreenWindow]) -> Int { all.firstIndex { $0.number == window.window.windowNumber } ?? .max }
}

/// Watches when macOS's password window goes away, and whether the user clicked after that. Yawn itself only hears how it
/// ended once its helper is installed, and by then the user may be in another app. On a thread of its own, because the
/// main thread may stand still.
final class PasswordWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false, wasOpen = false
    private var closedAt: Double?
    private let isOpen: @Sendable () -> Bool, now: @Sendable () -> Double, pressed: @Sendable (Double) -> Bool

    init(isOpen: @escaping @Sendable () -> Bool = PasswordWatch.isOnScreen,
         now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
         pressed: @escaping @Sendable (Double) -> Bool = { Pressed.since($0) }) {
        self.isOpen = isOpen; self.now = now; self.pressed = pressed
    }

    func start() {
        Thread.detachNewThread { [self] in
            while look() { Thread.sleep(forTimeInterval: 0.25) }
        }
    }

    /// Looks once whether the password window is open. False after `stop`.
    func look() -> Bool {
        let open = isOpen()
        return lock.withLock {
            if ended { return false }
            if open { (wasOpen, closedAt) = (true, nil) } else if wasOpen, closedAt == nil { closedAt = now() }
            return true
        }
    }

    /// Whether the user went on somewhere else after the password. If the window was never seen, nobody knows, so no.
    func stop() -> Bool {
        let closed = lock.withLock { ended = true; return closedAt }
        // The click on its button is a little older than the end of the window.
        return closed.map { pressed($0) } ?? false
    }

    /// These two draw macOS's password windows. The names of programs, unlike the titles of windows, need no permission.
    static func window() -> Int? {
        ScreenWindow.list().first { ["SecurityAgent", "coreautha"].contains($0[kCGWindowOwnerName as String] as? String) }?[kCGWindowNumber as String] as? Int
    }
    static let isOnScreen: @Sendable () -> Bool = { window() != nil }
}
