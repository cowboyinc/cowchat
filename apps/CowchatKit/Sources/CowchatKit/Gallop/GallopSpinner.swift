// Vendored from cowboyinc/macos Gallop/GallopSpinner.swift at 1f727d9558032b6827122838df4f0be0f3aa2520 — verbatim.
// Diff against upstream before re-copying.

import SwiftUI

/// Gallop's `Spinner` in its default variant: an open arc for inline and in-button waits.
public struct GallopSpinner: View {
    private static let rotationDuration = 1.0

    private let diameter: CGFloat
    private let color: Color
    private let label: LocalizedStringResource

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(diameter: CGFloat = 12, color: Color = Palette.nugget500, label: LocalizedStringResource = "Loading") {
        self.diameter = diameter
        self.color = color
        self.label = label
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: Self.rotationDuration) / Self.rotationDuration
            Circle()
                .trim(from: 0, to: 0.75)
                .stroke(color, style: StrokeStyle(lineWidth: diameter / 6, lineCap: .round))
                .padding(diameter / 12)
                .rotationEffect(.degrees(reduceMotion ? 0 : phase * 360))
                .frame(width: diameter, height: diameter)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
    }
}
