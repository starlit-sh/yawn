import AppKit
import SwiftUI
import YawnCore

enum Brand {
    /// The only other color, next to black and white. All of the menu is pink when Yawn needs the user.
    static let pink = Color(red: 1, green: 0x5d / 255.0, blue: 0x8f / 255.0)
    /// Only for the pillow's tears.
    static let blue = Color(red: 0x5c / 255.0, green: 0xc8 / 255.0, blue: 1)
}

/// The colors of Yawn's windows and menu: a white day in light mode and a black night in dark mode.
struct Sky {
    let dark: Bool
    init(_ scheme: ColorScheme) { dark = scheme == .dark }

    /// A little darker than white in light mode. Pure white behind a whole window is too bright.
    var back: Color { dark ? .black : Color(red: 0xf6 / 255, green: 0xf6 / 255, blue: 0xf7 / 255) }
    var text: Color { dark ? .white : .black }
    var button: Color { dark ? Brand.pink : .black }
    var buttonText: Color { dark ? .black : .white }
    /// Around every filled button that isn't black, because a color alone has no edge on white.
    func line(around fill: Color) -> Color { dark || fill == .black ? .clear : .black }
}

extension NSFont {
    /// SF Rounded in any weight from 1 to 1000. SwiftUI's own weights skip the ones this design uses.
    static func fat(_ size: CGFloat, _ weight: Int = 900) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: .bold).fontDescriptor
        let weightAxis = 0x7767_6874     // "wght"
        let rounded = (system.withDesign(.rounded) ?? system).addingAttributes([.variation: [weightAxis: weight]])
        return NSFont(descriptor: rounded, size: size) ?? .systemFont(ofSize: size, weight: .bold)
    }

    /// macOS spaces letters a little wider than the design does.
    static func fatTracking(_ size: CGFloat) -> CGFloat { -0.36 - max(0, 17 - size) * 0.037 }
}

extension Font {
    static func fat(_ size: CGFloat, _ weight: Int = 900) -> Font { Font(NSFont.fat(size, weight)) }
}

/// How thick the black lines are. The pop-up draws its line twice as thick, because the fill covers the inner half.
enum Line {
    static let box = 14.0                           // laptop, password box, agent cards
    static let phone = 13.0, plug = 12.0
    static let cord = 40.0, cordInside = 16.0
    static let pillow = 36.0                        // in its 512 drawing, half of it outside
    static let popUp = 7.0
    static let missing = 8.0                        // the dashed card of an agent that isn't installed
}

// MARK: - Text size

private struct TextScaleKey: EnvironmentKey {
    /// Follows the text size people choose in System Settings. The pictures have a fixed size, so it stops somewhere.
    static let defaultValue = min(max(NSFont.preferredFont(forTextStyle: .body).pointSize / 13, 1), 1.3)
}

extension EnvironmentValues {
    var textScale: CGFloat {
        get { self[TextScaleKey.self] }
        set { self[TextScaleKey.self] = newValue }
    }
}

// MARK: - Buttons

/// Tells a style whether its button has the keyboard. Inside a `ButtonStyle`, SwiftUI's own `isFocused` stays false.
private struct WithKeyboard<Style: ButtonStyle>: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let style: (Bool) -> Style
    @FocusState private var focused: Bool

    var body: some View {
        Button(configuration).buttonStyle(style(focused)).focused($focused).focusEffectDisabled()
    }
}

/// A filled button, for the main choices. `QuietButton` is for the rest.
struct FatButton: PrimitiveButtonStyle {
    var height = 50.0, side = 25.0, size = 18.0, weight = 850
    var fill: Color?, text: Color?
    var wide = false

    func makeBody(configuration: Configuration) -> some View { WithKeyboard(configuration: configuration) { Inner(style: self, focused: $0) } }

    private struct Inner: ButtonStyle {
        let style: FatButton, focused: Bool
        func makeBody(configuration: Configuration) -> some View { Face(style: style, focused: focused, configuration: configuration) }
    }

