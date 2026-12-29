import AppKit
import Testing
@testable import YawnUI

/// What was in front, and whether the user went somewhere else. No window is shown.
@MainActor struct InFrontTests {
    @Test func whatIsInFront() {
        let yawn = ScreenWindow(number: 1, pid: 10, frame: .init(x: 100, y: 100, width: 760, height: 500))
        let claude = ScreenWindow(number: 2, pid: 20, frame: .init(x: 0, y: 0, width: 1400, height: 900))
        let beside = ScreenWindow(number: 3, pid: 30, frame: .init(x: 900, y: 0, width: 300, height: 300))
        let menuBar = ScreenWindow(number: 4, pid: 40, frame: .init(x: 0, y: 0, width: 1400, height: 900), level: 24)
        let own = ScreenWindow(number: 5, pid: 10, frame: yawn.frame)
        #expect(ScreenWindow.isInFront(1, in: [menuBar, beside, own, yawn, claude]))
        #expect(!ScreenWindow.isInFront(1, in: [claude, yawn]))
        #expect(!ScreenWindow.isInFront(1, in: [claude]), "it is on another space or closed")
        #expect(ScreenWindow.front(of: 20, in: [yawn, .init(number: 6, pid: 20, frame: .init(x: 0, y: 0, width: 90, height: 20)), claude]) == claude.frame)
        #expect(ScreenWindow.front(of: 50, in: [yawn, claude]) == nil)
    }

    /// Without the titles, which macOS only gives to programs that may record the screen.
    @Test func whatMacOSSaysAboutAWindow() {
        let info: [String: Any] = [kCGWindowNumber as String: 7, kCGWindowOwnerPID as String: pid_t(9), kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0,
                                   kCGWindowBounds as String: CGRect(x: 5, y: 50, width: 100, height: 150).dictionaryRepresentation]
        #expect(ScreenWindow(info, mainHeight: 900) == ScreenWindow(number: 7, pid: 9, frame: .init(x: 5, y: 700, width: 100, height: 150)))
        #expect(ScreenWindow(info.merging([kCGWindowAlpha as String: 0.0]) { $1 }, mainHeight: 900) == nil)
        #expect(ScreenWindow([:], mainHeight: 900) == nil)
    }

    /// `open` is whether macOS's window is there at each look. The click is at 2.5.
    private func left(_ open: [Bool], click: Double?) -> Bool {
        nonisolated(unsafe) var i = 0
        let watch = PasswordWatch(isOpen: { open[i] }, now: { Double(i) }, pressed: { since in click.map { $0 > since } ?? false })
        for n in open.indices { i = n; #expect(watch.look()) }
        let left = watch.stop()
        #expect(!watch.look(), "the thread ends")
        return left
    }

    @Test func goingSomewhereElseAfterThePassword() {
        #expect(!left([false, true, true, false, false], click: nil), "typed it, and waited")
        #expect(!left([false, true, true, false], click: 2.5), "clicked OK")
        #expect(left([false, true, false, false, false], click: 2.5), "went on in another app while the helper was installed")
        #expect(!left([false, true, false, true, false], click: 2.5), "a wrong password, then another try")
        #expect(!left([false, false], click: 0.5), "never saw the window")
        #expect(!left([true, true], click: 0.5), "still there")
    }

    /// Yawn is opened again, or its menu opens a window. macOS's window stays in front and keeps the keyboard until it is gone.
    @Test func aWindowThatIsOpenedMeanwhileWaits() {
        func window(_ password: Int?) -> (PlayedTests.Pretend, InFront) {
            let window = PlayedTests.Pretend(), front = InFront(window)
            window.isReleasedWhenClosed = false
            front.passwordWindow = { password }
            return (window, front)
        }
        let (new, newFront) = window(7), (open, openFront) = window(7), (early, earlyFront) = window(nil), (gone, goneFront) = window(7)
        open.orderFrontRegardless()
        let after = AroundPassword.begin([])
        for front in [newFront, openFront, openFront, earlyFront, goneFront] { front.bring() }
        #expect(new.isBehind && new.came == 0 && new.level == .normal)
        #expect(open.came == 1 && !open.isBehind && open.level == .normal, "it stays where it is")
        #expect(early.came == 1 && early.level == .normal, "macOS's window isn't there yet, and comes above it")
        gone.close()
        after()
        #expect(new.came == 1 && new.level == .floating && open.came == 2 && early.came == 2 && gone.came == 0)
        openFront.bring()
        #expect(open.came == 3, "and from here on as always")
    }

    @Test func theMainScreenCountsFromTheTop() {
        #expect(ScreenWindow.flipped(.init(x: 10, y: 30, width: 100, height: 200), mainHeight: 900) == .init(x: 10, y: 670, width: 100, height: 200))
        // Above the main screen.
        #expect(ScreenWindow.flipped(.init(x: 0, y: -500, width: 100, height: 200), mainHeight: 900) == .init(x: 0, y: 1200, width: 100, height: 200))
    }

    @Test func theScreenshotToolIsNoMenuBar() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982), level = Int(CGWindowLevelForKey(.mainMenuWindow))
        func window(_ height: Double, _ level: Int) -> [String: Any] {
            [kCGWindowLayer as String: level, kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 1512, height: height).dictionaryRepresentation]
        }
        let screenshot = window(982, level), menuBar = window(33, level), dock = window(982, 20)
        #expect(NSScreen.menuBarHeight(on: screen, in: [screenshot, menuBar, dock]) == 33, "otherwise the menu opens below the screen")
        #expect(NSScreen.menuBarHeight(on: screen, in: [screenshot, dock]) == nil)
    }
}
