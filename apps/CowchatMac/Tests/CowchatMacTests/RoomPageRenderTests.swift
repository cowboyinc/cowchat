import AppKit
import SwiftUI
import XCTest
@testable import CowchatMac
@testable import CowchatKit

/// Renders of the screens the room page and sidebar round changed (Patrick's notes of 8 Dec), in light and dark, saved
/// only when `COWCHAT_SHEET_SNAPSHOTS` names a folder (`SheetHost.snapshot`). Without it, each test only lays its
/// screen out.
@MainActor
final class RoomPageRenderTests: XCTestCase {
    func testHarnessMarksAtThePlaceSlotsSizesAndAt24() throws {
        let marks = HStack(spacing: 24) {
            ForEach([16, 18, 24] as [CGFloat], id: \.self) { size in
                VStack(spacing: 12) {
                    HarnessMark(harness: .claudeCode, size: size)
                    HarnessMark(harness: .codex, size: size)
                }
            }
        }
        .padding(20)
        .frame(width: 200, height: 120)
        .background(SemanticColor.surface400)
        try SheetHost(marks, size: CGSize(width: 200, height: 120)).snapshot("harness-marks")
    }

    /// The sidebar's cells for each kind of room, as the list draws them on the sidebar's Surface/400: live sessions'
    /// rooms with their harness's mark, working, waiting, idle and selected; rooms people share, unread and read; an
    /// API-key room while its connection is down and once it has failed; and rooms on this Mac, up and failed.
    func testTheSidebarsCellsForEachKindOfRoom() throws {
        func cell(_ name: String, _ icon: SidebarPlaceIcon, connection: SidebarConnection = .up, mark: SidebarMark? = nil,
                  time: String = "14m", unread: Bool = false, selected: Bool = false) -> some View {
            SidebarCell(name: name, placeIcon: icon, connection: connection, mark: mark, time: time, isUnread: unread,
                        isSelected: selected, open: {}, menu: { EmptyView() })
        }
        let list = VStack(alignment: .leading, spacing: 2) {
            cell("inbox-badges", .session(.claudeCode), mark: .working)
            cell("parity-sign-in", .session(.codex), mark: .waiting("Codex"))
            cell("fix-reconnect", .session(.claudeCode), selected: true)
            cell("sidebar-search", .session(.codex), time: "1h")
            cell("mac-launch", .people, unread: true)
            cell("Cowboy", .people, time: "3h")
            cell("junction", .onlineDown, connection: .offline, time: "2h")
            cell("district", .onlineFailed, connection: .failed, time: "5h")
            cell("scratch", .thisMac, time: "1d")
            cell("lobby", .thisMacFailed, connection: .failed, time: "")
        }
        .padding(8)
        .frame(width: 280, height: 400, alignment: .top)
        .background(SemanticColor.surface400)
        try SheetHost(list, size: CGSize(width: 280, height: 400)).snapshot("sidebar-cells")
    }

}
