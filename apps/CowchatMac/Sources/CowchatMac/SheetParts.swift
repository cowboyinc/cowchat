import SwiftUI
import CowchatKit

/// The frame of the sheets that start something, New room, Join with invite code and Add person
/// (add-new-company note, section 0), drawn from the Join sheet's: 480 wide on Surface/600 with 26 padding and its
/// parts 20 apart, its height fitting its content. The title is Heading 4 on one line, truncated at the tail, with
/// nothing under it. An error is one Caption line in Text/Error 8 above the buttons.
///
/// A sheet never grows past the window's height under the toolbar (`sheetHeightLimit`). When it would, its list of
/// people gives way and scrolls, so the buttons stay in the window at its smallest size.
struct SheetFrame<Content: View, Buttons: View>: View {
    let title: String
    var error: String?
    @ViewBuilder let content: () -> Content
    @ViewBuilder let buttons: () -> Buttons
    @Environment(\.sheetHeightLimit) private var heightLimit

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title)
                .gallopText(.h4, color: SemanticColor.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            content()
            VStack(alignment: .leading, spacing: 8) {
                if let error {
                    Text(error)
                        .gallopText(.caption, color: SemanticColor.textError)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                buttons()
            }
        }
        .padding(26)
        .frame(width: 480, alignment: .leading)
        .frame(maxHeight: heightLimit ?? .infinity, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .background(SemanticColor.surface600)
    }
}

private struct SheetHeightLimitKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// How tall a starting sheet may be: the window's height under the toolbar, less a margin.
    var sheetHeightLimit: CGFloat? {
        get { self[SheetHeightLimitKey.self] }
        set { self[SheetHeightLimitKey.self] = newValue }
    }
}

/// A part of a sheet under its label, as the Join sheet's "Add a session": Caption in Text/Tertiary, 4 above the
/// field or rows it names.
struct SheetGroup<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .gallopText(.caption, color: SemanticColor.textTertiary)
                .lineLimit(1)
            content()
        }
    }
}

/// Cancel and the act at the right, 10 apart, as 36 pills with the act prominent. Escape is Cancel and Return is the
/// act. While busy, the act shows the small spinner before its label in its rest colours, and both are disabled, so
/// neither takes a click and Return doesn't press the act.
struct SheetButtons: View {
    let act: String
    /// What a screen reader calls the act, when it is more than `act`, as Rename's "Rename room".
    var actAccessibilityLabel: String?
    var isEnabled = true
    var busy = false
    let cancel: () -> Void
    let perform: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            // copy:
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
                .macAccessibleAction(label: "Cancel", isEnabled: !busy, action: cancel)
            Button(action: perform) {
                HStack(spacing: 6) {
                    if busy {
                        GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault).frame(width: 16, height: 16)
                    }
                    Text(act)
                }
            }
            .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: busy))
            .keyboardShortcut(.defaultAction)
            .disabled(!isEnabled)
            .macAccessibleAction(label: actAccessibilityLabel ?? act, isEnabled: isEnabled && !busy, action: perform)
        }
        .buttonStyle(CowchatPillButtonStyle())
        .disabled(busy)
    }
}

/// A confirmation drawn in place, under what it asks about, in place of an alert: its one sentence in Body S,
/// Text/Secondary, then 12 under it Cancel and the act at the end, 36 pills 10 apart, the act in the destructive style.
/// Nothing happens until the act is pressed, and Cancel closes it with everything as it was. As it opens it scrolls
/// itself into sight, since it can open under the fold, as it does under Settings' Team switch.
struct InlineConfirmation: View {
    let text: String
    let act: String
    /// What a screen reader calls the act, when it is more than `act`, as "Remove Adrian Kenny".
    var actAccessibilityLabel: String?
    var isEnabled = true
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text)
                .gallopText(.bodyS, color: SemanticColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                // copy:
                Button("Cancel", action: cancel)
                    .buttonStyle(CowchatPillButtonStyle())
                    .macAccessibleAction(label: "Cancel", action: cancel)
                Button(act, role: .destructive, action: confirm)
                    .buttonStyle(CowchatPillButtonStyle())
                    .disabled(!isEnabled)
                    .macAccessibleAction(label: actAccessibilityLabel ?? act, isEnabled: isEnabled, action: confirm)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ScrollsIntoSight())
    }

    /// Scrolls its scroll view, if it is in one, to show it whole, once, when it is first in a window with a size.
    private struct ScrollsIntoSight: NSViewRepresentable {
        final class Marker: NSView {
            private var hasScrolled = false

            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                scrollOnce()
            }

            override func setFrameSize(_ newSize: NSSize) {
                super.setFrameSize(newSize)
                scrollOnce()
            }

            private func scrollOnce() {
                guard !hasScrolled, window != nil, bounds.height > 0 else { return }
                hasScrolled = true
                // On the run loop's next turn, once the scroll view has taken the content's new height.
                RunLoop.main.perform(inModes: [.common]) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.scrollToVisible(self.bounds)
                    }
                }
            }
        }

        func makeNSView(context: Context) -> Marker { Marker() }
        func updateNSView(_ nsView: Marker, context: Context) {}
    }
}

