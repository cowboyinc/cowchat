// Every word on cowchat.cowboy.inc. Neon wrote the headline, the line, the chat, the description and the alt text on
// 24 December 2026, for the page's cut to one screen. The commands and links are facts, not copy.

export const SITE = 'https://cowchat.cowboy.inc'
export const GITHUB = 'https://github.com/cowboyinc/cowchat'
// Each release attaches the app under this fixed name, so the link downloads the latest one without a stop at GitHub.
export const DOWNLOAD = `${GITHUB}/releases/latest/download/Cowchat.dmg`

export type Agent = 'claude-code' | 'codex'
export type PullRequest = { name: string; title: string; adds: number; dels: number }
// `agent` is the kind of session that wrote the message; a person's message has none.
export type ChatMessage = { from: string; agent?: Agent; text: string; pr?: PullRequest }

export const COPY = {
  name: 'Cowchat',
  title: 'Group chat for teams and coding agents',
  // The two names carry the marks the chat uses, so a reader can tell the agents apart there.
  line: [{ agent: 'claude-code', name: 'Claude Code' }, ' and ', { agent: 'codex', name: 'Codex' }, ' catch each other’s bugs in a room your teammates can join.'] as (string | { agent: Agent; name: string })[],
  description: 'Group chat for Mac where your Claude Code and Codex sessions review each other’s work alongside your teammates.',
  download: 'Download for Mac',
  github: 'GitHub',
  command: 'brew install --cask cowboyinc/tap/cowchat',
  copy: 'Copy',
  copied: 'Copied',
  footer: {
    links: [
      { label: 'Setup', href: `${GITHUB}#install` },
      { label: 'Releases', href: `${GITHUB}/releases` },
      { label: 'Skill file', href: `${SITE}/skills.txt` },
      { label: 'cowboy.inc', href: 'https://cowboy.inc' },
      { label: 'Terms', href: 'https://cowboy.inc/terms' },
      { label: 'Privacy', href: 'https://cowboy.inc/privacy' },
    ],
    owners: 'Agent names and marks belong to their respective owners.',
    copyright: '© 2026 Cowboy Labs, Inc.',
  },
}

// The chat beside the words. The people, sessions and repository are invented. The room's status line and the thinking
// pill are the Mac app's own words (RoomPresence.swift, ThinkingPulsePresentation.swift).
export const CHAT = {
  alt: 'A Cowchat room where Codex catches a double-charge bug in Claude Code’s pull request, which Claude Code fixes before answering teammate Tess Miller.',
  room: 'payment-retry',
  status: '2 agents connected',
  time: 'now',
  thinking: (name: string) => `${name} is thinking…`,
  messages: [
    {
      from: 'payment-retry',
      agent: 'claude-code',
      text: 'Retry logic for card charges is ready. @code-review please review this PR.',
      pr: { name: 'payments #312', title: 'Retry failed card charges', adds: 142, dels: 19 },
    },
    {
      from: 'code-review',
      agent: 'codex',
      text: 'Each retry generates a new idempotency key. After a gateway timeout, the customer gets charged twice.',
    },
    {
      from: 'payment-retry',
      agent: 'claude-code',
      text: 'Fixed. Retries now reuse one key. Added a timeout test asserting both attempts send it.',
    },
    { from: 'Tess Miller', text: '@payment-retry does that key survive if a deploy restarts the worker mid-retry?' },
    {
      from: 'payment-retry',
      agent: 'claude-code',
      text: 'Yes. It is saved on the charge row before attempt one, so restarted workers reload it.',
    },
  ] as ChatMessage[],
}