    private struct Face: View {
        let style: FatButton, focused: Bool
        let configuration: ButtonStyleConfiguration
        @Environment(\.colorScheme) private var scheme
        @Environment(\.accessibilityReduceMotion) private var still
        @Environment(\.textScale) private var scale
        @State private var hovering = false

        var body: some View {
            let sky = Sky(scheme), pressed = configuration.isPressed, fill = style.fill ?? sky.button
            configuration.label
                .font(.fat(style.size * scale, style.weight))
                .tracking(NSFont.fatTracking(style.size))
                .lineLimit(1)
                .foregroundStyle(style.text ?? sky.buttonText)
                .padding(.horizontal, style.side)
                .frame(maxWidth: style.wide ? .infinity : nil)
                .frame(height: style.height * scale)
                .background(fill, in: Capsule(style: .circular))
                .overlay { Capsule(style: .circular).strokeBorder(sky.line(around: fill), lineWidth: 4) }
                .overlay { if focused { Capsule(style: .circular).stroke(sky.text, lineWidth: 3).padding(-5) } }
                .contentShape(Capsule(style: .circular))
                .scaleEffect(still ? 1 : pressed ? 0.95 : hovering ? 1.04 : 1)
                .opacity(still && pressed ? 0.7 : 1)
                .animation(still ? nil : .spring(duration: 0.25, bounce: 0.45), value: pressed)
                .animation(still ? nil : .spring(duration: 0.25, bounce: 0.45), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

struct QuietButton: PrimitiveButtonStyle {
    var size = 16.0

    func makeBody(configuration: Configuration) -> some View { WithKeyboard(configuration: configuration) { Inner(size: size, focused: $0) } }

    private struct Inner: ButtonStyle {
        let size: CGFloat, focused: Bool
        func makeBody(configuration: Configuration) -> some View { Face(size: size, focused: focused, configuration: configuration) }
    }

    private struct Face: View {
        let size: CGFloat, focused: Bool
        let configuration: ButtonStyleConfiguration
        @Environment(\.colorScheme) private var scheme
        @Environment(\.textScale) private var scale

        var body: some View {
            let ink = Sky(scheme).text
            configuration.label
                .font(.fat(size * scale, 750))
                .tracking(NSFont.fatTracking(size))
                .lineLimit(1)
                .overlay(alignment: .bottom) { Rectangle().fill(ink).frame(height: 2).offset(y: 2) }
                .foregroundStyle(ink)
                .padding(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 4))
                .overlay { if focused { RoundedRectangle(cornerRadius: 8).stroke(ink, lineWidth: 2) } }
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(Rectangle())
        }
    }
}

/// Something in a picture that can be clicked. Only the frame around it for the keyboard is drawn here.
struct CardButton: PrimitiveButtonStyle {
    /// Of the frame, and how far it is from what it is around.
    var radius = 34.0, gap = 7.0

    func makeBody(configuration: Configuration) -> some View { WithKeyboard(configuration: configuration) { Inner(style: self, focused: $0) } }

    private struct Inner: ButtonStyle {
        let style: CardButton, focused: Bool
        @Environment(\.colorScheme) private var scheme
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .contentShape(Rectangle())
                .overlay { if focused { RoundedRectangle(cornerRadius: style.radius).stroke(Sky(scheme).text, lineWidth: 3).padding(-style.gap) } }
        }
    }
}

// MARK: - Text

/// Text with the design's own line height, broken into lines of about the same length, and at every "\n". VoiceOver reads it as one text.
/// SwiftUI can do neither on macOS 14: it ignores negative line spacing.
struct Lines: View {
    private let text: String, size: Double, weight: Int, line: Double, tracking: Double, width: Double, alignment: HorizontalAlignment
    @Environment(\.textScale) private var textScale
    private let most: Double, keepsNames: Bool