/// Done, which ends a sheet that shows or changes things rather than starting one: Invites, Settings and the bot key
/// sheet. It is a 36 pill at the sheet's bottom right, and Escape presses it. It is prominent when it is the
/// sheet's only act, and secondary beside an act that is, as in Settings, whose pages hold Save, Connect and Allow.
struct SheetDoneButton: View {
    var prominent = true
    let done: () -> Void

    var body: some View {
        // copy:
        Button("Done", action: done)
            .buttonStyle(CowchatPillButtonStyle(prominent: prominent))
            .keyboardShortcut(.cancelAction)
            .macAccessibleAction(label: "Done", action: done)
    }
}

/// A code shown once, as a new bot key or invite: the 40 field read-only, Gallop's Code style in Text/Primary on
/// Textfield/Default with a 1-point Border/Default edge, 13 in, cut in the middle, and selectable.
struct SheetSecretField: View {
    let value: String

    var body: some View {
        Text(verbatim: value)
            .gallopText(.code, color: SemanticColor.textPrimary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
            .background(SemanticColor.textfieldDefault, in: Capsule())
            .overlay { Capsule().strokeBorder(SemanticColor.borderDefault, lineWidth: 1) }
    }
}

/// A secondary 36 pill that puts `value` on the pasteboard and reads Copied, keeping its width, until another of the
/// sheet's copy buttons is pressed.
struct SheetCopyButton: View {
    let title: String
    let value: String
    @Binding var copied: String?

    var body: some View {
        Button(action: copy) {
            // The wider label holds the width, so the button does not move when it reads Copied.
            ZStack {
                Text(title).hidden()
                // copy:
                Text(copied == title ? "Copied" : title)
            }
        }
        .buttonStyle(CowchatPillButtonStyle())
        .macAccessibleAction(label: title, action: copy)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = title
    }
}

/// One choice in a sheet's list, the Join sheet's session row made shared: 44 tall, 16 in, a 24 mark slot, 12, the
/// name in Body M, a 100 fact column in Body S Text/Tertiary aligned right, 12, a 16 slot that holds the tick on a
/// chosen row, then 16. The hover is the page rows'. Rows are separated by `PageRowSeam`.
///
/// Given `remove` in place of `choose`, the row is not a button and its 16 slot holds Remove (navigation round 2,
/// section 6.2), as New room's picked people have it. Given neither, the row is only read, as the People panel's people
/// are. `endingAtEdge()` drops the 12 and the 16 slot, as the People panel draws its rows.
struct SheetChoiceRow<Mark: View>: View {
    /// Where the names start: the 16 in, the 24 mark and the 12 after it.
    static var nameLeading: CGFloat { 16 + 24 + 12 }

    let name: String
    var fact: String?
    var detail: String?
    var isChosen = false
    var isEnabled = true
    private var showsEmptyRing = false
    private let choose: (() -> Void)?
    private let remove: (() -> Void)?
    /// Whether the row keeps the 24 mark slot and the 12 after it. A list none of whose rows has a mark, as Invites',
    /// starts its names 16 in.
    private var hasMarkSlot = true
    /// Whether the row ends at its 16 inset, with no 12 and 16 slot (`endingAtEdge()`).
    private var endsAtEdge = false
    /// Whether the name keeps its whole width before the fact does (`namingFirst()`).
    private var namesFirst = false
    private var fitsFact = false
    private var nameTruncation = Text.TruncationMode.tail
    @ViewBuilder let mark: () -> Mark

