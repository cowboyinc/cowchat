#if canImport(AppKit)
import AppKit
import SwiftUI
import XCTest
@testable import CowchatKit

/// `gallopCard` as vendored from the macos repo: its padding is the caller's, 16 when not given.
final class GallopCardTests: XCTestCase {
    @MainActor
    func testTheCardTakesItsContentPadding() {
        func size(_ view: some View) -> CGSize { NSHostingView(rootView: view).fittingSize }
        let content = Color.clear.frame(width: 10, height: 10)
        XCTAssertEqual(size(content.gallopCard()), CGSize(width: 42, height: 42))
        XCTAssertEqual(size(content.gallopCard(cornerRadius: 16, contentPadding: 28)), CGSize(width: 66, height: 66))
        XCTAssertEqual(size(content.gallopCard(contentPadding: 0)), CGSize(width: 10, height: 10))
    }
}
#endif
