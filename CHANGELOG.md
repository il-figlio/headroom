# Changelog

All notable changes to Headroom are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and Headroom uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). Versions before
the first public release were private builds and were never published for
download.

## [Unreleased]

### Changed
- New app icon: a white pixel monitor with a green pulse, matching the other
  Roguelite Labs apps. The menu bar mark is unchanged.

## [1.0.0]

### Added
- The app list ends with **System and other**: memory of helpers, menu
  bar apps, and background processes that can't be linked to an app, such as Safari's web
  pages.
- Monitor opens from the notch, menu bar, or Dock. Cards and individual
  accounts expand independently above the app list. In Settings → Limits, choose
  which time windows and model allowances to show for each account.
- Settings → Limits notices Claude Code, Codex, and Ante even when they
  aren't on the app's search path, by checking their usual install places
  and data folders. When Claude Code is installed but its sign-in can't be
  used, it explains why and offers Ante, with its install command ready to
  copy.
- Opened from Downloads or a disk image, Headroom offers to move itself into
  Applications and reopen, so it can update itself. It never replaces a
  different app named Headroom there.
- Settings → General → Colour-blind colours switches the status colours
  to the Okabe–Ito palette. Off by default.

### Changed
- The header shows persistent, directly selectable Monitor, Trends and
  Settings tabs in one full-width segmented row below the title; the
  active tab stays selected on repeat click, so Monitor is always one
  click away.
- The Limits card keeps usage, refresh and row expansion; the sliders
  shortcut is gone and limit configuration lives in Settings.
- The header brand mark and the app icon use the monochrome pulse design
  from the cross-app design review; the menu-bar template glyph is
  unchanged.
- **Memory used** now counts app, wired, and compressed memory without cached
  files. The memory chart can show a step at the time of the update.
- Opening the panel, which hovering over the notch also does, refreshes
  Limits at most once a minute. The refresh button still works right away.
- Added list prices for newer Claude and OpenAI models, and usage without a
  known price is now shown next to every cost.
- Opening Trends or Settings swaps the whole panel below the header for the
  drawer instead of squeezing the cards and the app list under it, so only
  one list scrolls at a time.
- Colour now only says how a reading is doing: green, orange and red.
  Agents are told apart by name, their burn-chart bars are shades of grey,
  and plan-usage and app-memory bars stay grey until they need attention.
- The panel no longer shows detail bubbles on hover. Hovering only
  highlights a row; the numbers that matter are on the card itself, and
  Trends & advice has the full breakdown.
- New app icon: an activity monitor, a cream screen with a live pulse on a
  dark green tile, replacing the white gauge. The menu bar shows the same
  mark in one colour that follows the menu bar's light or dark appearance.
- Limits reads Claude Code's sign-in from the login Keychain only after you
  press **Connect Claude Code…** in Settings → Limits, which replaces the
  default-on **Use Claude Code's Keychain sign-in** setting. macOS could show
  its “wants to use your confidential information” password sheet for a
  background read even though Headroom asked it not to. Now that sheet can
  appear only for the read you start with Connect. Background checks read
  the item only when macOS has already allowed Headroom (Always Allow, in a
  signed build) and otherwise ask you to connect again. Nobody is connected
  by the update; `~/.claude/.credentials.json` and Ante's sign-ins work
  without connecting.
- Agents parses common UTC timestamps faster on Apple Silicon running
  macOS 14 or later, without changing saved timestamps or token totals.
  Intel and macOS 13 use the previous parser.

### Fixed
- Token totals were wrong after more than 2 MB of a transcript was waiting:
  too high for Codex, too low for Claude. The backlog is now read in steps.
- A damaged history database no longer stops recording for good. It is set
  aside, never deleted, and a new one is started.
- Disk scans no longer report growth when one of the two readings was
  partial, and stopping during the last folder no longer saves the scan.
- Pressure spikes shorter than the sampling interval are recorded.
- An agent session is no longer matched to an unrelated program that merely
  has the agent's name in an argument, or to an agent in another folder.
- The Codex card notices a new sign-in without waiting an hour.
- The uninstall steps in the README also remove caches and saved window state.
- Unselected Settings tab labels and the panel's close button now clear
  the 4.5:1 text-contrast floor in light mode (5.01:1, up from 3.84:1);
  dark mode is unchanged, and the active drawer disc stays as it was.
- Opening Trends or Settings no longer lets the cards overlap the chart
  while the panel animates, and the drawer keeps more room for the cards
  on short displays like the MacBook Air.
- Running `--scan`, `--capture`, or `--report` before Headroom was ever
  opened no longer makes the first launch treat a new install as an
  existing one. Before, that launch started with Limits on and showed no
  welcome window.
- The saved Limits readings a build up to 0.8.0 kept in
  `~/Library/Application Support/Headroom` are no longer left there when
  the history move was held up on one launch and finished on the next.
  While the move is held up, turning Limits off deletes that copy too.
- Archiving history now saves a complete SQLite snapshot, including committed
  write-ahead log rows, before clearing the active history. An open reader
  can finish, and a busy writer leaves history unchanged for a later retry.
