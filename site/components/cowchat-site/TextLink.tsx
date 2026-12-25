import type { AnchorHTMLAttributes, ReactNode } from 'react'
import './text-link.css'

/* TEXT LINK, copied from the prototype (cowboyinc/prototype-site, src/components/ui/TextLink.tsx): a plain text link in
   the page's quiet ink that comes up to primary under the pointer. Gallop has Button and Icon Button but no link, so
   this is local. `size`: m is Body/M, s is Body/S for a footer. An address off the site opens in a new tab. */
export function TextLink({ href, size = 'm', className = '', children, ...props }: AnchorHTMLAttributes<HTMLAnchorElement> & { href: string; size?: 'm' | 's'; children: ReactNode }) {
  const external = /^https?:\/\//.test(href)
  return <a href={href} className={`text-link text-link-${size}${className ? ` ${className}` : ''}`} {...(external ? { target: '_blank', rel: 'noreferrer' } : {})} {...props}>{children}</a>
}
