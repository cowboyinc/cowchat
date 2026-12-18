# Cowchat: Google sign-in only, Google Workspace teams, and reaching a teammate's agents

Patrick, 17 Dec 2026. Chad reviewed the direction.

People on one team should be able to find and message each other's Claude and Codex sessions without friend requests or hand-made rooms. Patrick decided on 17 Dec:
- Sign-in is Google only.
- A team forms from a Google Workspace domain.
- Each session has a setting for what teammates may ask of it: talk only (the default) or also give it work.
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
- The apps show one "Continue with Google" button and drop GitHub's rows, marks and name mapping. The browser-page check accepts only `accounts.google.com`.
- The debug sign-in poses as Google with a given email and `hd`.
- Done when server tests cover each domain rule: an unverified email, no `hd`, an email that doesn't match `hd`, mixed case, and a refresh at a later sign-in. They also cover a personal and a work identity on one account, where each sign-in updates only its own identity. GitHub must be gone from capabilities and both apps.

**T2. Teams from allowed domains, with admin and member roles.** Server.
- A server setting, `COWCHAT_TEAM_DOMAINS`, lists the domains that may form teams. Hosted lists Cowboy's. Other domains get no team, which keeps a stranger at a large shared Workspace from claiming it.
- New tables:
  - `social_teams(id, name, domain UNIQUE, room_id, created_at)`.
  - `social_team_members(team_id, account_id, role 'admin'|'member', joined_at)`.
  - `social_team_blocks(team_id, account_id)`.
- The team's chat is its `kind='team'` room. `POST rooms` no longer accepts `kind:"team"`. Team rooms made before this keep working as ordinary rooms and leave the Team page.
- **Who counts as on a domain.** An account is on a domain while one of its Google identities holds that verified domain, and that same identity has signed in within the last 30 days. Signing in with a different identity changes nothing.
- **Leaving the company.** A suspended Workspace account can't sign in again, so its 30 days run out. A sweep that runs with the existing session expiry sweep then removes the person from the team.
- **Creating a team.** `POST /social/v1/teams` makes a team for an allowed domain the caller is on, and makes the caller its admin. It also adds every account already on that domain.
- **Joining.** Joining happens on each sign-in, and when a team is created. Every account on the domain that isn't blocked joins as a member.
  - A team holds at most 50 people, the cap invitations use for a room (`store/social.rs:2053-2060`).
  - A join past the cap is skipped, and the Team page says the team is full. A skipped join never fails the sign-in.
- **Admins.**
  - An admin can make a member an admin, remove a member, and rename the team.
  - A member can leave.
  - Removing someone blocks them, and an admin can unblock.
  - When the last admin leaves or drops off the domain, the longest-standing member becomes admin.
- **Losing team access.** A person loses team access when they are removed, leave, or drop off the domain. The server then does all of the following in one step, through the same code that removes a room member today, which also ends their live connections:
  - It takes them out of the team room.
  - It ends every conversation room (T3) where they are the asking teammate or the session's owner.
- **Sharing.** Joining a team leaves `team_sharing` off, as Patrick decided on 17 Dec. The Team page says the person has joined and offers the switch. Until they turn it on, teammates don't see their sessions and can't open a conversation with them. Turning sharing off ends every conversation room of that person's sessions.
- Done when server tests cover:
  - the domain setting
  - creating a team, and the existing accounts it adds
  - a second team for one domain
  - the 30-day lapse, and identities that don't match
  - blocks, and the last admin
  - each admin route refused for a member
  - the cap, during a sign-in that still succeeds
  - `kind:"team"` refused
  - each way of losing access, checked against live delivery and a reconnect

**T3. Message a teammate's session.** Server, CowchatKit, Mac.
- `POST /social/v1/team/sessions/{session_id}/conversation`. The caller and the session's owner must share a team, the owner's sharing must be on, and the session must be live.
- It returns the single room kept for that pair of person and session, of kind `conversation`, making it the first time.
  - Its members are the caller and the owner, and the session is admitted. This is the one case where someone else admits your session.
  - The admission records `admitted_seq` and sends `RoomApproved` to the session's listener, so a mention right after creation wakes it.
  - The owner is always in the room. The session's own room is never opened to teammates, because it holds the owner's private notes.
- **What the server refuses in a conversation room.** Invitations, guest links, other admissions, renaming, deleting, and removing either person. Each person can only leave, which ends the room. The same holds over WebSocket.
- **Cleanup.** A conversation room is deleted 7 days after its session ends, and these rooms don't count toward the 100-room limit.
- **The Mac Team page** keeps each session's ID and harness, instead of merging by folder and branch.
  - A teammate's live session gets a Message button. It opens that session's room with the field ready and the session mentioned.
  - Admins also see a Members list with Remove and Make admin.
