# Headroom product page copy

Draft copy for a Headroom product website or GitHub social card. Images live
in this folder; the app icon comes from `Resources/Headroom.png`, so a new
icon only needs that file (and `scripts/build-icon.sh`) replaced.

## Hero

**How much room does your Mac have left?**

Headroom shows memory pressure and free disk space in your Mac's notch or
menu bar. One click shows which apps use the most memory, lets you quit them
safely, and charts the last 24 hours.

[Download for macOS] · `brew install --cask il-figlio/tap/headroom`

Free and open source · macOS 13 or later · Apple silicon and Intel ·
Signed and notarized

Image: `docs/scene-laptop.png` (notch) or `docs/scene-desktop.png` (menu bar).

## Three reasons to install it

**See pressure, not just usage.** Headroom reads memory pressure straight
from the kernel, the same signal macOS uses, so "Elevated" means your Mac is
actually working to find room, not just that RAM is full.

**Quit the right app, safely.** An app's memory includes the
helper processes Headroom can link to it, and the rest is shown as System
and other. Quit lets the app
ask you to save; Force Quit asks you first. Headroom never quits or deletes
anything on its own.

**Know before the disk fills.** After a few hours of history, Headroom shows
how fast your disk is filling and roughly how many days are left.

## For people who code with AI agents

Turn on **Limits** to see your Codex and Claude plan windows next to memory
and disk, including separate Personal and Work accounts through Ante. Turn on
**Agents** to see running coding-agent sessions, their memory, and today's
tokens and estimated spend. Both are off until you turn them on.

Image: `docs/panel-tour.gif`.

## Private by design

No account, no analytics, no telemetry. History stays on your Mac for 30
days. Headroom reuses sign-in files your tools already saved, never reads the
login Keychain, and never refreshes, writes, or copies a token. The only
network requests are update checks and, if you turn on Limits, your own plan
usage. Link: PRIVACY.md.

Image: `docs/settings-tour.gif`.

## Trends

24-hour memory and disk charts, time under pressure, and plain-language
recommendations such as "Disk is filling quickly" or "Watch Chrome's growth".
A largest-folders scan runs only when you press the button.

Image: `docs/trends-v2.png`. Video: `docs/media/headroom-live.mp4`.

## Short descriptions

- **One line:** Memory pressure and free disk space in your Mac's notch or menu bar.
- **App Store style (170 characters):** See memory pressure and free disk space at a glance, find the apps using the most memory, quit them safely, and follow 24-hour trends.
- **GitHub repo description:** A small native macOS monitor for memory pressure, disk space, and coding-plan limits, in the notch or menu bar.