- An install from before 0.9.0 whose history couldn't move on its first
  launch of this version is no longer treated as a new install, so it keeps
  Limits on and doesn't see the welcome window.
- A folder named `log.md` in `~/Library/Application Support/Headroom` (which
  another app could keep there) always counts as not Headroom's. Before, the
  answer could depend on an unrelated earlier error and hold up the history
  move.
- A Limits reading whose sign-in went away while it was being fetched (for
  example after signing out) is no longer shown or saved.

## [0.9.0] - 2026-11-28

### Added
- A short welcome on first launch explaining what Headroom measures, where
  it lives, and the optional features, plus a Settings window (⌘,) and an
  About panel.
- Public updates: Headroom checks a public, signed update feed and no longer
  needs a GitHub login. The download is a notarized DMG, and later updates
  install in place. By default Headroom checks once a day and downloads and
  installs a signed update by itself; both can be turned off in Settings →
  Updates, and the welcome window says so.
- Hover details across the panel: rest on any row, meter, or tile to see
  exactly what it measures.
- Named Claude accounts from Ante: each signed-in account gets its own row
  in Limits, read through the `ante usage` command. Named accounts need the
  Ante CLI at `~/.ante/bin/ante`; while any exist, they replace the Claude
  Code row.
- Limits can use Claude Code's sign-in from the login Keychain when macOS
  grants Headroom access without a prompt. Turn this off with **Use Claude
  Code's Keychain sign-in** in Settings → Limits.
- Claude's model-specific weekly windows (for example Sonnet or Opus) appear
  alongside the 5-hour and weekly windows when Anthropic reports them.
- When a sign-in changes, Limits notices on its next poll without reading
  the secret to check, even if the previous token still works, so switching
  accounts shows the new account.
- Codex sessions stored in dated folders are now picked up by Agents.

### Changed
- History, the quota cache and the observation log now live in
  `~/Library/Application Support/org.headroom.app`. An unrelated app also
  called Headroom (the `headroom` Homebrew cask) uses
  `~/Library/Application Support/Headroom`, and uninstalling it with `--zap`
  deletes that folder. On first launch Headroom moves its own files out of
  it, the `Archives` folder included, but only when the log there was
  written by this app. An interrupted move is finished on the next launch,
  and the move is skipped while another copy of Headroom is running.
- If that move can't be finished, Headroom still opens. History is off for
  that launch, Settings → History and the Trends window say why and what to
  do, and the move is tried again at the next launch. `--scan`, `--capture`
  and `--report` exit with an error while the move is blocked.
- A `~/Library/Application Support/Headroom` that is a file, or whose
  `log.md` is missing or can't be read, is treated as not Headroom's and
  left alone. A damaged old database is moved as it is, with its `-wal` and
  `-shm` files. A stray `history.sqlite-wal` or `history.sqlite-shm` in the
  new folder with no database beside it is renamed to
  `<name>.orphaned-<timestamp>` and kept.
- The disk consumer scan starts only when you press its button in Trends.
  It no longer starts by itself when you open Trends with results more than
  a day old. The first scan can make macOS ask for access to folders such
  as Desktop, Documents, and Downloads; Headroom works without them and
  labels those folders as partial.
- The fill rate and the days-until-full estimate appear once disk readings
  span at least six hours, and are fitted across all of the window's
  samples, so one large download no longer reads as a daily rate.
- The Agents card's tokens and estimated spend for today count only usage
  from the current local day, not the lifetime total of every session that
  was active today.
- The Claude usage request identifies itself as `Headroom`, like the Codex
  request, instead of as the Claude Code CLI, so Headroom no longer runs
  `claude --version`.
- Sizes pick their unit from their size everywhere: under 1 GB in MB, 1 TB or
  more in TB, daily disk rates included ("205 MB/day"), and the Trends charts
  label their axis in the unit that fits the largest value.
