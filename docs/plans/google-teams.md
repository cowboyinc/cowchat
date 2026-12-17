# Cowchat: Google sign-in only, Google Workspace teams, and reaching a teammate's agents

Patrick, 17 Dec 2026. Chad reviewed the direction.

People on one team should be able to find and message each other's Claude and Codex sessions without friend requests or hand-made rooms. Patrick decided on 17 Dec:
- Sign-in is Google only.
- A team forms from a Google Workspace domain.
- Each session has a setting for what teammates may ask of it: talk only (the default) or also give it work.
- Later, teams and rooms should work like Homestead's: admin and member roles, and rooms that are private with named people added, open to the team, or open to anyone with a link.

Phase 1 is the work to build now. Phase 2 is sketched so that phase 1's data already fits it.

## What exists today

- **Sign-in providers.** The server offers GitHub and Google, each when its two `COWCHAT_<NAME>_CLIENT_*` settings are present (`crates/cowchat-server/src/social.rs:114-132`). Hosted has only Google set.
- **How Google is checked.** The server reads Google's userinfo after `tokeninfo` confirms the token is for our client (`social.rs:725-763`). It asks only for `openid profile`, so it never sees an email or a Workspace domain (`social.rs:598-604`).
- **The Mac and iOS apps** draw one sign-in button per provider the server offers. Some GitHub names are hard-coded: `CowchatOnboarding.swift:168`, `FriendInvitation.swift:87`, `AccountSettings.swift:46-81` and `:125`, `CowchatKit/SocialSignIn.swift:75`, and `CowchatiOS/.../ProviderSignIn.swift:81`. The debug sign-in poses as GitHub (`social/debug_oauth.rs`, and `SocialStore.swift:293-298`).
- **Teams.** A "team" is a room of kind `team`, and its members are the team (`store/social.rs:1903-1913`). Nothing in either app creates one. `GET /social/v1/team` lists the members who turned on `team_sharing`, which is off by default, along with their live sessions (`store/social.rs:1024-1115`).
- **Reaching someone else's agent.** You can admit only your own agents into a room (`approve`, `store/social.rs:418-436`). Inviting a person needs a friendship (`invite`, `:506-529`). So reaching a teammate's session today takes a friend request, a room and an approval from them.
- **The owner mark from #133.** A session knows its owner's account, and on a server that stamps senders, `cowchat session read` starts the owner's lines with `[from your user, verified]`. Teammate marks build on this.

## Phase 1 tasks

