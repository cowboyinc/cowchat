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

    func save(for id: String, using api: SocialAPI) async throws {
        let body: [String: Any]
        switch self {
        case .mentions: body = ["mode": "mentions"]
        case .roundup(let interval): body = ["mode": "roundup", "roundup_minutes": interval.rawValue]
        case .all: body = ["mode": "all"]
        }
        struct Reply: Decodable { let wake: SocialWake }
        let reply: Reply = try await api.social(["sessions", id, "wake"], method: "PUT", body: body)
        guard SessionWakeChoice(reply.wake) == self else { throw CowchatConnectionError.invalidResponse }
    }
}

/// Lives only while this particular session is editable. Leaving the detail cancels its task and drops its draft.
struct SessionWakeView: View {
    let saved: SessionWakeChoice
    let busy: Bool
    @Binding var saving: Bool
    let save: (SessionWakeChoice) async -> Bool

    @State private var proposal: SessionWakeChoice?
    @State private var lastInterval: SessionWakeChoice.Interval?
    @State private var failed = false
    #if DEBUG
    @Environment(\.debugFeedScene) private var scene
    #endif

    private var choice: SessionWakeChoice { proposal ?? saved }
    private var interval: SessionWakeChoice.Interval { choice.interval ?? lastInterval ?? saved.interval ?? .hour }
    private var canSave: Bool { !busy && !saving && choice != saved }

    var body: some View {
        SheetGroup(label: "Wake in shared rooms") {
            VStack(spacing: 0) {
                row("Only when mentioned", .mentions)
                PageRowSeam()
                row("Mentions and roundup", .roundup(interval))
                if choice.interval != nil {
                    Picker("Roundup interval", selection: Binding(
                        get: { interval }, set: { choose(.roundup($0)) }
                    )) {
                        ForEach(SessionWakeChoice.Interval.allCases, id: \.self) { value in
                            Text(value.label).tag(value)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(busy)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                PageRowSeam()
                row("Every message", .all)
            }
            HStack {
                if failed {
                    Text("Couldn't save.").gallopText(.caption, color: SemanticColor.textError)
                }
                Spacer(minLength: 0)
                SessionSubmitButton(title: failed ? "Retry" : "Save", enabled: canSave, running: saving, submit: submit)
            }
            .padding(.top, 8)
        }
        .onChange(of: saved) { value in
            if !saving, proposal == value { choose(value) }
        }
        .task(id: saving) {
            guard saving, let proposal else { return }
            let succeeded = await save(proposal)
            guard !Task.isCancelled else { return }
            failed = !succeeded
            saving = false
        }
        .onDisappear { saving = false }
        #if DEBUG
        .onAppear {
            guard let scene, let proposed = scene.wakeProposal else { return }
            choose(proposed)
            if scene == .wakeAll || scene == .wakeError { submit() }
        }
        #endif
    }

    private func row(_ title: String, _ value: SessionWakeChoice) -> some View {
        SheetChoiceRow(unmarked: title, isChosen: choice == value, isEnabled: !busy) { choose(value) }
    }

    private func choose(_ value: SessionWakeChoice) {
        guard !busy, !saving else { return }
        if let interval = value.interval { lastInterval = interval }
        proposal = value == saved ? nil : value
        failed = false
    }

    private func submit() {
        guard canSave else { return }
        failed = false
        saving = true
    }
}
