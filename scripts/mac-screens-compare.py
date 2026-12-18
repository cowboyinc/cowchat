#!/usr/bin/env python3
"""Lays each screen the Mac redesign changed side by side: the approved design from the prototype's tour, the base
capture from before the redesign, and this branch's capture. It reads PNG files and manifest.md from disk and writes
one PNG per screen and an index.html; it launches nothing.

    python3 scripts/mac-screens-compare.py               # every changed screen
    python3 scripts/mac-screens-compare.py --all         # every screen either capture run holds
    python3 scripts/mac-screens-compare.py scenes        # the scene list for the prototype's light tour
    python3 scripts/mac-screens-compare.py scenes --dark # and for its dark tour

The folders, each a flag:

    --approved       target/proto-approved        the prototype's tour, light (NN-scene-<id>.png)
    --approved-dark  target/proto-approved-dark   the same tour in dark mode, for the dark captures
    --base           ../mac-ui-audit/target/mac-screens-final, the captures before the redesign
    --branch         target/mac-screens-redesign  this branch's captures from scripts/mac-screens.py
    --out            target/mac-screens-compare   where the PNGs and index.html go

Relative paths are taken from this worktree. Captures are matched by name without their number, since the two runs
number them differently. A screen with no approved design is compared with the nearest approved screens its plan task
names (docs/plans/mac-redesign.md); a screen the redesign removed has no branch capture.
"""
from __future__ import annotations

import argparse
import html
import sys
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


@dataclass
class Screen:
    slug: str  # the capture's name in scripts/mac-screens.py, without its number
    change: str  # what changed it, by plan item
    scenes: list[str] = field(default_factory=list)  # prototype scenes to compare with (approved.md)
    changed: bool = True
    removed: bool = False
    nearest: bool = False  # the scenes are the nearest approved screens, since this one had no approved design


SETTINGS_FROM = ["settings-account", "settings-agents"]  # D5 draws Settings from the approved Account and Agents pages

SCREENS = [
    Screen("first-run-sign-in", "Unchanged", ["signed-out"], changed=False),
    Screen("first-run-waiting-for-browser", "Unchanged", ["signing-in"], changed=False),
    Screen("first-run-name", "Unchanged", ["setup-name"], changed=False),
    Screen("first-run-agents", "B3: Codex's meta line; B4: Skip with nothing connected", ["setup-agents"]),
    Screen("first-run-codex-confirm", "B3: the Start Codex service? dialog is gone", removed=True),
    Screen("first-run-agents-connected", "B3: Codex reads Connected after Connect", ["setup-agents"]),
    Screen("first-run-waiting-for-session", "B4: Start a session, its one line, and Skip", ["setup-waiting"]),
    Screen("first-run-done-session-room", "B5: first run ends on the session's room", ["setup-first-session"]),
    Screen("inbox-empty", "A1, B6: no Home room or General; E1: the empty lobby sits last", ["inbox-empty"]),
    Screen("inbox", "C2: the mention line; A1, B6, E1: the sidebar", ["inbox"]),
    Screen("session-room", "C1, A2: names in the header and name lines; C3: the session's avatar",
           ["session-working"]),
    Screen("session-room-all-messages", "C1: names; C3: the fold control, inline code and the pull request",
           ["finished-work"]),
    Screen("shared-room", "C1, A2: names; C4: the faded feed top", ["district"]),
    Screen("shared-room-narrow", "C4: the feed stays at its end when the window narrows", ["district"]),
    Screen("shared-room-all-messages", "C1: names; C3: the chart's frame and one Codex mark; plan F: #126",
           ["junction-all"]),
    Screen("empty-room", "Unchanged", ["empty-account-room"], changed=False),
    Screen("add-person", "Unchanged", ["add-person"], changed=False),
    Screen("room-participants", "D2: People… drawn from Add person and the Join sheet", ["add-person", "inbox-join"],
           nearest=True),
    Screen("invites", "D3: Invites drawn from Join with invite code and the bot key sheet", ["join-code"],
           nearest=True),
    Screen("new-room", "D8: the people area fits its rows", ["new-room"]),
    Screen("friends", "D8: no group head over a single group", ["friends"]),
    Screen("team", "A3 and plan F: Ryan's #126 from a shared room", ["team"]),
    Screen("settings-account", "D1: Done; D5: no subtitles; D8: nothing focused", ["settings-account"]),
    Screen("settings-connection", "D5: one card of rows", SETTINGS_FROM, nearest=True),
    Screen("settings-agents", "B3: Codex Connected; D4: no setup bot; D5", ["settings-agents"]),
    Screen("settings-theme", "D5: tick rows", SETTINGS_FROM, nearest=True),
    Screen("settings-roomicons", "D7: the page is gone", removed=True),
    Screen("settings-notifications", "D5: one card of switches, with Messages for you", SETTINGS_FROM, nearest=True),
    Screen("settings-updates", "D5: the version with Check, then the switches", SETTINGS_FROM, nearest=True),
    Screen("settings-whatsnew", "D6: the page is gone", removed=True),
    Screen("whats-new", "D6: What's New is gone", removed=True),
    Screen("settings-agents-new-bot", "D4: New bot opens empty", ["settings-agents"]),
    Screen("dark-inbox", "As the Inbox, in dark mode", ["inbox"]),
    Screen("dark-session-room", "As the session room, in dark mode", ["session-working"]),
    Screen("dark-shared-room", "C3: the chart's frame in dark mode", ["junction-all"]),
    Screen("dark-friends", "As Friends, in dark mode", ["friends"]),
    Screen("dark-team", "As Team, in dark mode", ["team"]),
    Screen("dark-new-room", "As New room, in dark mode", ["new-room"]),
    Screen("dark-settings-account", "As Settings, Account, in dark mode", ["settings-account"]),
    Screen("disconnected-account", "E2: account rooms keep their icons, and an Offline row under Team", ["offline"]),
    Screen("disconnected-both", "E2: the Offline row with This Mac down too", ["offline"]),
    Screen("settings-connection-api-key", "D5: the API key row Connected, with Disconnect", SETTINGS_FROM,
           nearest=True),
    Screen("join-with-code", "Unchanged", ["join-code"], changed=False),
]