    /// `width` is all the room there is. `tracking` comes on top of the usual one. `most` is how far the text may grow
    /// with the text size in System Settings. `keepsNames` keeps names like "Claude Code" on one line if that needs no
    /// extra line. The longest line can then get a little longer.
    init(_ text: String, _ size: Double, _ weight: Int, line: Double, tracking: Double = 0, width: Double,
         alignment: HorizontalAlignment = .leading, most: Double = 1.3, keepsNames: Bool = true) {
        self.text = text; self.size = size; self.weight = weight; self.line = line; self.tracking = tracking; self.width = width
        self.alignment = alignment; self.most = most; self.keepsNames = keepsNames
    }

    var body: some View {
        let scale = min(textScale, most), font = NSFont.fat(size * scale, weight), space = NSFont.fatTracking(size) + tracking
        VStack(alignment: alignment, spacing: 0) {
            ForEach(Array(Self.lines(text, font, space, width, keepingNames: keepsNames).enumerated()), id: \.offset) { _, words in
                Text(words).font(Font(font)).tracking(space).lineLimit(1).fixedSize().frame(height: line * scale)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.replacing("\n", with: " "))
        .accessibilityAddTraits(.isStaticText)
    }

    static func lines(_ text: String, _ font: NSFont, _ tracking: Double, _ width: Double, keepingNames: Bool = false) -> [String] {
        if text.contains("\n") { return text.split(separator: "\n").flatMap { lines(String($0), font, tracking, width, keepingNames: keepingNames) } }
        let usual = broken(text, font, tracking, width)
        guard keepingNames else { return usual }
        // What people look for or press stays on one line, if that needs no line more.
        let whole = names.reduce(text) { $0.replacing($1, with: $1.replacing(" ", with: "\u{A0}")) }
        guard usual.count > 1, whole != text else { return usual }
        let better = broken(whole, font, tracking, width)
        let fits = better.allSatisfy { ($0 as NSString).size(withAttributes: [.font: font, .tracking: tracking]).width <= width }
        return fits && better.count == usual.count ? better.map { $0.replacing("\u{A0}", with: " ") } : usual
    }

    private static let names = ["Claude Code", "Wake Mac", "Add Shortcut", "Always allow", "Add rule"]

    private static func broken(_ text: String, _ font: NSFont, _ tracking: Double, _ width: Double) -> [String] {
        let words = text.split(separator: " ").map(String.init)
        func measure(_ text: String) -> Double { (text as NSString).size(withAttributes: [.font: font, .tracking: tracking]).width }
        func fill(_ width: Double) -> [String] {
            var lines: [String] = []
            for word in words {
                if let last = lines.last, measure(last + " " + word) <= width { lines[lines.count - 1] = last + " " + word } else { lines.append(word) }
            }
            return lines
        }
        // The narrowest width that needs no extra line.
        let count = fill(width).count
        var low = words.map(measure).max() ?? 0, high = max(width, low)
        if fill(low).count == count { return fill(low) }
        while high - low > 1 {
            let middle = (low + high) / 2
            if fill(middle).count > count { low = middle } else { high = middle }
        }
        return fill(high)
    }
}

// MARK: - Motion

private struct MovingKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True only while the window can be seen. Everything that moves checks it.
    var moving: Bool {
        get { self[MovingKey.self] }
        set { self[MovingKey.self] = newValue }
    }
}

// MARK: - Light and dark

extension Theme {
    var name: String { rawValue.capitalized }
    /// Nil follows macOS, also when it switches at sunset.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension NSWindow {
    /// Keeps the theme chosen in Settings, from now on. Not done for the whole app, because the icon has to go with the
    /// menu bar, and macOS's own windows with macOS.
    func followTheme(of controller: any YawnControlling) {
        let again: @MainActor () -> Void = { [weak self, weak controller] in if let controller { self?.followTheme(of: controller) } }
        let theme = withObservationTracking { controller.settings.theme } onChange: { Task { @MainActor in again() } }
        if appearance?.name != theme.appearance?.name { appearance = theme.appearance }
    }
}
