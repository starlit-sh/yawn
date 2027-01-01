import AppKit
import SwiftUI
import YawnCore

/// The steps for the iPhone, opened from Settings. They take the place of Settings in the same window. The pillow goes from
/// its place there into their picture, and back at the end.
@MainActor @Observable final class PhoneSteps {
    private(set) var flow: SetupFlow?
    /// They are over, and the pillow is on its way back.
    private(set) var isLeaving = false
    @ObservationIgnored private(set) var stage = Stage()
    /// The window of Settings, and its pillow.
    @ObservationIgnored weak var host: HostWindow?
    @ObservationIgnored private weak var settings: SettingsStage?
    @ObservationIgnored private var mover: BesideMover?
    @ObservationIgnored private var size = CGSize.zero
    /// Only fades with Reduce Motion.
    @ObservationIgnored var isCalm = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    @ObservationIgnored private var landing: Task<Void, Never>?
    /// The window is closed. Nobody would see the steps.
    @ObservationIgnored private var isOver = false

    var isOpen: Bool { flow != nil && !isLeaving }

    /// Long enough for the pillow's way back.
    static let way = Duration.milliseconds(550)
    /// Until Shortcuts opens there is a moment to read, after everything has moved.
    @ObservationIgnored var pace = SetupFlow.Pace(look: .seconds(1.4))

    /// Nearly as large as setup, the window keeps its size. With larger text Settings is a lot bigger.
    static func size(from settings: CGSize) -> CGSize {
        abs(settings.width - SetupView.size.width) < 60 && abs(settings.height - SetupView.size.height) < 10 ? settings : SetupView.size
    }

    /// From the top left corner of Settings to that of the steps. Both have the same middle.
    static func corner(in settings: CGSize) -> CGPoint { .init(x: (settings.width - SetupView.size.width) / 2, y: (settings.height - SetupView.size.height) / 2) }

    func open(_ controller: any YawnControlling, newKey: Bool = false, from settings: SettingsStage, size: CGSize) {
        guard !isOpen, !isOver else { return }
        land()
        (self.settings, self.size) = (settings, size)
        stage = Stage()
        stage.start(from: settings.pillowInWindow.moved(from: Self.corner(in: size)))
        let flow = SetupFlow(controller: controller, pace: pace, phoneAgain: true, newKey: newKey)
        flow.end = { [weak self] in self?.end() }
        if let host {
            flow.cameBack = { [weak host] in host?.show() }
            flow.whileLookingAway = { await YawnPopUp.whileLookingAway(inWindow: $0, for: $1, worked: { $0 }, $2) }
            mover = BesideMover(host, flow, staysHere: true)
            mover?.isCalm = isCalm
            mover?.turn(to: Self.size(from: size))
        }
        self.flow = flow
        flow.start()
    }

    func fit(_ size: CGSize) { mover?.fit(size) }

    /// Back to Settings. `comes`: in front again, unless the user went to another app. The steps may have ended with a tap on the iPhone.
    func end(comes: Bool = true) {
        guard isOpen, let flow, let settings else { return }
        let isSmall = mover?.isBeside == true
        flow.close()
        mover?.finish(as: size)
        mover = nil
        // macOS may not know yet that the click was in Yawn.
        if comes, let host, flow.endedByClick || !host.front.isLeft { host.show() }
        if isSmall || isCalm() || flow.controller.removal != .no {
            settings.rise()
            self.flow = nil
            return
        }
        isLeaving = true
        stage.leave(to: settings.home.moved(from: Self.corner(in: size)))
        landing = Task { [weak self] in
            try? await Task.sleep(for: Self.way)
            if !Task.isCancelled { self?.land() }
        }
    }

    private func land() {
        landing?.cancel()
        guard isLeaving else { return }
        settings?.land(stage.pillow)
        (flow, isLeaving) = (nil, false)
    }

    /// The window is closing.
    func close() {
        isOver = true
        landing?.cancel()
        mover?.stop()
        mover = nil
        flow?.close()
        (flow, isLeaving) = (nil, false)
    }
}

private extension Pillow {
    func moved(from corner: CGPoint) -> Pillow {
        var new = self
        (new.x, new.y) = (x - corner.x, y - corner.y)
        return new
    }
}

/// How the steps lie over Settings. Nil in setup's own window.
struct OverSettings {
    let stage: Stage
    let isLeaving: Bool
    /// How much more room the pillow's way needs on each side.
    let margin: Double
}

private struct OverSettingsKey: EnvironmentKey { static let defaultValue: OverSettings? = nil }
extension EnvironmentValues {
    var overSettings: OverSettings? { get { self[OverSettingsKey.self] } set { self[OverSettingsKey.self] = newValue } }
}