def is_dark(slug: str) -> bool:
    return slug.startswith("dark-")


def tour_scenes(dark: bool) -> list[str]:
    """The prototype scenes the tour must write, in first-use order, for the light or the dark tour."""
    names: list[str] = []
    for screen in SCREENS:
        if is_dark(screen.slug) == dark:
            names += [scene for scene in screen.scenes if scene not in names]
    return names


def capture_slug(name: str) -> str:
    number, separator, slug = Path(name).stem.partition("-")
    return slug if separator and number.isdecimal() else ""


def captures(folder: Path) -> dict[str, Path]:
    """A capture folder's PNGs by name without their number."""
    return {slug: path for path in sorted(folder.glob("*.png")) if (slug := capture_slug(path.name))}


def tour_images(folder: Path) -> dict[str, Path]:
    """A tour folder's scene images by scene id; the tour names them NN-scene-<id>.png."""
    return {slug.removeprefix("scene-"): path for slug, path in captures(folder).items() if slug.startswith("scene-")}


def manifest_notes(folder: Path) -> dict[str, list[str]]:
    """The Expected and Noticed lines mac-screens.py wrote for each capture, by name without its number."""
    notes: dict[str, list[str]] = {}
    manifest = folder / "manifest.md"
    if not manifest.is_file():
        return notes
    slug = None
    for line in manifest.read_text().splitlines():
        if line.startswith("## ") and line.endswith(".png"):
            slug = capture_slug(line[3:])
        elif slug and line.startswith(("- Expected: ", "- Noticed: ")):
            notes.setdefault(slug, []).append(line[2:])
    return notes


# MARK: Drawing

def font(size: int):
    from PIL import ImageFont
    for path in ("/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc"):
        try:
            return ImageFont.truetype(path, size)
        except OSError:
            continue
    return ImageFont.load_default(size)


PANEL_HEIGHT = 740  # points: the captures are 1480 pixels tall at 2x
PLACEHOLDER_WIDTH = 1080
GAP = 24
LABEL = 40
TITLE = 72
INK = (29, 25, 22)
FAINT = (114, 103, 95)
PAPER = (249, 247, 245)
EMPTY = (235, 229, 223)


def panel(path: Path | None, missing: str):
    """One column: the image scaled to the panel height, or a placeholder saying why there is none."""
    from PIL import Image, ImageDraw
    if path is not None:
        image = Image.open(path).convert("RGB")
        width = round(image.width * PANEL_HEIGHT / image.height)
        return image.resize((width, PANEL_HEIGHT), Image.LANCZOS)
    image = Image.new("RGB", (PLACEHOLDER_WIDTH, PANEL_HEIGHT), EMPTY)
    draw = ImageDraw.Draw(image)
    text = font(26)
    box = draw.textbbox((0, 0), missing, font=text)
    draw.text(((PLACEHOLDER_WIDTH - box[2]) / 2, (PANEL_HEIGHT - box[3]) / 2), missing, font=text, fill=FAINT)
    return image


def compose(title: str, columns: list[tuple[str, object]], out: Path) -> None:
    from PIL import Image, ImageDraw
    width = sum(image.width for _, image in columns) + GAP * (len(columns) + 1)
    sheet = Image.new("RGB", (width, TITLE + LABEL + PANEL_HEIGHT + GAP), PAPER)
    draw = ImageDraw.Draw(sheet)
    draw.text((GAP, 22), title, font=font(30), fill=INK)
    x = GAP
    for label, image in columns:
        draw.text((x, TITLE + 6), label, font=font(22), fill=FAINT)
        sheet.paste(image, (x, TITLE + LABEL))
        x += image.width + GAP
    sheet.save(out)