    init(name: String, fact: String? = nil, detail: String? = nil, isChosen: Bool, isEnabled: Bool = true,
         showsEmptyRing: Bool = false, choose: @escaping () -> Void, @ViewBuilder mark: @escaping () -> Mark) {
        self.name = name
        self.fact = fact
        self.detail = detail
        self.isChosen = isChosen
        self.isEnabled = isEnabled
        self.showsEmptyRing = showsEmptyRing
        self.choose = choose
        remove = nil
        self.mark = mark
    }

    init(name: String, fact: String? = nil, isEnabled: Bool = true, remove: @escaping () -> Void,
         @ViewBuilder mark: @escaping () -> Mark) {
        self.name = name
        self.fact = fact
        self.isEnabled = isEnabled
        choose = nil
        self.remove = remove
        self.mark = mark
    }

    init(name: String, fact: String? = nil, detail: String? = nil, @ViewBuilder mark: @escaping () -> Mark) {
        self.name = name
        self.fact = fact
        self.detail = detail
        choose = nil
        remove = nil
        self.mark = mark
    }

    /// Drop the trailing slot and its spacing. In People, wake values and Remove then line up with the bot
    /// picker's ticks at the same 16-point inset.
    func endingAtEdge() -> Self {
        var row = self
        row.endsAtEdge = true
        return row
    }

    /// The row with its name kept whole while there is room for it: when the row is short of width the fact is cut
    /// with "…" first, and the name only once the fact has given up all it can. The Inbox's session picker, beside the
    /// list in a narrow window, draws its rows so, since the session's name tells sessions in one repo apart.
    func namingFirst() -> Self {
        var row = self
        row.namesFirst = true
        return row
    }

    /// Give a short, known value (such as a wake choice) just its natural width.
    func fittingFact() -> Self {
        var row = self
        row.fitsFact = true
        return row
    }

    /// Cut a long name in its middle, so both its start and the end that tells two sessions apart stay, as
    /// sidebar-search and sidebar-search-keyboard-shortcuts.
    func keepingNameEnds() -> Self {
        var row = self
        row.nameTruncation = .middle
        return row
    }

    var body: some View {
        if let remove, endsAtEdge {
            row {
                // copy:
                Button("Remove", action: remove)
                    .buttonStyle(CowchatPillButtonStyle())
                    .disabled(!isEnabled)
                    .macAccessibleAction(label: "Remove \(name)", isEnabled: isEnabled, action: remove)
                    .padding(.leading, 12)
            }
        } else if let remove {
            row { SheetRemoveButton(name: name, isEnabled: isEnabled, remove: remove) }
        } else if let choose {
            Button(action: choose) {
                row {
                    if isChosen {
                        GallopIconView(icon: .checkmark, fallbackSystemName: "checkmark", size: 16)
                            .foregroundStyle(SemanticColor.iconPrimary)
                    } else if showsEmptyRing {
                        Circle().strokeBorder(SemanticColor.iconTertiary, lineWidth: 1.25)
                            .frame(width: 14, height: 14)
                    }
                }
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.45)
            }
            .buttonStyle(PageRowButtonStyle())
            .focusable(false)
            .disabled(!isEnabled)
            // copy:
            .macAccessibleAction(label: [name, detail, fact].compactMap { $0 }.joined(separator: ", "),
                                 value: isChosen ? "Selected" : "Not selected", takesSpace: true,
                                 isEnabled: isEnabled, action: choose)
        } else {
            row { EmptyView() }
                .accessibilityElement(children: .combine)
        }
    }

