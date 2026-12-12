import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

final class MessageRenderingTests: XCTestCase {
    @MainActor
    func testScreenshotLikeBlocksRenderWithVisibleVerticalSeparation() throws {
        let content = """
        Resolved the rebase itself.

        ## WHAT THE CONFLICT WAS

        Resolved properly.
        """
        // Keep this below the disclosure threshold: otherwise the button alone
        // can make the structured renderer taller and mask a flattened body.
        XCTAssertFalse(MessagePreview.needsDisclosure(for: content))
        let structured = ImageRenderer(
            content: ExpandableMessageText(content: content)
                .frame(width: 520, alignment: .leading)
        )
        let flattened = ImageRenderer(
            content: Text("Resolved the rebase itself.WHAT THE CONFLICT WASResolved properly.")
                .frame(width: 520, alignment: .leading)
        )

        let structuredImage = try XCTUnwrap(structured.cgImage)
        let flattenedImage = try XCTUnwrap(flattened.cgImage)

        XCTAssertGreaterThan(
            structuredImage.height,
            flattenedImage.height * 3,
            "separate block views must be laid out vertically, not overlaid at one origin"
        )
    }

    func testPathologicalMarkdownUsesOneTextBackedRenderElement() {
        let content = String(repeating: "# heading\n", count: 8_000)
        let plan = MessageRenderPlan.make(for: content)

        guard case .plainText(let rendered) = plan else {
            return XCTFail("large heading-heavy messages must bypass block view expansion")
        }
        XCTAssertEqual(rendered, content)
        XCTAssertEqual(plan.renderedElementCount, 1)
    }

    func testOrdinaryMarkdownKeepsStructuredRendering() {
        let plan = MessageRenderPlan.make(for: "Intro.\n\n## Heading\n\n- item")

        guard case .structured(let segments) = plan else {
            return XCTFail("ordinary messages should retain rich block rendering")
        }
        XCTAssertEqual(segments.map(\.kind), [.prose, .heading(level: 2), .unorderedList])
        XCTAssertEqual(plan.renderedElementCount, 3)
    }

    func testCollapsedInitializationDoesNotBuildTheFullExpandedPlan() {
        let content = String(repeating: "a", count: MessagePreview.characterLimit + 1)
        var plannedSources: [String] = []

        _ = ExpandableMessageText(
            content: content,
            makeRenderPlan: { source in
                plannedSources.append(source)
                return .plainText(source)
            }
        )

        XCTAssertEqual(plannedSources, [String(content.prefix(MessagePreview.characterLimit))])
        XCTAssertFalse(plannedSources.contains(content))
    }

    /// "Show full response" sits under the text, where it is cut, as the last thing the message draws.
    @MainActor
    func testShowFullResponseSitsUnderTheText() throws {
        let content = (1...12).map { "Line \($0) of the session's report." }.joined(separator: "\n")
        XCTAssertTrue(MessagePreview.needsDisclosure(for: content))
        let host = NSHostingView(rootView: ExpandableMessageText(content: content).frame(width: 520, alignment: .leading))
        host.frame.size = host.fittingSize
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.display()
        host.layoutSubtreeIfNeeded()

        func controls(in view: NSView) -> [AccessibleActionOverlay.ActionView] {
            ((view as? AccessibleActionOverlay.ActionView).map { [$0] } ?? []) + view.subviews.flatMap(controls(in:))
        }
        let control = try XCTUnwrap(controls(in: host).first { $0.label == "Show full response" })
        let frame = control.convert(control.bounds, to: host)
        let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
        XCTAssertGreaterThan(top, host.bounds.height / 2, "The control is under the text, not over it")
        XCTAssertEqual(top + frame.height, host.bounds.height, accuracy: 2, "Nothing follows it, such as a lone \"…\"")
    }

    /// Inline code takes Gallop's Code style, mono 14 at 500, instead of a monospaced copy of Body L's 16 at 550.
    func testInlineCodeTakesTheCodeFont() {
        let text = MessageContentParser.cachedInline("Badges read `InboxStore.unreadCount` \(UUID()) now.")
        let code = text.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        XCTAssertEqual(code.map { String(text[$0.range].characters) }, ["InboxStore.unreadCount"])
        XCTAssertEqual(code.map(\.swiftUI.font), [MessageContentParser.inlineCodeFont])
        XCTAssertTrue(text.runs.filter { $0.inlinePresentationIntent?.contains(.code) != true }
            .allSatisfy { $0.swiftUI.font == nil }, "The words around it keep the row's Body L")
        let font = SeasonFontProvider().nativeFont(for: .code)
        XCTAssertEqual(font.pointSize, 14)
        XCTAssertTrue(font.isFixedPitch)
        XCTAssertEqual(GallopTextStyle.code.weight, 500)
    }

