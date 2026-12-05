import AppKit
import Foundation
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// A room selected where no one sees it, attachments' HTTP session, and Copy connect prompt for owners only
/// (plan task 3, "Verify, then fix" and "Owner-only buttons").
@MainActor
final class RoomOnScreenTests: XCTestCase {
    private let me = SocialAccount(id: "me", handle: "chad", displayName: "Chad DePue")
    private var server: AccountServer!

    override func setUp() async throws { server = AccountServer() }
    override func tearDown() async throws { server.close() }

    private func room(_ id: String, activity: String) -> Room {
        Room(roomID: id, name: id, description: nil, parentID: nil, createdAt: "2026-12-05T08:00:00Z", createdBy: nil,
             visibility: "private", lastActivity: activity, memberCount: nil, encrypted: false)
    }

    private func message(in roomID: String, at timestamp: String, seq: Int) -> [String: Any] {
        ["message_id": "m\(seq)", "room_id": roomID, "agent_id": "s-live", "agent_name": "fix", "content": "Done.",
         "timestamp": timestamp, "seq": seq]
    }

    private func started(_ connection: QuietConnection, profile: ConnectionProfile = .local) async throws -> ChatStore {
        let suite = "RoomOnScreenTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = ChatStore(connection: connection, defaults: defaults, connectionProfile: profile)
        store.start()
        for _ in 0..<200 where store.selectedRoomID == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertNotNil(store.selectedRoomID)
        return store
    }

    func testARoomSelectedOutOfSightStaysUnreadUntilItShows() async throws {
        let connection = QuietConnection()
        connection.rooms = [room("fix", activity: "2026-12-05T09:00:00Z")]
        let store = try await started(connection)
        store.isOnScreen = false
        connection.onEvent?("message_received", message(in: "fix", at: "2026-12-05T10:00:00Z", seq: 2))
        let fix = try XCTUnwrap(store.rooms.first)
        XCTAssertTrue(store.isUnread(fix), "Selected under the Inbox, the room isn't read")
        store.isOnScreen = true
        XCTAssertFalse(store.isUnread(try XCTUnwrap(store.rooms.first)), "Shown, it is")
    }

    func testOnlyTheActiveServersRoomIsOnScreenAndNotUnderAPage() async throws {
        let workspace = try AccountWorkspace.make(server: server, credentials: .signedIn(me, endpoint: server.endpoint),
                                                  test: self)
        workspace.useSocialSession(workspace.social.savedSession)
        let account = try XCTUnwrap(workspace.accountGlobal)
        XCTAssertEqual(workspace.page, .inbox, "Signed in, the app opens on the Inbox")
        XCTAssertFalse(account.isOnScreen)
        XCTAssertFalse(workspace.local.isOnScreen)
        await workspace.select(room: room("fix", activity: "2026-12-05T09:00:00Z"), on: .accountGlobal)
        XCTAssertTrue(account.isOnScreen)
        XCTAssertFalse(workspace.local.isOnScreen)
        workspace.show(.team)
        XCTAssertFalse(account.isOnScreen)
    }

    // MARK: Attachments

    func testAttachmentsLoadOverTheSessionThatRefusesRedirects() async throws {
        XCTAssertTrue(ChatStore.attachmentSession === SocialAPI.secureSession,
                      "URLSession.shared follows a redirect with the key and caches private blobs on disk")
        XCTAssertTrue(ChatStore.thumbnailSession === ChatStore.attachmentSession)
        let saved = ChatStore.attachmentSession
        ChatStore.attachmentSession = server.session
        defer { ChatStore.attachmentSession = saved }
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        let png = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?
            .representation(using: .png, properties: [:]))
        server.files["/api/blobs/b-shot"] = png
        let profile = try ConnectionProfile.cowchatCloud(urlString: server.endpoint.absoluteString, apiKey: "cagt_key")
        let store = ChatStore(connection: QuietConnection(), defaults: try XCTUnwrap(UserDefaults(suiteName: "RoomOnScreenTests.\(UUID().uuidString)")),
                              connectionProfile: profile)
        let thumbnail = await store.thumbnailImage(FileAttachment(blobID: "b-shot", name: "shot.png", size: nil))
        XCTAssertNotNil(thumbnail)
        do {
            _ = try await store.downloadAttachment(FileAttachment(blobID: "b-missing", name: "notes.txt", size: nil))
            XCTFail("A missing blob is an error")
        } catch ChatStore.AttachmentError.httpStatus(let status) {
            XCTAssertEqual(status, 404)
        }
        XCTAssertEqual(server.calls.map(\.path), ["/api/blobs/b-shot", "/api/blobs/b-missing"])
        XCTAssertEqual(server.calls.map(\.key), ["cagt_key", "cagt_key"])
    }

    // MARK: Copy connect prompt

    func testOnlyTheOwnerOfAnAccountRoomIsOfferedTheConnectPrompt() async throws {
        server.routes["GET /social/v1/capabilities"] = { _ in (200, #"{"providers":["google"]}"#) }
        server.routes["GET /social/v1/me"] = { _ in
            (200, #"{"account":{"id":"me","handle":"chad","display_name":"Chad DePue"},"identities":[]}"#)
        }
        for list in ["friends": "friends", "friend-requests": "requests", "agents": "agents",
                     "room-invitations": "invitations"] {
            server.routes["GET /social/v1/\(list.key)"] = { _ in (200, #"{"\#(list.value)":[]}"#) }
        }
        server.routes["GET /social/v1/rooms"] = { _ in
            (200, #"{"rooms":[{"room_id":"mine","name":"mine","owner_id":"me","kind":"chat","session":null},{"room_id":"theirs","name":"theirs","owner_id":"renzo","kind":"chat","session":null}]}"#)
        }
        let workspace = try AccountWorkspace.make(server: server, credentials: .signedIn(me, endpoint: server.endpoint),
                                                  test: self)
        await workspace.social.refresh()
        XCTAssertTrue(workspace.offersConnectPrompt(roomID: "mine", on: .accountGlobal))
        XCTAssertFalse(workspace.offersConnectPrompt(roomID: "theirs", on: .accountGlobal),
                       "Only the owner can mint the guest invite")
        XCTAssertTrue(workspace.offersConnectPrompt(roomID: "lobby", on: .global))
        XCTAssertTrue(workspace.offersConnectPrompt(roomID: "lobby", on: .local))
    }
}