    private func row(@ViewBuilder end: () -> some View) -> some View {
        HStack(spacing: 0) {
            if hasMarkSlot {
                ZStack { mark() }
                    .frame(width: 24, height: 24)
                Spacer().frame(width: 12)
            }
            if namesFirst, let fact {
                Text(name)
                    .gallopText(.bodyM, color: SemanticColor.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Spacer(minLength: 12)
                Text(fact)
                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 100, alignment: .trailing)
            } else {
                // A detail sits 2 under the name, as a Team or Inbox row's second line does.
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .gallopText(.bodyM, color: SemanticColor.textPrimary)
                        .lineLimit(1)
                        .truncationMode(nameTruncation)
                    if let detail {
                        Text(detail)
                            .gallopText(.caption, color: SemanticColor.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let fact {
                    Text(fact)
                        .gallopText(.bodyS, color: SemanticColor.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: fitsFact, vertical: false)
                        .frame(width: fitsFact ? nil : 100, alignment: .trailing)
                        .padding(.leading, fitsFact ? 8 : 0)
                }
            }
            if endsAtEdge {
                end()
            } else {
                Spacer().frame(width: 12)
                ZStack { end() }
                    .frame(width: 16, height: 16)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }
}

extension SheetChoiceRow where Mark == EmptyView {
    init(unmarked name: String, isChosen: Bool, isEnabled: Bool, choose: @escaping () -> Void) {
        self.init(name: name, isChosen: isChosen, isEnabled: isEnabled, choose: choose) { EmptyView() }
        hasMarkSlot = false
    }

    /// A row with no mark slot, its name 16 in, that holds Remove when `remove` is given and is only read otherwise.
    init(unmarked name: String, fact: String? = nil, remove: (() -> Void)?) {
        if let remove {
            self.init(name: name, fact: fact, remove: remove) { EmptyView() }
        } else {
            self.init(name: name, fact: fact) { EmptyView() }
        }
        hasMarkSlot = false
    }
}

/// Remove in a picked person's tick slot: Gallop's `dismiss` at 16 in Icon/Tertiary, Icon/Primary under the pointer,
/// with a 24 by 24 press area centred on the slot.
private struct SheetRemoveButton: View {
    let name: String
    var isEnabled = true
    let remove: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: remove) {
            GallopIconView(icon: .dismiss, fallbackSystemName: "xmark.circle.fill", size: 16)
                .foregroundStyle(isHovering ? SemanticColor.iconPrimary : SemanticColor.iconTertiary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        // copy:
        .help("Remove")
        // copy:
        .macAccessibleAction(label: "Remove \(name)", isEnabled: isEnabled, action: remove)
    }
}

/// A list's one line when it has no rows, 44 tall in Body M Text/Tertiary, 16 in, as "No friends found".
struct SheetEmptyRow: View {
    let text: String

    var body: some View {
        Text(text)
            .gallopText(.bodyM, color: SemanticColor.textTertiary)
            .lineLimit(1)
            .padding(.leading, 16)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
    }
}

/// The 40 field as the label of a menu (add-new-company note, section 0): Body M on Textfield/Default with a 1-point
/// Border/Default edge, 13 in at the start, a leading mark 8 before the text, and Gallop's `chevronDown` at 16 in
/// Icon/Tertiary 11 from the end. The menu is the system menu. It is built as a plain button-style menu with the
/// indicator hidden, so the label draws as it is.
///
/// In a page header it is 36, as the search beside it is, with its 20 avatar 8 in so it sits centred in the end cap, a
/// title of at most `titleMaxWidth`, and Gallop's Dropdown hover: Textfield/Hover with Border/Hover under the pointer
/// (navigation round 2, section 4.3).
struct SheetMenuField<Leading: View, Items: View>: View {
    let title: String
    /// Draws the title in Text/Tertiary, as a placeholder.
    var isPlaceholder = false
    var isEnabled = true
    var help: String?
    let accessibilityLabel: String
    var height: CGFloat = 40
    var leadingInset: CGFloat = 13
    var titleMaxWidth: CGFloat?
    var hovers = false
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let items: () -> Items
    @State private var isHovering = false

    var body: some View {
        Menu(content: items) {
            HStack(spacing: 8) {
                leading()
                Text(title)
                    .gallopText(.bodyM, color: isPlaceholder ? SemanticColor.textTertiary : SemanticColor.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: titleMaxWidth ?? .infinity, alignment: .leading)
                GallopIconView(icon: .chevronDown, fallbackSystemName: "chevron.down", size: 16)
                    .foregroundStyle(SemanticColor.iconTertiary)
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, 11)
            .frame(height: height)
            .background(isHovered ? SemanticColor.textfieldHover : SemanticColor.textfieldDefault, in: Capsule())
            .overlay {
                Capsule().strokeBorder(isHovered ? SemanticColor.borderHover : SemanticColor.borderDefault,
                                       lineWidth: 1)
            }
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { isHovering = $0 }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .help(help ?? "")
        .accessibilityLabel("\(accessibilityLabel), \(title)")
    }

    private var isHovered: Bool { hovers && isHovering && isEnabled }
}

extension SheetMenuField where Leading == EmptyView {
    init(title: String, isPlaceholder: Bool = false, isEnabled: Bool = true, help: String? = nil,
         accessibilityLabel: String, @ViewBuilder items: @escaping () -> Items) {
        self.init(title: title, isPlaceholder: isPlaceholder, isEnabled: isEnabled, help: help,
                  accessibilityLabel: accessibilityLabel, leading: { EmptyView() }, items: items)
    }
}

/// What a sheet's list of people holds (add-new-company note, section 1): the people picked, in the order they were
/// picked, then the rest in the server's order. A search keeps the picked rows at the top whether or not they match
/// and lists the rest that match by name or handle.
enum PeopleList {
    /// The rows a list shows with its more row closed and nothing typed.
    static let limit = 5

    static func rows(_ people: [SocialAccount], picked: [String], query: String) -> [SocialAccount] {
        let first = picked.compactMap { id in people.first { $0.id == id } }
        let rest = people.filter { !picked.contains($0.id) }
        let typed = query.trimmingCharacters(in: .whitespaces)
        return first + (typed.isEmpty ? rest : rest.filter { FriendSearch.holds($0, query: typed) })
    }

    /// The rows' area: as tall as the unfiltered list needs, up to five 44 rows with the 8 seams between them, and the
    /// 32 more row when there are more than five. It never changes while the person types.
    static func height(count: Int) -> CGFloat {
        let shown = max(1, min(count, limit))
        return CGFloat(shown) * 44 + CGFloat(shown - 1) * 8 + (count > limit ? 32 : 0)
    }

    /// New room's suggestions while the person types (navigation round 2, section 6.2): the people who match by name
    /// or handle and are not picked, in the server's order, at most `limit`.
    static func suggestions(_ people: [SocialAccount], picked: [String], query: String,
                            limit: Int = 3) -> [SocialAccount] {
        let typed = query.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return [] }
        return Array(people.filter { !picked.contains($0.id) && FriendSearch.holds($0, query: typed) }.prefix(limit))
    }

    /// The picks with `id` first, so New room shows the newest pick at the top. A person is picked once.
    static func picking(_ id: String, into picked: [String]) -> [String] {
        [id] + picked.filter { $0 != id }
    }

    /// The picks without `id`, as Remove leaves them.
    static func removing(_ id: String, from picked: [String]) -> [String] {
        picked.filter { $0 != id }
    }

    /// What Return in New room's search does: pick the first suggestion, or with nothing typed, submit the sheet.
    enum Submit: Equatable {
        case pick(String)
        case submitEmpty
        case nothing
    }

    static func submit(_ people: [SocialAccount], picked: [String], query: String) -> Submit {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return .submitEmpty }
        return suggestions(people, picked: picked, query: query, limit: 1).first.map { .pick($0.id) } ?? .nothing
    }

    // copy:
    /// The more row's words, with the list's noun: how many more it shows, or once open, how many it hides again.
    static func moreTitle(hidden: Int, showsAll: Bool, noun: (one: String, many: String)) -> String {
        guard showsAll else { return "Show \(hidden) more" }
        return "Hide \(hidden) \(hidden == 1 ? noun.one : noun.many)"
    }
}

/// A search field over a list of people that picks several (add-new-company note, sections 0 and 1): the 40 field with
/// the search icon, then 8 under it the rows, each the 24 avatar, the full name and the handle with its @, ticked once
/// picked. With nothing typed, five rows and the more row show. Return in the field picks the first match and clears
/// the field, and in an empty field it calls `submitEmpty`.
struct PeoplePicker: View {
    let people: [SocialAccount]
    @Binding var picked: [String]
    let placeholder: String
    /// The line when there are no people at all.
    let emptyLine: String
    var noun: (one: String, many: String) = ("friend", "friends")
    var submitEmpty: () -> Void = {}
    @State private var query = ""
    @State private var showsAll = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CapsuleField(placeholder: placeholder, text: $query, showsSearchIcon: true, onSubmit: submit)
                .focused($isFocused)
            ScrollView {
                VStack(spacing: 0) {
                    let rows = PeopleList.rows(people, picked: picked, query: query)
                    let isTyped = !query.trimmingCharacters(in: .whitespaces).isEmpty
                    let shown = isTyped || showsAll ? rows : Array(rows.prefix(PeopleList.limit))
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, person in
                        if index > 0 { PageRowSeam() }
                        SheetChoiceRow(name: person.displayName, fact: "@\(person.handle)",
                                       isChosen: picked.contains(person.id)) {
                            toggle(person.id)
                        } mark: {
                            SocialPersonAvatar(name: person.displayName, size: 24, letters: 1)
                        }
                    }
                    if people.isEmpty {
                        SheetEmptyRow(text: emptyLine)
                    } else if isTyped, !people.contains(where: { FriendSearch.holds($0, query: query) }) {
                        // copy:
                        SheetEmptyRow(text: "No \(noun.many) found")
                    }
                    if !isTyped, rows.count > PeopleList.limit {
                        SessionsMoreRow(title: PeopleList.moreTitle(hidden: rows.count - PeopleList.limit,
                                                                    showsAll: showsAll, noun: noun),
                                        indent: SheetChoiceRow<EmptyView>.nameLeading, surface: .page) {
                            showsAll.toggle()
                        }
                    }
                }
            }
            .scrollIndicators(.automatic)
            // As tall as the unfiltered list, or less when the window is too short for the sheet, down to one row.
            .frame(minHeight: 44, idealHeight: PeopleList.height(count: people.count),
                   maxHeight: PeopleList.height(count: people.count))
        }
        .onAppear { isFocused = true }
    }

