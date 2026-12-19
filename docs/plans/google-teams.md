# Cowchat: Google sign-in only, Google Workspace teams, and reaching a teammate's agents

Patrick, 17 Dec 2026. Chad reviewed the direction.

People on one team should be able to find and message each other's Claude and Codex sessions without friend requests or hand-made rooms. Patrick decided on 17 Dec:
- Sign-in is Google only.
- A team forms from a Google Workspace domain.
- A teammate can ask to talk to one of your sessions; the session joins only when you approve, as with adding it to a room today.
- Later, teams and rooms should work like Homestead's: admin and member roles, and rooms that are private with named people added, open to the team, or open to anyone with a link.

Phase 1 is the work to build now. Phase 2 is sketched so that phase 1's data already fits it.

## What exists today

- **Sign-in providers.** The server offers GitHub and Google, each when its two `COWCHAT_<NAME>_CLIENT_*` settings are present (`crates/cowchat-server/src/social.rs:114-132`). Hosted offers only Google.
- **How Google is checked.** The server reads Google's userinfo after `tokeninfo` confirms the token is for our client (`social.rs:725-763`). It asks only for `openid profile`, so it never sees an email or a Workspace domain (`social.rs:598-604`).
- **Accounts and identities.** An account can hold several identities, keyed by provider and subject (`store/social.rs:535`). A device key names the account, not the identity it signed in with.
- **The apps.** Both draw one sign-in button per provider the server offers. GitHub is hard-coded in `CowchatOnboarding.swift:168`, `FriendInvitation.swift:87`, `AccountSettings.swift:46-81` and `:125`, `CowchatKit/SocialSignIn.swift:75`, and `CowchatiOS/.../ProviderSignIn.swift:81`. The debug sign-in poses as GitHub (`social/debug_oauth.rs`, `SocialStore.swift:293-298`).
- **Teams.** A "team" is any room of kind `team`, and anyone can make one with `POST rooms` (`store/social.rs:1903-1913`). Neither app does. `GET /social/v1/team` lists members who turned on `team_sharing`, which is off by default, with their live sessions (`store/social.rs:1024-1115`). The Mac merges sessions by folder and branch, and drops their IDs (`TeamStore.swift:93-110`).
- **Rooms.** Access follows `social_members` and `social_admissions` (`store/social.rs:75-108`). A room's owner can invite friends (`:2053`), make guest links (`:613-649`), remove members (`:2121`) and delete the room (`store.rs:795-837`). You can admit only your own agents (`approve`, `store/social.rs:418-436`). Admitting sends `RoomApproved` to a listening session only from three routes (`social.rs:416-444`).
- **The owner mark from #133.** On a server that stamps senders, `cowchat session read` starts the owner's lines with `[from your user, verified]`. The Claude plugin explains the mark only when the CLI's help names it.

## Phase 1 tasks