# MARK: Main

def resolve(value: str) -> Path:
    return (ROOT / value).resolve()


def compare(args: argparse.Namespace) -> int:
    try:
        import PIL  # noqa: F401
    except ImportError:
        print("This needs Pillow: python3 -m pip install Pillow", file=sys.stderr)
        return 2
    approved, approved_dark = tour_images(resolve(args.approved)), tour_images(resolve(args.approved_dark))
    base_folder, branch_folder = resolve(args.base), resolve(args.branch)
    base, branch = captures(base_folder), captures(branch_folder)
    notes = manifest_notes(branch_folder)
    out = resolve(args.out)
    out.mkdir(parents=True, exist_ok=True)

    screens = [screen for screen in SCREENS if args.all or screen.changed]
    if args.all:
        known = {screen.slug for screen in SCREENS}
        extra = [slug for slug in list(branch) + list(base) if slug not in known]
        screens += [Screen(slug, "Not in this script's list", changed=False) for slug in dict.fromkeys(extra)]

    written, gaps = [], []
    for number, screen in enumerate(screens, 1):
        tour = approved_dark if is_dark(screen.slug) else approved
        columns = []
        for scene in screen.scenes or [None]:
            if scene is None:
                columns.append(("Approved", panel(None, "No approved design")))
                continue
            label = f"{'Nearest approved' if screen.nearest else 'Approved'}: scene {scene}"
            if is_dark(screen.slug):
                label += ", dark"
            columns.append((label, panel(tour.get(scene), "Not in the tour's folder")))
            if scene not in tour:
                gaps.append(f"{screen.slug}: no image for scene {scene}{' (dark)' if is_dark(screen.slug) else ''}")
        before, after = base.get(screen.slug), branch.get(screen.slug)
        columns.append((f"Base: {before.name}" if before else "Base", panel(before, "Not captured")))
        columns.append((f"This branch: {after.name}" if after else "This branch",
                        panel(after, "Removed by the redesign" if screen.removed else "Not captured")))
        if before is None:
            gaps.append(f"{screen.slug}: no base capture in {base_folder}")
        if after is None and not screen.removed:
            gaps.append(f"{screen.slug}: no capture in {branch_folder}")
        name = f"{number:02d}-{screen.slug}.png"
        compose(f"{screen.slug}: {screen.change}", columns, out / name)
        written.append((name, screen))

    rows = []
    for name, screen in written:
        lines = "".join(f"<li>{html.escape(line)}</li>" for line in notes.get(screen.slug, []))
        rows.append(f'<section><h2>{html.escape(screen.slug)}</h2><p>{html.escape(screen.change)}</p>'
                    f'{f"<ul>{lines}</ul>" if lines else ""}<a href="{name}"><img src="{name}" alt=""></a></section>')
    (out / "index.html").write_text(
        "<!doctype html><meta charset=utf-8><title>Mac redesign comparison</title><style>"
        "body{font:15px -apple-system,sans-serif;margin:24px;background:#F9F7F5;color:#1D1916}"
        "img{width:100%;border:1px solid #D9CFC4}section{margin-bottom:48px}h2{margin:0 0 4px}p{margin:0 0 8px}"
        "</style><h1>Mac redesign: approved, base, this branch</h1>"
        f"<p>Approved from {html.escape(str(resolve(args.approved)))} and "
        f"{html.escape(str(resolve(args.approved_dark)))}; base from {html.escape(str(base_folder))}; this branch "
        f"from {html.escape(str(branch_folder))}.</p>"
        + "".join(rows))
    print(f"Wrote {len(written)} comparisons and index.html to {out}")
    for gap in gaps:
        print(f"missing: {gap}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", nargs="?", choices=["compare", "scenes"], default="compare")
    parser.add_argument("--all", action="store_true", help="every screen either run captured, changed or not")
    parser.add_argument("--dark", action="store_true", help="with scenes: the dark tour's list")
    parser.add_argument("--approved", default="target/proto-approved")
    parser.add_argument("--approved-dark", default="target/proto-approved-dark")
    parser.add_argument("--base", default="../mac-ui-audit/target/mac-screens-final")
    parser.add_argument("--branch", default="target/mac-screens-redesign")
    parser.add_argument("--out", default="target/mac-screens-compare")
    args = parser.parse_args()
    if args.what == "scenes":
        print(",".join(tour_scenes(args.dark)))
        return 0
    return compare(args)


if __name__ == "__main__":
    sys.exit(main())
