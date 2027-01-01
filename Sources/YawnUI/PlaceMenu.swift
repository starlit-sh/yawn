import AppKit
import SwiftUI

/// The places in Settings, one below the other. A pill with a star lies behind the chosen one, and an exclamation mark says
/// that something is wrong at another one.
struct PlaceMenu: View {
    let places: [SettingsView.Place], chosen: SettingsView.Place
    let troubled: Set<SettingsView.Place>
    var focus: FocusState<Bool>.Binding
    let choose: (SettingsView.Place) -> Void

    static let width = 246.0, row = 40.0, indent = 17.0
    /// With Reduce Motion, the pill is at the new place at once.
    static func motion(still: Bool) -> Animation? { still ? nil : .spring(response: 0.42, dampingFraction: 0.68) }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.textScale) private var u
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var hovered: SettingsView.Place?

    private var index: Int { places.firstIndex(of: chosen) ?? 0 }
    private var sky: Sky { Sky(scheme) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            names(sky.text)
            marks
            pill
            // The same names once more, only where the pill is, so each letter changes its color as the pill passes it.
            names(sky.buttonText).mask(alignment: .topLeading) { onThePill(Capsule(style: .circular)) }
        }
        .overlay { buttons }
        .animation(Self.motion(still: still), value: index)
        .animation(still ? nil : .spring(response: 0.3, dampingFraction: 0.6), value: hovered)
        // The arrow keys work as soon as the window is open, whatever System Settings says about the keyboard.
        .focusable(interactions: .edit)
        .focusEffectDisabled()
        .focused(focus)
        .onMoveCommand { direction in
            let next = index + (direction == .down ? 1 : direction == .up ? -1 : 0)
            if next != index, places.indices.contains(next) { choose(places[next]) }
        }
    }

    private func names(_ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(places, id: \.self) { place in
                Text(place.title)
                    .font(.fat(23 * u)).tracking(NSFont.fatTracking(23) - 0.3)
                    .lineLimit(1)
                    .foregroundStyle(color)
                    .scaleEffect(hovered == place && chosen != place && !still ? 1.04 : 1, anchor: .leading)
                    .padding(.leading, Self.indent * u)
                    .frame(width: Self.width * u, height: Self.row * u, alignment: .leading)
                    .accessibilityHidden(true)      // the buttons have the names
            }
        }
    }

    /// Where the star of the pill comes. At the chosen place, the row itself says what is wrong.
    private var marks: some View {
        VStack(spacing: 0) {
            ForEach(places, id: \.self) { place in
                Text("!")
                    .font(.fat(15 * u))
                    .foregroundStyle(.black)
                    .frame(width: 20 * u, height: 20 * u)
                    .background(Brand.pink, in: Circle())
                    .background { Circle().fill(.black).padding(-3 * u) }
                    .scaleEffect(troubled.contains(place) && place != chosen ? 1 : 0)
                    .padding(.trailing, 11.5 * u)
                    .frame(width: Self.width * u, height: Self.row * u, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .animation(Self.motion(still: still), value: troubled)
    }

    private var pill: some View {
        onThePill(Capsule(style: .circular).fill(sky.text)
            .overlay(alignment: .trailing) {
                StarShape()
                    .fill(Brand.pink)
                    .stroke(.black, style: .init(lineWidth: sky.dark ? 3.5 * u : 0, lineJoin: .round))
                    .frame(width: 21 * u, height: 21 * u)
                    .rotationEffect(.degrees(still ? 0 : 72 * Double(index)))
                    .padding(.trailing, 11 * u)
            }
            // Without keyboard navigation nothing else here takes the keyboard, and the pill already shows where it is.
            .overlay { if focus.wrappedValue, NSApp?.isFullKeyboardAccessEnabled == true { Capsule(style: .circular).stroke(sky.text, lineWidth: 3).padding(-5) } })
    }

    private func onThePill(_ content: some View) -> some View {
        content.frame(width: Self.width * u, height: Self.row * u).offset(y: Self.row * Double(index) * u)
    }

    private var buttons: some View {
        VStack(spacing: 0) {
            ForEach(places, id: \.self) { place in
                Button { choose(place) } label: { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { hovered = $0 ? place : hovered == place ? nil : hovered }
                    .accessibilityLabel(place.title)
                    .accessibilityValue(troubled.contains(place) ? "Has a problem" : "")
                    .accessibilityAddTraits(place == chosen ? .isSelected : [])
            }
        }
    }
}
