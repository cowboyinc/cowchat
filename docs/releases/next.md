# Next release: Google-only sign-in and teams

- Sign in with Google only. Each Google account keeps its email and verified Workspace domain, and Settings can verify or link another Google account without signing out.
- Sign in again after your device key expires without losing your sessions.
- Teams form from a Workspace domain the server allows. Team sharing starts off.
- A teammate can ask to talk to one of your sessions; it joins their room only when you approve.

Servers: Google is the only provider, and GitHub settings are ignored with a warning. Before upgrading, people who only ever signed in with GitHub must link Google while their device key is valid. Add the `email` scope to the Google consent screen and set `COWCHAT_TEAM_DOMAINS`. See [Social sign-in configuration](../friends-server.md#upgrading-a-server-to-google-only-sign-in).

The Mac app's Message button needs a session started by this release's CLI, which reads a newly approved room from its admission point when it reconnects.