    private func toggle(_ id: String) {
        if let index = picked.firstIndex(of: id) { picked.remove(at: index) } else { picked.append(id) }
    }

    private func submit() {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            submitEmpty()
            return
        }
        guard let first = PeopleList.rows(people, picked: picked, query: query).first(where: { !picked.contains($0.id) })
        else { return }
        picked.append(first.id)
        query = ""
    }
}

/// New room's People (navigation round 2, section 6.2): the friend search, then 8 under it an area as tall as what it
/// shows, one to three 44 rows with the 8 seams between them (Mac redesign plan, D8). More than three picks scroll.
/// When the window is too short for the sheet, the area gives up height first, down to one row.
///
/// With nothing typed the area shows the people picked, newest first, each with Remove, or "No one added". While the
/// person types it suggests up to three friends who match and are not picked. Pressing one, or Return for the first,
/// picks them and clears the field, and the focus stays in the field. Escape clears the text. Return with nothing
/// typed calls `submitEmpty`.
struct PickedPeople: View {
    let people: [SocialAccount]
    @Binding var picked: [String]
    let placeholder: String
    /// The line when there are no people at all.
    let emptyLine: String
    var submitEmpty: () -> Void = {}
    @State private var query = ""
    @FocusState private var isFocused: Bool

    /// How many rows the area shows: the suggestions while the person types, else the people picked, and at least
    /// the one line that says there are none.
    static func rowsShown(_ people: [SocialAccount], picked: [String], query: String) -> Int {
        guard !people.isEmpty else { return 1 }
        let typed = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let count = typed ? PeopleList.suggestions(people, picked: picked, query: query).count
            : picked.filter { id in people.contains { $0.id == id } }.count
        return max(1, count)
    }