    /// A session's avatar is its harness's mark, even where the harness's own app is installed.
    @MainActor
    func testACodexMessageDrawsTheHarnessMark() throws {
        let saved = AgentAppResolver.findApplication
        defer { AgentAppResolver.findApplication = saved }
        AgentAppResolver.findApplication = { $0 == "com.openai.codex" ? URL(fileURLWithPath: "/Applications/Codex.app") : nil }
        XCTAssertNotNil(AgentAppResolver.installedApp(for: .codex))

        func pixels<V: View>(_ view: V) throws -> Data {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            return try XCTUnwrap(image.dataProvider?.data as Data?)
        }
        XCTAssertEqual(try pixels(AgentAvatar(name: "fix-reconnect", harness: .codex, size: 24)),
                       try pixels(HarnessMark(harness: .codex, size: 24)))
        XCTAssertNotEqual(try pixels(AgentAvatar(name: "Ryan Chan", size: 24)),
                          try pixels(HarnessMark(harness: .codex, size: 24)), "A person keeps their initial")
    }

    /// The harness mark at the sidebar's 16 draws its glyph heavier and larger than the 24 recipe scaled down, so it
    /// reads in the place slot (Patrick, 8 Dec), and at 24 it draws as it always has.
    @MainActor
    func testTheHarnessMarkDrawsAHeavierGlyphAt16AndTheSameAt24() throws {
        /// The mark as it was drawn at every size before: the glyph bold at 0.56 of the square.
        struct Recipe: View {
            let harness: LiveSession.Harness
            let size: CGFloat
            var body: some View {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(harness == .claudeCode ? HexColor.adaptive(light: "#D97757", dark: "#D97757") : Palette.bison900)
                    .overlay {
                        Image(systemName: harness == .claudeCode ? "asterisk" : "chevron.left.forwardslash.chevron.right")
                            .font(.system(size: size * 0.56, weight: .bold))
                            .foregroundStyle(Palette.white)
                    }
                    .frame(width: size, height: size)
            }
        }
        func image<V: View>(_ view: V) throws -> CGImage {
            let renderer = ImageRenderer(content: view.environment(\.colorScheme, .light))
            renderer.scale = 2
            return try XCTUnwrap(renderer.cgImage)
        }
        /// How many pixels are near white, which is the glyph's ink on either mark in light mode.
        func ink(_ image: CGImage) throws -> Int {
            let bitmap = NSBitmapImageRep(cgImage: image)
            var count = 0
            for x in 0..<bitmap.pixelsWide {
                for y in 0..<bitmap.pixelsHigh {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if color.alphaComponent > 0.9, color.redComponent > 0.9, color.greenComponent > 0.9,
                       color.blueComponent > 0.9 { count += 1 }
                }
            }
            return count
        }
        for harness in [LiveSession.Harness.claudeCode, .codex] {
            let at24 = try image(HarnessMark(harness: harness, size: 24))
            XCTAssertEqual(at24.dataProvider?.data as Data?, try image(Recipe(harness: harness, size: 24)).dataProvider?.data as Data?,
                           "\(harness.appName) at 24 is unchanged")
            let mark = try ink(try image(HarnessMark(harness: harness, size: 16)))
            let recipe = try ink(try image(Recipe(harness: harness, size: 16)))
            XCTAssertGreaterThan(Double(mark), Double(recipe) * 1.3, "\(harness.appName) at 16 has more ink")
        }
    }
}

/// A redraw of the room rebuilds every row, so the parsing a message needs must happen once per distinct content.
final class MessageParseCacheTests: XCTestCase {
    @MainActor
    func testRebuildingAMessageReusesItsLayout() {
        let content = "Intro \(UUID()).\n\n## Heading\n\n- item"
        let misses = MessageTextLayout.cache.misses

        for _ in 0..<50 { _ = ExpandableMessageText(content: content) }

        XCTAssertEqual(MessageTextLayout.cache.misses, misses + 1, "the views parsed the message more than once")
        XCTAssertTrue(MessageTextLayout.cache.contains(content), "the views did not use the shared cache")
    }

