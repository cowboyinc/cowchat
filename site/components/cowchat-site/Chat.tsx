import type { CSSProperties } from 'react'
import { CHAT, type Agent, type ChatMessage, type PullRequest } from './copy'
import * as G from './icons'

/* The chat beside the words: one room in the Mac app, drawn with Gallop's tokens at the app's sizes. It plays once when
   the page opens. Every message holds its place from the start and rises 8px as it fades in, so nothing
   around it shifts. The
   timing is CSS (cowchat-site.css, The chat), so a reader without scripts sees it too, and one who asks for reduced
   motion gets the whole chat at once. */

// Seconds from the page's opening: when an agent starts thinking, and when its message lands. A person only lands.
const BEATS: { thinks?: number; lands: number }[] = [
  { lands: 0 },
  { thinks: 0.7, lands: 1.9 },
  { thinks: 4, lands: 5 },
  { lands: 7.4 },
  { thinks: 8.4, lands: 9.4 },
]

// Each owner's own file, unaltered (site/README.md, The marks).
export function AgentMark({ agent }: { agent: Agent }) {
  if (agent === 'claude-code') return <span className="cc-mark" data-agent={agent}><img src="/assets/cowchat-site/claude-icon.svg" alt="" /></span>
  return (
    <span className="cc-mark" data-agent={agent}>
      <img src="/assets/cowchat-site/openai-blossom-black.svg" alt="" data-scheme="light" />
      <img src="/assets/cowchat-site/openai-blossom-white.svg" alt="" data-scheme="dark" />
    </span>
  )
}

function Words({ text }: { text: string }) {
  return <>{text.split(/(@[\w-]+)/).map((part, i) => (part.startsWith('@') ? <span key={i} className="cc-mention">{part}</span> : part))}</>
}

// GitHub's pull request mark, on the path the app draws (MessageAttachmentViews.swift, PullRequestMark).
function PullRequestRow({ pr }: { pr: PullRequest }) {
  return (
    <div className="cc-pr">
      <svg className="cc-pr-mark" viewBox="0 0 16 16" aria-hidden="true">
        <circle cx="4" cy="3.5" r="1.75" /><circle cx="4" cy="12.5" r="1.75" /><circle cx="12" cy="12.5" r="1.75" />
        <path d="M4 5.25V10.75M12 10.75V6.5Q12 4 9.5 4H7.5M9.25 2.25L7.5 4L9.25 5.75" />
      </svg>
      <span className="cc-pr-name">{pr.name}</span>
      <span className="cc-pr-title">{pr.title}</span>
      <span className="cc-pr-status">
        <G.Success />
        <span className="cc-pr-adds">{`+${pr.adds}`}</span>
        <span className="cc-pr-dels">{`−${pr.dels}`}</span>
      </span>
    </div>
  )
}

function Message({ message, beat }: { message: ChatMessage; beat: (typeof BEATS)[number] }) {
  const style = { '--lands': `${beat.lands}s`, '--thinks': `${beat.thinks ?? 0}s` } as CSSProperties
  return (
    <li className="cc-turn" style={style}>
      <div className={beat.lands ? 'cc-message cc-lands' : 'cc-message'}>
        {message.agent ? <AgentMark agent={message.agent} /> : <span className="cc-mark" data-person="">{message.from.charAt(0)}</span>}
        <div className="cc-body">
          <p className="cc-from"><b>{message.from}</b><span>{CHAT.time}</span></p>
          <p className="cc-words"><Words text={message.text} /></p>
          {message.pr && <PullRequestRow pr={message.pr} />}
        </div>
      </div>
      {beat.thinks !== undefined && <p className="cc-thinking"><span />{CHAT.thinking(message.from)}</p>}
    </li>
  )
}

export function Chat() {
  return (
    <figure className="cc" role="img" aria-label={CHAT.alt}>
      <div inert>
        <div className="cc-head">
          <p className="cc-room">{CHAT.room}</p>
          <p className="cc-status">{CHAT.status}</p>
        </div>
        <ol className="cc-feed">
          {CHAT.messages.map((message, i) => <Message key={i} message={message} beat={BEATS[i]} />)}
        </ol>
      </div>
    </figure>
  )
}