    /// The area's height for `rows` rows, up to three.
    static func areaHeight(rows: Int) -> CGFloat {
        let shown = max(1, min(rows, 3))
        return CGFloat(shown) * 44 + CGFloat(shown - 1) * 8
    }

    private var isTyped: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CapsuleField(placeholder: placeholder, text: $query, showsSearchIcon: true, clearsOnEscape: true,
                         onSubmit: submit) {
                if !query.isEmpty {
                    Button { query = "" } label: {
                        GallopIconView(icon: .dismiss, fallbackSystemName: "xmark.circle.fill", size: 13)
                            .foregroundStyle(SemanticColor.iconTertiary)
                    }
                    .buttonStyle(.plain)
                    // copy:
                    .macAccessibleAction(label: "Clear search") { query = "" }
                }
            }
            .focused($isFocused)
            ScrollView {
                VStack(spacing: 0) {
                    if people.isEmpty {
                        SheetEmptyRow(text: emptyLine)
                    } else if isTyped {
                        suggestions
                    } else {
                        pickedRows
                    }
                }
            }
            .scrollIndicators(.automatic)
            .frame(minHeight: 44, idealHeight: areaHeight, maxHeight: areaHeight, alignment: .top)
        }
    }

    private var areaHeight: CGFloat {
        Self.areaHeight(rows: Self.rowsShown(people, picked: picked, query: query))
    }

    @ViewBuilder private var suggestions: some View {
        let shown = PeopleList.suggestions(people, picked: picked, query: query)
        if shown.isEmpty {
            // copy:
            SheetEmptyRow(text: "No friends found")
        }
        ForEach(Array(shown.enumerated()), id: \.element.id) { index, person in
            if index > 0 { PageRowSeam() }
            SheetChoiceRow(name: person.displayName, fact: "@\(person.handle)", isChosen: false) {
                pick(person.id)
            } mark: {
                SocialPersonAvatar(name: person.displayName, size: 24, letters: 1)
            }
        }
    }

    @ViewBuilder private var pickedRows: some View {
        let shown = picked.compactMap { id in people.first { $0.id == id } }
        if shown.isEmpty {
            // copy:
            SheetEmptyRow(text: "No one added")
        }
        ForEach(Array(shown.enumerated()), id: \.element.id) { index, person in
            if index > 0 { PageRowSeam() }
            SheetChoiceRow(name: person.displayName, fact: "@\(person.handle)") {
                picked = PeopleList.removing(person.id, from: picked)
            } mark: {
                SocialPersonAvatar(name: person.displayName, size: 24, letters: 1)
            }
        }
    }

    private func pick(_ id: String) {
        picked = PeopleList.picking(id, into: picked)
        query = ""
        isFocused = true
    }

    private func submit() {
        switch PeopleList.submit(people, picked: picked, query: query) {
        case let .pick(id): pick(id)
        case .submitEmpty: submitEmpty()
        case .nothing: break
        }
    }
}