**T1. Google only, with a verified domain per identity.** Server, CowchatKit, Mac, iOS.
- The server registers only Google. If GitHub settings are present it logs a warning at start. The release notes say that a self-hosted server set up with GitHub must add Google, and that each person must link Google before their device key expires (30 days), or the account can't be reached again.
- Google sign-in asks for `openid email profile`, and reads `email`, `email_verified` and `hd` from userinfo after the existing `tokeninfo` check.
- `social_identities` gains `email`, `hosted_domain` and `domain_verified_at`. The domain is kept only when `email_verified` is true, `hd` is present, and the email ends in `@` plus `hd`, compared case-insensitively. It is never worked out from the email alone.
- Each sign-in or link updates the fields of the identity used, and no other identity. Today a repeated link changes nothing (`store/social.rs:2277-2310`). Emails still never merge accounts.
- **Checking in again without signing out.** Signing out revokes the hooks' keys and ends every running session (`SocialStore.swift:343`), and the Mac offers Google linking only when Google isn't linked yet (`SocialStore.swift:109, 232`). Settings gets "Verify with Google", which runs the existing signed-in link flow and refreshes the fields of a Google identity already linked to the account. If Google returns an identity the account doesn't have, Verify refuses and says so, since linking it would give that Google account a way in (`store/social.rs:2277-2283`). Verify has its own start route, and the exchange carries that intent through, so it never falls back to linking; hosted 0.9.16 would treat a signed-in start as a link and ignore an unknown field (v0.9.16 `social.rs:418-450`, `store/social.rs:1769-1794`).
- **Linking a work account.** Someone signed in with a personal Google account gets "Link another Google account", since the Link action disappears once any Google identity exists today (`SocialStore.swift:109-111`). Settings lists each identity by provider and subject (`AccountSettings.swift:37-48`). That is how people record their domain after the deploy, and how they stay on it.
- **After the device key expires.** The link flow needs an unexpired key (`store/social.rs:2203-2206`), and today the Mac requires signing out before an ordinary sign-in (`SocialStore.swift:225-235`). The Mac lets an expired session sign in with Google directly, and keeps the hooks' keys when the account that comes back is the same one.
- The apps show one "Continue with Google" button and drop GitHub's rows, marks and name mapping. The browser-page check accepts only `accounts.google.com`.
- The debug sign-in poses as Google with a given email and `hd`.
- Done when server tests cover each domain rule: an unverified email, no `hd`, an email that doesn't match `hd`, mixed case, and a refresh at a later sign-in or verify. They also cover a personal and a work identity on one account, where each sign-in updates only its own identity. Tests show Verify with Google keeps the hooks' keys and refuses an unlinked identity, and a sign-in after expiry keeps the hooks' keys for the same account and not for another. GitHub must be gone from capabilities and both apps.

**T2. Teams from allowed domains, with admin and member roles.** Server.
- A server setting, `COWCHAT_TEAM_DOMAINS`, lists the domains that may form teams. Hosted lists Cowboy's. Other domains get no team, which keeps a stranger at a large shared Workspace from claiming it.
- New tables:
  - `social_teams(id, name, domain UNIQUE, created_at)`.
  - `social_team_members(team_id, account_id, role 'admin'|'member', joined_at)`.
  - `social_team_exclusions(team_id, account_id, reason 'removed'|'left')`.
- A team has no chat room of its own in phase 1. People find each other on the Team page and talk through the sessions' conversation rooms (T3). `POST rooms` no longer accepts `kind:"team"`. Team rooms made before this keep working as ordinary rooms and leave the Team page.
- **Who counts as on a domain.** An account is on a domain while one of its Google identities holds that verified domain, and that same identity has signed in or verified within the last 30 days. Signing in with a different identity changes nothing.
- **Leaving the company.** A suspended Workspace account can't sign in again, so its 30 days run out. A sweep that runs with the existing session expiry sweep then removes the person from the team.
- **Creating a team.** `POST /social/v1/teams` makes a team for an allowed domain the caller is on, and makes the caller its admin. It also adds every account already on that domain. On hosted, Chad makes Cowboy's team this way during the deploy (T4).
- **Joining.** On each sign-in or verify, and when a team is created, every account on the domain without an exclusion joins as a member.
- **Admins and leaving.**
  - An admin can make a member an admin, remove a member, and rename the team. Removing records the exclusion `removed`, and only an admin can lift it.
  - A member can leave. That records `left`, so a later sign-in doesn't bring them back. `POST teams/{id}/join` lifts their own `left` exclusion.
  - When the last admin leaves or drops off the domain, the longest-standing member becomes admin. When a team with no members gains one, that person becomes admin.
- **Losing team access.** A person loses team access when they are removed, leave, or drop off the domain. In one step, the server ends every conversation room (T3) where they are the asking teammate or the session's owner, and ends their live connections to those rooms.
- **Sharing.** Joining a team leaves `team_sharing` off, as Patrick decided on 17 Dec. Hosted 0.9.16 already lets anyone turn sharing on without a team, so every new membership, a rejoin included, sets it off explicitly; a routine sign-in leaves it as it is. The Team page says the person has joined and offers the switch. Until they turn it on, teammates don't see their sessions and can't open a conversation with them. Turning sharing off ends every conversation room of that person's sessions.
- Done when server tests cover:
  - the domain setting
  - creating a team, and the existing accounts it adds
  - a second team for one domain
  - the 30-day lapse, and identities that don't match
  - removal, leaving, a sign-in after leaving, rejoining, and the last admin
  - each admin route refused for a member
  - sharing set off on joining, for an account upgraded with sharing already on, and kept on a later sign-in
  - `kind:"team"` refused
  - each way of losing access, checked against live delivery and a reconnect

