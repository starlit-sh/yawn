import SwiftUI

// The switch, the picker and the white button that Settings and the menu share. All of them can be used with the keyboard and
// VoiceOver, and grow with the Mac's text size.

private let bounce = Animation.spring(response: 0.38, dampingFraction: 0.62)

struct StarShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let scale = rect.width / Shapes.starSize
        return Shapes.star.applying(.init(translationX: rect.midX, y: rect.midY).scaledBy(x: scale, y: scale))
    }
}

/// A thick line around the control that has the keyboard, outside the control's own black line. White in dark
/// mode, black in light mode.
private struct FocusLine: ViewModifier {
    let focused: Bool
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.overlay { if focused { Capsule(style: .circular).stroke(Sky(scheme).text, lineWidth: 3).padding(-5) } }
    }
}

/// The star is the knob, and rolls to the other side. A click anywhere on the row counts.
struct StarSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: Configuration
        @FocusState private var focused: Bool

        var body: some View {
            Button { configuration.isOn.toggle() } label: {
                HStack(spacing: 10) {
                    configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                    Knob(isOn: configuration.isOn).modifier(FocusLine(focused: focused)).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(Plain())
            .focused($focused)
            .focusEffectDisabled()
            .accessibilityAddTraits(.isToggle)
        }
    }

    /// The system's plain style fades the whole row while it's pressed.
    private struct Plain: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View { configuration.label }
    }

    private struct Knob: View {
        let isOn: Bool
        @Environment(\.textScale) private var u
        @Environment(\.accessibilityReduceMotion) private var still

        var body: some View {
            ZStack {
                PillText(words: isOn ? "On" : "Off", up: isOn)
                StarShape()
                    .fill(.white)
                    .stroke(.black, style: .init(lineWidth: 3 * u, lineJoin: .round))
                    .frame(width: 19 * u, height: 19 * u)
                    .rotationEffect(.degrees(isOn && !still ? 576 : 0))     // as far as something this big rolls. It looks the same after.
                    .offset(x: (isOn ? 57 : -57) * u)
                    .animation(still ? .easeOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.72), value: isOn)
            }
            .animation(still ? .easeOut(duration: 0.2) : bounce, value: isOn)
            .modifier(Pill(fill: isOn ? Brand.pink : .white))
            .animation(.easeOut(duration: 0.2), value: isOn)
        }
    }
}

/// The shape every control in a row has, so they line up.
private struct Pill: ViewModifier {
    var fill = Color.white
    @Environment(\.textScale) private var u

    func body(content: Content) -> some View {
        content
            .frame(width: 142 * u, height: 26 * u)
            .background(fill, in: Capsule(style: .circular))
            .padding(4 * u)
            .background(.black, in: Capsule(style: .circular))
    }
}

/// The words in the middle of a pill. New ones push the old ones out.
private struct PillText: View {
    let words: String, up: Bool
    @Environment(\.textScale) private var u
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        ZStack {
            Text(words)
                .font(.fat(15 * u, 800)).tracking(NSFont.fatTracking(15))
                .foregroundStyle(.black)
                .lineLimit(1)
                .id(words)
                .transition(still ? .opacity : .asymmetric(insertion: .offset(y: up ? 24 : -24), removal: .offset(y: up ? -24 : 24)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

/// Grows under the pointer and gives way when pressed.
private struct Press: ButtonStyle {
    var pressed = 0.82, hovered = 1.12
    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration) }
    struct Face: View {
        let style: Press
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var still
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .scaleEffect(still || !enabled ? 1 : configuration.isPressed ? style.pressed : hovering ? style.hovered : 1)
                .animation(still ? nil : bounce, value: configuration.isPressed)
                .animation(still ? nil : bounce, value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

/// A button at the end of a row, as big as the switches.
struct PillButton: View {
    let words: String
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) { PillText(words: words, up: true).modifier(Pill()).modifier(FocusLine(focused: focused)) }
            .buttonStyle(Press(pressed: 0.95, hovered: 1.04))
            .focused($focused)
            .focusEffectDisabled()
    }
}

/// Shows a text that is changed on a page of its own. As high as the switches, and as wide as the row leaves room for.
struct TextButton: View {
    let words: String
    let action: () -> Void
    @Environment(\.textScale) private var u
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            Text(words)
                .font(.fat(13 * u, 600))
                .foregroundStyle(.black)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 12 * u)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 26 * u)
                .background(.white, in: Capsule(style: .circular))
                .padding(4 * u)
                .background(.black, in: Capsule(style: .circular))
                .modifier(FocusLine(focused: focused))
        }
        .buttonStyle(Press(pressed: 0.97, hovered: 1.02))
        .focused($focused)
        .focusEffectDisabled()
    }
}

/// A white field for one line of text, as high as the switches. The keyboard goes there at once.
struct LineField: View {
    let label: String, prompt: String
    @Binding var text: String
    let submit: () -> Void
    @Environment(\.textScale) private var u
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text, prompt: Text(prompt).foregroundStyle(.black.opacity(0.6)))
            .textFieldStyle(.plain)
            .labelsHidden()
            .accessibilityLabel(label)
            .font(.fat(13 * u, 600))
            .foregroundStyle(.black)
            .environment(\.colorScheme, .light)
            .autocorrectionDisabled()
            .focused($focused)
            .onSubmit(submit)
            .padding(.horizontal, 12 * u)
            .frame(height: 26 * u)
            .background(.white, in: Capsule(style: .circular))
            .padding(4 * u)
            .background(.black, in: Capsule(style: .circular))
            .modifier(FocusLine(focused: focused))
            .task {
                try? await Task.sleep(for: .milliseconds(50))       // in the same moment as the field comes, SwiftUI ignores it
                focused = true
            }
    }
}

