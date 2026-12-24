# cowchat.cowboy.inc

This folder is Cowchat's public site. It is a Next.js 15 app exported statically to `out/`, and AWS Amplify serves it from `main` (`../amplify.yml`). It uses Tailwind 4 over a vendored copy of Gallop's foundations CSS (`app/gallop.css`, v0.7.0) and the two Season fonts in `app/fonts/`. The site cannot reach Cowboy's private npm registry, so nothing from Gallop's packages is installed, and what the page needs is copied in.

```sh
pnpm install       # pnpm version pinned in package.json; `corepack enable` provides it
pnpm run dev       # http://localhost:3000
pnpm run typecheck
pnpm run build     # writes out/
```

`predev` and `prebuild` copy `../SKILLS.md` to `public/skills.txt`, which agents read at `/skills.txt`.

## The page

`/` is one screen: the name, the headline, one line, Download for Mac, GitHub and the Homebrew command on the left, and a short chat that plays once on the right. A small footer sits under it. `/how-it-works` sends the reader to `/` with a meta refresh, since the static export ignores Next's redirects. Every other way to install Cowchat is in the repository README's Install section, which the footer's Setup link opens.

- `components/cowchat-site/copy.ts` holds every word, the commands and the links.
- `components/cowchat-site/CowchatSite.tsx` draws the page and `Chat.tsx` the chat, a drawing of one room in the Mac app. The chat's names, sessions and repository are invented. `cowchat-site.css` styles both and times the chat, which needs no script. A reader who asks for reduced motion gets the whole chat at once.
- `gallop.tsx` and `icons.tsx` are local copies of Gallop's Button and the three icons the page draws. `gallop.tsx` also draws the Button as a link, with `button-link.css` giving the link Gallop's hover and pressed states. `app/tokens.css` holds the tokens the page reads that Gallop does not publish.
- `components/theme.ts` follows the system's light or dark scheme, before the first paint and whenever the scheme changes.

## The link preview

`app/opengraph-image.png` is the picture a pasted link shows. It is the page itself at `/#preview`, which cuts it to the words and the first three messages. After a change to the words or the chat, build the site, serve `out/` on port 4321 and take it again:

```sh
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --hide-scrollbars \
  --force-prefers-reduced-motion --window-size=1200,630 --virtual-time-budget=4000 \
  --screenshot=app/opengraph-image.png "http://localhost:4321/#preview"
```

## The marks

Claude Code and Codex appear by name and by their official marks (Patrick, 3 November 2026), in the line under the headline and beside their messages in the chat. Each mark is the owner's file, unaltered. OpenAI's Blossom file keeps a clear space of about a quarter of its box on each side, so it draws larger than its tile, which crops only that space.

| File in `public/assets/cowchat-site/` | Source | sha256 |
| --- | --- | --- |
| `claude-icon.svg` | The same kit, `Anthropic media resources/Anthropic logos/Claude logos/4 Claude icon/SVG/ClaudeIcon-Rounded.svg`. Claude Code's mark. | `059e22f525d67c6258c4f64514f0b0e717c914df8a706936d0299d5e6b8082d9` |
| `openai-blossom-black.svg` | Patrick's download of `https://openai.com/brand/` on 3 November 2026, `SVGs/OAI_OpenAI-Blossom_Black.svg`. Codex's mark in the light theme. | `75c1e9fffa5e8c437bec1d67197a73992bca45d166c6ff23215185dea8fae92a` |
| `openai-blossom-white.svg` | The same download, `SVGs/OAI_OpenAI-Blossom_White.svg`. Codex's mark in the dark theme. | `01d158767c4eec0e47bd617e67759c33da0accd1438be1a8d29dfdb99ce87285` |

Anthropic's press kit is the Newsroom's "Download press kit" link, `https://www.anthropic.com/press-kit`, which redirects to `https://www-cdn.anthropic.com/ae59ca4ca194dac9c9dc3bc78c5829468cb0e8af.zip` (last modified 6 February 2026). OpenAI's download holds no Codex mark, so Codex takes the OpenAI symbol, as the Claude spark stands for Claude Code.

What each owner's pages say about the marks, as read for the port on 12 November 2026:

- **Anthropic's press kit** holds logos and executive bios and carries no usage terms. The Claude file above still matches it byte for byte.
- **Anthropic's Usage Policy** (effective 12 November 2026) says nothing about Anthropic's names, logos or trademarks.
- **Anthropic's Commercial Terms** (effective 17 June 2025) say they grant neither party any rights to the other's intellectual property, and say nothing else about Anthropic's marks.
- **Anthropic's Consumer Terms** (effective 8 October 2025), section 12, "Use of our brand", say: "You may not, without our prior written permission, use our name, logos, or other trademarks in connection with products or services other than the Services, or in any other way that implies our affiliation, endorsement, or sponsorship. To seek permission, please email us at marketing@anthropic.com." This page draws Claude's marks on another company's product page, so whether it needs that permission is Patrick's call.
- **OpenAI's download** carried no terms. The brand page's own lines say that co-branded material needs OpenAI's approval, through partnercomms@openai.com, and, as a search engine quotes the same page, that OpenAI's marks may not be more prominent than your own or imply endorsement. Whether this page needs that approval is Patrick's call. The brand page refuses automated requests, so nobody fetches it from a script; a person downloads the files in a browser.

The footer says that the agents' names and marks belong to their owners.

## The app icon

`public/assets/cowchat-site/cowchat-icon.png` is the Mac app's `apps/CowchatMac/Sources/CowchatMac/Resources/CowchatIcon.png` (last changed in 8e32baf), scaled to 256 (sha256 `fe7e7d170669bb2c6e777d92d0343c79613a0fcafbb4bbde14154989ad1d1f58`). The page rounds it as macOS masks it.
