import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

final class ComposerTextFieldTests: XCTestCase {
    @MainActor
    private func makeComposer(
        draft: Binding<String>,
        onSubmit: @escaping () -> Void = {},
        onCancel: (() -> Void)? = nil
    ) -> ComposerTextField {
        ComposerTextField(
            text: draft,
            placeholder: "Message lobby",
            isEnabled: true,
            onSubmit: onSubmit,
            onCancel: onCancel
        )
    }

    @MainActor
    func testNativeEditEventUpdatesTheSwiftUIBinding() {
        var draft = ""
        let binding = Binding<String>(get: { draft }, set: { draft = $0 })
        let coordinator = makeComposer(draft: binding).makeCoordinator()
        let textView = NSTextView()
        textView.string = "hello from the composer"

        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))

        XCTAssertEqual(draft, "hello from the composer")
    }

    /// A pasted block of code keeps its line breaks and its indentation, in the field and in the draft.
    @MainActor
    func testAPastedMultiLineIndentedDraftIsKeptAsItIs() {
        var draft = ""
        let binding = Binding<String>(get: { draft }, set: { draft = $0 })
        let coordinator = makeComposer(draft: binding).makeCoordinator()
        let textView = NSTextView()
        let pasted = "\n    func reconnect() {\n        retry(after: 30)\n    }\n"
        textView.string = pasted

        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))

        XCTAssertEqual(draft, pasted)
        XCTAssertEqual(textView.string, pasted)
    }

    /// The field is one line tall when empty, grows a line at a time, and stops at five.
    @MainActor
    func testTheFieldGrowsToFiveLinesThenStops() {
        let one = ComposerTextField.height(of: "", width: 400)
        XCTAssertEqual(one, ComposerTextField.naturalHeight)
        XCTAssertEqual(ComposerTextField.height(of: "one line", width: 400), one)
        let three = ComposerTextField.height(of: "one\ntwo\nthree", width: 400)
        XCTAssertEqual(three, one * 3, accuracy: 3)
        let five = ComposerTextField.height(of: "1\n2\n3\n4\n5", width: 400)
        XCTAssertEqual(five, one * 5, accuracy: 5)
        XCTAssertEqual(ComposerTextField.height(of: (1...12).map(String.init).joined(separator: "\n"), width: 400), five,
                       "Past five lines the field scrolls")
        XCTAssertEqual(ComposerTextField.height(of: "one\n", width: 400), one * 2, accuracy: 2,
                       "A line break at the end starts a line")
        XCTAssertGreaterThan(ComposerTextField.height(of: String(repeating: "wrap ", count: 60), width: 200), one,
                             "A long line wraps")
    }

    @MainActor
    func testReturnSubmitsTheCurrentText() {
        var draft = ""
        var didSubmit = false
        let binding = Binding<String>(get: { draft }, set: { draft = $0 })
        let coordinator = makeComposer(draft: binding, onSubmit: { didSubmit = true }).makeCoordinator()
        let textView = NSTextView()
        textView.string = "send me"

        let handled = coordinator.textView(
            textView,
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )

        XCTAssertTrue(handled)
        XCTAssertTrue(didSubmit)
        XCTAssertEqual(draft, "send me")
    }

    @MainActor
    func testEscapeInvokesCancelAndIsConsumed() {
        var draft = ""
        var didCancel = false
        let binding = Binding<String>(get: { draft }, set: { draft = $0 })
        let coordinator = makeComposer(draft: binding, onCancel: { didCancel = true }).makeCoordinator()

        let handled = coordinator.textView(
            NSTextView(),
            doCommandBy: #selector(NSResponder.cancelOperation(_:))
        )

        XCTAssertTrue(handled)
        XCTAssertTrue(didCancel)
    }

    @MainActor
    func testEscapeWithoutCancelHandlerIsNotConsumed() {
        var draft = ""
        let binding = Binding<String>(get: { draft }, set: { draft = $0 })
        let coordinator = makeComposer(draft: binding).makeCoordinator()

        let handled = coordinator.textView(
            NSTextView(),
            doCommandBy: #selector(NSResponder.cancelOperation(_:))
        )

        XCTAssertFalse(handled)
    }
}