**T3. Ask to talk to a teammate's session.** Server, CowchatKit, Mac.

A teammate can ask to talk to one of your sessions, and the session joins only when you approve, the same way you add a session to a room today (Patrick, 18 Dec). This keeps today's trust model: to the session, room text from anyone but its owner is untrusted, its own permission settings still apply, and the owner can read the conversation while it exists.
- `POST /social/v1/team/sessions/{session_id}/conversation`. The caller and the session's owner must share a team, the owner's sharing must be on, and the session must be live and registered by a CLI that reads from `admitted_seq` when it finds an approved room on reconnect. The 0.9.16 CLI doesn't (`v0.9.16` `cowchat-cli/src/main.rs:2240-2254`) and could skip the first message, so the registration says so and the Team page offers Message only for those sessions.
- It returns the single room kept for that pair of person and session, of kind `conversation`, making it the first time.
  - A new table `social_conversations(room_id PRIMARY KEY, team_id, requester_id, session_id, state 'requested'|'approved', created_at, UNIQUE(requester_id, session_id))` records the pair. Cleanup and access use it, because ending or revoking a session deletes its admissions (`store/social.rs:1134, 1831`).
  - Its members are the caller and the owner. The session isn't admitted yet.
  - The owner gets a request in their Inbox: "@handle wants to talk to <session name>", with Approve and Decline.
  - Approve goes through the existing `POST rooms/{room_id}/agents`, which sends `RoomApproved` (`social.rs:416-444`). It needs the owner's human key, the exact session requested and a request still pending, and it marks the request approved and admits the session in one transaction, recording `admitted_seq`, so a mention right after it wakes the session. Today `approve` only writes the admission (`store/social.rs:418-436`).
  - Decline applies only to that pending room ID, so a stale answer can't end an approved conversation or touch a newer request. It ends the conversation and saves a notice for the teammate outside the room, keyed by the old room ID, since deleting a room clears its Inbox rows (`store/social.rs:1429-1435`, `store.rs:2632-2643`).
  - Until approval, the server refuses messages in the room. The Mac keeps the teammate's draft and disables Send, and says it's waiting for the owner.
  - The session's own room is never opened to teammates, because it holds the owner's private notes.
- **Ending a conversation** deletes the room, its history and its row together, whatever ends it: either person leaving, a decline, lost team access, sharing turned off, or cleanup. Ordinary member removal would leave the room behind (`store/social.rs:2103-2119`). Asking again afterwards makes a fresh room and a fresh request.
- **What the server refuses in a conversation room.** Invitations, guest links, admissions other than the owner approving that one session, renaming, deleting, removing either person, and removing the session's admission, which the owner's Remove would do today (`store/social.rs:2084-2101`, `RoomParticipantsSheet.swift:46-55`). Both people get Leave instead, with `DELETE` on their membership, and that ends the room. A WebSocket `leave_room` only stops listening, because the Mac sends it whenever someone switches rooms (`ChatStore.swift:1151`).
- **Cleanup.** A conversation room is deleted 7 days after its session ends, or 7 days after a request nobody answered, and these rooms don't count toward the 100-room limit.
- **The Mac.**
  - The Team page keeps each session's ID and harness, instead of merging by folder and branch. A teammate's live session gets a Message button. It opens the conversation; once the owner approves, Send turns on, and the session's ID goes straight into the message's `mentions`, since resolving the typed name can pick a person's handle first or stop at a space (`MentionResolver.swift:36-40`, `WorkspaceStore.swift:327-333`).
  - The owner's Inbox shows the request with Approve and Decline, next to the room invitations it already shows.
  - Admins also see a Members list with Remove and Make admin.
