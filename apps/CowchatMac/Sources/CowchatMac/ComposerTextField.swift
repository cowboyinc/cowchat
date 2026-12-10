import AppKit
import SwiftUI
import CowchatKit

/// A native macOS text field for the chat composer. Using AppKit here avoids
/// SwiftUI focus regressions inside a NavigationSplitView detail column.
///
/// Built on `NSTextView` rather than `NSTextField`: the field-editor caret
/// always spans the full line box, which reads as oversized against Season's
/// proportions — a text view lets the insertion point be drawn at text
/// height instead.
struct ComposerTextField: NSViewRepresentable {
    /// The keys a list over the field, such as the @ completion, can take before the field does.
    enum Key { case up, down, tab, enter, escape }

    @Binding var text: String
    let placeholder: String
    let isEnabled: Bool
    let onSubmit: () -> Void
    var onCancel: (() -> Void)?
    /// Offered each of `Key` first; returning true keeps the field from acting on it.
    var onKey: ((Key) -> Bool)?
    /// Each new value focuses the field with the cursor after its text, as opening a room with a started draft asks.
    var focusRequest = 0
    /// The @names the field draws in the accent once they are typed out. The colour goes on the layout manager as a
    /// temporary attribute, so the field's plain text and its typing attributes stay as they are.
    var mentionMarks = MentionMarks()

    /// The font's real line height. Framing the field shorter than this makes
    /// the layout draw a cramped, mis-centered insertion caret.
    static let naturalHeight: CGFloat = {
        let font = SeasonFontProvider().nativeFont(for: .bodyL)
        return ceil(font.ascender - font.descender + font.leading)
    }()

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit, onCancel: onCancel, onKey: onKey, focusRequest: focusRequest,
                    mentionMarks: mentionMarks)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let font = SeasonFontProvider().nativeFont(for: .bodyL)

        let textView = ComposerTextView()
        textView.focusesOnAppear = context.environment.composerFocusesOnAppear
        textView.font = font
        textView.textColor = SemanticColor.AppKitColor.textPrimary
        textView.insertionPointColor = SemanticColor.AppKitColor.textPrimary
        textView.focusRingType = .none
        textView.drawsBackground = false
        textView.isRichText = false
        textView.usesFontPanel = false
        textView.usesFindPanel = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = true
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: Self.naturalHeight
        )
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: Self.naturalHeight
        )
        textView.delegate = context.coordinator

        // Borderless clip container so long drafts scroll horizontally and
        // the caret stays in view; never shows scrollers.
        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.focusRingType = .none
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? ComposerTextView else { return }
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onCancel = onCancel
        context.coordinator.onKey = onKey
        context.coordinator.mentionMarks = mentionMarks
        textView.placeholderString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: SemanticColor.AppKitColor.textTertiary,
                .font: SeasonFontProvider().nativeFont(for: .bodyL),
            ]
        )
        textView.textColor = SemanticColor.AppKitColor.textPrimary
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled
        textView.setAccessibilityLabel(placeholder)
        if textView.string != text {
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        context.coordinator.markMentions(in: textView)
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window, textView.isEditable else { return }
                window.makeFirstResponder(textView)
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
                textView.scrollRangeToVisible(textView.selectedRange())
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var onSubmit: () -> Void
        var onCancel: (() -> Void)?
        var onKey: ((Key) -> Bool)?
        var focusRequest: Int
        var mentionMarks: MentionMarks

        init(text: Binding<String>, onSubmit: @escaping () -> Void, onCancel: (() -> Void)?,
             onKey: ((Key) -> Bool)?, focusRequest: Int, mentionMarks: MentionMarks) {
            self.text = text
            self.onSubmit = onSubmit
            self.onCancel = onCancel
            self.onKey = onKey
            self.focusRequest = focusRequest
            self.mentionMarks = mentionMarks
        }

        /// Draws each typed-out @name in the accent, and everything else in the field's own colour.
        func markMentions(in textView: NSTextView) {
            guard let layoutManager = textView.layoutManager else { return }
            let string = textView.string
            layoutManager.removeTemporaryAttribute(
                .foregroundColor, forCharacterRange: NSRange(location: 0, length: (string as NSString).length))
            for mark in mentionMarks.marks(in: string, completedOnly: true) {
                layoutManager.addTemporaryAttribute(
                    .foregroundColor, value: MentionMarks.accent, forCharacterRange: NSRange(mark.range, in: string))
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            // Single-line composer: flatten pasted newlines.
            if textView.string.contains(where: \.isNewline) {
                textView.string = textView.string
                    .components(separatedBy: .newlines)
                    .joined(separator: " ")
            }
            text.wrappedValue = textView.string
            markMentions(in: textView)
        }

        func textView(
            _ textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if let key = Self.key(for: commandSelector), let onKey {
                // The list over the field reads the draft, so it must be current first.
                text.wrappedValue = textView.string
                if onKey(key) { return true }
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let onCancel {
                onCancel()
                return true
            }
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
            text.wrappedValue = textView.string
            onSubmit()
            return true
        }

        private static func key(for selector: Selector) -> Key? {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): return .up
            case #selector(NSResponder.moveDown(_:)): return .down
            case #selector(NSResponder.insertTab(_:)): return .tab
            case #selector(NSResponder.insertNewline(_:)): return .enter
            case #selector(NSResponder.cancelOperation(_:)): return .escape
            default: return nil
            }
        }
    }
}

/// Draws the placeholder itself (`NSTextView` has none) and trims the
/// insertion caret from the full line box down to text height — cap top to
/// just under the baseline — so it hugs the glyphs the way web inputs do.
final class ComposerTextView: NSTextView {
    var placeholderString: NSAttributedString? {
        didSet { needsDisplay = true }
    }

    private var hasRequestedFocus = false
    /// Whether the field takes the keyboard as it appears (`EnvironmentValues.composerFocusesOnAppear`).
    var focusesOnAppear = true

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, focusesOnAppear, !hasRequestedFocus else { return }
        hasRequestedFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, self.isEditable else { return }
            window.makeFirstResponder(self)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let placeholderString, placeholderString.length > 0 else { return }
        // Drop the placeholder onto the layout manager's baseline (it rounds
        // ascent up) so the first typed character replaces it without a jump.
        var origin = textContainerOrigin
        if let font = placeholderString.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
           let layoutManager {
            origin.y += layoutManager.defaultBaselineOffset(for: font) - font.ascender
        }
        placeholderString.draw(at: origin)
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        super.drawInsertionPoint(in: caretRect(for: rect), color: color, turnedOn: flag)
    }

    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        // The system invalidates the caret using the untrimmed line-box rect;
        // widen it so blink-off erases the trimmed caret cleanly.
        super.setNeedsDisplay(rect.union(caretRect(for: rect)), avoidAdditionalLayout: flag)
    }

    private func caretRect(for rect: NSRect) -> NSRect {
        guard let font = (typingAttributes[.font] as? NSFont) ?? self.font,
              let layoutManager
        else { return rect }
        let baseline = rect.minY + layoutManager.defaultBaselineOffset(for: font)
        var caret = rect
        caret.origin.y = baseline - font.capHeight - 2
        caret.size.height = font.capHeight + 5
        return caret
    }
}

private struct ComposerFocusesOnAppearKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether a composer's field takes the keyboard as it appears, as it does in a room. Beside the Inbox's list it
    /// waits for a click, so the list keeps its keys while a selection shows a room.
    var composerFocusesOnAppear: Bool {
        get { self[ComposerFocusesOnAppearKey.self] }
        set { self[ComposerFocusesOnAppearKey.self] = newValue }
    }
}
