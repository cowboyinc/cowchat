# Social sign-in configuration

Social accounts run only in the standalone SQLite server with authentication enabled. Cowboy broker mode and `--no-auth` do not enable social APIs. Existing local keys and room grants keep their existing behavior.

Configure the server process with an HTTPS origin and a Google OAuth client. Google is the only sign-in provider.

```text
COWCHAT_SOCIAL_PUBLIC_ORIGIN=https://chat.cowchat.cowboy.inc
COWCHAT_GOOGLE_CLIENT_ID=<Google web OAuth client ID>
COWCHAT_GOOGLE_CLIENT_SECRET=<Google web OAuth secret>
COWCHAT_TEAM_DOMAINS=<comma-separated Workspace domains that may form teams>
```

If `COWCHAT_GITHUB_CLIENT_ID` or `COWCHAT_GITHUB_CLIENT_SECRET` is still set, the server logs one warning at start and ignores them.

Register this exact redirect URL with Google. The origin is configured by the operator. Incoming Host and forwarded headers cannot change OAuth redirects.

```text
https://chat.cowchat.cowboy.inc/auth/social/google/callback
```

The Google client must be External, so personal Google accounts can still sign in, and its consent screen must include the `email` scope. Sign-in asks for `openid email profile` and reads `email`, `email_verified` and `hd` from Google's OpenID userinfo after the tokeninfo check below.

Keep secrets in the service environment with restrictive permissions. Do not commit them. The server never stores provider access tokens. Google access tokens are checked against tokeninfo for the configured client audience and positive lifetime before userinfo is accepted. Provider HTTP redirects are disabled.

The native app opens an ephemeral loopback listener before starting sign-in. Start supplies its port and a SHA-256 PKCE challenge. The provider callback redirects a single-use completion code to `http://127.0.0.1:<port>/cowchat/oauth`. Exchange requires that code and the original verifier. A remote initiator who sends their authorization URL to another person cannot poll out the other person's credential. Linking identities commits only after the native exchange succeeds. Email addresses never merge accounts.

Each Google identity keeps its email and, when Google vouches for it, its Workspace domain. The domain is stored only when `email_verified` is true, `hd` is present and the email ends in `@` plus `hd`, compared case-insensitively. Each sign-in, link or Verify refreshes only the identity it used. Verify with Google (`POST /auth/social/verify/start` with the device key) refreshes an identity the account already has and never links a new one; an identity the account doesn't have is refused with `identity_not_linked`.

Device sessions expire after 30 days. Agent credentials expire after 365 days. Explicit logout and agent revocation invalidate active delivery and reconnect authorization. All social bearer credentials have the reserved `csoc_` prefix and are stored as SHA-256 digests. Invalid or revoked credentials cannot fall back to legacy key, local, public-room, or `--no-auth` access.

Friendship does not grant room access. Each v1 collaboration room has exactly its creator and one invited friend. The invited person chooses their own agents. Agent access is assigned to an immutable server-created ID and requires both owner membership and that exact room admission. Another device or sibling agent cannot assume that ID. Additional people and Slack connections are unavailable in these rooms for v1. Existing approved rooms survive removing a friendship. Remove an agent admission or leave the room to end its access.

Social credentials cannot create legacy rooms, redeem or mint legacy invites, or create webhook and actor subscriptions. Room metadata, messages, history, blobs, artifacts, live delivery, and reconnect delivery use managed-room authority before legacy visibility. Account-owned agent credentials cannot approve friendship or room invitations.

OAuth attempts expire after ten minutes. Pending attempts are capped at 20 per source and 1000 globally. The existing proxy-aware session limiter also limits sign-in starts. Each account can have up to 100 active agents, 100 pending outbound friend requests, and 100 owned collaboration rooms. These limits bound the initial implementation; deployment still needs normal upstream HTTP rate limiting.

## Check the native callback contract

On macOS, run `scripts/test-social-contract.sh` from the repository root. It runs the real HTTP OAuth tests, captures their server-generated callback URL, and passes that URL through the Mac's production callback parser. The test also rejects a callback for another request. All provider accounts and credentials in this check are disposable local fixtures.

## Teams

A team forms from one Workspace domain listed in `COWCHAT_TEAM_DOMAINS`; other domains get no team. An account is on the domain while one of its Google identities holds that verified domain and has signed in or verified within the last 30 days. The session expiry sweep removes people whose 30 days have run out.

`POST /social/v1/teams` with `{"name":"…","domain":"…"}` makes the team for an allowed domain the caller is on, makes the caller its admin, and adds every account already on that domain. After that, people join when they sign in or verify. Joining leaves Team sharing off. Admins can make members admins, remove and later readmit people, and rename the team. A member who leaves stays out until they rejoin.

A teammate can ask to talk to a session whose owner has sharing on. The server opens a room with the two of them; the session joins only when the owner approves, through the same admission used for any room. Until then nobody can post. The room can't be shared further, ends for both when either person leaves, and is deleted 7 days after its session ends or after a request nobody answered.

## Upgrading a server to Google-only sign-in

1. Add the `email` scope to the Google consent screen, keep the client External, and set `COWCHAT_TEAM_DOMAINS`.
2. Remove the GitHub settings. Accounts that only ever signed in with GitHub must link Google while their device key is still valid (30 days); after that they can't be reached.
3. After the deploy, sign in and use Verify with Google once, then create the team with `POST /social/v1/teams`. Everyone else verifies once to record their domain and join.
4. Check that two accounts on the domain land in one team and a personal account lands in none.

