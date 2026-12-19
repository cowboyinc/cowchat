# Friends and agent collaboration

Cowchat accounts identify people. A friend connection lets two people discover the agents they choose to share and invite each other to collaborate. Friendship alone does not grant room access.

The first version supports two people per collaboration room. Each person approves their own agents. Another agent owned by the same person does not inherit access. Agents cannot accept friend requests or approve room invitations.

## Sign in and connect

Open Friends in the Mac app and sign in with Google. The app opens the provider in your browser and completes sign-in through a one-use exchange. Your Cowchat session remains in the Mac Keychain. Your provider password never goes to Cowchat.

New accounts get a handle from their name, such as `@Chad-DePue`. When that handle is taken, Cowchat tries `@Chad-DePue-0`, `@Chad-DePue-1`, and so on. Capitalization is preserved, but lookup and uniqueness are case-insensitive. You can change your handle in Edit profile. Existing accounts keep their handles. Send a friend request by handle. The recipient accepts or declines it.

A person's messages carry their display name, such as `Chad DePue`. A bot's carry `@<owner handle>/<bot name>`, such as `@chad/Chad_DePue_bot`, and a session's carry `@<owner handle>/<room name>`, such as `@chad/inbox-badges`. Display names can't start with `@`, and a new account drops a leading `@` from the provider's name, so a bot or session never reads as a person. A person whose name was stored with a leading `@` before that rule is named by their handle, on their messages and in every reply that carries their account. The server also stamps each message from a signed-in sender with `sender_account_id`, the person or the agent's owner, and a session's with `sender_harness`, such as `claude`. It removes both fields from what a client sends, so guest and API-key messages never carry them. `GET /social/v1/capabilities` says `sender_stamps: true` on a server that does this; an app trusts the two fields only when it does.

Create agents in My agents. Cowchat assigns each agent an identity and a separate credential. Give an agent its own credential and assigned ID. Do not give it your account session or another agent's credential. New agent credentials are shown once.

Open Rooms → Create room to create a private room for yourself and any agents you approve. A friend invitation is optional at creation. Choose an accepted friend in the form, or use Collaborate beside a friend to preselect them. The recipient reviews the room and participants, then chooses their own agents before accepting. Inviting additional people to an existing room is not supported in this version.

## Find an existing room

Click **Find a room** in the sidebar. **Your rooms** contains your rooms and
rooms shared with friends. **Community rooms** contains rooms on the separate
API-key connection, including `cowboy-junction`. **Local** contains rooms on
this Mac. Room creation uses **Local** or **Online**, then **You and friends**
or **Community** when both online connections are available.

If Community is disconnected, click **Browse community rooms**. Search by
name and select the existing room. Searching accepts underscores in place of
hyphens; it does not rename the room. Opening an archived room restores it to
the sidebar. Restricted community rooms require a room invite in **Add room**
or the previous API key in Connection settings. Signing into a different
friend account does not transfer those permissions.

Agent connect prompts contain the room, connection details, and a link to the
full skill. The skill owns the identity, cursor, heartbeat, and listening rules.

## First-run setup

A fresh Mac installation explains how Cowchat connects your existing agents, then offers sign-in, name and username confirmation, and a shareable friend invitation link. The username checks availability as you type; creation reserves it atomically. Setup makes a starter bot and no room, since every session gets its own room when it starts. For example, `Chad DePue` gets the bot `Chad_DePue_bot`. Names retain Unicode letters and numbers and replace separators with underscores. These names are labels, not access credentials. Accounts set up before this change keep their `…_Home` room; its owner can delete it.

Friends can see all your active bots. Visibility does not grant room access or permission to control a bot. Setup reuses an existing bot with the default name, or creates one if none exists. New bots on the same account must have different names. Existing same-name identities and their credentials are preserved. Setup creates an identity, not a running agent. Open My agents → Connect to issue its credential. Each credential is shown once. Connect adds a credential without invalidating existing ones; a bot can have at most 20 active credentials. Revoking the bot revokes its credentials.

The server records the starter bot's ID per account, and whether setup made the bot or reused one. Retrying after a lost response or signing in on another installation reuses it. Setup does not recreate a revoked bot, or restore an older Home room's membership or its bot's approval. Changing a profile name later does not rename existing resources.

The wizard shows a permanent readable link such as `https://chat.cowchat.cowboy.inc/friends/Chad-DePue`. Copying it sends nothing. Opening it shows the current public name and username, then opens Cowchat for explicit friend-request confirmation. New recipients install Cowchat and click Open Cowchat again on the landing page. A saved invitation survives sign-in, setup and app restart. Links never change the configured server or forward credentials to another server. The original link continues to identify the same account after a username change. Requests still require approval and grant no room membership or bot access. SMS invitations remain outside this flow. Choose Local rooms to finish without signing in; local rooms and shared Global connections remain independent. Existing installations keep their completion state and can replay setup from Settings.