struct RowTitle: View {
    let words: String
    init(_ words: String) { self.words = words }
    @Environment(\.textScale) private var u
    var body: some View { Text(words).font(.fat(15 * u, 700)).tracking(NSFont.fatTracking(15)).lineLimit(1) }
}

/// One of a few values, with minus and plus, or with arrows if no value is more than another. The arrow keys change it too.
struct Choice<Value: Hashable>: View {
    let title: String
    /// What VoiceOver says instead of the title.
    var spoken: String?
    @Binding var value: Value
    let values: [Value]
    let name: (Value) -> String
    /// After the last value comes the first one again.
    var goesRound = false

    @Environment(\.textScale) private var u
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Bool
    @State private var up = true

    private var index: Int { values.firstIndex(of: value) ?? 0 }

    var body: some View {
        HStack(spacing: 10) {
            RowTitle(title).frame(maxWidth: .infinity, alignment: .leading)
            stepper
        }
        .accessibilityElement(children: .ignore)
        .accessibilityRepresentation {
            Slider(value: Binding { Double(index) } set: { move(Int($0.rounded()) - index) }, in: 0...Double(max(1, values.count - 1)), step: 1)
                .accessibilityLabel(spoken ?? title)
                .accessibilityValue(name(value))
                .disabled(!enabled)
        }
    }

    private var stepper: some View {
        HStack(spacing: 0) {
            step(-1)
            PillText(words: name(value), up: up)
            step(1)
        }
        .padding(2 * u)
        .modifier(Pill())
        .modifier(FocusLine(focused: focused))
        .animation(still ? .easeOut(duration: 0.2) : bounce, value: value)
        .contentShape(Capsule(style: .circular))
        .focusable(enabled, interactions: .activate)
        .focusEffectDisabled()
        .focused($focused)
        .onMoveCommand { move($0 == .left || $0 == .down ? -1 : 1) }
    }

    private func move(_ by: Int) {
        guard enabled, let next = next(by) else { return }
        up = by > 0
        value = next
    }

    private func next(_ by: Int) -> Value? {
        let next = goesRound ? (index + by + values.count) % values.count : index + by
        return values.indices.contains(next) ? values[next] : nil
    }

    private func step(_ by: Int) -> some View {
        StepButton(isNext: by > 0, isArrow: goesRound, possible: next(by) != nil) { move(by) }
    }

    private struct StepButton: View {
        let isNext: Bool, isArrow: Bool, possible: Bool
        let action: () -> Void
        @Environment(\.textScale) private var u

        var body: some View {
            Button(action: action) {
                Path { p in
                    if isArrow {
                        let back = (isNext ? 9.2 : 12.8) * u, tip = (isNext ? 13.2 : 8.8) * u
                        p.addLines([.init(x: back, y: 6.8 * u), .init(x: tip, y: 11 * u), .init(x: back, y: 15.2 * u)])
                        return
                    }
                    p.move(to: .init(x: 6.5 * u, y: 11 * u)); p.addLine(to: .init(x: 15.5 * u, y: 11 * u))
                    if isNext { p.move(to: .init(x: 11 * u, y: 6.5 * u)); p.addLine(to: .init(x: 11 * u, y: 15.5 * u)) }
                }
                .stroke(.white, style: .init(lineWidth: 3.2 * u, lineCap: .round, lineJoin: .round))
                .frame(width: 22 * u, height: 22 * u)
                .background(.black, in: Circle())
                .contentShape(Circle().inset(by: -6))
            }
            .buttonStyle(Press())
            .buttonRepeatBehavior(.enabled)
            .focusable(false)
            .opacity(possible ? 1 : 0)
            .disabled(!possible)
        }
    }
}

/// In the menu, with a black line around it. White, except for the one thing to press.
struct MenuButton: ButtonStyle {
    var height = MenuCard.button, side = 16.0, size = 14.0
    /// Chosen with the arrow keys.
    var selected = false
    var fill = Color.white, text = Color.black

    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration) }

    private struct Face: View {
        let style: MenuButton
        let configuration: Configuration
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var still
        @Environment(\.textScale) private var scale
        @State private var hovering = false

        var body: some View {
            let pressed = configuration.isPressed
            configuration.label
                .font(.fat(style.size * scale, 800))
                .tracking(NSFont.fatTracking(style.size))
                .lineLimit(1)
                .foregroundStyle(style.text)
                .padding(.horizontal, style.side)
                .frame(height: style.height * scale)
                .background(style.fill, in: Capsule(style: .circular))
                .background { Capsule(style: .circular).fill(.black).padding(-4) }
                .overlay { if style.selected || focused { Capsule(style: .circular).stroke(Sky(scheme).text, lineWidth: 2.5).padding(-6.5) } }
                .contentShape(Capsule(style: .circular))
                .scaleEffect(still ? 1 : pressed ? 0.95 : hovering ? 1.04 : 1)
                .opacity(still && pressed ? 0.7 : 1)
                .animation(still ? nil : bounce, value: pressed)
                .animation(still ? nil : bounce, value: hovering)
                .onHover { hovering = $0 }
        }
    }
}
