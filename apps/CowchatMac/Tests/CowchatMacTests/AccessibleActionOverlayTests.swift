import AppKit
import XCTest
@testable import CowchatMac
@testable import CowchatKit

final class AccessibleActionOverlayTests: XCTestCase {
    @MainActor
    func testNativeAccessibilityButtonPublishesLabelValueAndAction() {
        var didPress = false
        let view = AccessibleActionOverlay.ActionView()
        view.label = "Open lobby"
        view.accessibilityValueText = "selected"
        view.action = { didPress = true }

        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .button)
        XCTAssertEqual(view.accessibilityLabel(), "Open lobby")
        XCTAssertEqual(view.accessibilityValue() as? String, "selected")
        XCTAssertTrue(view.accessibilityPerformPress())
        XCTAssertTrue(didPress)
    }

    @MainActor
    func testASwitchReadsAsASwitchThatIsOnOrOff() {
        var presses = 0
        let view = AccessibleActionOverlay.ActionView()
        view.label = "Mac notifications"
        view.switchIsOn = true
        view.action = { presses += 1 }

        XCTAssertEqual(view.accessibilityRole(), .checkBox)
        XCTAssertEqual(view.accessibilitySubrole(), .switch)
        XCTAssertEqual(view.accessibilityValue() as? NSNumber, 1)
        view.switchIsOn = false
        XCTAssertEqual(view.accessibilityValue() as? NSNumber, 0)
        XCTAssertTrue(view.accessibilityPerformPress())
        XCTAssertEqual(presses, 1)

        view.switchIsOn = nil
        XCTAssertEqual(view.accessibilityRole(), .button, "Without a switch state it is a button")
        XCTAssertNil(view.accessibilitySubrole())
    }

    /// A switch whose value flips tells VoiceOver, once per change. A new element, or a value set again unchanged,
    /// says nothing.
    @MainActor
    func testASwitchPostsValueChangedWhenItFlips() {
        let view = AccessibleActionOverlay.ActionView()
        var heard: [NSAccessibility.Notification] = []
        view.postNotification = { element, notification in
            XCTAssertTrue(element === view)
            heard.append(notification)
        }
        view.switchIsOn = true
        XCTAssertEqual(heard, [], "Its first value isn't a change")
        view.switchIsOn = false
        XCTAssertEqual(heard, [.valueChanged])
        view.switchIsOn = false
        XCTAssertEqual(heard, [.valueChanged], "The same value again isn't a change")
        view.switchIsOn = true
        XCTAssertEqual(heard, [.valueChanged, .valueChanged])
    }

    @MainActor
    func testDisabledAccessibilityButtonRejectsPress() {
        var didPress = false
        let view = AccessibleActionOverlay.ActionView()
        view.actionIsEnabled = false
        view.action = { didPress = true }

        XCTAssertFalse(view.accessibilityPerformPress())
        XCTAssertFalse(didPress)
    }
}