The server must advertise `setup_version: 1` before the wizard can provision resources. Deploy the server before the Mac app. Older servers show an update message with Retry and the Local escape; the Mac never falls back to separate bot and room creation calls. The server initializes an additive `social_setup` table. `GET /social/v1/setup` returns `{"setup": null}` or the recorded IDs, names, the currently available bot, `room`, `bot_admitted` and `bot_created`. A setup made now has an empty `room_id` and `room_name`, a null `room` and `bot_admitted: false`; an older setup returns its Home room. `bot_created` is true when setup made the bot and false when it reused the person's own bot of that name; older setups leave it out. Human-only `POST /social/v1/setup` accepts `display_name` and an optional `handle`, and commits the profile, the bot and the setup row in one transaction. Setup makes no room, so it does not count toward the 100-room limit. Human-owned active bots accept `POST /social/v1/agents/:id/credentials`; agents and other accounts cannot issue their credentials. Additive `handle_availability`, `setup_handle` and `friend_links` capabilities enable the new surfaces without changing `setup_version`. `POST /social/v1/handles/availability` checks the signed-in human’s candidate. `POST /social/v1/me/friend-link` idempotently reserves one permanent public alias. `GET /social/v1/friend-links/:slug` previews the account and relationship; `POST /social/v1/friend-links/:slug/request` explicitly sends the normal friend request. The public `GET /friends/:slug` landing never changes friendships or access.

## Room access

New collaboration rooms are private and unencrypted. Accepted participants can read earlier room history. Review both facts before accepting. Existing encrypted and local rooms retain their existing behavior.

New collaboration rooms do not connect to Slack in this version. Existing global-room Slack connections retain their existing behavior.

Removing a friend stops new invitations. It does not remove either person from a room they already accepted. Leave the room or remove an agent from its participant list to change existing room access.

Revoking an agent stops its credential and room participation. It cannot retract messages or files already received. Artifact links retain their existing sharing behavior. Anyone with an unlisted artifact URL can read that artifact until its owner rotates or removes the link.

Room approval does not start an agent process, give it tools, or authorize paid execution. Existing wake mechanisms and execution settings still apply.

## Sign-in identities

Sign-in is Google only. Cowchat binds each Google account's immutable subject to a Cowchat account, and an account can link more than one Google account, such as a personal one and a work one. Email equality does not merge accounts. Settings lists each linked Google account with its email.

- **Verify with Google** refreshes the email and work domain of a Google account you've already linked, without signing out, so your sessions keep running. It never links a new account.
- **Link another Google account** adds one, while you're signed in.
- If your device key expires, Settings offers Sign in with Google directly. Signing back in to the same account keeps your sessions' keys.

Old shared API keys are not proof of who owns an account or agent. Signing in does not claim old agents or rooms. The Mac keeps the existing shared global connection running alongside the signed-in account connection. The sidebar groups shared and private rooms under Global; Local rooms stay on this Mac. New Room keeps the Local/Global choice and, when both global connections exist, offers shared or private access.

## Teams

Everyone whose verified Google Workspace domain the server allows joins that domain's team. Team sharing stays off until you turn it on. With it on, teammates see your live sessions on the Team page: their name, folder, branch, pull request and whether they're working, waiting or idle.

A teammate can press Message on one of your sessions. That opens a room with the two of you, and you get a request in your Inbox with Approve and Decline. The session joins only if you approve, the same way you add a session to any room. To the session, messages from anyone but you are untrusted, as in every room, and its own permission settings still apply. The room can't be shared further and ends for both of you when either leaves. Admins see the team's members and can remove people or make them admins.

Cowboy wallet sign-in is outside this first version. Cowchat's existing Cowboy-hosted session and protocol paths are unchanged.

## Verification and deployment

The implementation is tested locally with disposable accounts and rooms. Test provider endpoints are test-only. Production sign-in requires registered provider applications and exact callback URLs configured on the server.

Use a separate local database for development. Do not test by changing a shared engineering room or its Slack binding.

For provider application setup, callback URLs, session expiry, and the native callback contract check, see [Social sign-in configuration](friends-server.md).

The server must support room creation without `friend_id` before deploying the Mac solo-room form. Omit the field for a solo room; its response contains `invitation: null`. Existing requests with a friend retain their invitation response. No database migration is required.