/// The 0.9.15 header of the Slack sheet: a Heading 3 title, a line under it and a close button. The sheets this plan
/// redraws use `SheetFrame` instead.
struct CowchatSheetHeader: View {
    let title: String
    let subtitle: String
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).gallopText(.h3, color: SemanticColor.textPrimary)
                Text(subtitle).gallopText(.bodyM, color: SemanticColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(action: close) {
                GallopIconView(icon: .dismiss, fallbackSystemName: "xmark", size: 16)
                    .foregroundStyle(SemanticColor.iconSecondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close \(title)")
            .help("Close")
        }
        .padding(28)
    }
}

/// The app's one button, a 36 pill in Body S Strong: Gallop's primary button when `prominent`, its secondary button with
/// a 0.5 Border/Default edge otherwise, and its destructive primary button for `role: .destructive`. Each takes Gallop's
/// fill and label tokens at rest, under the pointer and while pressed. Disabled, it keeps its rest colours at 0.45.
/// A `busy` pill is disabled while its act runs, so it takes no click or Return, but keeps its rest colours at full
/// strength, so the spinner beside its label shows.
struct CowchatPillButtonStyle: ButtonStyle {
    static let height: CGFloat = 36
    var prominent = false
    var busy = false
    /// A sign-in provider's door, as Cowboy's sign-in draws it: Surface/700 with a 1-point Border/Default edge inside,
    /// Text/Primary, and Surface/600 on hover. Filled pills stay for Cowchat's own actions.
    var identity = false
    @Environment(\.isEnabled) private var isEnabled

    enum Kind: CaseIterable {
        case primary, secondary, destructive

        init(prominent: Bool, role: ButtonRole?) {
            self = role == .destructive ? .destructive : prominent ? .primary : .secondary
        }
    }

    enum Phase: CaseIterable {
        case rest, hover, pressed
    }

    /// The fill and the label's colour for a kind of pill in a phase, from Gallop's button tokens.
    static func colors(_ kind: Kind, _ phase: Phase) -> (fill: Color, label: Color) {
        switch (kind, phase) {
        case (.primary, .rest): return (SemanticColor.buttonPrimaryDefault, SemanticColor.buttonPrimaryTextDefault)
        case (.primary, .hover): return (SemanticColor.buttonPrimaryHover, SemanticColor.buttonPrimaryTextHover)
        case (.primary, .pressed): return (SemanticColor.buttonPrimaryPressed, SemanticColor.buttonPrimaryTextPressed)
        case (.secondary, .rest): return (SemanticColor.buttonSecondaryDefault, SemanticColor.buttonSecondaryTextDefault)
        case (.secondary, .hover): return (SemanticColor.buttonSecondaryHover, SemanticColor.buttonSecondaryTextHover)
        case (.secondary, .pressed):
            return (SemanticColor.buttonSecondaryPressed, SemanticColor.buttonSecondaryTextPressed)
        case (.destructive, .rest):
            return (SemanticColor.buttonPrimaryDestructiveDefault, SemanticColor.buttonPrimaryDestructiveTextDefault)
        case (.destructive, .hover):
            return (SemanticColor.buttonPrimaryDestructiveHover, SemanticColor.buttonPrimaryDestructiveTextHover)
        case (.destructive, .pressed):
            return (SemanticColor.buttonPrimaryDestructivePressed, SemanticColor.buttonPrimaryDestructiveTextPressed)
        }
    }

