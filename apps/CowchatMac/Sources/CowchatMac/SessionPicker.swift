import SwiftUI
import CowchatKit

/// The pick belongs to one invitation or one room. Only the rows change when the search changes.
struct SessionSelection {
    static let limit = 100
    var query = ""
    private(set) var ids: Set<String> = []
    private(set) var ended = 0

    var endedMessage: String? {
        guard ended > 0 else { return nil }
        return ended == 1 ? "1 session ended." : "\(ended) sessions ended."
    }

    /// An empty Join is intentional only before picking, or after explicitly clearing the picks.
    func canSubmit(joining: Bool, busy: Bool) -> Bool {
        !busy && (!ids.isEmpty || (joining && ended == 0))
    }

    func canToggle(_ id: String) -> Bool { ids.contains(id) || ids.count < Self.limit }

    mutating func toggle(_ id: String) {
        guard canToggle(id) else { return }
        ended = 0
        if !ids.insert(id).inserted { ids.remove(id) }
    }

    mutating func selectAll(_ rows: [Row]) {
        ended = 0
        for row in rows where ids.count < Self.limit { ids.insert(row.id) }
    }

    mutating func clear() {
        ids.removeAll()
        ended = 0
    }

    mutating func beginRequest() { ended = 0 }

    /// A failed POST says only "not found". Compare the original picks to the refreshed live list, even if a
    /// session_state arrived while the request was in flight. A newly admitted session hasn't ended.
    mutating func reconcile(live: Set<String>, admitted: Set<String> = []) {
        ids.subtract(admitted)
        let lost = ids.subtracting(live)
        guard !lost.isEmpty else { return }
        ended += lost.count
        ids.subtract(lost)
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let harness: LiveSession.Harness
        let detail: String?
    }

    /// LiveSessions already puts the newest first. Keep that order even when Select all reaches 100.
    func rows(_ sessions: [LiveSession], names: [String: String]) -> [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let byName = Dictionary(grouping: sessions) { (names[$0.id] ?? $0.baseName).lowercased() }
        var seen: Set<String> = []
        return sessions.compactMap { session in
            guard seen.insert(session.id).inserted else { return nil }
            let name = names[session.id] ?? session.baseName
            let matchesName = term.isEmpty || name.localizedCaseInsensitiveContains(term)
            let place = [session.folder, session.branch].filter { !$0.isEmpty && $0 != name }
            guard matchesName || place.contains(where: { $0.localizedCaseInsensitiveContains(term) }) else { return nil }
            var detail: String?
            if let same = byName[name.lowercased()], same.count > 1 {
                let identical = same.filter { $0.folder == session.folder && $0.branch == session.branch }
                detail = (place + (identical.count > 1 ? [session.id] : [])).joined(separator: " · ")
            } else if !matchesName {
                detail = place.joined(separator: " · ")
            }
            return Row(id: session.id, name: name, harness: session.harness, detail: detail)
        }
    }
}

/// Shared by the invitation pane and the in-place Add screen. Only the rows scroll.
struct SessionPicker: View {
    let sessions: [LiveSession]
    let names: [String: String]
    @Binding var selection: SessionSelection
    let busy: Bool
    @FocusState private var searching: Bool

    var body: some View {
        let rows = selection.rows(sessions, names: names)
        VStack(alignment: .leading, spacing: 8) {
            SearchCapsule(placeholder: "Search sessions", text: $selection.query, isFocused: $searching,
                          clearLabel: "Clear search")
                .disabled(busy)
            tools(rows)
            if rows.isEmpty {
                SheetEmptyRow(text: "No matches")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            if row.id != rows.first?.id { PageRowSeam() }
                            SheetChoiceRow(name: row.name, detail: row.detail,
                                           isChosen: selection.ids.contains(row.id),
                                           isEnabled: !busy && selection.canToggle(row.id)) {
                                selection.toggle(row.id)
                            } mark: {
                                HarnessMark(harness: row.harness, size: 24)
                            }
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .frame(maxHeight: CGFloat(rows.count * (44 + 8) - 8))
            }
        }
    }

    private func tools(_ rows: [SessionSelection.Row]) -> some View {
        let count = selection.ids.count
        let canSelect = !busy && count < SessionSelection.limit && rows.contains { !selection.ids.contains($0.id) }
        let canClear = !busy && (count > 0 || selection.ended > 0)
        return HStack(spacing: 6) {
            Text("\(count) selected")
                .gallopText(.bodyS, color: SemanticColor.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button("Select all") { selection.selectAll(rows) }
                .disabled(!canSelect)
                .macAccessibleAction(label: "Select all", isEnabled: canSelect) { selection.selectAll(rows) }
            Button("Clear") { selection.clear() }
                .disabled(!canClear)
                .macAccessibleAction(label: "Clear", isEnabled: canClear) { selection.clear() }
        }
        .buttonStyle(CowchatPillButtonStyle())
    }
}

struct SessionSubmitButton: View {
    let title: String
    let enabled: Bool
    let running: Bool
    let submit: () -> Void

    var body: some View {
        Button(action: submit) {
            HStack(spacing: 6) {
                if running {
                    GallopSpinner(color: SemanticColor.buttonPrimaryIconDefault).frame(width: 16, height: 16)
                }
                Text(title)
            }
        }
        .buttonStyle(CowchatPillButtonStyle(prominent: true, busy: running))
        .disabled(!enabled)
        .macAccessibleAction(label: title, isEnabled: enabled, action: submit)
    }
}
