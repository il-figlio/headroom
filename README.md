# Headroom

<p align="center">
  <img src="Resources/Headroom.png" alt="Headroom app icon" width="112">
</p>

**How much room does your Mac have left?** Headroom is a small native macOS
utility that shows memory pressure and free disk space where you already
look: in the notch, in the menu bar, or from the Dock. Click a card to
expand it in place. Click again to collapse it. Apps stays visible below
the cards so you can search and quit apps while comparing readings.
The chart and gear buttons open Trends and Settings above the cards.
History stays on your Mac.

<p align="center">
  <img src="docs/scene-laptop.png" alt="Headroom's panel opening from the notch on a laptop, with memory, disk, plan limits, and apps with Quit buttons, shown with demo data" width="47.5%">
  <img src="docs/scene-desktop.png" alt="Headroom's panel opening from the menu bar on a desktop display, with memory, disk, coding agents, and apps with Quit buttons, shown with demo data" width="51%">
</p>

[Using Linux? See Linux installation and configuration.](#linux)

## Download

- **[Download the latest release](https://github.com/il-figlio/headroom/releases/latest)**
  from GitHub Releases. Download `Headroom-<version>.dmg`, open it, and
  drag `Headroom.app` to the Applications folder. (The `-universal.zip`
  next to it is the archive Headroom's own updater downloads.)

Releases are signed with a Developer ID and notarized by Apple.

## Requirements

- macOS 13 Ventura or later
- Apple Silicon or Intel

## What it shows

- **Memory pressure:** Normal, Elevated, or Critical, straight from the
  kernel, with memory used, swap, and compressed memory.
- **Disk:** free, purgeable, and total space and, once Headroom has several
  hours of history, the rate it's filling and an estimate of days until
  full.
- **Apps:** each app's memory, including the helper processes Headroom can
  link to it, with **Quit** (apps can ask you to save) and a confirmed
  **Force Quit**. macOS runs some helpers, such as Safari's web pages and
  virtual machines, outside their app; those are totaled with menu bar apps and
  background processes under **System and other**.
  Nothing is ever quit automatically.
- **Limits:** Codex and Claude plan usage only, read through the providers'
  unofficial usage endpoints with sign-in files already on your Mac. It
  reads Claude Code's Keychain sign-in only after you press **Connect**, so
  background checks never show a password prompt. Off
  until you turn it on. Separate rows for named Claude accounts (such as Personal
  and Work) need the [Ante](https://ante.run) CLI. In **Settings → Limits →
  Show in Monitor**, choose the windows each account reports, such as 5h,
  Week, or individual models. Automatic shows the highest active percentage.
  Click Limits for every window and its reset time, when available.
- **Agents:** running coding-agent sessions, their memory, and today's
  tokens and estimated spend. Off by default.
- **Trends:** 24-hour memory and disk charts, time spent under pressure,
  recommendations, and a list of the largest folders that is measured only
  when you press its scan button.

Hide or show cards from the panel's **···** menu.

<p align="center">
  <img src="docs/panel-tour.gif" alt="Animated tour of Headroom's panel: the overview, expanded plan limits, and coding agents, shown with demo data" width="44%">
  <img src="docs/trends-v2.png" alt="Headroom's Trends window with memory and disk history, shown with demo data" width="49%">
</p>

Screenshots use the app's real views with invented demo data. A
[13-second screen recording](docs/media/headroom-live.mp4) shows the real
app on a fresh Mac: the welcome window, the menu bar panel, and Trends.

For the details behind each reading, see [How Headroom works](docs/how-it-works.md).

## Privacy

Headroom has no account, no analytics, and no telemetry. Your history stays
on your Mac: readings older than 30 days are deleted automatically, and
archives you create stay until you delete them. Headroom connects to the
internet only to check for updates and, if you turn on Limits, to ask Codex
and Claude for your own plan usage through their unofficial usage
endpoints. Headroom never refreshes, writes, or copies a provider's
sign-in. Agents reads coding-agent transcripts read-only and keeps only
metadata such as token counts. [PRIVACY.md](PRIVACY.md) lists exactly what
is read, stored, and sent.

<p align="center">
  <img src="docs/settings-tour.gif" alt="Animated tour of Headroom's Settings tabs: General, Limits, and History, shown with demo data" width="420">
</p>

## Updates

Headroom updates itself with [Sparkle](https://sparkle-project.org). By
default it checks once a day (the first check can happen shortly after you
first open it), downloads and installs a signed update automatically, and
may quit and relaunch itself to finish. Every update is signed and verified
before it's installed. You can turn off automatic checks or automatic
installation in Settings → Updates, and check manually at any time.

## Uninstall

1. In Headroom's settings (Settings → General), turn off **Open at login**,
   then quit Headroom.
2. Move `Headroom.app` from Applications to the Trash.
3. To remove your history and settings too:

   ```sh
   rm -rf ~/Library/Application\ Support/org.headroom.app
   rm -rf ~/Library/Caches/org.headroom.app
   rm -rf ~/Library/HTTPStorages/org.headroom.app
   rm -rf ~/Library/Saved\ Application\ State/org.headroom.app.savedState
   defaults delete org.headroom.app
   ```

   Some of these may not exist. The first one also holds your history
   archives.

If you built Headroom from source with the default signing, the build also
created a local code-signing keychain at
`~/Library/Application Support/Headroom/signing/`. To remove it, run:

```sh
security delete-keychain ~/Library/Application\ Support/Headroom/signing/headroom-signing.keychain-db
rm -rf ~/Library/Application\ Support/Headroom/signing
```

## Build from source

You need macOS 13 or later and Swift 5.9 or later (Xcode or the Command Line
Tools). See [CONTRIBUTING.md](CONTRIBUTING.md) for building, testing, and
the project's design rules.

## Contributing

Bug reports, ideas, and pull requests are welcome: see
[CONTRIBUTING.md](CONTRIBUTING.md). Report security problems privately as
described in [SECURITY.md](SECURITY.md). Changes are listed in
[CHANGELOG.md](CHANGELOG.md).

## Acknowledgements

Thanks to [CodexBar](https://github.com/steipete/CodexBar) by Peter
Steinberger, whose documentation of the Codex and Claude usage endpoints
(including Claude's per-model weekly windows)
informed Limits. Headroom re-implements that behavior from the
documentation and contains no CodexBar code. See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

[MIT](LICENSE). Headroom includes [Sparkle](https://sparkle-project.org),
which has its own [license](Resources/Sparkle-LICENSE).

## Linux

Headroom for Linux is a background monitor for memory, disk space, and
optional plan quotas. It requires Linux with `/proc` and Python 3.11 or newer.
Desktop delivery can use `dbus-next` with a session notification daemon or
`xmessage` on X11.

From the repository root, install and enable the systemd user service:

```sh
install -Dm755 linux/headroom_linux.py ~/.local/bin/headroom-linux
install -Dm644 linux/headroom.service ~/.config/systemd/user/headroom.service
systemctl --user daemon-reload
systemctl --user enable --now headroom.service
```

To customize thresholds and watched filesystems, copy
[`linux/headroom.example.toml`](linux/headroom.example.toml) to
`${XDG_CONFIG_HOME:-$HOME/.config}/headroom/config.toml`. Quota monitoring is
off by default. To enable it, set `[quota]` `enabled = true` and supply a
compatible local JSON file. Restart the service after changing config.

To uninstall:

```sh
systemctl --user disable --now headroom.service
rm ~/.config/systemd/user/headroom.service ~/.local/bin/headroom-linux
systemctl --user daemon-reload
```

See the [Linux guide](linux/README.md) for the quota file format, desktop
session setup, custom XDG locations, and the `headroomctl` fallback.