- Disks of 1 TB or more show sizes in TB (for example "1.26 TB free of
  2.00 TB") in the panel, menu bar, Trends, and log.md.
- Limits is opt-in on new installs. While it's off, Headroom reads no
  sign-ins, runs no provider CLI, and makes no usage requests. Existing
  installs keep their current setting.
- With Limits off, Settings no longer looks for sign-ins at all: it doesn't
  check whether one exists and doesn't list Ante account names. Turning
  Limits off also forgets any token held in memory and deletes
  `quota-cache.json`.
- While Limits is on and no sign-in is left (you signed out of the tools, or
  turned off Keychain use and the Keychain item was the only sign-in), the
  Limits card is cleared, `quota-cache.json` is deleted, and any token or
  reading held in memory is forgotten. Turning off **Use Claude Code's
  Keychain sign-in** drops a token read from the Keychain right away.
- Limits usage requests don't follow redirects.
- New app icon: a white gauge on a black tile with its needle near the low
  end.
- Limits is clearer: the most constrained window is shown first, values are
  labeled "% used", and a reading that couldn't be refreshed is dimmed and
  labeled with when it was fetched.
- Agents is off by default. Turn it on from the panel's widget menu. While
  it's off, Headroom does no agent scanning. The welcome window and Settings
  say that it reads local coding-agent transcripts (Claude Code, Codex and
  others).
- The Agents card is built around what's running now: project, agent, and
  the live memory of each agent's processes, then today's tokens and
  estimated spend.
- Agents reads the process list with `/bin/ps` and stops waiting for it
  after a time limit.
- Limits never refreshes, writes, or copies provider credentials and never
  asks for Keychain permission. When a sign-in expires, the provider's own
  app or CLI renews it.
- Faster and lighter: memory and disk readings appear before slower history
  and agent work, quiet agent rescans and history writes are several times
  faster, and the `log.md` report is rewritten at most every 15 minutes (or
  when you open it) instead of every minute.

### Removed
- Headroom no longer reads the early prototype's `org.memoryline.app`
  preferences.

### Fixed
- Token counts from agent transcripts are accurate when a line is still
  being written, a read fails, or the file grows during a read. Previously
  such lines could be skipped or counted twice.
- A replaced or restored transcript is no longer counted twice.
- Codex token totals no longer count cached input and reasoning output
  twice.
- A Claude Code message that appears on several transcript lines, or is
  copied into a resumed session's transcript, is counted once while
  Headroom keeps running. Headroom remembers only the most recent 20,000
  responses, in memory, so a copy that arrives after a relaunch, or after
  20,000 newer responses, is counted again.
- Opus 4 and 4.1 usage is shown as unpriced instead of being priced at
  the Opus 4.5 rate.
- Samples, events, hourly agent totals, and agent session rows older than
  30 days are pruned whenever the database is opened, not only while
  recording. With Headroom left running, hourly agent totals and agent
  session rows are also pruned once a day while it records history, even
  with Agents off.
- Stored agent session metadata (project folder and transcript path) is
  deleted 30 days after the session's last activity.
- A Codex usage response with an unexpected field loses only that field or
  window instead of the whole reading, and a response that can't be decoded
  is reported as an unexpected response rather than a network error.
- A failed Ante usage read no longer blanks the account, a hung Ante process
  is stopped after its timeout, and the last good reading survives a failed
  fetch at launch.
- Opening Headroom on a Mac with no display attached no longer crashes.
- After you archive history, Trends no longer shows the archived disk
  consumer scan.

## [0.8.0] - 2026-10-15

### Added
- In-app updates with [Sparkle](https://sparkle-project.org): check,
  download, verify, install, and relaunch. Automatic checks and automatic
  installation can each be turned off.
- Universal app for Apple Silicon and Intel, Developer ID signed and
  notarized by Apple.

## [0.7.2] - 2026-10-15

### Added
- The app icon now appears in the menu bar, the collapsed notch, and the
  panel header; the installed version is shown under the panel title.
- **Check for Updates** command.

## [0.7.1] - 2026-10-15

### Added
- First app icon.
- Repository screenshots rendered from the real app views with clearly
  labeled demo data.

## [0.7.0] - 2026-10-14

### Added
- **Limits** card: your Codex and Claude plan usage windows, credit
  balance, plan name, and reset times, read with your existing sign-ins.
  Polled about every 15 minutes, with rate limits respected and the last
  good reading kept on failure.

### Fixed
- Limits rows no longer truncate; the collapsed notch title no longer clips.

## [0.6.1] - 2026-10-14

### Changed
- Gauges replaced by compact bars with a highlighted warning zone. Memory
  and Disk sit side by side.
- The Agents card shows an honest idle state instead of "0 active".

## [0.6.0] - 2026-10-14

### Added
- Customizable panel: show or hide any card from **··· → Widgets** or by
  right-clicking it. The app list always keeps a minimum height.

## [0.5.0] - 2026-10-14

### Added
- Sparklines for memory and disk, an hourly token chart on the Agents card,
  and a proportional memory bar on each app row.

## [0.4.0] - 2026-10-14

### Added
- **Agents**: tracks coding-agent sessions (Claude Code, Codex, OpenClaw,
  and a generic reader for other JSONL transcripts) with tokens, estimated
  cost, and live/stuck/ended health.
- **Favorites dock**: pin apps for one-click switching or launching.

## [0.3.0] - 2026-10-14

### Added
- Disk tracking: free, purgeable, and total space, a 24-hour chart, fill rate,
  and an estimate of days until full.
- On-demand, throttled scan of the largest disk consumers, with Reveal in
  Finder and Copy Path. Headroom never deletes anything.
- History stops writing when less than about 512 MB is free.

### Fixed
- History recording no longer uses a stale memory-pressure reading.

## [0.2.0] - 2026-10-14

### Added
- Local history (30 days), a Trends window with 24-hour charts and
  rules-based recommendations, recording controls, and archiving.
- A generated `log.md` report of daily readings and recent actions.

## [0.1.0] - 2026-10-14

First prototype.

### Added
- Memory pressure in the notch on laptops and the menu bar on other Macs.
- Per-app memory with helper processes grouped under their app.
- Guarded **Quit** and confirmed **Force Quit**.
