import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// The app's controls take their colours from Gallop's state tokens (Gallop audit of the Mac redesign).
final class GallopControlsTests: XCTestCase {
    /// The sRGB hex a colour resolves to in light or dark, as `SemanticColor.allTokens` writes it.
    static func hex(_ color: Color, dark: Bool) -> String {
        var resolved = ""
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let ns = NSColor(color).usingColorSpace(.sRGB)!
            resolved = String(format: "#%02X%02X%02X", Int(round(ns.redComponent * 255)),
                              Int(round(ns.greenComponent * 255)), Int(round(ns.blueComponent * 255)))
        }
        return resolved
    }

    /// Fails unless `color` is the Gallop token `name` in both light and dark.
    static func assertToken(_ color: Color, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let token = SemanticColor.allTokens.first(where: { $0.name == name }) else {
            return XCTFail("No token \(name)", file: file, line: line)
        }
        XCTAssertEqual(hex(color, dark: false), token.light, "\(name), light", file: file, line: line)
        XCTAssertEqual(hex(color, dark: true), token.dark, "\(name), dark", file: file, line: line)
    }

    // MARK: The pill

    func testAPillsKindFollowsItsProminenceAndRole() {
        typealias Kind = CowchatPillButtonStyle.Kind
        XCTAssertEqual(Kind(prominent: true, role: nil), .primary)
        XCTAssertEqual(Kind(prominent: false, role: nil), .secondary)
        XCTAssertEqual(Kind(prominent: false, role: .cancel), .secondary)
        XCTAssertEqual(Kind(prominent: false, role: .destructive), .destructive)
        XCTAssertEqual(Kind(prominent: true, role: .destructive), .destructive, "The role wins")
    }

    func testAPillIsPressedBeforeHoveredAndAtRestWhileDisabled() {
        let phase = CowchatPillButtonStyle.phase
        XCTAssertEqual(phase(true, false, false), .rest)
        XCTAssertEqual(phase(true, false, true), .hover)
        XCTAssertEqual(phase(true, true, true), .pressed)
        XCTAssertEqual(phase(true, true, false), .pressed)
        XCTAssertEqual(phase(false, true, true), .rest, "A disabled pill keeps its rest colours")
    }

    func testEachPillPhaseTakesGallopsButtonTokens() {
        let expected: [(CowchatPillButtonStyle.Kind, CowchatPillButtonStyle.Phase, String, String)] = [
            (.primary, .rest, "buttonPrimaryDefault", "buttonPrimaryTextDefault"),
            (.primary, .hover, "buttonPrimaryHover", "buttonPrimaryTextHover"),
            (.primary, .pressed, "buttonPrimaryPressed", "buttonPrimaryTextPressed"),
            (.secondary, .rest, "buttonSecondaryDefault", "buttonSecondaryTextDefault"),
            (.secondary, .hover, "buttonSecondaryHover", "buttonSecondaryTextHover"),
            (.secondary, .pressed, "buttonSecondaryPressed", "buttonSecondaryTextPressed"),
            (.destructive, .rest, "buttonPrimaryDestructiveDefault", "buttonPrimaryDestructiveTextDefault"),
            (.destructive, .hover, "buttonPrimaryDestructiveHover", "buttonPrimaryDestructiveTextHover"),
            (.destructive, .pressed, "buttonPrimaryDestructivePressed", "buttonPrimaryDestructiveTextPressed"),
        ]
        XCTAssertEqual(expected.count, CowchatPillButtonStyle.Kind.allCases.count * CowchatPillButtonStyle.Phase.allCases.count)
        for (kind, phase, fill, label) in expected {
            let colors = CowchatPillButtonStyle.colors(kind, phase)
            Self.assertToken(colors.fill, fill)
            Self.assertToken(colors.label, label)
        }
    }

    /// Every kind of pill in every phase, and disabled, in light and dark.
    @MainActor
    func testThePillsDrawEachPhase() throws {
        let host = SheetHost(PillPhases().padding(20).background(SemanticColor.surface600),
                             size: CGSize(width: 560, height: 230))
        try host.snapshot("pill-phases")
    }
}

/// A grid of the pill's kinds by phase, for looking at.
private struct PillPhases: View {
    var body: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(CowchatPillButtonStyle.Kind.allCases, id: \.self) { kind in
                GridRow {
                    ForEach(CowchatPillButtonStyle.Phase.allCases, id: \.self) { phase in
                        CowchatPillFace(kind: kind, phase: phase) { Text(Self.title(kind)) }
                    }
                    CowchatPillFace(kind: kind, isEnabled: false) { Text(Self.title(kind)) }
                }
            }
        }
    }

    private static func title(_ kind: CowchatPillButtonStyle.Kind) -> String {
        switch kind {
        case .primary: return "Save key"
        case .secondary: return "Cancel"
        case .destructive: return "Forget key"
        }
    }
}