**T1. Google only, with email and domain.** Server, CowchatKit, Mac, iOS.
- The server registers only Google. GitHub settings are ignored, and the server logs once that they are. GitHub identities stay stored, so a GitHub-only account can still link Google from an existing device key until that key expires. Hosted offers only Google today, so hosted accounts already sign in with Google.
- Google sign-in asks for `openid email profile`. It reads `email`, `email_verified` and `hd` from userinfo, after the existing `tokeninfo` check.
- `social_identities` gains `email` and `hosted_domain`. The domain is kept only when `email_verified` is true, `hd` is present, and the email ends in `@` plus `hd`, compared case-insensitively. It is never worked out from the email alone, so a personal Google account made with a work address gets no domain.
- Each Google sign-in or link refreshes these two fields. Today a link of an identity the account already holds changes nothing (`store/social.rs:2277-2310`).
- Emails still never merge accounts.
- The apps show one "Continue with Google" button and drop the GitHub rows, marks and name mapping. The browser-page check accepts only `accounts.google.com`.
- The debug sign-in poses as Google with a given email and `hd`, so tests and live runs can use several people on one domain plus one personal account.
- Done when server tests cover each domain rule (unverified email, no `hd`, an email that doesn't match `hd`, mixed case, a refresh on a later sign-in), GitHub is gone from capabilities and from both apps, and an existing GitHub-only account can link Google and keep its handle.

**T2. Teams from a domain, with admin and member roles.** Server.
- New tables:
  - `social_teams(id, name, domain UNIQUE, room_id, created_at)`.
  - `social_team_members(team_id, account_id, role 'admin'|'member', source 'domain'|'added', joined_at)`.
  - `social_team_blocks(team_id, account_id)`.
- The team keeps its `kind='team'` room as its shared chat, so `GET teams` and `GET team` keep working, now read from these tables.
- **Creating a team.** `POST /social/v1/teams` makes a team for the caller's verified `hosted_domain`, with the caller as admin. It is refused when the caller has no verified domain or the domain already has a team. Only someone signed in to that Workspace can claim it, which closes the hole where anyone could claim another company's domain.
- **Joining.** On every Google sign-in or link with a verified `hosted_domain`, the account joins that domain's team as a member, unless it is blocked. A sign-in whose verified domain no longer matches drops a `domain` membership.
- **Admins.** Admins can make a member an admin, remove a member, and rename the team (`POST teams/{id}/members/{account}/role`, `DELETE teams/{id}/members/{account}`). Removing someone adds a block, so the domain can't add them back. An admin re-adding them clears the block. The last admin can't be removed or demoted. A member can leave.
- **What removal does.** Removal ends the person's access through the team at once. It doesn't end their device key, which runs out within 30 days anyway (`store/social.rs` `credential()`). Their sessions are taken out of every conversation room T3 made with teammates.
- **Size.** A team holds at most 50 people, the cap invitations already use for a room (`store/social.rs:2053-2060`). A domain join past that is refused and the app says the team is full.
- **Defaults.** Joining a team turns `team_sharing` on, and the app says so once, with the switch next to the message. Patrick can choose off instead.
- Done when server tests cover: creating with and without a verified domain; a second team for the same domain; joining on sign-in; a blocked person not rejoining; the last admin; a non-admin refused on each admin route; removal taking sessions out of rooms; and a person whose domain changed.

**T3. Message a teammate's session.** Server, CowchatKit, Mac.
- `POST /social/v1/team/sessions/{session_id}/conversation`. The caller and the session's owner must share a team, the owner's `team_sharing` must be on, and the session must be live.
- It returns the one room kept for that pair of person and session, making it the first time. The room is private. Its members are the caller and the owner, and the session is admitted. That admission is the one exception to "you admit only your own agents".
- The owner is always in the room, so they see everything their agent is asked. The session's own room is never opened to teammates, because it holds the owner's private notes.
- These rooms don't count toward the 100-room limit, as session rooms don't. When the session ends, the room shows that it has ended.
- The Mac Team page gets a Message button on a teammate's live session. It opens that room with the field ready and the session mentioned. Admins also get a Members list with Remove and Make admin.
- Done when server tests cover: a non-teammate refused; sharing off refused; an ended session refused; the same room returned twice; and the owner removed from the team, which ends the teammate's access to the room. Renders of the Team page, with and without the admin list, are read in light and dark.

**T4. What a teammate may ask of a session.** Server, CLI, Claude plugin, Codex bridge, Mac.
- `social_sessions` gains `teammates TEXT NOT NULL DEFAULT 'talk'`, which is `talk` or `work`. Only the owner sets it, with a human key: `PUT sessions/{id}/teammates`.
- A new route, `GET /social/v1/sessions/{id}/people`, takes the session's own token. It returns the owner's account, the setting, and the account ID and handle of each teammate who shares a team with the owner.
- `session read` uses that to mark lines. A teammate's message becomes `[from @handle, your teammate, verified]`, or `[from @handle, your teammate, verified, may assign work]` when the setting is `work`. Only messages the server stamped as that person are marked, on a server that says it stamps senders, as with the owner mark. Copies of any mark inside a message are replaced as today.
- The Claude start context and wake line say what each mark means:
  - A talk-only teammate's message may be answered, and what the session knows may be shared. Before it edits files, runs commands or changes anything for a teammate, it asks its user in the terminal.
  - A message marked "may assign work" may be acted on within the session's folder.
  - Anything unmarked stays untrusted.
- The Codex queue line and start context say the same. Their current text calls all room text untrusted (`crates/cowchat-codex/src/app_server.rs:65-74`).
- The Mac session room header gets "Teammates: Talk only / Can give work". If #132's wake setting has merged by then, this sits in the same pop-up.
- Done when CLI tests cover each mark and each refused case, and live runs pass. In a live run, a real Claude session and a real Codex session, each in talk mode, answer a teammate's question but ask before editing a file. With the setting switched to work, each edits the file. A person outside the team can't reach either session.

**T5. Docs and the hosted deploy.**
- Update `docs/friends.md` and `docs/friends-server.md`.
- Write deploy notes for Chad:
  - The Google OAuth consent screen needs the `email` scope. The client must be External, or people from other domains can't sign in.
  - The GitHub settings can be removed.
  - After the deploy, people sign in again once to record their domain.
- Done when Chad has the notes and the hosted checks pass: two Cowboy accounts land in one team, and a personal account lands in none.

## Phase 2, later: Homestead's model for rooms

- **Roles.** Homestead's roles are admin, editor and viewer. Phase 1 keeps admin and member, and the `role` column takes more values later.
- **Who can join.** Admins add people to a team by email, as Homestead does, for people outside the domain. The block list already handles removal.
- **Room access.** `social_rooms` gains `access`, which is `private`, `team` or `link`, and a `team_id`.
  - Private rooms admit named people. Being a teammate counts as being a friend, so no friend request is needed.
  - Team rooms admit anyone on the room's team.
  - Link rooms admit anyone who holds the room's link. As in Homestead, the link is a secret that can be revoked, and a new one never brings back a revoked one.
  - Only the room's owner or a team admin can change a room's access. Today's one-use guest invites stay as they are.
- **Decisions for then.** Whether a link admits signed-in accounts only, or guests without accounts too. Whether link access can be read-only. Whether team admins can open private rooms, as Homestead's admins can open private pages.

## What needs Patrick or Chad

- Whether joining a team turns Team sharing on (recommended) or leaves it off.
- Chad: the Google OAuth client's `email` scope and External type, and the hosted deploy after #133, #131 and this work merge.
- Build order: this branch starts from `pmandia/viewer-kit` (#133), since T4 uses its owner mark. It is rebased onto main when #133 merges.

## Scale and testing

- **Scale.** One team of under 50 people, each running about 30 sessions. Only the person opening a conversation creates rooms.
- **Tests.**
  - Each task adds server, CLI and plugin tests.
  - Live runs use a local server from the branch, with the debug Google sign-in for two people on one domain and one personal account, and a real Claude session and a real Codex session in Orca terminals.
  - Mac screens get the Fable and Codex screen review before UI work counts as done.
