# How Headroom works

The technical details behind each part of the panel. For what Headroom
reads and sends, see [PRIVACY.md](../PRIVACY.md).

## Memory

- **Kernel memory pressure** (`kern.memorystatus_vm_pressure_level`):
  Normal, Elevated, or Critical, plus dispatch-source events. A change that
  comes too soon after the last snapshot for another one is saved as an
  event by itself, so brief spikes are still recorded. Pressure is the primary health signal.
  It is never inferred from "RAM used".
- **Estimated memory used, swap, and compressed memory** from
  `host_statistics64` and `vm.swapusage`. Used is anonymous memory that
  can't simply be purged, plus wired memory and the space the compressor
  occupies; cached files aren't counted. Earlier builds counted
  *active* pages instead of anonymous ones, which included some cached files
  and missed inactive app memory. Saved readings aren't converted, so the
  memory chart can show a step at the time of the update.
- **Per-app footprints** from the `proc_pid_rusage` physical footprint,
  grouped by parent chain and bundle path so helper processes count toward
  their app. macOS starts some helpers itself, outside the app that uses
  them (WebKit's web page processes and virtual machines, for example), and
  no public interface says which app they serve. **System and other** totals
  those along with menu bar apps and your other background processes. It is shown only in the
  panel, not saved in history, and doesn't cover processes that belong to
  macOS or other users.
- **Guarded quit.** Quit sends a normal terminate request, so apps can ask
  you to save. Force Quit asks for confirmation first. Every request
  revalidates the process ID, bundle identity, and launch date, so a
  recycled process ID can never quit the wrong process. Finder and Headroom
  itself are protected. Nothing is ever quit automatically.
- **Favorites dock.** Pin apps from a row's ··· menu. A compact icon strip
  appears under the header: click to switch to a running app or launch it.
  Pins are stored in preferences.

## Disk

- **Free, purgeable, and total** capacity from a single volume-attribute
  read, sampled with memory history. No scanning is involved.
- **Trends:** a 24-hour free-space chart, the measured fill rate, and an
  estimate of days until full. The fill rate and the estimate appear only
  once disk readings span at least six hours, and they are fitted across
  all of the window's samples, so one large download doesn't read as a
  daily rate.
- **Consumer scan, on demand only.** A bounded set of roots (your home
  folder at depth one, `~/Library` one level deeper, and `/Applications`)
  is walked on a single thread at the lowest I/O priority
  (`IOPOL_THROTTLE`). The scan never starts by itself: in the app, only
  the scan button in Trends (**Scan consumers** the first time, **Rescan**
  after that) starts it, and the `--scan` flag runs the same scan from a
  terminal. It can be cancelled, and its results are kept, with
  per-location changes since the previous scan, until the next scan
  replaces them. A change is shown only when both readings were complete.
  The scan also runs `/usr/bin/tmutil listlocalsnapshots /`
  to count Time Machine local snapshots.
- **Folder access prompts.** The first scan can make macOS ask whether
  Headroom may access folders such as Desktop, Documents, and Downloads
  and, on macOS 14 or later, other apps' data. Headroom works without
  granting any of them: a folder you don't allow isn't read, and its row is
  labeled as a partial reading.
- **Non-destructive by design.** Rows offer *Reveal in Finder* and *Copy
  path*. There is no delete button. Headroom observes continuously,
  analyzes on demand, and never deletes.
- **Disk-full guard.** With less than about 512 MB free, history stops
  writing rather than add to the problem.

Consumer totals don't add up to physical usage: APFS snapshots, clones, and
shared allocations make that impossible, and Headroom doesn't claim
otherwise.

## Limits

Limits shows your Codex and Claude plan usage windows, the plan name,
credit balance where one exists, and reset times. On new installs Limits is
off until you turn it on. While it is off, Headroom reads no sign-ins, runs
no command-line tools, and makes no usage requests, and Settings doesn't
look for sign-ins at all: it doesn't check whether a sign-in exists and
doesn't list Ante account names. Turning Limits off also forgets any token
held in memory and deletes `quota-cache.json`.

- **Codex** reads the sign-in that the Codex CLI stores in
  `~/.codex/auth.json` (read-only) and asks
  `chatgpt.com/backend-api/wham/usage` for the plan, rate-limit windows, and
  credits. An API-key-only sign-in has no plan limits to show.
- **Claude** uses the first sign-in that has an unexpired token, in this
  order: Claude Code's `~/.claude/.credentials.json`, Ante's original
  single-file sign-in `~/.ante/auth/credentials/oauth/anthropic.json`, then
  Claude Code's `Claude Code-credentials` login-Keychain item once you press
  **Connect Claude Code…** in Settings → Limits. Connect is the only read
  macOS may answer with its Allow / Always Allow sheet. Background polls
  first check the item's access list (attributes only) and read the secret
  only when this signed Headroom is already allowed; otherwise the row asks
  you to connect again. It asks `api.anthropic.com/api/oauth/usage` for the
  5-hour window, the weekly window, and model-specific weekly windows (for
  example Sonnet or Opus) when Anthropic reports them.
- **Sign-in changes.** Headroom notices a changed sign-in from the
  file's modification time, without reading it to check. It notices on the next poll even when the previous token
  still works, so after you switch accounts Limits shows the new one.
- **Named Claude accounts from Ante.** Separate rows for accounts such as
  Personal and Work need the Ante CLI installed at `~/.ante/bin/ante`, with
  named sign-ins in `~/.ante/auth/credentials/oauth/anthropic/`. Headroom
  lists those file names (it never opens the files) and runs
  `ante usage anthropic/<account> --json` for each, with a 20-second limit.
  Ante manages its own sign-ins. While any named Ante account exists, those
  accounts replace the Claude Code row, and Settings says so.
- **Read-only.** Headroom never refreshes, rotates, writes, or copies
  provider tokens. When a sign-in expires, Limits says so and the
  provider's own app or CLI (or Ante) renews it.
- **Polite polling.** About every 15 minutes and when the panel opens, but
  an opening (hovering counts) never polls within a minute of the last poll.
  The refresh button does. If Codex refuses a sign-in, Headroom waits an
  hour, or until the sign-in file changes, before asking again.
  `Retry-After` and HTTP 429 responses back a source off. Usage requests
  don't follow redirects. A failed refresh keeps the last good reading,
  dimmed and labeled with when it was fetched. A window whose reset time
  has passed shows "Reset — updating". Collapsed, each account shows its
  most constrained window; expand it for the rest.
- **Unexpected responses.** If a Codex response contains a field Headroom
  doesn't expect, only that field or window is dropped and the rest is
  shown. A response that can't be decoded at all is reported as an
  unexpected response, not as a network error.
- **Nothing without a sign-in.** If no provider sign-in exists, nothing is
  fetched and the card stays hidden. When the last sign-in goes away while
  Limits is on (you signed out of the tools), the card is cleared,
  `quota-cache.json` is deleted, and anything held in memory is forgotten.

### Supported and not supported

| Tool | Supported | Why |
| --- | --- | --- |
| Codex (ChatGPT plan) | Yes | Reuses the Codex CLI's sign-in file |
| Claude (Claude Code) | Yes | Reuses Claude Code's sign-in file |
| Claude, named accounts | Yes, with the Ante CLI | Ante reads its own sign-ins and fetches the usage |
| Gemini, Cursor, Copilot, Windsurf, and others | No | Their usage would require browser cookies, a new sign-in, or refreshing and writing tokens, none of which Headroom does |

The usage endpoints Limits calls are the ones the providers' own apps use.
They are unofficial, undocumented, and can change or stop working without
notice. [PRIVACY.md](../PRIVACY.md#limits-off-until-you-turn-it-on) lists
every file Limits reads and every request it makes.

## Agents

Agents is off by default. Turn it on from the panel's widget menu. While it
is off, Headroom does no agent scanning at all.

- **What's running now.** The card leads with running sessions: the project,
  the agent, and the live memory footprint of each agent's process tree,
  then today's tokens and estimated spend. A process shared by several
  transcripts is counted once.
- **Today means today.** Today's tokens and estimated spend count only
  usage whose own timestamps fall in the current local day. They are
  derived from the hourly totals, so a session that has run for days adds
  only what it used today, not its lifetime total. The hourly totals
  follow UTC hours, so in a time zone offset by 30 or 45 minutes the
  part-hour after local midnight is counted with the previous day.
- **Provider-agnostic.** Headroom watches the folders coding agents keep
  their session transcripts in (`~/.claude`, `~/.codex`, `~/.openclaw`,
  `~/.devin`, `~/.local/share/devin`, and the folders used by Goose,
  opencode, Aider, Gemini, Cursor, Windsurf, Amp, Continue, and Codeium;
  [PRIVACY.md](../PRIVACY.md#agents-off-by-default) lists every path).
  Claude Code, Codex, and OpenClaw have dedicated readers; any other JSONL
  transcript goes through a generic reader.
- **Incremental.** Transcripts are append-only, so Headroom resumes each file
  at its last complete line and only reads new data, at most 2 MB per file
  and about 16 MB in all per scan. A longer backlog is read over the next
  scans, and the card says so until it is done. Codex writes running totals:
  if Headroom starts partway through a transcript, the first total is only a
  starting point, because the usage before it can't be dated. A partially written line is read once it is complete. Offsets,
  file identities, sessions, and usage are saved together, so a replaced or
  restored transcript isn't counted twice. Sessions are rescanned about every
  45 seconds, or every 15 seconds while the panel is open.
- **Counted once.** A Claude Code message that appears on several transcript
  lines, or that is copied into a resumed session's transcript, is counted
  once while Headroom keeps running. Headroom remembers only the most
  recent 20,000 responses, in memory, so a copy that arrives after a
  relaunch, or after 20,000 newer responses, is counted again. Codex
  totals count cached input and reasoning output once, not a second time
  on top of the input and output that already include them.
- **Live health.** Transcripts are matched to running processes by program
  name (not by a file argument that happens to have it) and by project or
  working folder. Processes are listed with `/bin/ps` under a time limit: `live`, `stuck` (process alive
  but transcript quiet for 10 minutes), `zombie` (file grew with no
  process), or `ended`. If the process list can't be read, the card says
  so, sessions are shown as live or ended from transcript activity alone,
  and memory isn't shown.
- **Honest cost.** Tokens are priced per model from a versioned table.
  Newer models are matched by their exact name and use the providers' public
  list prices as of the date in the table. Models without a known price are
  counted in a separate *unpriced* bucket instead
  of being folded into a wrong-looking total, and shown wherever a cost is.
  Among them are Opus 4 and 4.1, and models whose price depends on the
  length of each prompt (Haiku 5.5, GPT-5.4, 5.5 and 5.6), which transcripts'
  totals don't tell. Today's unpriced figure is a lower bound.
- **Retention.** Hourly token totals older than 30 days are deleted. A
  session's stored metadata (its project folder and transcript path
  included) is deleted 30 days after the session's last activity. Both
  happen when the database opens (every launch) and once a day while
  Headroom records history. With history on, each agent scan also drops
  expired sessions when it saves, and expired hourly totals whenever it
  adds new ones. The read position and identity kept for each transcript
  stay while the file exists or its session is saved; only an agent scan
  with history on removes them.
- **Tool categories.** Raw tool names (`Bash`, `exec_command`,
  `send_message`, `mcp__*`) collapse into categories so usage compares
  across agents.
- **Read-only.** Transcripts are never modified, and Headroom writes nothing
  into agent folders.

## Placement

- **Notch** on Macs that have one (hover to peek, click to pin), **menu bar**
  otherwise. Choose Automatic, Menu bar, or Notch; a closed laptop lid falls
  back to the menu bar.
- The collapsed indicator shows memory only until disk gets tight: below 10%
  free a drive dot appears, and below 5% it turns red.
- Optional **Open at login** (Settings → General) through `SMAppService`.
  No Accessibility or Screen Recording permission is needed. A
  duplicate-instance check keeps two copies from competing for the notch.

## History

- SQLite (the system library, in WAL mode) in
  `~/Library/Application Support/org.headroom.app/`. One snapshot about
  every minute while recording, plus extra samples when pressure changes.
  Sleep and downtime gaps are excluded from trends.
- **30-day retention.** Samples, events, hourly agent totals, and agent
  session rows older than 30 days are pruned every time the database is
  opened, which happens at every launch even when recording is paused, and
  while recording: samples and events with every sample, agent rows once a
  day (agent scans also prune them, as described under Agents). Archives,
  the last consumer scan, and preferences are not pruned: they stay until
  you delete them (or, for the scan, until you scan again).
- A `log.md` report (summary, daily readings, app footprints, disk
  consumers, recommendations, pressure transitions, and quit outcomes) is
  rewritten at most every 15 minutes, and immediately when you open it.
- Pause or resume recording, archive and restart the baseline, and open or
  reveal the data from the Trends window. Archiving saves a database snapshot
  and the existing `log.md` in `Archives/<timestamp>-<id>/` before resetting
  the active history. Another reader can keep using the previous snapshot;
  if a writer is busy, wait for it to finish and retry.

Recommendations are honest about uncertainty: footprint growth doesn't prove
a leak, and partial readings are labeled as partial.

## Where data lives

```
~/Library/Application Support/org.headroom.app/
├── history.sqlite     # samples, events, disk consumers, agent sessions (WAL)
├── log.md             # generated report
├── quota-cache.json   # last Limits readings; deleted when Limits is off or no sign-in is left
├── Damaged/
│   └── <timestamp>-<id>/   # a damaged history.sqlite, with its -wal and -shm
└── Archives/
    └── <timestamp>-<id>/   # an archived history.sqlite and log.md
```

If SQLite reports that `history.sqlite` is damaged, Headroom moves it and
its `-wal` and `-shm` files into a folder in `Damaged`, starts a new database, and says
so in Trends and Settings until you dismiss it. Nothing is deleted. A database
that is merely busy, unreadable, or on a full disk is left where it is.

Preferences, including update settings, are stored in the
`org.headroom.app` defaults domain.

Builds up to 0.8.0 kept this data in
`~/Library/Application Support/Headroom`. On first launch Headroom moves
its own files from there: the database, `log.md`, `quota-cache.json`, and
the `Archives` folder. It does so only if the `log.md` there was written by
this app, because an unrelated app uses the same folder name. A move that
was interrupted is finished on the next launch, and the move is skipped
while another copy of Headroom is running. If the new folder already has
a `quota-cache.json` file (a launch whose move couldn't finish saves one
when Limits is on), the old copy is deleted. A directory by that name
pauses the move and both paths are kept so the next launch can retry.
While the move is blocked, turning Limits off or losing the last sign-in
also clears the app's old cache file.

If `~/Library/Application Support/Headroom` is a file, or its `log.md` is
missing or can't be read, Headroom treats the folder as not its own and
leaves it alone. A damaged old database is moved as it is, together with
its `-wal` and `-shm` files. A stray `history.sqlite-wal` or
`history.sqlite-shm` in the new folder with no database beside it is
renamed to `<name>.orphaned-<timestamp>` and kept, so it can't pair with
the database that arrives.

If the move can't be finished (for example, the old database is in use or
the disk is full), Headroom still opens, but history is off for that
launch. Settings → History and the Trends window say why and what to do,
and the next launch tries the move again. `--scan`, `--capture` and
`--report` exit with an error while the move is blocked.

## Resource cost

Collapsed, Headroom reads a cheap kernel counter every 15 seconds and
listens for pressure events. Recording history adds one app scan and a
small database write about once a minute. With the panel open, readings
refresh every 2 seconds on a background queue. In short checks on one Mac,
Headroom used about 0.1% of one CPU core and a physical footprint of about
26 MB with history on. The consumer scan is the only folder walk in the
app, and it is throttled, cancellable, and on demand.

## Command line

Running the app's binary with a flag performs one task and exits, or opens
part of the UI at launch. These are useful for scripting and verification.

| Flag | What it does |
| --- | --- |
| `--diagnose` | Prints live memory and disk readings and grouped app footprints, then exits |
| `--capture` | Records one history sample and regenerates `log.md`, then exits |
| `--report` | Regenerates `log.md` from existing history, then exits |
| `--scan` | Runs the throttled consumer scan, saves the results, regenerates `log.md`, prints the path of `log.md`, then exits |
| `--history-dir` | Prints the data folder path, then exits |
| `--check-for-updates` | Asks GitHub's public releases API, anonymously, for this project's releases and prints the newest stable release tag, then exits. Nothing else in the app uses that endpoint; update checks themselves read the signed feed |
| `--show-panel` | Opens the panel right after launch |
| `--show-trends` | Opens the Trends window right after launch |
| `--screenshots [folder]` | Exports labeled screenshots with isolated demo data, without live monitoring |

For example:

```sh
/Applications/Headroom.app/Contents/MacOS/Headroom --diagnose
```