- Session replies in conversation rooms set `display_external` true, so the teammate sees them in unread activity on the Mac and unfolded on iOS (`session.rs:552`, `MessagesForPeople.swift:172-174`).
- Done when server tests cover:
  - each refused case above, over HTTP and WebSocket
  - a non-teammate, sharing off and an ended session
  - a request, then approve, decline, and no answer; a message refused before approval; a stale decline after approval and against a newer request; the decline notice reaching a requester who was offline; a session on the 0.9.16 CLI not offered; and a listener that reconnects between approval and the first message
  - each way a conversation ends, then asking again with a fresh room ID and none of the old history
  - the same room returned twice
  - switching away and back over WebSocket, which keeps the room
  - a listener already running that wakes on the first mention after approval
  - cleanup after the session's admissions are gone
- A Mac test shows Message reaching the chosen session after approval when Claude and Codex share a branch, when a session's name matches a person's handle, and when its folder has a space. Renders of the Team page with and without the admin list, the waiting room, and the Inbox request are read in light and dark.

**T4. Docs and the hosted deploy.**
- Update `docs/friends.md`, `docs/friends-server.md` and the release notes.
- Deploy notes for Chad:
  - Add the `email` scope to the Google consent screen, and make sure the client is External.
  - Set `COWCHAT_TEAM_DOMAINS`.
  - Remove the GitHub settings.
  - After the deploy, verify with Google once, then make Cowboy's team with `POST /social/v1/teams`. Everyone else verifies with Google once to record their domain and join.
- Done when the hosted checks pass: two Cowboy accounts land in one team, and a personal account lands in none.

## Phase 2, later: Homestead's model for rooms

- **Roles.** Homestead's roles are admin, editor and viewer. Phase 1 keeps admin and member, and the `role` column takes more values later.
- **Who can join.** Admins add people by email, as Homestead does, for people outside the domain.
- **Room access.** `social_rooms` gains `access`, which is `private`, `team` or `link`, and a `team_id`.
  - Private rooms admit named people. Being a teammate counts as being a friend.
  - Team rooms admit anyone on the room's team.
  - Link rooms admit anyone with the room's link, which is a revocable secret that is never brought back once revoked.
  - Only the room's owner or a team admin changes a room's access. Today's one-use guest invites stay.
- **Decisions for then.** Whether a link admits guests without accounts. Whether link access can be read-only. Whether team admins can open private rooms, as Homestead's admins can open private pages.

## Reviews

Astra (gpt-6.3-astra, ultra) reviewed this plan three times on 17 and 18 Dec: medium, medium, then high, with its last five fixes taken in. On 18 Dec Patrick replaced a per-session teammate setting with owner approval (T3). Astra's one review of that change (medium, `reviews/cowchat-google-teams-plan-approval/astra.md`) is taken in, with no further rounds. Reviews in `~/.local/state/patrick-workflow/reviews/cowchat-google-teams-plan-astra-ultra/`.

## What needs Patrick or Chad

- **Patrick.** Joining a team leaves Team sharing off (17 Dec). A teammate's request to talk to a session needs the owner's approval (18 Dec). Still open: which Cowchat room to coordinate in while building.
- **Chad.** The Google client's `email` scope and External type, the domain list, the hosted deploy after #133, #131 and this work merge, and making Cowboy's team after it.
- **Build order.** This branch starts from `pmandia/viewer-kit` (#133) and is rebased onto main when #133 merges.

## Scale and testing

- **Scale.** One team of under 50 people, each running about 30 sessions. The Team page's pull-request lookup scans room members once per live session (`store/social.rs:1025, 1078-1086`); an index on `social_members(account_id, room_id)` keeps that fast at this size, by Astra's measurement 320 ms down to 53 ms with 1,440 live sessions. Phase 1 has no member cap and no team chat room; both can come with phase 2. Only the person opening a conversation creates rooms, and ended ones are deleted after 7 days.
- **Testing.**
  - Each task adds server, CowchatKit and Mac tests.
  - Live runs use a local server from the branch, with the debug Google sign-in for two people on one domain and one personal account, and real Claude and Codex sessions in Orca terminals.
  - Mac screens get the Fable and Codex screen review before UI work counts as done.
