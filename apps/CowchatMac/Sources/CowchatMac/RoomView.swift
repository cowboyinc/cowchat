import AppKit
import SwiftUI
import CowchatKit

struct ChatRoomView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var workspace: WorkspaceStore
    @EnvironmentObject private var sessions: LiveSessions
    @Environment(\.roomOffersPeople) private var roomOffersPeople
    @Environment(\.roomSaysWhenItsMessageIsMissing) private var roomSaysWhenItsMessageIsMissing
    let room: Room
    @Binding var isSidebarVisible: Bool
    @State private var isRoomKeyPresented = false
    @State private var roomKeyDraft = ""
    @State private var roomKeyError: String?
    @State private var isDestroyConfirmationPresented = false
    @State private var isDestroyingRoom = false
    @State private var isInvitesPresented = false
    @State private var isSlackPresented = false
    @State private var isLeasesPresented = false
    @State private var isArtifactPresented = false
    @State private var isNotificationsPresented = false
    @State private var isMessageListNearBottom = true
    /// The feed's width when `isMessageListNearBottom` was last judged.
    @State private var feedWidth: CGFloat?
    @State private var newMessageCount = 0
    /// What the last copy of the connect prompt carried, which the line over the field names until the room changes,
    /// a message arrives or a minute passes (`copyConfirmationLifetime`).
    @State private var copiedAccess: ChatStore.CopiedAccess?
    /// How many copies this view has made, so each starts the line's minute again.
    @State private var copies = 0
    /// The list is revealed only after the initial bottom-anchor scroll, so a
    /// room switch never paints top-anchored content and animates it away.
    @State private var hasPositionedInitialScroll = false
    /// The newest message the feed has acted on, so an update that brings several messages is judged by all of them.
    @State private var actedOnArrival: MessageArrivalIdentity?
    /// The runs of hidden agent messages opened in place, by their first message.
    @State private var openRuns: Set<String> = []
    /// The focused message's row, in the feed's visible area, while it is laid out.
    @State private var focusFrame: FocusedRowFrame?
    /// The run of hidden messages opened for the focused message, which stays open when a trim renames it.
    @State private var focusRun: String?
    /// The focus whose message the feed last told the workspace was on screen, so it tells it once.
    @State private var shownFocusTicket: Int?
    /// The focused message while its row is tinted, for a moment after the feed scrolls to it.
    @State private var highlightedMessageID: String?

    /// The Destroy alert's line, naming what goes with the room: the server deletes its messages, files, tasks and
    /// votes with it (`delete_room_artifacts_in_transaction` in `crates/cowchat-server/src/store.rs`).
    // copy:
    static let destroyMessage = "Deletes this room for everyone, with its messages, files, tasks and votes. This can't "
        + "be undone."

    private var title: String { room.name }

    private var isAccountRoom: Bool { workspace.activeServer == .accountGlobal }

    private var offersRoomNotifications: Bool {
        workspace.activeServer == .global || store.isPosse(room)
    }

    private var watchedActorsMenuTitle: String {
        let actors = store.notificationPreference(for: room).watchedActors
        if actors.isEmpty { return "Watched actors…" }
        return "Watched actors (\(actors.map { "@\($0)" }.joined(separator: ", ")))…"
    }

    /// Whether the room offers its People panel, from the header's people button. Beside the Inbox's list it doesn't.
    private var offersPeople: Bool {
        roomOffersPeople
            && RoomPeople.isOffered(isLocal: store.isLocalConnection, apiKey: store.connectionProfile.apiKey)
    }

    /// Whether the People panel shows at the room's right: where the room offers it, while the person has it open.
    private var showsPeople: Bool { offersPeople && workspace.showsRoomPeople }

    /// The narrow panel shadow separates People from the conversation in a compact window.
    static let compactFeedWidth: CGFloat = 480

    /// Whether the viewer owns this account room, which is where a typed @name of one of their live sessions becomes a
    /// mention, since the app knows only the viewer's sessions.
    private var ownsRoom: Bool {
        let social = workspace.social
        let owner = social.rooms.first { $0.roomId == room.id }?.ownerId
        return isAccountRoom && owner != nil && owner == social.account?.id
    }

    /// Who sent each message and who is active, named for the viewer, in an account room. Other rooms have no accounts,
    /// so their senders keep the names they were sent with.
    private var senders: RoomSenders {
        guard isAccountRoom else { return RoomSenders() }
        return RoomSenders(viewerID: workspace.social.account?.id, participants: workspace.participants[room.id],
                           sessions: sessions.sessions, sessionNames: sessions.roomNames,
                           serverStamps: workspace.social.senderStampsSupported, messages: store.messages)
    }

    private var offersConnectPrompt: Bool { workspace.offersConnectPrompt(roomID: room.id, on: workspace.activeServer) }

    /// Whether this is a session's own room, which the server admits the session to as it makes the room, so its empty
    /// state has no copy button. Its ⋯ menu keeps one.
    private var isSessionRoom: Bool {
        isAccountRoom && workspace.social.rooms.first { $0.roomId == room.id }?.session != nil
    }

    /// Whether this is a teammate's conversation with one session (Google teams plan, T3), which offers both people
    /// Leave in People and none of a room's management.
    private var isConversation: Bool { workspace.isConversation(room.id, on: workspace.activeServer) }

    /// The line over the field while a conversation waits for its owner's approval, or once its session has ended,
    /// when Send is off and the draft stays.
    private var conversationLine: String? {
        isAccountRoom ? workspace.conversationLine(roomID: room.id) : nil
    }

    /// Whether the account's room list names this room, so the Mac knows whether it is a conversation. Until then Send
    /// is off. Other rooms are always known.
    private var isKnownRoom: Bool {
        !isAccountRoom || workspace.knowsAccountRoom(room.id)
    }

    /// The @names this room's messages and composer draw in the accent. In an account room they are its participants,
    /// the names a mention can resolve to, once they have loaded; before that, and in other rooms, the live sessions
    /// of the room's owner when that is the viewer, and the people the app knows.
    private var mentionMarks: MentionMarks {
        let social = workspace.social
        if isAccountRoom, let list = workspace.participants[room.id] {
            let names = list.agents.map(\.name) + (workspace.roomSession(of: room.id).map { [$0.name] } ?? [])
            return MentionMarks(sessionNames: names, people: list.members, viewer: social.account)
        }
        return MentionMarks(sessionNames: ownsRoom ? sessions.sessions.map(sessions.name(of:)) : [],
                            people: social.friends.map(\.account), viewer: social.account)
    }

    private var paneState: RoomPaneState {
        RoomPaneState.state(
            connectionStatus: store.connectionStatus,
            isLoadingMessages: store.isLoadingMessages,
            hasMessages: !store.messages.isEmpty
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            chatHeader

            // The feed and composer always end at the People panel, so messages wrap above Send.
            GeometryReader { area in
                let compact = area.size.width - RoomPeoplePanel.width < Self.compactFeedWidth
                ZStack(alignment: .trailing) {
                    VStack(spacing: 0) {
                        ZStack {
                            messageList
                                .environment(\.mentionMarks, mentionMarks)
                            if store.isLoadingMessages && !hasPositionedInitialScroll {
                                GallopSpinner()
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            switch paneState {
                            case .empty: emptyRoom
                            case .unreachable(let reason): unreachableRoom(reason)
                            case .loading, .chat: EmptyView()
                            }
                        }
                        .padding(.trailing, showsPeople ? RoomPeoplePanel.width : 0)
                        composer
                            .padding(.trailing, showsPeople ? RoomPeoplePanel.width : 0)
                    }
                    if showsPeople {
                        peoplePanel
                            .shadow(color: Palette.black.opacity(compact ? 0.08 : 0), radius: 12, x: -2)
                            .transition(.move(edge: .trailing))
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showsPeople)
        .background(SemanticColor.surface500)
        .onChange(of: room.id) { _ in copiedAccess = nil }
        .onChange(of: store.messages.last?.id) { _ in copiedAccess = nil }
        .task(id: copies) {
            guard copiedAccess != nil else { return }
            do { try await Task.sleep(for: Self.copyConfirmationLifetime) } catch { return }
            copiedAccess = nil
        }
        .task(id: room.id) {
            // The open account room's participants, for its mentions and their marks.
            if isAccountRoom {
                // A room the connection listed before the account's list did may be a conversation: Send waits for the
                // list to say.
                if !workspace.knowsAccountRoom(room.id) { await workspace.social.refreshRooms() }
                // A session's own room reads its wake choice, so the ⋯ menu ticks what is saved.
                if let session = sessions.session(inRoom: room.id) { workspace.refreshWake(of: session) }
                _ = await workspace.participants.load(room.id)
            }
        }
        .sheet(isPresented: $isRoomKeyPresented) {
            RoomKeySheet(roomName: room.name, isUnlocked: store.unlockedRoomIDs.contains(room.id),
                         draft: $roomKeyDraft, error: roomKeyError, save: saveRoomKey, forget: forgetRoomKey) {
                isRoomKeyPresented = false
            }
            .onDisappear { roomKeyDraft = ""; roomKeyError = nil }
        }
        .sheet(isPresented: $isLeasesPresented) {
            RoomLeasesView(room: room).environmentObject(store)
        }
        .sheet(isPresented: $isArtifactPresented) {
            RoomArtifactView(room: room).environmentObject(store)
        }
        .sheet(isPresented: $isSlackPresented) {
            SlackRoomView(room: room).environmentObject(store)
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .cowchatDebugOpen)) { note in
            if note.object as? String == "invites" { isInvitesPresented = true }
        }
        #endif
        .sheet(isPresented: $isInvitesPresented) {
            RoomInvitesView(room: room)
                .environmentObject(store)
        }
        .sheet(isPresented: $isNotificationsPresented) {
            RoomNotificationSettingsSheet(room: room, store: store)
        }
        .alert("Destroy \(room.name)?", isPresented: $isDestroyConfirmationPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Destroy", role: .destructive) {
                isDestroyingRoom = true
                Task {
                    _ = await store.destroy(room)
                    isDestroyingRoom = false
                }
            }
        } message: {
            Text(Self.destroyMessage)
        }
        .toolbar {
            // With the unified toolbar's title hidden there is no flexible
            // space in the strip, so primaryAction items pack against the
            // leading cluster; the Spacer pins the menu to the window's
            // trailing edge.
            ToolbarItemGroup(placement: .primaryAction) {
                Spacer()
                Menu {
                    // copy:
                    Toggle("Show all messages", isOn: Binding(
                        get: { store.showsAllMessages(in: room.id) },
                        set: { store.setShowsAllMessages($0, in: room.id) }
                    ))
                    // copy:
                    let tags = MessageFeed.tagLabels(store.messages)
                    if !tags.isEmpty || store.tagFilter(in: room.id) != nil {
                        Picker("Filter by tag", selection: Binding(
                            get: { store.tagFilter(in: room.id) },
                            set: { store.setTagFilter($0, in: room.id) }
                        )) {
                            Text("All messages").tag(String?.none)
                            ForEach(tags, id: \.self) { Text($0).tag(String?.some($0)) }
                        }
                        .pickerStyle(.menu)
                    }
                    if offersRoomNotifications {
                        Divider()
                        // copy:
                        Picker("Notifications", selection: Binding(
                            get: { store.notificationPreference(for: room).mode },
                            set: { store.setNotificationMode($0, for: room) }
                        )) {
                            ForEach(RoomNotificationMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        Button(watchedActorsMenuTitle) { isNotificationsPresented = true }
                    }
                    Divider()
                    Button("Leases…") { isLeasesPresented = true }
                    if offersConnectPrompt {
                        Button(store.copyPromptTitle) { copyConnectPrompt() }
                    }
                    if !store.isLocalConnection {
                        Button("Artifact…") { isArtifactPresented = true }
                        if !isAccountRoom || (ownsRoom && !isConversation) {
                            Button("Invites…") { isInvitesPresented = true }
                        }
                        if !store.connectionProfile.apiKey.hasPrefix("csoc_") {
                            Button("Slack…") { isSlackPresented = true }
                        }
                    }
                    Divider()
                    if isAccountRoom, let session = sessions.session(inRoom: room.id) {
                        // copy:
                        Button("Add person…") { workspace.presentAddPerson(to: session) }
                        if let menu = workspace.wakeMenu(for: [session.id]) {
                            SessionWakeMenuItems(menu: menu) {
                                workspace.chooseWake($0, for: [session.id], from: .room(session.id))
                            }
                        }
                    }
                    // Rename and destroy are creator-only, so for other
                    // agents' rooms they are hidden rather than left as
                    // permanently disabled clutter.
                    if store.canRename(room) && !isConversation {
                        Button("Rename room") { store.presentRename(room) }
                    }
                    Button("Archive room") { Task { await store.archive(room) } }
                    if !store.connectionStatus.isConnected {
                        Button("Reconnect") { store.start() }
                    }
                    if store.canDestroy(room) && !isConversation {
                        Divider()
                        Button("Destroy room…", role: .destructive) {
                            isDestroyConfirmationPresented = true
                        }
                        .disabled(isDestroyingRoom)
                    }
                } label: {
                    GallopIconView(icon: .ellipsis, fallbackSystemName: "ellipsis", size: 17)
                        .foregroundStyle(SemanticColor.iconSecondary)
                }
                .menuIndicator(.hidden)
                .accessibilityLabel("Room actions")
            }
        }
    }

    private func saveRoomKey() {
        do { try store.saveRoomSecret(roomKeyDraft, for: room); isRoomKeyPresented = false }
        catch { roomKeyError = "Could not save the key. Check that it matches this room and Keychain is available." }
    }

    private func forgetRoomKey() {
        do { try store.forgetRoomSecret(for: room); isRoomKeyPresented = false }
        catch { roomKeyError = error.localizedDescription }
    }

    private var chatHeader: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    if store.isPosse(room) {
                        GallopIconView(icon: .posse, fallbackSystemName: "person.2", size: 16)
                            .foregroundStyle(SemanticColor.iconSecondary)
                            .help("Posse")
                    }
                    Text(title)
                        .gallopText(.h4, color: SemanticColor.textPrimary)
                        .lineLimit(1)
                    if room.encrypted {
                        GallopIconView(icon: .lock, fallbackSystemName: "lock.fill", size: 12)
                            .foregroundStyle(SemanticColor.iconTertiary)
                    }
                }
                TimelineView(.periodic(from: .now, by: 10)) { timeline in
                    let presence = presenceSummary(at: timeline.date)
                    Text(presence.text)
                        .gallopText(.caption,
                                    color: presence.isActive ? SemanticColor.warning : SemanticColor.textTertiary)
                        .lineLimit(1)
                }
            }

            Spacer()
            headerControls
        }
        .padding(.top, 10)
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .frame(height: 58)
    }

    /// For the person's own live sessions, the wake pop-up and Open in Orca or the session's app come before People.
    /// Controls are 36 points tall with 12 points between them.
    private var headerControls: some View {
        HStack(spacing: 0) {
            if isAccountRoom, let session = sessions.session(inRoom: room.id) {
                SessionWakeHeaderControl(session: session, workspace: workspace)
            }
            SessionTerminalButton(session: isAccountRoom ? sessions.session(inRoom: room.id) : nil, leadingGap: 12)
            if offersPeople {
                // copy:
                RoomHeaderToggle(icon: .posse, fallbackSystemName: "person.2", isOn: showsPeople,
                                 help: showsPeople ? "Hide people" : "Show people", label: "People",
                                 toggle: togglePeople)
                    .padding(.leading, 12)
            }
        }
    }

    private func togglePeople() {
        workspace.showRoomPeople(!workspace.showsRoomPeople)
    }

    /// The session bound to this room already has its name in the header.
    private var peoplePanel: some View {
        let senders = senders
        return RoomPeoplePanel(social: workspace.social, roomID: room.id, participants: workspace.participants,
                               sessions: sessions.sessions, ownAgentNames: sessions.roomNames,
                               roomSessionID: workspace.roomSession(of: room.id)?.id,
                               harnesses: RoomPeopleList.harnesses(senders: senders, messages: store.messages),
                               wakes: workspace.sessionWakes, isConversation: isConversation)
    }

    /// Where the copy action puts its text: the system's pasteboard, or a test's own.
    static var pasteboard = NSPasteboard.general
    /// How long the line confirming a copy stays, unless the room changes or a message arrives first.
    static var copyConfirmationLifetime: Duration = .seconds(60)

    private func copyConnectPrompt() {
        Task {
            do {
                let copied = try await store.copyableConnectPrompt(for: room)
                let pasteboard = Self.pasteboard
                pasteboard.clearContents()
                pasteboard.setString(copied.text, forType: .string)
                copiedAccess = copied.access
                copies += 1
            } catch is CancellationError {
                return
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func openAttachment(_ attachment: FileAttachment) {
        Task {
            do {
                try await store.openAttachment(attachment)
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    /// Whether the feed draws the message as its own row, outside a closed fold.
    private func isOwnRow(_ message: ChatMessage) -> Bool {
        MessageFeed.items(store.messages, showsAll: store.showsAllMessages(in: room.id), openRuns: openRuns,
                          tag: tagFilter)
            .contains { if case .message(let shown, _) = $0 { return shown.id == message.id } else { return false } }
    }

    // MARK: The message an Inbox item opens at

    /// The store's focus when it is this room's (`ChatStore.MessageFocus`).
    private var focus: ChatStore.MessageFocus? {
        store.focus.flatMap { $0.roomID == room.id ? $0 : nil }
    }

    /// The room's tag filter, set aside while the focused message is one it would hide. A filter chosen while the room
    /// is focused ends a focus it hides (`ChatStore.setTagFilter`), so it applies.
    private var tagFilter: String? {
        guard let tag = store.tagFilter(in: room.id) else { return nil }
        guard let focus, let message = store.messages.first(where: { $0.id == focus.messageID }),
              !message.metadata.tags.contains(where: { $0.matches(tag) }) else { return tag }
        return nil
    }

    /// The line over the field when the focused message can't be shown, in a room that says so.
    private var focusProblem: (text: String, icon: GallopIcon, fallback: String)? {
        guard roomSaysWhenItsMessageIsMissing, let focus else { return nil }
        switch focus.state {
        // copy:
        case .missing: return ("Can't find this message in this room.", .search, "magnifyingglass")
        // copy:
        case .failed: return ("Can't load this message.", .warning, "exclamationmark.triangle")
        case .searching, .found: return nil
        }
    }

    private var feedItems: [MessageFeedItem] {
        MessageFeed.items(store.messages, showsAll: store.showsAllMessages(in: room.id), openRuns: openRuns,
                          tag: tagFilter)
    }

    /// Opens the run of hidden messages holding the focused message, so its row is drawn, and remembers it.
    private func openFocusedRun() {
        guard let focus, focus.state == .found else { return }
        focusRun = nil
        for case .run(let run) in feedItems where run.messages.contains(where: { $0.id == focus.messageID }) {
            openRuns.insert(run.id)
            focusRun = run.id
        }
    }

    /// A trim that takes the first messages of the run opened for the focused message names the run by the next one,
    /// which would close it again. It opens under its new name.
    private func keepFocusedRunOpen() {
        guard let opened = focusRun else { return }
        let stillNamed = feedItems.contains { if case .run(let run) = $0 { return run.id == opened } else { return false } }
        if !stillNamed { openFocusedRun() }
    }

    /// The feed's first place, while it is still hidden: at the focused message, at its end with no focus, one that
    /// wasn't found or one whose message a trim has taken since, or nowhere yet while earlier pages are read for the
    /// focus. Then the feed shows.
    private func positionFeed(_ proxy: ScrollViewProxy, viewportHeight: CGFloat) {
        if let focus, focus.state == .searching { return }
        if let focus, focus.state == .found, store.messages.contains(where: { $0.id == focus.messageID }) {
            openFocusedRun()
            DispatchQueue.main.async {
                proxy.scrollTo(focus.messageID, anchor: .center)
                hasPositionedInitialScroll = true
                highlight(focus.messageID)
                reportFocusShown(viewportHeight: viewportHeight)
            }
            return
        }
        proxy.scrollTo("message-list-bottom", anchor: .bottom)
        hasPositionedInitialScroll = true
    }

    /// A focus that changed under a feed already shown: the feed scrolls to its message, and whether it is on screen
    /// is checked then, since a feed already at the message doesn't move. One that can't be shown takes the feed to its
    /// end, where opening the room puts it, rather than where the pages read for it pushed it. One that arrives before
    /// the feed has a place gives it one.
    private func follow(_ focus: ChatStore.MessageFocus?, _ proxy: ScrollViewProxy, viewportHeight: CGFloat) {
        guard let focus, focus.state != .searching else { return }
        guard hasPositionedInitialScroll else {
            if !store.messages.isEmpty { positionFeed(proxy, viewportHeight: viewportHeight) }
            return
        }
        guard focus.state == .found else {
            DispatchQueue.main.async { proxy.scrollTo("message-list-bottom", anchor: .bottom) }
            return
        }
        openFocusedRun()
        DispatchQueue.main.async {
            proxy.scrollTo(focus.messageID, anchor: .center)
            highlight(focus.messageID)
            reportFocusShown(viewportHeight: viewportHeight)
        }
    }

    private func highlight(_ messageID: String) {
        highlightedMessageID = messageID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            guard highlightedMessageID == messageID else { return }
            withAnimation(.easeOut(duration: 0.4)) { highlightedMessageID = nil }
        }
    }

    /// Tells the workspace the focused message is on screen, once a shown feed has some of its row in view.
    private func reportFocusShown(viewportHeight: CGFloat) {
        guard let focus, focus.state == .found, hasPositionedInitialScroll, shownFocusTicket != focus.ticket,
              let row = focusFrame, row.messageID == focus.messageID, row.frame.maxY > 0,
              row.frame.minY < viewportHeight else { return }
        shownFocusTicket = focus.ticket
        workspace.focusedMessageShown(focus, in: store)
    }

    private func toggleRun(_ run: HiddenMessageRun) {
        // A run the person opens or closes is theirs from then on.
        if run.id == focusRun { focusRun = nil }
        withAnimation(.easeInOut(duration: 0.16)) { openRuns.formSymmetricDifference([run.id]) }
    }

    private func saveAttachment(_ attachment: FileAttachment) {
        Task {
            do {
                let saved = try await store.downloadAttachment(attachment)
                NSWorkspace.shared.activateFileViewerSelecting([saved])
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func presenceSummary(at now: Date) -> ChatPresenceSummary {
        ChatPresencePresentation.summary(
            members: store.roomMembers,
            currentAgentID: store.agentID,
            fallbackMemberCount: room.memberCount,
            fallbackMemberCountIncludesCurrentAgent:
                store.fallbackMemberCountIncludesCurrentAgent(in: room.id),
            recentActivityByAgent: store.recentAgentActivityAt[room.id],
            now: now,
            connectionStatus: store.connectionStatus,
            sessionState: isAccountRoom ? sessions.state(ofRoom: room.id) : nil,
            title: title,
            name: senders.name(of:)
        )
    }

    private var messageList: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            ScrollViewReader { proxy in
                GeometryReader { viewport in
                ZStack(alignment: .bottom) {
                    ScrollView {
                        // A plain VStack on purpose. LazyVStack's prefetch
                        // cache never converges when variable-height rows are
                        // appended while the view is scrolled up: each pass
                        // shifts the height estimates, signalPrefetch requests
                        // another update, and the main thread livelocks at
                        // 100% CPU re-laying-out the feed (ANRs of 2026-08-06
                        // and 2026-08-19, both sample-confirmed in
                        // LazyLayoutViewCache.signalPrefetch). History is
                        // bounded, so eager layout converges in one pass.
                        VStack(alignment: .leading, spacing: 22) {

                        let pulseAnchors = ThinkingPulsePresentation.anchors(
                            messages: store.messages,
                            pulses: store.thinkingPulses[room.id, default: [:]],
                            currentAgentID: store.agentID,
                            now: timeline.date
                        )

                        let senders = senders

                        let feed = MessageFeed.items(
                            store.messages,
                            showsAll: store.showsAllMessages(in: room.id),
                            openRuns: openRuns,
                            tag: tagFilter
                        )

                        ForEach(feed) { item in
                            switch item {
                            case .message(let message, let quiet):
                                VStack(alignment: .leading, spacing: 10) {
                                    MessageFeedRow(
                                        message: store.displayMessage(message),
                                        isMine: message.agentID == store.agentID,
                                        now: timeline.date,
                                        quiet: quiet,
                                        senderName: senders.name(of: message),
                                        harness: senders.harness(of: message),
                                        onSaveAttachment: room.encrypted ? nil : { saveAttachment($0) },
                                        onOpenAttachment: room.encrypted ? nil : { openAttachment($0) }
                                    )
                                    .equatable()
                                    ForEach(
                                        pulseAnchors.byMessageID[message.id] ?? [],
                                        id: \.agentID
                                    ) { pulse in
                                        ThinkingPulsePill(pulse: pulse)
                                    }
                                }
                                .background {
                                    if message.id == focus?.messageID {
                                        GeometryReader { row in
                                            Color.clear.preference(
                                                key: FocusedRowFrameKey.self,
                                                value: FocusedRowFrame(messageID: message.id,
                                                                       frame: row.frame(in: .named("cowchatFeed"))))
                                        }
                                    }
                                }
                                .background {
                                    if highlightedMessageID == message.id {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(SemanticColor.buttonGhostPressed)
                                            .padding(.horizontal, -10)
                                            .padding(.vertical, -6)
                                    }
                                }
                                .id(message.id)
                            case .run(let run):
                                // A closed run keeps the pulses of the agents inside it under its row.
                                VStack(alignment: .leading, spacing: 10) {
                                    HiddenRunRow(run: run) { toggleRun(run) }
                                    if !run.isOpen {
                                        ForEach(
                                            run.messages.flatMap { pulseAnchors.byMessageID[$0.id] ?? [] },
                                            id: \.agentID
                                        ) { pulse in
                                            ThinkingPulsePill(pulse: pulse)
                                        }
                                    }
                                }
                                .id(item.id)
                            }
                        }

                        // Pulsing agents who haven't spoken yet pill at the
                        // end of the feed rather than vanishing.
                        ForEach(pulseAnchors.unanchored, id: \.agentID) { pulse in
                            ThinkingPulsePill(pulse: pulse)
                        }

                            // Non-lazy containers fire onAppear on insertion,
                            // not on scroll — near-bottom detection reads the
                            // marker's position in the scroll viewport
                            // instead. The states it drives only affect the
                            // pill OVERLAY, never the feed's own layout, so
                            // the preference loop settles in one pass.
                            Color.clear
                                .frame(height: 1)
                                .id("message-list-bottom")
                                .background(
                                    GeometryReader { marker in
                                        Color.clear.preference(
                                            key: FeedBottomOffsetKey.self,
                                            value: FeedBottomMarker(minY: marker.frame(in: .named("cowchatFeed")).minY,
                                                                    width: marker.size.width)
                                        )
                                    }
                                )
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 18)
                        .padding(.bottom, 12)
                    }
                    .coordinateSpace(name: "cowchatFeed")
                    .onPreferenceChange(FocusedRowFrameKey.self) { frame in
                        focusFrame = frame
                        reportFocusShown(viewportHeight: viewport.size.height)
                    }
                    .onPreferenceChange(FeedBottomOffsetKey.self) { marker in
                        // A new width rewraps every row, which can push the end out of view before anything else
                        // runs. A feed that was at its end, as judged at the old width, goes back to it.
                        if marker.width != feedWidth {
                            let resized = feedWidth != nil
                            feedWidth = marker.width
                            if resized, isMessageListNearBottom, hasPositionedInitialScroll {
                                DispatchQueue.main.async { proxy.scrollTo("message-list-bottom", anchor: .bottom) }
                                return
                            }
                        }
                        let nearBottom = marker.minY <= viewport.size.height + 60
                        if nearBottom {
                            if !isMessageListNearBottom { isMessageListNearBottom = true }
                            if newMessageCount != 0 { newMessageCount = 0 }
                        } else if isMessageListNearBottom {
                            isMessageListNearBottom = false
                        }
                    }
                    .scrollIndicators(.hidden)
                    // The top 16 points fade, so a row scrolled under the header isn't cut off hard. A mask reads only
                    // the alpha of its colours.
                    .mask {
                        VStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                                .frame(height: 16)
                            Rectangle()
                        }
                    }
                    .opacity(hasPositionedInitialScroll ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: hasPositionedInitialScroll)

                    if newMessageCount > 0 {
                        NewMessagesPill(count: newMessageCount) { animated in
                            if animated {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo("message-list-bottom", anchor: .bottom)
                                }
                            } else {
                                proxy.scrollTo("message-list-bottom", anchor: .bottom)
                            }
                            newMessageCount = 0
                        }
                        .padding(.bottom, 12)
                    }
                }
                .onChange(of: MessageArrivalIdentity.latest(in: store.messages)) { newest in
                    guard let latest = store.messages.last else { return }
                    let arrived = FeedArrival.arrivals(in: store.messages, after: actedOnArrival)
                    actedOnArrival = newest
                    switch FeedArrival.action(hasPositioned: hasPositionedInitialScroll,
                                              isNearEnd: isMessageListNearBottom,
                                              isFromViewer: arrived.contains { $0.agentID == store.agentID },
                                              isOwnRow: { isOwnRow(latest) }) {
                    case .position:
                        // First population after a room switch: jump to the
                        // bottom, or to the focused message, unanimated while
                        // the list is still hidden, then fade it in already in
                        // place.
                        DispatchQueue.main.async { positionFeed(proxy, viewportHeight: viewport.size.height) }
                    case .follow:
                        newMessageCount = 0
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("message-list-bottom", anchor: .bottom)
                        }
                    case .count:
                        newMessageCount += 1
                    case .stay:
                        break
                    }
                }
                // The switch adds or takes away messages all through the feed, so a feed at its end stays there.
                .onChange(of: store.showsAllMessages(in: room.id)) { _ in
                    guard isMessageListNearBottom, hasPositionedInitialScroll else { return }
                    DispatchQueue.main.async {
                        proxy.scrollTo("message-list-bottom", anchor: .bottom)
                    }
                }
                .onChange(of: store.isLoadingMessages) { loading in
                    // A room with no history has nothing to position — reveal
                    // straight to the quiet-room state.
                    if !loading && store.messages.isEmpty {
                        hasPositionedInitialScroll = true
                    }
                }
                .onChange(of: focus) { follow($0, proxy, viewportHeight: viewport.size.height) }
                .onChange(of: store.messages.first?.id) { _ in keepFocusedRunOpen() }
                // Whether the focused message is on screen is judged only once the feed shows.
                .onChange(of: hasPositionedInitialScroll) { _ in
                    reportFocusShown(viewportHeight: viewport.size.height)
                }
                .onAppear {
                    actedOnArrival = MessageArrivalIdentity.latest(in: store.messages)
                    if !store.messages.isEmpty {
                        positionFeed(proxy, viewportHeight: viewport.size.height)
                    } else if !store.isLoadingMessages {
                        hasPositionedInitialScroll = true
                    }
                }
                }
            }
        }
    }

    /// A connected room with no messages: one quiet line, "No messages yet" in Body S and Text/Tertiary with no glyph
    /// (Patrick, 8 Dec), centred in the feed above the field, with the copy action below it as the secondary pill, so
    /// the button is no louder than the line. A session's own room has no pill.
    private var emptyRoom: some View {
        VStack(spacing: 0) {
            // copy:
            Text("No messages yet")
                .gallopText(.bodyS, color: SemanticColor.textTertiary)
            if offersConnectPrompt && !isSessionRoom {
                emptyRoomPromptButton
                    .padding(.top, 16)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyRoomPromptButton: some View {
        Button {
            copyConnectPrompt()
        } label: {
            // Reserve the wider label's width, so the pill does not resize when its label turns to Copied.
            ZStack {
                Text(store.copyPromptTitle).hidden()
                // copy:
                Text(copiedAccess != nil ? "Copied" : store.copyPromptTitle)
            }
        }
        .buttonStyle(CowchatPillButtonStyle())
        .macAccessibleAction(label: store.copyPromptTitle) {
            copyConnectPrompt()
        }
    }

    /// Offline or connecting with nothing loaded: the empty state's layout with the retry glyph, the connection's state
    /// as the title, and Reconnect while offline. `EmptyChatView`'s failed state without its caption or its
    /// troubleshooting text.
    private func unreachableRoom(_ reason: RoomPaneState.Unreachable) -> some View {
        VStack(spacing: 0) {
            GallopIconView(icon: .retry, fallbackSystemName: "arrow.clockwise", size: 24)
                .foregroundStyle(SemanticColor.iconTertiary)
            // copy:
            Text(reason == .connecting ? "Connecting…" : "Offline")
                .gallopText(.h5, color: SemanticColor.textPrimary)
                .padding(.top, 10)
            if reason == .offline {
                // copy:
                Button("Reconnect") { store.reconnect() }
                    .buttonStyle(CowchatPillButtonStyle(prominent: true))
                    .padding(.top, 16)
                    .macAccessibleAction(label: "Reconnect", action: store.reconnect)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The message field and Send, under the feed, with the line saying the Inbox's message can't be shown, the line
    /// confirming a copy of the connect prompt, and the room key's or the connection's line, above them when the room
    /// needs one.
    private var composer: some View {
        VStack(spacing: 0) {
            if let focusProblem {
                Label {
                    Text(focusProblem.text)
                } icon: {
                    GallopIconView(icon: focusProblem.icon, fallbackSystemName: focusProblem.fallback, size: 12)
                }
                .gallopText(.caption, color: SemanticColor.textTertiary)
                .padding(.bottom, 8)
            }
            if let copiedAccess {
                Label {
                    Text(copiedAccess.confirmation)
                } icon: {
                    GallopIconView(icon: .copy, fallbackSystemName: "doc.on.doc", size: 12)
                }
                .gallopText(.caption, color: SemanticColor.textTertiary)
                .padding(.bottom, 8)
            }
            if room.encrypted {
                Button {
                    roomKeyDraft = ""
                    roomKeyError = nil
                    isRoomKeyPresented = true
                } label: {
                    Label {
                        Text(store.unlockedRoomIDs.contains(room.id) ? "Room key saved" : "Add room key to read and send messages")
                    } icon: {
                        GallopIconView(icon: .lock, fallbackSystemName: "lock.fill", size: 12)
                    }
                    .gallopText(.caption, color: SemanticColor.textTertiary)
                }.buttonStyle(.plain).padding(.bottom, 8)
            } else if !store.connectionStatus.isConnected {
                Label {
                    Text("Offline. Reconnect to send.")
                } icon: {
                    GallopIconView(icon: .networkDown, fallbackSystemName: "wifi.slash", size: 12)
                }
                .gallopText(.caption, color: SemanticColor.textTertiary)
                .padding(.bottom, 8)
            } else if let conversationLine {
                let ended = workspace.conversation(inRoom: room.id)?.hasEnded == true
                Label {
                    Text(conversationLine)
                } icon: {
                    GallopIconView(icon: ended ? .circleX : .thinking,
                                   fallbackSystemName: ended ? "xmark.circle" : "clock", size: 12)
                }
                .gallopText(.caption, color: SemanticColor.textTertiary)
                .padding(.bottom, 8)
            }

            ComposerInputRow(
                composer: store.composer,
                placeholder: "Message \(title)",
                isEnabled: isRoomWritable,
                // A conversation's draft stays in the field until its owner approves, and once its session ends.
                isSendable: store.connectionStatus.isConnected && isRoomWritable && isKnownRoom
                    && conversationLine == nil,
                mentionMarks: mentionMarks,
                onSubmit: sendDraft
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(SemanticColor.surface500)
    }

    /// Sends the draft. In an account room, its @ words become mentions of the room's people, sessions and bots
    /// (`WorkspaceStore.sendAccountDraft`). A conversation's draft mentions its session, and stays until its owner
    /// approves (`WorkspaceStore.sendConversationDraft`). A room the account's list doesn't name yet waits for it.
    private func sendDraft() {
        guard isAccountRoom else {
            store.sendDraft()
            return
        }
        if isConversation {
            workspace.sendConversationDraft(in: store, roomID: room.id)
            return
        }
        guard !isKnownRoom || store.draft.contains("@") else {
            store.sendDraft()
            return
        }
        Task { await workspace.sendAccountDraft(in: store, roomID: room.id) }
    }

    private var isRoomWritable: Bool {
        !room.encrypted || store.unlockedRoomIDs.contains(room.id)
    }
}

/// The composer's field and send button. It alone observes the draft, so typing redraws this row and not the room
/// view, its message list or anything else that watches `ChatStore`.
private struct ComposerInputRow: View {
    @ObservedObject var composer: ComposerDraft
    let placeholder: String
    let isEnabled: Bool
    /// Whether the room can take a message now, before the draft's own text is considered.
    let isSendable: Bool
    let mentionMarks: MentionMarks
    let onSubmit: () -> Void
    @State private var isFieldHovering = false

    private var canSend: Bool {
        isSendable && !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        // A draft of several lines grows the field upward; Send stays level with its last line.
        HStack(alignment: .bottom, spacing: 8) {
            ComposerTextField(
                text: $composer.text,
                placeholder: placeholder,
                isEnabled: isEnabled,
                onSubmit: onSubmit,
                mentionMarks: mentionMarks
            )
            .padding(.horizontal, 16)
            .padding(.vertical, (44 - ComposerTextField.naturalHeight) / 2)
            .background(
                isFieldHovering ? SemanticColor.textfieldHover : SemanticColor.textfieldDefault,
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(isFieldHovering ? SemanticColor.borderHover : SemanticColor.borderDefault, lineWidth: 1)
            }
            .onHover { isFieldHovering = $0 }

            Button(action: onSubmit) {
                GallopIconView(icon: .send, fallbackSystemName: "paperplane.fill", size: 18)
                    .foregroundStyle(SemanticColor.buttonPrimaryIconDefault)
                    .frame(width: 36, height: 36)
                    .background(SemanticColor.buttonPrimaryDefault, in: Circle())
                    .overlay { Circle().stroke(Palette.nugget300, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .opacity(canSend ? 1 : 0.4)
            .padding(.bottom, 4)
            .macAccessibleAction(
                label: "Send message",
                isEnabled: canSend,
                action: onSubmit
            )
        }
    }
}

/// The feed's bottom marker: its distance from the top of the scroll viewport, which is smaller than the viewport's
/// height when the reader is at (or near) the bottom, and the feed's width, read in the same layout pass.
private struct FeedBottomMarker: Equatable {
    var minY: CGFloat = .infinity
    var width: CGFloat = 0
}

/// The focused message's row in the feed's visible area, while it is laid out, with the message it belongs to, so a
/// row laid out for an earlier focus never counts for the next.
private struct FocusedRowFrame: Equatable {
    let messageID: String
    let frame: CGRect
}

private struct FocusedRowFrameKey: PreferenceKey {
    static var defaultValue: FocusedRowFrame?
    static func reduce(value: inout FocusedRowFrame?, nextValue: () -> FocusedRowFrame?) {
        value = nextValue() ?? value
    }
}

private struct FeedBottomOffsetKey: PreferenceKey {
    static var defaultValue = FeedBottomMarker()
    static func reduce(value: inout FeedBottomMarker, nextValue: () -> FeedBottomMarker) {
        let next = nextValue()
        if next.minY < value.minY { value = next }
    }
}

/// What the room's feed does when a message arrives at its end.
enum FeedArrival: Equatable {
    /// The room's first messages: the feed jumps to its end unanimated while it is still hidden.
    case position
    /// The feed scrolls to the newest message.
    case follow
    /// The message counts in "N new messages" over a feed scrolled up.
    case count
    /// The feed stays where it is: a hidden message joined a fold, so there is nothing new to read.
    case stay

    /// A message the person sent always takes the feed to it, wherever the feed was (Patrick, 8 Dec). Another arrival
    /// is followed only by a feed at its end. `isFromViewer` says whether any message that arrived in the update is the
    /// person's, since a send can land with a newer message from someone else. `isOwnRow` says whether the feed draws
    /// the newest message as its own row, outside a closed fold, and is asked only for an arrival the feed doesn't
    /// follow.
    static func action(hasPositioned: Bool, isNearEnd: Bool, isFromViewer: Bool,
                       isOwnRow: () -> Bool) -> FeedArrival {
        guard hasPositioned else { return .position }
        if isFromViewer || isNearEnd { return .follow }
        return isOwnRow() ? .count : .stay
    }

    /// The messages that arrived since the feed last acted, which was on `acted`: those after it in the feed's order.
    /// With nothing acted on yet, every message. When `acted` is no longer in the feed, the newest message alone.
    static func arrivals(in messages: [ChatMessage], after acted: MessageArrivalIdentity?) -> ArraySlice<ChatMessage> {
        guard let acted else { return messages[...] }
        guard let index = messages.lastIndex(where: { $0.id == acted.messageID }) else { return messages.suffix(1) }
        return messages[(index + 1)...]
    }
}

/// How a room names who sent each message and who is active in its header line, by `SenderName`, and which harness a
/// session's message came from, for its avatar and its Open in chip. The harness is the one the server stamped on the
/// message, or the viewer's live session's, never one read from a name. In an account room the stamped harness counts
/// only when the account server stamps senders (`sender_stamps`).
struct RoomSenders {
    let names: SenderName
    /// The room's agents by agent ID, from its participants.
    let agents: [String: SocialAgent]
    /// The harness of each of the viewer's live sessions, by agent ID.
    let harnesses: [String: LiveSession.Harness]
    /// Whether a message's `sender_harness` counts.
    private let stampedHarness: Bool
    /// The newest loaded message with an account stamp from each agent ID, which says whose a connected member is.
    /// Empty unless the account server stamps senders.
    private let stamped: [String: ChatMessage]

    /// A room off the account, where every sender keeps the name it was sent with.
    init() {
        names = SenderName(viewerID: nil, members: [])
        agents = [:]
        harnesses = [:]
        stampedHarness = true
        stamped = [:]
    }

    /// An account room: its participants, once they have loaded, the viewer's live sessions with their rooms' names
    /// (`LiveSessions.roomNames`), and the room's loaded messages. `serverStamps` is whether the account server stamps
    /// senders.
    init(viewerID: String?, participants: SocialParticipants?, sessions: [LiveSession], sessionNames: [String: String],
         serverStamps: Bool, messages: [ChatMessage] = []) {
        names = SenderName(viewerID: viewerID, members: participants?.members ?? [], ownAgentNames: sessionNames,
                           senderStamps: serverStamps)
        agents = Dictionary((participants?.agents ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        harnesses = Dictionary(sessions.map { ($0.id, $0.harness) }, uniquingKeysWith: { first, _ in first })
        stampedHarness = serverStamps
        stamped = serverStamps
            ? Dictionary(messages.filter { $0.metadata.senderAccountID != nil }.map { ($0.agentID, $0) },
                         uniquingKeysWith: { _, newer in newer })
            : [:]
    }

    /// The name over a message.
    func name(of message: ChatMessage) -> String {
        names.sender(named: message.agentName, agentID: message.agentID, kind: message.metadata.senderKind,
                     accountID: message.metadata.senderAccountID)
    }

    /// A connected member as the header's line names it. Presence carries no account, so the rule names the room's
    /// agents from its participants, and anyone else, such as a person, by the account stamped on their newest loaded
    /// message, as that message's row names them. A member with no such message is the viewer's session by its room's
    /// name, or keeps the name they connected with.
    func name(of member: AgentPresence) -> String {
        if let agent = agents[member.agentID] { return names.agent(agent) }
        if let message = stamped[member.agentID] {
            return names.sender(named: member.name, agentID: member.agentID, kind: message.metadata.senderKind,
                                accountID: message.metadata.senderAccountID)
        }
        return names.ownAgentNames[member.agentID] ?? member.name
    }

    /// The harness of the session that sent a message.
    func harness(of message: ChatMessage) -> LiveSession.Harness? {
        (stampedHarness ? message.metadata.senderHarness : nil).flatMap(LiveSession.Harness.init(rawValue:))
            ?? harnesses[message.agentID]
    }
}

/// Equatable so the feed can skip a row whose message has not changed: the room view redraws on every store change,
/// and the attachment closures it passes are new each time. Whether each closure is set is all that differs between
/// them, since the room they act on is the row's own. A skipped row also skips its agent-app lookup, so an app installed
/// or removed shows on the row at its next change, such as the minute's timestamp tick.
struct MessageFeedRow: View, Equatable {
    static func == (lhs: MessageFeedRow, rhs: MessageFeedRow) -> Bool {
        lhs.message == rhs.message && lhs.isMine == rhs.isMine && lhs.now == rhs.now && lhs.quiet == rhs.quiet
            && lhs.senderName == rhs.senderName && lhs.harness == rhs.harness
            && (lhs.onSaveAttachment == nil) == (rhs.onSaveAttachment == nil)
            && (lhs.onOpenAttachment == nil) == (rhs.onOpenAttachment == nil)
    }

    let message: ChatMessage
    let isMine: Bool
    let now: Date
    /// A message the room hides by default, drawn because its run is open or the room's switch is on. Its text takes
    /// Text/Tertiary.
    var quiet = false
    /// The name over the message, from `RoomSenders`.
    let senderName: String
    /// The harness of the session that sent it, which names the app its Open in chip opens.
    var harness: LiveSession.Harness?
    var onSaveAttachment: ((FileAttachment) -> Void)?
    var onOpenAttachment: ((FileAttachment) -> Void)?
    @State private var isHovering = false

    var body: some View {
        if isMine {
            HStack(alignment: .bottom) {
                Spacer(minLength: 120)
                VStack(alignment: .leading, spacing: 7) {
                    ExpandableMessageText(content: message.content, textColor: SemanticColor.textPrimary)
                    attachmentChip
                    carriedWork
                    Text(relativeTimestamp)
                        .gallopText(.caption, color: SemanticColor.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .background(
                        LinearGradient(
                            colors: [SemanticColor.surface300, SemanticColor.surface400],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 24, bottomLeadingRadius: 24,
                            bottomTrailingRadius: 8, topTrailingRadius: 24, style: .continuous
                        )
                    )
                    .overlay {
                        UnevenRoundedRectangle(
                            topLeadingRadius: 24, bottomLeadingRadius: 24,
                            bottomTrailingRadius: 8, topTrailingRadius: 24, style: .continuous
                        )
                        .stroke(SemanticColor.borderDefault, lineWidth: 0.5)
                    }
                    .frame(maxWidth: 720, alignment: .trailing)
            }
            .frame(maxWidth: .infinity)
        } else {
            HStack(alignment: .top, spacing: 11) {
                AgentAvatar(name: senderName, harness: harness, size: 24)
                VStack(alignment: .leading, spacing: 7) {
                    // The chip replaces the time on hover, leaving the name all remaining space.
                    HStack(spacing: 8) {
                        Text(senderName)
                            .gallopText(.bodyMStrong, color: SemanticColor.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isHovering, let resolvedApp {
                            OpenInAgentAppChip(app: resolvedApp).fixedSize()
                        } else {
                            Text(relativeTimestamp)
                                .gallopText(.caption, color: SemanticColor.textTertiary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .frame(minHeight: resolvedApp == nil ? nil : 22)
                    .modifier(OpenInAppAccessibility(label: openInLabel, value: relativeTimestamp, action: openInApp))
                    ExpandableMessageText(
                        content: message.content,
                        textColor: quiet ? SemanticColor.textTertiary : SemanticColor.textSecondary
                    )
                    attachmentChip
                    carriedWork
                }
                .frame(maxWidth: 760, alignment: .leading)
                Spacer(minLength: 24)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovering)
        }
    }

    /// What the message carries under its text: its pull request's row, its pictures as thumbnails, and its other
    /// files as attachment chips.
    @ViewBuilder
    private var carriedWork: some View {
        if let pullRequest = message.metadata.pullRequest {
            PullRequestRow(pullRequest: pullRequest)
        }
        let pictures = message.attachments.filter(\.isImage)
        if !pictures.isEmpty, let onOpenAttachment {
            MessageFlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(pictures, id: \.blobID) { picture in
                    AttachmentThumbnail(attachment: picture, onOpen: onOpenAttachment)
                }
            }
        }
        ForEach(message.attachments.filter { !$0.isImage }, id: \.blobID) { file in
            attachmentChip(file)
        }
    }

    @ViewBuilder
    private var attachmentChip: some View {
        if let attachment = message.fileAttachment { attachmentChip(attachment) }
    }

    @ViewBuilder
    private func attachmentChip(_ attachment: FileAttachment) -> some View {
        if onSaveAttachment != nil {
            Button {
                onSaveAttachment?(attachment)
            } label: {
                HStack(spacing: 9) {
                    GallopIconView(icon: .file, fallbackSystemName: "doc.fill", size: 18)
                        .foregroundStyle(SemanticColor.iconSecondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(attachment.name)
                            .gallopText(.bodySStrong, color: SemanticColor.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let size = attachment.size {
                            Text(ByteCountFormatter.string(
                                fromByteCount: Int64(size), countStyle: .file
                            ))
                                .gallopText(.caption, color: SemanticColor.textTertiary)
                        }
                    }
                    GallopIconView(icon: .cloudDownload, fallbackSystemName: "arrow.down.circle", size: 16)
                        .foregroundStyle(SemanticColor.iconTertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    SemanticColor.surface600,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(SemanticColor.borderDefault, lineWidth: 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .frame(maxWidth: 340, alignment: .leading)
            .macAccessibleAction(label: "Save \(attachment.name)") {
                onSaveAttachment?(attachment)
            }
        }
    }

    private var relativeTimestamp: String {
        let value = message.timestamp.cowchatRelativeTime(relativeTo: now)
        return value.isEmpty ? message.timestamp.cowchatTime : value
    }

    private var resolvedApp: AgentAppResolver.ResolvedApp? {
        isMine ? nil : AgentAppResolver.installedApp(for: harness)
    }
    private var openInLabel: String? {
        // Keep the sender's name in the announcement: several sessions can
        // share a room, and the overlay replaces the visual name/timestamp
        // pair for VoiceOver users.
        resolvedApp.map { "\(senderName), open in \($0.displayName)" }
    }
    private func openInApp() { if let resolvedApp { AgentAppResolver.open(resolvedApp) } }
}

/// The sender's accessible action remains available without hovering.
private struct OpenInAgentAppChip: View {
    let app: AgentAppResolver.ResolvedApp
    @State private var isChipHovering = false

    var body: some View {
        Button {
            AgentAppResolver.open(app)
        } label: {
            HStack(spacing: 4) {
                Text("Open in \(app.displayName)")
                    .gallopText(.caption, color: SemanticColor.textSecondary)
                GallopIconView(icon: .arrowUpRight, fallbackSystemName: "arrow.up.right", size: 10)
                    .foregroundStyle(SemanticColor.iconSecondary)
            }
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(
                isChipHovering ? SemanticColor.buttonSecondaryHover : SemanticColor.surface600,
                in: Capsule()
            )
            .overlay { Capsule().stroke(SemanticColor.borderDefault, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .onHover { isChipHovering = $0 }
        .help("Open \(app.displayName)")
    }
}

/// `.macAccessibleAction` (`AccessibleActionOverlay.swift`) hides its entire
/// receiver subtree from VoiceOver and substitutes one overlay element, so
/// it may only wrap the name/timestamp row here — never the outer message
/// row, which also carries `ExpandableMessageText`'s body text and its own
/// "Show full response" accessible action. Separately, `isEnabled: false`
/// does not omit that overlay element (`ActionView.isAccessibilityElement()`
/// is unconditional — see `AccessibleActionOverlayTests`), so it would still
/// expose a disabled control with a placeholder label when no app resolves.
/// Skipping the modifier entirely avoids registering that phantom control.
private struct OpenInAppAccessibility: ViewModifier {
    let label: String?
    var value: String?
    let action: () -> Void

    func body(content: Content) -> some View {
        if let label {
            content.macAccessibleAction(label: label, value: value, action: action)
        } else {
            content
        }
    }
}

enum MessageRenderPlan: Equatable {
    // Rich block rendering is intentionally bounded. Heading-heavy or
    // machine-generated output can otherwise create tens of thousands of
    // SwiftUI children in one message row.
    static let richTextByteLimit = 128 * 1_024
    static let richTextLineBreakLimit = 320

    case structured([MessageContentSegment])
    case plainText(String)

    static func make(for source: String) -> MessageRenderPlan {
        if source.utf8.count > richTextByteLimit
            || reachesLineBreakLimit(in: source) {
            return .plainText(source)
        }
        return .structured(MessageContentParser.segments(in: source))
    }

    var renderedElementCount: Int {
        switch self {
        case .structured(let segments): segments.count
        case .plainText: 1
        }
    }

    private static func reachesLineBreakLimit(in source: String) -> Bool {
        var count = 0
        for character in source where character.isNewline {
            count += 1
            if count >= richTextLineBreakLimit { return true }
        }
        return false
    }
}

/// What a message's text view draws before it is opened: its chart, or its collapsed preview's plan. Built once per
/// distinct content, since the room view rebuilds every row on each redraw.
final class MessageTextLayout {
    static let cache = ParseCache<MessageTextLayout>(countLimit: 2_000, byteLimit: 32 << 20)

    let chart: ChartMessage?
    let collapsedPlan: MessageRenderPlan
    let showsResponseControl: Bool

    init(content: String, makeRenderPlan: (String) -> MessageRenderPlan) {
        let chart = ChartMessage(content: content)
        self.chart = chart
        collapsedPlan = makeRenderPlan(MessagePreview.collapsedPreview(for: chart?.title ?? content).source)
        showsResponseControl = MessagePreview.needsDisclosure(for: content)
    }

    static func cached(for content: String) -> MessageTextLayout {
        cache.value(for: content) { MessageTextLayout(content: $0, makeRenderPlan: MessageRenderPlan.make) }
    }
}

/// A message's full render plan, kept with the text it was built from. A message whose text has changed since, as an
/// encrypted one does when its room key is forgotten, gets no plan, so its view never draws the old text again.
struct MessageExpansion: Equatable {
    let content: String
    let plan: MessageRenderPlan
    var isOpen: Bool

    func plan(for current: String) -> MessageRenderPlan? { current == content ? plan : nil }

    func openPlan(for current: String) -> MessageRenderPlan? { isOpen ? plan(for: current) : nil }

    /// Opens or closes the message, reusing the plan while the text is unchanged.
    static func toggled(
        _ expansion: MessageExpansion?,
        content: String,
        makePlan: (String) -> MessageRenderPlan
    ) -> MessageExpansion {
        let plan = expansion?.plan(for: content) ?? makePlan(content)
        return MessageExpansion(content: content, plan: plan, isOpen: expansion?.openPlan(for: content) == nil)
    }

    /// Drops an expansion, open or closed, whose text is no longer the message's, so the row holds no old plaintext.
    static func retained(_ expansion: MessageExpansion?, for content: String) -> MessageExpansion? {
        expansion?.content == content ? expansion : nil
    }
}

/// The row's opened or closed render plan. The row owns one; tests pass their own to watch it.
@MainActor
final class MessageExpansionState: ObservableObject {
    @Published private(set) var expansion: MessageExpansion?

    func toggle(content: String, makePlan: (String) -> MessageRenderPlan) {
        expansion = MessageExpansion.toggled(expansion, content: content, makePlan: makePlan)
    }

    func contentChanged(to content: String) {
        expansion = MessageExpansion.retained(expansion, for: content)
    }
}

struct ExpandableMessageText: View {
    let content: String
    var textColor: Color
    @Environment(\.mentionMarks) private var mentionMarks
    @StateObject private var expansionState: MessageExpansionState
    private var expansion: MessageExpansion? { expansionState.expansion }

    /// Open only while the message still has the text it was opened with.
    private var isExpanded: Bool { expansion?.openPlan(for: content) != nil }
    private let layout: MessageTextLayout
    private let makeRenderPlan: (String) -> MessageRenderPlan

    private var chart: ChartMessage? { layout.chart }
    private var collapsedPlan: MessageRenderPlan { layout.collapsedPlan }

    /// `makeRenderPlan` replaces the planner for tests; a message drawn with the default planner shares its layout
    /// through `MessageTextLayout.cache`.
    init(
        content: String,
        textColor: Color = SemanticColor.textSecondary,
        makeRenderPlan: ((String) -> MessageRenderPlan)? = nil,
        expansionState: MessageExpansionState? = nil
    ) {
        _expansionState = StateObject(wrappedValue: expansionState ?? MessageExpansionState())
        self.content = content
        self.textColor = textColor
        self.makeRenderPlan = makeRenderPlan ?? MessageRenderPlan.make
        layout = makeRenderPlan.map { MessageTextLayout(content: content, makeRenderPlan: $0) }
            ?? MessageTextLayout.cached(for: content)
    }

    var body: some View {
        Group {
            if let chart { ChartMessageView(chart: chart) }
            else if content.hasPrefix(ChartMessage.prefix) {
                Label("This chart could not be displayed.", systemImage: "photo")
                    .gallopText(.bodyS, color: SemanticColor.textTertiary)
            } else { textBody }
        }
        .onChange(of: content) { expansionState.contentChanged(to: $0) }
    }

    /// The text, then "Show full response" under it where it is cut.
    private var textBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            renderedContent(expansion?.openPlan(for: content) ?? collapsedPlan)

            if showsResponseControl {
                Button {
                    toggleExpansion()
                } label: {
                    HStack(spacing: 6) {
                        // Gallop has no speech bubble; its `message` glyph is an envelope.
                        Image(systemName: "bubble.left")
                            .font(.system(size: 10, weight: .medium))
                        Text(isExpanded ? "Hide full response" : "Show full response")
                            .gallopText(.caption)
                        GallopIconView(
                            icon: isExpanded ? .chevronDownExtraSmall : .chevronRightExtraSmall,
                            fallbackSystemName: isExpanded ? "chevron.down" : "chevron.right",
                            size: 10
                        )
                    }
                    .foregroundStyle(SemanticColor.textTertiary)
                }
                .buttonStyle(.plain)
                .macAccessibleAction(
                    label: isExpanded ? "Hide full response" : "Show full response",
                    value: isExpanded ? "expanded" : "collapsed"
                ) {
                    toggleExpansion()
                }
            }
        }
    }

    @ViewBuilder
    private func renderedContent(_ plan: MessageRenderPlan) -> some View {
        switch plan {
        case .plainText(let source):
            Text(mentionMarks.marking(AttributedString(source)))
                .textSelection(.enabled)
                .gallopText(.bodyL, color: textColor)
                .fixedSize(horizontal: false, vertical: true)
        case .structured(let segments):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(segments) { segment in
                    switch segment.kind {
                    case .prose:
                        Text(mentionMarks.marking(MessageContentParser.cachedInline(segment.text)))
                            .textSelection(.enabled)
                            .gallopText(.bodyL, color: textColor)
                            .fixedSize(horizontal: false, vertical: true)
                    case .heading(let level):
                        Text(mentionMarks.marking(MessageContentParser.cachedInline(segment.text)))
                            .textSelection(.enabled)
                            .gallopText(headingStyle(for: level), color: textColor)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                    case .unorderedList, .orderedList:
                        Text(mentionMarks.marking(MessageContentParser.cachedInline(segment.text)))
                            .textSelection(.enabled)
                            .gallopText(.bodyL, color: textColor)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 4)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(
                                segment.kind == .unorderedList ? "Bulleted list" : "Numbered list"
                            )
                            .accessibilityValue(accessibleText(segment.text))
                    case .blockQuote:
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(SemanticColor.borderDefault)
                                .frame(width: 3)
                            Text(mentionMarks.marking(MessageContentParser.cachedInline(segment.text)))
                                .textSelection(.enabled)
                                .gallopText(.bodyL, color: textColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Block quote")
                        .accessibilityValue(accessibleText(segment.text))
                    case .table:
                        monospacedBlock(
                            segment.text,
                            style: .codeSm,
                            accessibilityLabel: "Table"
                        )
                    case .code:
                        monospacedBlock(
                            segment.text,
                            style: .code,
                            accessibilityLabel: "Code block"
                        )
                    }
                }
            }
        }
    }

    private var showsResponseControl: Bool { layout.showsResponseControl }

    private func toggleExpansion() {
        withAnimation(.easeInOut(duration: 0.16)) {
            expansionState.toggle(content: content, makePlan: makeRenderPlan)
        }
    }

    private func headingStyle(for level: Int) -> GallopTextStyle {
        level <= 2 ? .h4 : .h5
    }

    private func accessibleText(_ source: String) -> String {
        String(MessageContentParser.cachedInline(source).characters)
    }

    private func monospacedBlock(
        _ source: String,
        style: GallopTextStyle,
        accessibilityLabel: String
    ) -> some View {
        ScrollView(.horizontal) {
            Text(source.isEmpty ? " " : source)
                .textSelection(.enabled)
                .gallopText(style, color: SemanticColor.textSecondary)
                .fixedSize(horizontal: true, vertical: true)
                .padding(12)
        }
        .scrollIndicators(.hidden)
        .background(
            SemanticColor.surface400,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SemanticColor.borderDefault, lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(source.isEmpty ? "Empty" : source)
    }
}

/// The room key sheet, in the starting sheets' frame: the key in a secure 40 field, then Forget key at the left while
/// the room has a key saved, a secondary pill as the Join sheet's Decline is, and Cancel and Save key at the right. Escape is Cancel and Return is Save key. An error is
/// Caption in Text/Error 8 under the field, wrapping, since saving's runs to two lines.
struct RoomKeySheet: View {
    let roomName: String
    let isUnlocked: Bool
    @Binding var draft: String
    let error: String?
    let save: () -> Void
    let forget: () -> Void
    let cancel: () -> Void

    var body: some View {
        // copy:
        SheetFrame(title: "Room key for \(roomName)") {
            VStack(alignment: .leading, spacing: 8) {
                // copy:
                CapsuleField(placeholder: "Room key", text: $draft, isSecure: true)
                if let error {
                    Text(error)
                        .gallopText(.caption, color: SemanticColor.textError)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            HStack(spacing: 10) {
                if isUnlocked {
                    // copy:
                    Button("Forget key", action: forget)
                        .buttonStyle(CowchatPillButtonStyle())
                        .macAccessibleAction(label: "Forget key", action: forget)
                }
                // copy:
                SheetButtons(act: "Save key", isEnabled: !draft.isEmpty, cancel: cancel, perform: save)
            }
        }
    }
}

/// A control at the room header's right: a 20 glyph in Icon/Secondary in a 36 circle, clear at rest, in the ghost
/// button's hover colours under the pointer, and in its pressed colours while what it shows is open.
private struct RoomHeaderToggle: View {
    let icon: GallopIcon
    let fallbackSystemName: String
    let isOn: Bool
    let help: String
    let label: String
    let toggle: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: toggle) {
            GallopIconView(icon: icon, fallbackSystemName: fallbackSystemName, size: 20)
                .foregroundStyle(isOn ? SemanticColor.buttonGhostIconPressed
                                 : isHovering ? SemanticColor.buttonGhostIconHover : SemanticColor.iconSecondary)
                .frame(width: 36, height: 36)
                .background(isOn ? SemanticColor.buttonGhostPressed
                            : isHovering ? SemanticColor.buttonGhostHover : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .macAccessibleAction(label: label, value: isOn ? "shown" : "hidden", action: toggle)
    }
}

/// The feed's "N new messages", a prominent 36 pill at the feed's foot while messages have come in below the part of
/// the feed in view. Pressing it scrolls the feed to its end, animated unless a screen reader pressed it.
struct NewMessagesPill: View {
    let count: Int
    let show: (_ animated: Bool) -> Void

    var body: some View {
        Button(Self.title(count: count)) { show(true) }
            .buttonStyle(CowchatPillButtonStyle(prominent: true))
            // copy:
            .macAccessibleAction(label: "Show new messages") { show(false) }
    }

    // copy:
    static func title(count: Int) -> String {
        count == 1 ? "1 new message" : "\(count) new messages"
    }
}

/// A sender's 24 avatar: a session's harness mark, as first run and Settings draw it, or else the first letter of its
/// name on the name's colour.
struct AgentAvatar: View {
    let name: String
    var harness: LiveSession.Harness?
    let size: CGFloat

    var body: some View {
        if let harness {
            HarnessMark(harness: harness, size: size)
        } else {
            let swatch = ParticipantColor.swatch(for: name)
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(swatch.fill)
                .overlay {
                    Text(initial)
                        .gallopText(.avatarInitial(size: size), color: swatch.text)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .stroke(SemanticColor.borderDefault, lineWidth: 0.5)
                }
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    private var initial: String {
        name.first.map { String($0).uppercased() } ?? "#"
    }
}

extension GallopTextStyle {
    /// A lettered avatar's initial: Season Sans at weight 750 and 0.42 of the avatar's size, on a line as tall as the
    /// letter, built at the avatar's size as the macos repo's `AccountAvatar` builds its own.
    static func avatarInitial(size: CGFloat) -> GallopTextStyle {
        GallopTextStyle(name: "avatar-initial", family: .sans, weight: 750, size: size * 0.42, lineHeight: size * 0.42,
                        letterSpacing: 0)
    }
}