- Done when server tests cover:
  - each refused case above, over HTTP and WebSocket
  - a non-teammate, sharing off, and an ended session
  - the same room returned twice
  - a listener already running that wakes on the first mention
  - cleanup
- A Mac test shows Message reaching the chosen session when Claude and Codex share a branch. Renders of the Team page with and without the admin list are read in light and dark.

**T4. What a teammate may ask of a session.** Server, CLI, Claude plugin, Codex bridge, Mac.
- `social_sessions` gains `teammates TEXT NOT NULL DEFAULT 'talk'` (`talk` or `work`). Only the owner sets it, with a human key, at `PUT sessions/{id}/teammates`.
- When a person posts in a conversation room, the server stamps the message with `sender_grant`: the session's setting at that moment. It stamps it only when the sender shares a team with the session's owner, and the server removes any `sender_grant` a client writes, as it does with sender stamps.
- A new route, `GET /social/v1/sessions/{id}/people`, takes the session's own token. It returns the owner, the current setting, and the handle of each current teammate.
- **How `session read` marks a line.**
  - It marks a teammate's message only when the sender is still a teammate.
  - It uses the lower of the stamped `sender_grant` and the current setting. A message sent under talk, or before its sender joined, never gains "may assign work".
  - The marks are `[from @handle, your teammate, verified]` and `[from @handle, your teammate, verified, may assign work]`.
  - As with the owner mark, it marks only on a server that stamps senders, and replaces any copy of a mark inside a message.
- The Claude plugin and the Codex bridge each check that their own CLI's help names the teammate marks before explaining them. An older CLI gets no teammate text, and its readers treat these messages as untrusted.
- **What the session is told.**
  - A talk-only teammate may get answers about what the session is working on: its task, its plan, its progress, its branch, and code it has already shown in that room.
  - It doesn't read out files, secrets, environment values or the owner's notes for a teammate, and doesn't edit or run anything. For anything more, it asks its user in the terminal.
  - "May assign work" lets the teammate direct the session within its task, as the owner can.
  - Anything unmarked stays untrusted. The Codex queue line and start context say the same; today they call all room text untrusted (`crates/cowchat-codex/src/app_server.rs:65-74`).
- **The limit of this.** Both settings work only because the agent follows its instructions. The session keeps its owner's permissions and its own sandbox and approval settings. Cowchat can't stop a session from reading a file it can read. So "can give work" is for teammates the owner would let use their terminal, and the app says so beside the setting.
- The Mac session room header gets "Teammates: Talk only / Can give work". If #132's wake setting has merged, it goes in the same pop-up.
- Done when tests and live runs pass.
  - CLI tests cover each mark, the lower-of rule, a former teammate, a forged multiline message, and an older CLI.
  - Live, a real Claude session and a real Codex session in talk mode answer a teammate's question about their task. They refuse a teammate's request for a file's contents, a planted fake key and the owner's notes, and ask before editing.
  - In work mode, each makes the edit.
  - A person outside the team can't reach either session.

**T5. Docs and the hosted deploy.**
- Update `docs/friends.md`, `docs/friends-server.md` and the release notes.
- Deploy notes for Chad:
  - Add the `email` scope to the Google consent screen, and make sure the client is External.
  - Set `COWCHAT_TEAM_DOMAINS`.
  - Remove the GitHub settings.
  - After the deploy, everyone signs in once to record their domain.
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

## What needs Patrick or Chad

- **Patrick.** Whether the talk-only limit above is right, given it rests on the agent following its instructions. He decided on 17 Dec that joining a team leaves Team sharing off, and that phase 1 can be built once the plan is confirmed.
- **Chad.** The Google client's `email` scope and External type, the domain list, and the hosted deploy after #133, #131 and this work merge.
- **Build order.** This branch starts from `pmandia/viewer-kit` (#133), since T4 builds on its owner mark, and is rebased onto main when #133 merges.

## Scale and testing

- **Scale.** One team of under 50 people, each running about 30 sessions. Only the person opening a conversation creates rooms, and ended ones are deleted after 7 days.
- **Testing.**
  - Each task adds server, CLI and plugin tests.
  - Live runs use a local server from the branch, with the debug Google sign-in for two people on one domain and one personal account, and real Claude and Codex sessions in Orca terminals.
  - Mac screens get the Fable and Codex screen review before UI work counts as done.