    @MainActor
    func testLayoutMatchesTheUncachedParse() {
        let content = "Intro.\n\n## Heading\n\n- item"
        let layout = MessageTextLayout.cached(for: content)
        XCTAssertEqual(layout.collapsedPlan, MessageRenderPlan.make(for: content))
        XCTAssertNil(layout.chart)
        XCTAssertFalse(layout.showsResponseControl)
    }

    func testInlineMarkdownIsParsedOncePerText() {
        let text = "some **bold** \(UUID())"
        let misses = MessageContentParser.inlineCache.misses

        let first = MessageContentParser.cachedInline(text)
        for _ in 0..<50 { _ = MessageContentParser.cachedInline(text) }

        XCTAssertEqual(MessageContentParser.inlineCache.misses, misses + 1)
        XCTAssertEqual(MessageContentParser.cachedInline(text), first)
    }
}

final class MessageExpansionTests: XCTestCase {
    /// Forgetting a room key turns an open message's text into a placeholder; the old plaintext plan must not draw.
    func testAnOpenMessageWhoseTextChangedDrawsNoOldPlan() {
        let plaintext = "Secret.\n\n## Heading\n\n- item"
        let expansion = MessageExpansion(content: plaintext, plan: MessageRenderPlan.make(for: plaintext), isOpen: true)

        XCTAssertNotNil(expansion.openPlan(for: plaintext))
        XCTAssertNil(expansion.openPlan(for: "Encrypted message — add the room key to read it."))
        XCTAssertNil(expansion.plan(for: "Encrypted message — add the room key to read it."))
    }

    func testAClosedMessageKeepsItsPlanForReopening() {
        let content = "Long message"
        let expansion = MessageExpansion(content: content, plan: .plainText(content), isOpen: false)

        XCTAssertNil(expansion.openPlan(for: content))
        XCTAssertEqual(expansion.plan(for: content), .plainText(content))
    }

    /// A closed row keeps its plan for reopening, but forgetting the room key must release that plaintext too.
    func testForgettingTheKeyReleasesAClosedExpansion() {
        let plaintext = "Secret.\n\n## Heading\n\n- item"
        let placeholder = "Encrypted message — add the room key to read it."

        let opened = MessageExpansion.toggled(nil, content: plaintext, makePlan: MessageRenderPlan.make)
        let closed = MessageExpansion.toggled(opened, content: plaintext, makePlan: MessageRenderPlan.make)
        XCTAssertFalse(closed.isOpen)
        XCTAssertEqual(closed.content, plaintext)

        XCTAssertNil(MessageExpansion.retained(closed, for: placeholder))
        XCTAssertEqual(MessageExpansion.retained(closed, for: plaintext), closed)
    }
}

final class ExpandableMessageRowTests: XCTestCase {
    /// Drives the live row: expand, collapse, then forget the room key by redrawing the row with the placeholder.
    @MainActor
    func testForgettingTheKeyReleasesTheRowsClosedExpansion() async throws {
        let plaintext = "Secret.\n\n## Heading\n\n" + (1...40).map { "- item \($0)" }.joined(separator: "\n")
        let placeholder = "Encrypted message — add the room key to read it."
        let state = MessageExpansionState()
        let host = NSHostingView(rootView: ExpandableMessageText(content: plaintext, expansionState: state))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func redraw() async throws {
            window.display(); host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 100_000_000)
            window.display(); host.layoutSubtreeIfNeeded()
        }
        try await redraw()

        state.toggle(content: plaintext, makePlan: MessageRenderPlan.make)
        state.toggle(content: plaintext, makePlan: MessageRenderPlan.make)
        try await redraw()
        XCTAssertEqual(state.expansion?.isOpen, false)
        XCTAssertEqual(state.expansion?.content, plaintext, "a closed row keeps its plan while its text is unchanged")

        host.rootView = ExpandableMessageText(content: placeholder, expansionState: state)
        try await redraw()
        XCTAssertNil(state.expansion, "the row must drop the old plaintext once its text changes")
    }
}
