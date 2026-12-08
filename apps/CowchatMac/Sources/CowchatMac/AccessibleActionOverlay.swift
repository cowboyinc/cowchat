import AppKit
import SwiftUI
import CowchatKit

/// Gives custom-drawn SwiftUI controls a native macOS accessibility element.
/// SwiftUI's plain buttons in this app do not currently publish their labels
/// through AX, so the visual button remains the pointer target while this
/// transparent sibling provides the label and press action to assistive tech.
struct AccessibleActionOverlay: NSViewRepresentable {
    let label: String
    var value: String?
    /// Set for a switch, which reads as a switch that is on or off in place of a button with `value`.
    var switchIsOn: Bool?
    var isEnabled = true
    /// Actions beside the press, which a screen reader lists by name.
    var namedActions: [MacNamedAction] = []
    let action: () -> Void

    func makeNSView(context: Context) -> ActionView {
        let view = ActionView()
        update(view)
        return view
    }

    func updateNSView(_ view: ActionView, context: Context) {
        update(view)
    }

    private func update(_ view: ActionView) {
        view.label = label
        view.accessibilityValueText = value
        view.switchIsOn = switchIsOn
        view.actionIsEnabled = isEnabled
        view.action = action
        view.setAccessibilityCustomActions(namedActions.map { named in
            NSAccessibilityCustomAction(name: named.name) {
                named.action()
                return true
            }
        })
        view.setAccessibilityEnabled(isEnabled)
    }

    final class ActionView: NSView {
        var label = ""
        var accessibilityValueText: String?
        /// A switch's value. When it flips, whether at a press or later, as Team sharing's does once the server
        /// answers, the element tells VoiceOver its value changed.
        var switchIsOn: Bool? {
            didSet {
                if let oldValue, let switchIsOn, oldValue != switchIsOn { postNotification(self, .valueChanged) }
            }
        }
        var actionIsEnabled = true
        var action: () -> Void = {}
        /// Posts an accessibility notification for this element. A test can replace it to hear what the element posts.
        var postNotification: (NSView, NSAccessibility.Notification) -> Void = {
            NSAccessibility.post(element: $0, notification: $1)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { switchIsOn == nil ? .button : .checkBox }
        override func accessibilitySubrole() -> NSAccessibility.Subrole? { switchIsOn == nil ? nil : .switch }
        override func accessibilityLabel() -> String? { label }
        override func accessibilityValue() -> Any? { switchIsOn.map { NSNumber(value: $0) } ?? accessibilityValueText }
        override func accessibilityPerformPress() -> Bool {
            guard actionIsEnabled else { return false }
            action()
            return true
        }
    }
}

/// An action an accessible element offers by name beside its press, as a Team row's "Open on GitHub".
struct MacNamedAction {
    let name: String
    let action: () -> Void
}

extension View {
    func macAccessibleAction(
        label: String,
        value: String? = nil,
        isEnabled: Bool = true,
        namedActions: [MacNamedAction] = [],
        action: @escaping () -> Void
    ) -> some View {
        macAccessibleElement(label: label, value: value, switchIsOn: nil, isEnabled: isEnabled,
                             namedActions: namedActions, action: action)
    }

    /// The same element for a switch: it reads as a switch that is on or off, and pressing it calls `toggle`.
    func macAccessibleSwitch(label: String, isOn: Bool, isEnabled: Bool = true,
                             toggle: @escaping () -> Void) -> some View {
        macAccessibleElement(label: label, value: nil, switchIsOn: isOn, isEnabled: isEnabled, namedActions: [],
                             action: toggle)
    }

    private func macAccessibleElement(
        label: String,
        value: String?,
        switchIsOn: Bool?,
        isEnabled: Bool,
        namedActions: [MacNamedAction],
        action: @escaping () -> Void
    ) -> some View {
        accessibilityHidden(true)
            .overlay {
                AccessibleActionOverlay(
                    label: label,
                    value: value,
                    switchIsOn: switchIsOn,
                    isEnabled: isEnabled,
                    namedActions: namedActions,
                    action: action
                )
                .allowsHitTesting(false)
            }
    }
}
