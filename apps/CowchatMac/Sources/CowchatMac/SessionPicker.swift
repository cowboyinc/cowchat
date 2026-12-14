import SwiftUI
import CowchatKit

/// The pick belongs to one invitation or one room. Only the rows change when the search changes.
struct SessionSelection {
    static let limit = 100
    var query = ""
    // LiveSessions drops both the row and its room name when the session ends.
    private var selected: [String: String] = [:]
    private var endedNames: [String] = []
    var ids: Set<String> { Set(selected.keys) }

    var endedMessage: String? {
        guard let first = endedNames.first else { return nil }
        return endedNames.count == 1 ? "\(first) ended." : "\(endedNames.count) sessions ended."
    }

    var countLabel: String { "\(selected.count) selected" }

    func hiddenLabel(in rows: [Row]) -> String? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let hidden = ids.subtracting(rows.map(\.id)).count
        return hidden == 0 ? nil : "\(hidden) not shown"
    }

    /// An empty Join is intentional only before picking, or after explicitly clearing the picks.
    func canSubmit(joining: Bool, busy: Bool) -> Bool {
        !busy && (!selected.isEmpty || (joining && endedNames.isEmpty))
    }

    func canToggle(_ id: String) -> Bool { selected[id] != nil || selected.count < Self.limit }

    mutating func toggle(_ id: String, name: String) {
        guard canToggle(id) else { return }
        endedNames.removeAll()
        selected[id] = selected[id] == nil ? name : nil
    }

    mutating func selectAll(_ rows: [Row]) {
        endedNames.removeAll()
        for row in rows where selected.count < Self.limit { selected[row.id] = row.name }
    }

    mutating func clear() {
        selected.removeAll()
        endedNames.removeAll()
    }

    mutating func beginRequest() { endedNames.removeAll() }

    /// A failed POST says only "not found". Compare the original picks to the refreshed live list, even if a
    /// session_state arrived while the request was in flight. A newly admitted session hasn't ended.
    mutating func reconcile(live: Set<String>, admitted: Set<String> = []) {
        for (id, name) in selected {
            if admitted.contains(id) {
                selected[id] = nil
            } else if !live.contains(id) {
                endedNames.append(name)
                selected[id] = nil
            }
        }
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
            let matches = place.filter { !term.isEmpty && $0.localizedCaseInsensitiveContains(term) }
            guard matchesName || !matches.isEmpty else { return nil }
            var detail = matchesName ? nil : matches.first
            if let same = byName[name.lowercased()], same.count > 1 {
                let others = same.filter { $0.id != session.id }
                let candidates = matches.isEmpty ? place : matches
                detail = candidates.first { value in
                    !others.contains { $0.folder == value || $0.branch == value }
                } ?? matches.first ?? session.id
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
        let ids = selection.ids
        VStack(alignment: .leading, spacing: 8) {
            SearchCapsule(placeholder: "Search sessions", text: $selection.query, isFocused: $searching,
                          clearLabel: "Clear search", promptColor: SemanticColor.textTertiary)
                .disabled(busy)
            tools(rows, ids: ids)
            if rows.isEmpty {
                SheetEmptyRow(text: "No matches")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            if row.id != rows.first?.id { PageRowSeam() }
                            SheetChoiceRow(name: row.name, detail: row.detail,
                                           isChosen: ids.contains(row.id), isEnabled: !busy && selection.canToggle(row.id),
                                           showsEmptyRing: true) {
                                selection.toggle(row.id, name: row.name)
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

    private func tools(_ rows: [SessionSelection.Row], ids: Set<String>) -> some View {
        let canSelect = !busy && ids.count < SessionSelection.limit && rows.contains { !ids.contains($0.id) }
        let canClear = !busy && (!ids.isEmpty || selection.endedMessage != nil)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text(selection.countLabel)
                    .gallopText(.bodyS, color: SemanticColor.textSecondary)
                if let hidden = selection.hiddenLabel(in: rows) {
                    Text(hidden)
                        .gallopText(.caption, color: SemanticColor.textTertiary)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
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