    /// The phase a pill draws: pressed before hover, and rest while it is disabled.
    static func phase(isEnabled: Bool, isPressed: Bool, isHovering: Bool) -> Phase {
        guard isEnabled else { return .rest }
        return isPressed ? .pressed : isHovering ? .hover : .rest
    }

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if identity {
            IdentityPill(configuration: configuration, isEnabled: isEnabled)
        } else {
            Pill(configuration: configuration, kind: Kind(prominent: prominent, role: configuration.role),
                 isEnabled: isEnabled, busy: busy)
        }
    }

    private struct Pill: View {
        let configuration: Configuration
        let kind: Kind
        let isEnabled: Bool
        let busy: Bool
        @State private var isHovering = false

        var body: some View {
            CowchatPillFace(kind: kind, isEnabled: isEnabled || busy,
                            phase: CowchatPillButtonStyle.phase(isEnabled: isEnabled, isPressed: configuration.isPressed,
                                                                isHovering: isHovering)) {
                configuration.label
            }
            .onHover { isHovering = $0 }
        }
    }

    private struct IdentityPill: View {
        let configuration: Configuration
        let isEnabled: Bool
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .gallopText(.bodySStrong, color: SemanticColor.textPrimary)
                .padding(.horizontal, 18)
                .frame(height: 36)
                .background(isHovering && isEnabled ? SemanticColor.surface600 : SemanticColor.surface700, in: Capsule())
                .overlay(Capsule().strokeBorder(SemanticColor.borderDefault, lineWidth: 1))
                .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
                .contentShape(Capsule())
                .onHover { isHovering = $0 }
        }
    }
}

/// What `CowchatPillButtonStyle` draws for a kind of pill in a phase, given apart from the pointer so each phase can be
/// drawn on its own.
struct CowchatPillFace<Label: View>: View {
    let kind: CowchatPillButtonStyle.Kind
    var isEnabled = true
    var phase: CowchatPillButtonStyle.Phase = .rest
    @ViewBuilder let label: () -> Label

    var body: some View {
        let colors = CowchatPillButtonStyle.colors(kind, phase)
        label()
            .gallopText(.bodySStrong, color: colors.label)
            .padding(.horizontal, 18)
            .frame(height: CowchatPillButtonStyle.height)
            .background(colors.fill, in: Capsule())
            .overlay(Capsule().strokeBorder(SemanticColor.borderDefault, lineWidth: kind == .secondary ? 0.5 : 0))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Capsule())
    }
}

/// The picture at the top of the Slack sheet: Slack and Cowchat with an arrow both ways.
struct SlackBridgeIllustration: View {
    var body: some View {
        HStack(spacing: 18) {
            endpoint(title: "Slack", detail: "Your channel") {
                GallopIconView(icon: .slack, fallbackSystemName: "number", size: 24)
            }
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(SemanticColor.iconTertiary)
            endpoint(title: "Cowchat", detail: "Your global room") {
                // Gallop has no speech bubble; its `message` glyph is an envelope.
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 23, weight: .medium))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(SemanticColor.surface400, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Messages flow both ways between your Slack channel and global Cowchat room")
    }

    private func endpoint(title: String, detail: String, @ViewBuilder mark: () -> some View) -> some View {
        VStack(spacing: 7) {
            mark()
                .foregroundStyle(SemanticColor.textPrimary)
                .frame(width: 48, height: 48)
                .background(SemanticColor.surface700, in: RoundedRectangle(cornerRadius: 13))
            Text(title).gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
            Text(detail).gallopText(.caption, color: SemanticColor.textTertiary)
        }
        .frame(width: 160)
    }
}
