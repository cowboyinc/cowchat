import SwiftUI
import CowchatKit

/// The choices this version can both display and send. Attribution belongs to the server.
enum SessionWakeChoice: Equatable {
    enum Interval: Int, CaseIterable {
        case fifteen = 15, thirty = 30, hour = 60

        var label: String { self == .hour ? "1 hour" : "\(rawValue) min" }
    }

    case mentions, roundup(Interval), all

    init?(_ wake: SocialWake) {
        switch (wake.mode, wake.roundupMinutes) {
        case ("mentions", nil): self = .mentions
        case ("all", nil): self = .all
        case ("roundup", let minutes?):
            guard let interval = Interval(rawValue: minutes) else { return nil }
            self = .roundup(interval)
        default: return nil
        }
    }

    var interval: Interval? {
        if case .roundup(let interval) = self { return interval }
        return nil
    }

    var summary: String {
        switch self {
        case .mentions: return "Mentions"
        case .roundup(.hour): return "Mentions + 1h"
        case .roundup(let interval): return "Mentions + \(interval.rawValue)m"
        case .all: return "Every message"
        }
    }

    struct Reply: Decodable {
        let wake: SocialWake
        let supported: Bool
    }

    func save(for id: String, using api: SocialAPI) async throws -> Reply {
        let body: [String: Any]
        switch self {
        case .mentions: body = ["mode": "mentions"]
        case .roundup(let interval): body = ["mode": "roundup", "roundup_minutes": interval.rawValue]
        case .all: body = ["mode": "all"]
        }
        let reply: Reply = try await api.social(["sessions", id, "wake"], method: "PUT", body: body)
        guard SessionWakeChoice(reply.wake) == self else { throw CowchatConnectionError.invalidResponse }
        return reply
    }
}

/// The detail page keeps the draft even when a failed poll temporarily hides the controls.
struct SessionWakeDraft {
    var proposal: SessionWakeChoice?
    var lastInterval: SessionWakeChoice.Interval?
    var failed = false
    var saving = false
}

struct SessionWakeView: View {
    let saved: SessionWakeChoice
    let busy: Bool
    @Binding var draft: SessionWakeDraft
    #if DEBUG
    @Environment(\.debugFeedScene) private var scene
    #endif

    private var choice: SessionWakeChoice { draft.proposal ?? saved }
    private var interval: SessionWakeChoice.Interval { choice.interval ?? draft.lastInterval ?? saved.interval ?? .hour }
    private var canSave: Bool { !busy && !draft.saving && choice != saved }

    var body: some View {
        SheetGroup(label: "Wake in shared rooms") {
            VStack(spacing: 0) {
                row("Only when mentioned", .mentions)
                PageRowSeam()
                row("Mentions and roundup", .roundup(interval))
                if choice.interval != nil {
                    HStack(spacing: 4) {
                        ForEach(SessionWakeChoice.Interval.allCases, id: \.self) { value in
                            intervalButton(value)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                PageRowSeam()
                row("Every message", .all)
            }
            HStack {
                if draft.failed {
                    Text("Couldn't save.").gallopText(.caption, color: SemanticColor.textError)
                }
                Spacer(minLength: 0)
                SessionSubmitButton(title: draft.failed ? "Retry" : "Save", enabled: canSave,
                                    running: draft.saving, submit: submit)
            }
            .padding(.top, 8)
        }
        #if DEBUG
        .onAppear {
            guard draft.proposal == nil, let scene, let proposed = scene.wakeProposal else { return }
            choose(proposed)
            if scene == .wakeAll || scene == .wakeError { submit() }
        }
        #endif
    }

    private func intervalButton(_ value: SessionWakeChoice.Interval) -> some View {
        let selected = interval == value
        return Button { choose(.roundup(value)) } label: {
            Text(value.label)
                .gallopText(.bodyS, color: selected ? SemanticColor.textPrimary : SemanticColor.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(selected ? SemanticColor.buttonSecondaryDefault : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(busy)
        .macAccessibleAction(label: value.label, value: selected ? "Selected" : "Not selected",
                             takesSpace: true, isEnabled: !busy) { choose(.roundup(value)) }
    }

    private func row(_ title: String, _ value: SessionWakeChoice) -> some View {
        SheetChoiceRow(unmarked: title, isChosen: choice == value, isEnabled: !busy) { choose(value) }
    }

    private func choose(_ value: SessionWakeChoice) {
        guard !busy, !draft.saving else { return }
        if let interval = value.interval { draft.lastInterval = interval }
        draft.proposal = value == saved ? nil : value
        draft.failed = false
    }

    private func submit() {
        guard canSave else { return }
        draft.failed = false
        draft.saving = true
    }
}
