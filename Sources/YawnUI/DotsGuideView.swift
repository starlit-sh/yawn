import AppKit
import SwiftUI
import YawnCore

// ChatGPT has no link that fills in its form. This guide stands beside the browser and shows what to click there. The names are the
// ones on ChatGPT's page in January 2027.

/// Two pages. The page turns once the user has pasted both texts, see `DotsGuide`.
struct DotsGuideView: View {
    let controller: any YawnControlling
    let stop: () -> Void

    static let width = SmallSetup.width, side = 22.0
    static var room: Double { width - 2 * side }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var still
    @AccessibilityFocusState private var focused: Int?

    private var guide: DotsGuide { controller.dotsGuide }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if guide.page == 0 { fill.transition(.opacity) } else { finish.transition(.opacity) }
            }
            HStack(spacing: 14) {
                Button(PhoneWords.openAgain, action: controller.openAgentPage)
                if guide.page == 0 { Button("Next") { controller.turnDotsGuide(to: 1) } }
                Button("Back") { if guide.page == 0 { stop() } else { controller.turnDotsGuide(to: 0) } }
            }
            .buttonStyle(QuietButton(size: 14))
            .environment(\.textScale, 1)        // three of them have to fit
            .frame(height: 42, alignment: .leading)
            .padding(.leading, -4)
        }
        .padding(EdgeInsets(top: 38, leading: Self.side, bottom: 14, trailing: Self.side))
        .frame(width: Self.width, alignment: .leading)
        .fixedSize()
        .background(Sky(scheme).back)
        .foregroundStyle(Sky(scheme).text)
        .animation(still ? .easeOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.8), value: guide)
        .onAppear { focused = 0 }
        .onChange(of: guide.page) { focused = guide.page * 2 }
        .onChange(of: guide.filled) { if guide.filled == [.name] { VoiceOver.say("Now paste into \(Self.label(.address)).") } }
    }

    @ViewBuilder private func step(_ index: Int) -> some View {
        let words = WakeAgentWords.steps(.chatgpt)[index]
        HStack(alignment: .top, spacing: 8) {
            Text("\(index + 1)").font(.fat(14, 900)).foregroundStyle(Sky(scheme).buttonText)
                .frame(width: 22, height: 22).background(Sky(scheme).button, in: Circle())
            Lines(words, 17, 800, line: 22, width: Self.room - 30)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(index + 1). \(words)")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityFocused($focused, equals: index)
    }

    @ViewBuilder private var fill: some View {
        VStack(alignment: .leading, spacing: 8) {
            step(0)
            Cutout {
                VStack(alignment: .trailing, spacing: 7) {
                    TheirButton(words: "Add")
                    Text("Add custom MCP server").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 11).frame(height: 32)
                        .background(Theirs(scheme).faint, in: .rect(cornerRadius: 9)).pointedAt()
                }
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.bottom, 9)
            }
            .padding(.bottom, 8)
            .accessibilityHidden(true)
            step(1)
            Cutout { VStack(alignment: .leading, spacing: 8) { field(.name); description; field(.address) } }
        }
    }

    static func label(_ field: DotsGuide.Field) -> String { field == .name ? "Name" : "Connection" }

    /// It is there between the two, so that nobody pastes into it. Lower than in ChatGPT, or the guide wouldn't fit on the smallest screen.
    private var description: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Description (optional)").font(.system(size: 12)).opacity(0.6)
            RoundedRectangle(cornerRadius: 8).strokeBorder(Theirs(scheme).line, lineWidth: 1).frame(height: 20).opacity(0.6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Description (optional), stays empty")
    }

    private func field(_ field: DotsGuide.Field) -> some View {
        let label = Self.label(field), isFilled = guide.filled.contains(field), isNext = !guide.isByHand && guide.copied == field
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
            HStack(spacing: 6) {
                Text(isFilled || guide.isByHand ? field.text(for: address).replacing("https://", with: "") : "").font(.system(size: 12.5)).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
                if guide.isByHand {
                    Button(guide.copied == field ? "Copied" : "Copy") { controller.copyForDots(field) }.buttonStyle(FatButton(height: 24, side: 10, size: 12))
                        .fixedSize().environment(\.textScale, 1).accessibilityLabel("\(guide.copied == field ? "Copied" : "Copy") \(label)")
                } else if isFilled {
                    StarShape().fill(Brand.pink).stroke(.black, style: .init(lineWidth: 3, lineJoin: .round)).frame(width: 20, height: 20).rotationEffect(.degrees(-10))
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                } else if isNext {
                    Text("⌘ V").font(.fat(14, 900)).foregroundStyle(.black).padding(.horizontal, 9).frame(height: 24)
                        .background(Brand.pink, in: .rect(cornerRadius: 7)).overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.black, lineWidth: 2.5))
                }
            }
            .padding(.leading, 9).padding(.trailing, 5).frame(height: 32)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isNext ? Brand.pink : Theirs(scheme).line, lineWidth: isNext ? 3 : 1))
        }
        .accessibilityElement(children: guide.isByHand ? .contain : .ignore)
        .accessibilityLabel(guide.isByHand ? label : "\(label), \(isFilled ? "pasted" : isNext ? "copied" : "empty")")
    }

    private var address: String { if case .steps(_, let address) = controller.agentAdding { address } else { "" } }

    @ViewBuilder private var finish: some View {
        VStack(alignment: .leading, spacing: 8) {
            step(2)
            Cutout {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .black)).foregroundStyle(.black).frame(width: 18, height: 18)
                            .background(Brand.pink, in: .rect(cornerRadius: 5)).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.black, lineWidth: 2))
                        Text("I understand and want to continue").font(.system(size: 11.5, weight: .medium)).lineLimit(1).fixedSize()
                    }
                    TheirButton(words: "Create as a plugin").pointedAt().frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.bottom, 9)
            }
            .padding(.bottom, 8)
            .accessibilityHidden(true)
            step(3)
            Cutout { TheirButton(words: "Continue to Wake Mac").pointedAt().frame(maxWidth: .infinity).padding(.bottom, 9) }.accessibilityHidden(true)
        }
    }
}

