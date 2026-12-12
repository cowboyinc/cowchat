// Drawn from cowboyinc/macos SharedUI/DashToggle.swift at 1f727d9558032b6827122838df4f0be0f3aa2520. DashToggle is not
// copied because it needs that repo's `gallopFocusRing`, which needs macOS 14; this switch keeps the system's focus
// ring. Diff against upstream before redrawing.

import SwiftUI
import CowchatKit

/// Gallop's switch, as Dash draws it: a 24 by 16 track with a 12 Hay/100 knob 2 in from the end it is on. The track
/// takes Gallop's toggle tokens, on or off, at rest, under the pointer and while pressed, and Toggle/Disabled while
/// disabled. It is a button that flips the toggle, so the keyboard presses it as it presses any button, and a screen
/// reader is given the toggle it stands for.
struct GallopSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { configuration.label }
            .buttonStyle(Track(isOn: configuration.isOn))
            .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }

    /// The track's fill: pressed before hover, and Toggle/Disabled while disabled, whether on or off.
    static func trackColor(isOn: Bool, isEnabled: Bool, isHovering: Bool, isPressed: Bool) -> Color {
        guard isEnabled else { return SemanticColor.toggleDisabled }
        if isPressed { return isOn ? SemanticColor.toggleOnPressed : SemanticColor.toggleOffPressed }
        if isHovering { return isOn ? SemanticColor.toggleOnHover : SemanticColor.toggleOffHover }
        return isOn ? SemanticColor.toggleOnDefault : SemanticColor.toggleOffDefault
    }

    private struct Track: ButtonStyle {
        let isOn: Bool

        func makeBody(configuration: Configuration) -> some View {
            TrackBody(isOn: isOn, isPressed: configuration.isPressed)
        }
    }

    private struct TrackBody: View {
        let isOn: Bool
        let isPressed: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovering = false

        var body: some View {
            GallopSwitchFace(isOn: isOn, isEnabled: isEnabled, isHovering: isHovering, isPressed: isPressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isOn)
                .contentShape(Capsule())
                .onHover { isHovering = $0 }
        }
    }
}

/// What `GallopSwitchStyle` draws in a state, given apart from the pointer so each state can be drawn on its own.
struct GallopSwitchFace: View {
    let isOn: Bool
    var isEnabled = true
    var isHovering = false
    var isPressed = false

    var body: some View {
        Capsule()
            .fill(GallopSwitchStyle.trackColor(isOn: isOn, isEnabled: isEnabled, isHovering: isHovering,
                                               isPressed: isPressed))
            .frame(width: 24, height: 16)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(Palette.hay100)
                    .frame(width: 12, height: 12)
                    .padding(2)
            }
    }
}
