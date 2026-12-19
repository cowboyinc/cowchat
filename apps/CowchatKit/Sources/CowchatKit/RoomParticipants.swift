import Foundation

/// The participants of account rooms, from `GET /social/v1/rooms/:room/participants`, kept while the app runs so the
/// composer can resolve mentions. Each app loads the open room's list, and loads it again when someone joins or
/// leaves or a session starts or ends.
@MainActor
public final class RoomParticipants: ObservableObject {
    @Published public private(set) var byRoom: [String: SocialParticipants] = [:]
    private let fetch: (String) async throws -> SocialParticipants
    private var running: [String: Task<SocialParticipants?, Never>] = [:]
    private var issued: [String: Int] = [:]
    private var applied: [String: (number: Int, fresh: Bool)] = [:]
    private var generation = 0

    public init(initial: SocialParticipants? = nil, fetch: @escaping (String) async throws -> SocialParticipants) {
        self.fetch = fetch
        if let initial { byRoom[initial.roomId] = initial }
    }

    public subscript(roomID: String) -> SocialParticipants? { byRoom[roomID] }

    /// The room's participants: the kept list, the load under way, or a new load. Nil when none has loaded.
    public func load(_ roomID: String) async -> SocialParticipants? {
        if let kept = byRoom[roomID] { return kept }
        if let task = running[roomID] { return await task.value ?? byRoom[roomID] }
        return await refresh(roomID)
    }

    /// Loads the room's participants again. A failed load keeps the list there was; of two loads, the later one asked
    /// for wins. A caller checking listener support needs to distinguish a fresh reply from the kept list.
    @discardableResult
    public func refresh(_ roomID: String, requireFresh: Bool = false) async -> SocialParticipants? {
        let ticket = generation
        let number = (issued[roomID] ?? 0) + 1
        issued[roomID] = number
        let fetch = self.fetch
        let task = Task { try? await fetch(roomID) }
        running[roomID] = task
        let result = await task.value
        guard ticket == generation else { return nil }
        if running[roomID] == task { running[roomID] = nil }
        // A failed check also supersedes earlier reads. An old poll must never turn the kept
        // list back into evidence of a recent heartbeat.
        if number > (applied[roomID]?.number ?? 0) {
            let fresh = result?.roomId == roomID
            applied[roomID] = (number, fresh)
            if fresh { byRoom[roomID] = result }
        }
        if requireFresh, applied[roomID]?.fresh != true { return nil }
        return byRoom[roomID]
    }

    /// Keep the server's confirmed choice while the next participants read checks listener support.
    public func recordWake(_ wake: SocialWake, supported: Bool, for id: String, in roomID: String) {
        guard let entry = byRoom[roomID]?.sessionWakes?[id] else { return }
        applied[roomID] = (issued[roomID] ?? 0, false)
        byRoom[roomID]?.sessionWakes?[id] = .init(harness: entry.harness, wake: wake, supported: supported)
    }

    /// Admission confirms the entire batch. A poll may already have listed some of it.
    public func recordAdmission(_ agents: [SocialAgent], in roomID: String) {
        guard let room = byRoom[roomID] else { return }
        applied[roomID] = (issued[roomID] ?? 0, false)
        var admitted = Set(room.agents.map(\.id))
        byRoom[roomID]?.agents.append(contentsOf: agents.filter { admitted.insert($0.id).inserted })
    }

    /// Forgets every list, as signing out or into another account does.
    public func clear() {
        generation += 1
        running.values.forEach { $0.cancel() }
        running = [:]
        issued = [:]
        applied = [:]
        byRoom = [:]
    }
}
