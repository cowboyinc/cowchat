'use client'
import { useEffect, useLayoutEffect, useRef, useState } from 'react'
import { applyTheme, subscribeSystem } from '../theme'
import { AgentMark, Chat } from './Chat'
import { COPY, DOWNLOAD, GITHUB } from './copy'
import { Button, ButtonLink } from './gallop'
import * as G from './icons'
import { TextLink } from './TextLink'
import './cowchat-site.css'

/* cowchat.cowboy.inc: one screen and a footer (site/README.md). The words and the ways to get Cowchat are on the left,
   and a chat that plays once is on the right. A narrow window puts the chat under the words. */

// Copy reads Copied only once the clipboard holds the command. Where the browser refuses, the command is selected for
// the reader to copy by hand and the button keeps reading Copy.
function Command({ command }: { command: string }) {
  const code = useRef<HTMLElement>(null)
  const [copied, setCopied] = useState(false)
  useEffect(() => {
    if (!copied) return
    const timer = window.setTimeout(() => setCopied(false), 1600)
    return () => window.clearTimeout(timer)
  }, [copied])
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(command)
      setCopied(true)
    } catch {
      if (code.current) window.getSelection()?.selectAllChildren(code.current)
    }
  }
  return (
    <div className="cs-command">
      <code ref={code}>{command}</code>
      <Button variant="secondary" size="s" iconBefore={copied ? <G.Checkmark /> : <G.Copy />} onClick={copy}>
        {/* Both labels share one cell, so the button keeps its width when Copy turns to Copied. */}
        <span className="cs-copy">
          <span aria-hidden={copied || undefined} data-on={!copied || undefined}>{COPY.copy}</span>
          <span aria-hidden={!copied || undefined} data-on={copied || undefined}>{COPY.copied}</span>
        </span>
      </Button>
    </div>
  )
}

export function CowchatSite() {
  // The layout's script sets the scheme before the first paint; this keeps it in step while the page is open.
  useLayoutEffect(() => {
    applyTheme()
    return subscribeSystem(() => applyTheme())
  }, [])

  return (
    <div id="preview" className="cs">
      <main className="cs-main">
        <div className="cs-words">
          <p className="cs-brand"><img src="/assets/cowchat-site/cowchat-icon.png" width={56} height={56} alt="" />{COPY.name}</p>
          <h1>{COPY.title}</h1>
          <p className="cs-line">
            {COPY.line.map((part) => (typeof part === 'string' ? part : <span key={part.agent} className="cs-agent"><AgentMark agent={part.agent} />{part.name}</span>))}
          </p>
          <div className="cs-actions">
            <ButtonLink href={DOWNLOAD}>{COPY.download}</ButtonLink>
            <ButtonLink variant="secondary" href={GITHUB}>{COPY.github}</ButtonLink>
          </div>
          <Command command={COPY.command} />
        </div>
        <Chat />
      </main>
      <footer className="cs-foot">
        <p>{COPY.footer.copyright} {COPY.footer.owners}</p>
        <nav>{COPY.footer.links.map(({ label, href }) => <TextLink key={label} href={href} size="s">{label}</TextLink>)}</nav>
      </footer>
    </div>
  )
}