// MARK: - Parts of ChatGPT's page

/// The colors there, so that the eye finds the same things in the browser.
private struct Theirs {
    let ink: Color, paper: Color, line: Color, faint: Color
    init(_ scheme: ColorScheme) {
        let dark = scheme == .dark
        ink = dark ? .white : Color(white: 0.05)
        paper = dark ? Color(white: 0.13) : .white
        line = Color(white: dark ? 0.36 : 0.8)
        faint = Color(white: dark ? 0.25 : 0.92)
    }
}

private struct TheirButton: View {
    let words: String
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Text(words).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theirs(scheme).paper).lineLimit(1).fixedSize()
            .padding(.horizontal, 13).frame(height: 30).background(Theirs(scheme).ink, in: Capsule())
    }
}

/// A piece of the page, cut out.
private struct Cutout<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        content.foregroundStyle(Theirs(scheme).ink).padding(12).frame(width: DotsGuideView.room, alignment: .leading)
            .background(Theirs(scheme).paper, in: .rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(scheme == .dark ? .white : .black, lineWidth: 4))
    }
}

private extension View {
    /// The pointer is on it.
    func pointedAt() -> some View {
        overlay(alignment: .bottomTrailing) {
            ZStack {
                ForEach(0..<8) { i in Image(systemName: "cursorarrow").foregroundStyle(.white).offset(x: 1.8 * cos(Double(i) * .pi / 4), y: 1.8 * sin(Double(i) * .pi / 4)) }
                Image(systemName: "cursorarrow").foregroundStyle(.black)
            }
            .font(.system(size: 24, weight: .bold)).offset(x: -8, y: 19)
        }
    }
}

// MARK: - From Settings

/// A window of its own beside the browser, for someone who connects an agent in Settings. It closes when the user is done there.
@MainActor final class DotsGuideWindow {
    @MainActor @Observable final class Place: SendsElsewhere {
        var sentTo: SetupFlow.Elsewhere?
        let endedQuietly = true
    }

    let host: HostWindow
    let mover: BesideMover
    private let controller: any YawnControlling, place = Place()

    /// `back` runs after the button "Back" or "Cancel", and `closed` in any case.
    init(_ controller: any YawnControlling, window: NSWindow? = nil, back: @escaping () -> Void, closed: @escaping () -> Void) {
        self.controller = controller
        let there = controller.agentAdding.elsewhere
        var fit: (CGSize) -> Void = { _ in }
        host = HostWindow(title: "Connect an agent", resizes: true, window: window) { _ in
            Group { if there == .cloud(.chatgpt) { DotsGuideView(controller: controller, stop: { controller.closeAddAgent(); back() }) } else { AgentSteps(controller: controller, back: back) } }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { fit($0) }
        }
        mover = BesideMover(host, place)
        fit = { [weak mover] in mover?.fit($0) }
        mover.fit(host.window.frame.size)       // the view told its first size before there was a mover
        host.window.followTheme(of: controller)
        host.onClose = { [weak self] in
            self?.mover.stop()
            if controller.agentAdding.elsewhere == there { controller.closeAddAgent() }     // the red button
            closed()
        }
        // Not `show`, which would take the front from the browser.
        if let room = NSScreen.main?.visibleFrame { host.window.setFrame(Beside.waiting(host.window.frame.size, in: room, onLeft: there?.isOnLeft == true), display: false) }
        host.window.orderFrontRegardless()
        place.sentTo = there
        follow()
    }

    private func follow() {
        withObservationTracking { _ = controller.agentAdding } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.controller.agentAdding.elsewhere == self.place.sentTo { self.follow() } else { self.host.window.close() }
            }
        }
    }
}

/// What Settings shows, but small, because Settings is behind the browser.
struct AgentSteps: View {
    let controller: any YawnControlling
    let back: () -> Void
    @Environment(\.textScale) private var textScale
    @Environment(\.colorScheme) private var scheme
    private static let width = DotsGuideView.room

    var body: some View {
        AddAgentPage(controller: controller, title: { AnyView(Lines($0, 25, 900, line: 28, tracking: -0.3, width: Self.width).accessibilityAddTraits(.isHeader)) },
                     paragraphs: { all in AnyView(VStack(alignment: .leading, spacing: 8) { ForEach(all, id: \.self) { Lines($0, 15, 600, line: 20, width: Self.width) } }.padding(.top, 8)) }, cancelled: back)
            .padding(EdgeInsets(top: 40, leading: DotsGuideView.side, bottom: 20, trailing: DotsGuideView.side))
            .frame(width: DotsGuideView.width, alignment: .leading)
            .fixedSize()
            .background(Sky(scheme).back)
            .foregroundStyle(Sky(scheme).text)
            .environment(\.textScale, min(textScale, 1.06))      // both buttons have to fit
    }
}
