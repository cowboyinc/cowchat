// Vendored from cowboyinc/macos SharedUI/GallopCard.swift at 1f727d9558032b6827122838df4f0be0f3aa2520 — `import Gallop`
// dropped (SemanticColor is vendored locally) and the modifier made public; recipe otherwise verbatim. Diff against
// upstream before re-copying.

import SwiftUI

extension View {
    /// Gallop-styled raised card: `surface600` fill with a default border.
    public func gallopCard(
        cornerRadius: CGFloat = 8,
        contentPadding: CGFloat = 16,
        fill: Color = SemanticColor.surface600,
        stroke: Color = SemanticColor.borderDefault,
        lineWidth: CGFloat = 1
    ) -> some View {
        padding(contentPadding)
            .background(
                fill,
                in: RoundedRectangle(cornerRadius: cornerRadius)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(stroke, lineWidth: lineWidth)
            }
    }
}
