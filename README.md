# Awake

Keeps a MacBook running with its lid closed while Claude Code, Codex, T3 Code or Invariance Work runs a task,
and lets it sleep normally otherwise. Requires macOS 26 or later. The release
supports Apple Silicon and Intel Macs.

## Install

Download `Awake-<version>.dmg` from the
[latest release](https://github.com/theyluvEnething/awake/releases/latest),
drag Awake to Applications and open it there. Click **Set Up Awake** and allow
its helper in System Settings > General > Login Items & Extensions. Trust its
hooks once with `/hooks` in Codex.

Setup installs a root helper and two login items: the menu app and a check every
30 seconds. It adds its hooks to `~/.codex/hooks.json` beside your own. Claude
Code's hooks are copied for you to add to `~/.claude/settings.json`, or to
`/Library/Application Support/ClaudeCode/managed-settings.json` when managed
settings allow only managed hooks. The latter requires an administrator.

Awake checks for updates after launch and every six hours. Automatic updates
download quietly and install when you quit; Settings also offers **Restart to
update**. Turn off **Automatic updates** to use only **Check for updates**.
The version and check result appear in Settings. Updates verify both the signed
feed and archive before installation. Your settings and hooks stay in place.
For a manual download, quit the menu app before replacing `/Applications/Awake.app`.
**Uninstall Awake…** in Settings > App restores lid sleep, removes the helper, login
items, Codex hooks, state and log, then moves the app to the Trash.

## Use

Claude Code and Codex hooks mark each session as working from a prompt or tool
call until its turn ends. Lid sleep returns one minute after the last turn
finishes. If the lid is already closed, Awake requests sleep. A session that
sends no hook for 15 minutes, or whose agent process has exited, no longer counts.

T3 Code's local active turns are detected automatically while its server runs.
Awake reads T3's session state without changing its settings or database. Turns
waiting for approval or user input, completed turns and provider errors no longer
count. A running turn is checked every five seconds and gets the same one-minute
grace period when it ends. T3 0.0.45's session format is supported; Settings > Activity
shows T3's state and when monitoring is unavailable. Remote environments are not monitored by the Mac.

Invariance Work is detected automatically, even when its own idle-sleep option is off.
Every five seconds while Work runs, Awake reads only turn metadata from its local
account databases. Only unfinished primary turns marked `inProgress` that started
during this Work process count. No prompts, outputs or credentials are read.
Quiet turns renew until they finish, then get the same minute of grace. The Activity
view and `awake status` show whether local monitoring is available.

Choose one **Keep Mac awake** mode in the cup menu or Settings. The cup shows
the selection. The status line explains what is happening right now.

- **Off** (outline cup) allows normal lid sleep except during timers and explicit commands.
- **While agents work** (filled cup) follows Claude Code, Codex, T3 Code and Invariance Work.
- **Always** (steaming cup) keeps the Mac awake even without an active task.
- **Keep awake for** starts a 30-minute, one-hour or two-hour timer without changing
  the mode. Add 15 minutes or end it early. Ending the quick timer leaves other
  requests alone. A timer counts down even while protections pause its effect.
- **Keep display on** also prevents idle dimming while the lid is open when neither
  mode is keeping the desktop active. It cannot keep the Mac running with the lid
  closed on its own. A dot on the cup means the display request is active.
- **Activity…** opens the larger history window directly. A warning badge on the
  cup indicates a helper, display or power setting problem.

- **Hide covered agent apps** in Settings, on by default: Claude and T3 Code keep drawing while
  other apps' windows cover theirs completely, which cost about a third of a CPU core on a
  MacBook Pro. Awake checks every 30 seconds and hides such an app, as Cmd-H does, once all of
  its windows have been fully covered for two checks in a row and it isn't the frontmost app.
  Switching to it shows it again. Each hide is logged.

Awake remembers the mode and display selection across quit, logout and restart.
Quitting releases both effects and ends the quick timer. Opening Awake resumes
the saved preferences. Explicit command-line timers and commands run independently.
Settings and Activity stop refreshing while covered or minimized.
Settings and `awake status` also show other apps requesting that the Mac or
display stay awake while idle. Awake leaves those requests alone and does not
store their names or reasons in its activity history.

### Using the desktop with the lid closed

**While agents work** during an active turn or its grace period and **Always**
keep the desktop active on battery and AC, even with **Keep display on** unchecked.
Closing the lid can leave the session unlocked. Lock manually for privacy. Awake
doesn't unlock a protected session or grant screen recording or input permissions.
Timers and command-line jobs alone only keep the Mac running.

The menu app saves the built-in panel's brightness before turning it down to zero.
It restores the previous level when you reopen the lid or the hold ends. If macOS
removes the only active screen, Awake requests a wake, then tries a temporary
virtual display. It removes that display as soon as another screen is active,
the lid opens or the hold ends. These display controls depend on macOS and hardware.
Check the first closed-lid session on your Mac before relying on remote interaction.

Awake leaves your energy mode, audio output and Wi-Fi settings alone. For an iPhone
hotspot, choose **Automatic** under **Ask to join hotspots** in Wi-Fi settings
for [macOS to rejoin when no known network is available](https://support.apple.com/guide/mac-help/mh11935/mac).
The phone can still disconnect an idle hotspot.

### Battery and heat protections

When the battery isn't charging, Awake releases its lid holds at 20% and resumes
them above 25%. **Below 10%, Awake releases all its holds**, including **Keep
display on**, so macOS can sleep normally. This applies in every mode, even during
agent turns, timers and commands. Awake keeps your selections, leaves commands
running and lets timers count down. Other apps can still prevent sleep.

With the lid open, **Keep display on** can stay active at 10% on the way down.
After a drop below 10%, it waits for the battery to rise above 10%. Charging
clears both battery limits. Connecting a charger without charging does not.
All holds pause at a battery temperature of 40 °C until it falls below 36 °C,
or while thermal pressure is high or critical. A missing reading does not clear
an existing battery or temperature pause.

macOS can still force sleep at critical battery. Power changes are logged to
`~/Library/Logs/awake.log`. macOS 27 no longer reports the battery temperature
to apps, so Awake reads the hottest of the battery's SMC sensors instead.

Settings > Activity graphs active agent turns, battery level, battery temperature and
thermal state over time. The agents graph stacks Claude (orange), Codex (blue),
T3 Code (aqua) and Invariance Work (purple) turns in any mode. Its legend gives each count.
**Open in separate window** shows a larger, resizable activity monitor
with one-hour, six-hour, one-day and seven-day ranges, values at recorded moments,
minimum/maximum values and access to the text log. Awake records once a minute and
keeps seven days locally across restarts. Gaps during sleep and unavailable sensors
remain gaps. The one-day and seven-day ranges draw about 600 points, keeping the
highest temperature and thermal state of each stretch; the graphs redraw when a
sample arrives. Uninstall removes this history with the rest of Awake's state.

## Command line

Add this repository's `bin/` directory to PATH, or call
`/Applications/Awake.app/Contents/MacOS/awake` directly.

| Command | Description |
| --- | --- |
| `awake run -- <command>` | Request a hold while the command runs and pass through Ctrl-C and its exit code. |
| `awake for 90m` | Request a timed hold, such as `90s`, `90m`, `2h` or `1h30m`. |
| `awake stop` | End every `run` and `for` hold. |
| `awake set off\|auto\|on` | Choose Off, While agents work or Always. |
| `awake status` | Show mode, lid sleep, Awake's display hold, other requests, battery and thermal state. |

## Distribution and permissions

Lid-closed operation on an undocked Apple Silicon Mac uses the kernel's
`SleepDisabled` setting through `pmset -a disablesleep`. This disables other
forms of system sleep too. Idle-sleep assertions alone cannot provide this
behavior.

The root helper accepts only Awake clients signed by the same development team.
It runs fixed `pmset -a disablesleep 0|1` and `pmset -b powermode 0|1|2`
commands. The energy command is only used to restore an outstanding Low Power
override from an older release. At startup it restores lid sleep, and does the same when the helper
is disabled or the app is removed.

Awake is distributed outside the Mac App Store with Developer ID signing and
Apple notarization. [App Review guideline 2.4.5](https://developer.apple.com/app-store/review/guidelines/#hardware-compatibility)
requires sandboxing and prohibits escalation to root privileges. The current
lid-closed feature needs this helper, so this edition cannot be submitted under
those requirements. Notarization is separate from App Review.

## Build and release

Use Xcode 27 or later with Swift 6.4 or later. The app targets macOS 26.

```sh
swift test --package-path . --scratch-path build
xcodebuild -project Awake.xcodeproj -scheme Awake -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/Xcode \
  CODE_SIGNING_ALLOWED=NO build
```

`./release.sh` builds both universal binaries, checks their signatures and
bundled resources, notarizes and staples the app, then creates and verifies a
signed, notarized DMG. Outputs are in `dist/`, including the stapled app's update
ZIP, signed `appcast.xml`, Homebrew cask and `SHA256SUMS`. Publish all four assets
and the checksums on the same GitHub release. It replaces that output directory on each run.

The script uses the keychain's Developer ID Application identity for team
`KSF29ZC99W` and the notarytool keychain profile `notary`.
`AWAKE_TEAM_ID`, `AWAKE_SIGN_IDENTITY` and `AWAKE_NOTARY_PROFILE` override these.
To use an existing App Store Connect API key directly, set `AWAKE_NOTARY_KEY_PATH`
and `AWAKE_NOTARY_KEY_ID`, plus `AWAKE_NOTARY_ISSUER` for a team key. Keep the key outside the repository.
Set `AWAKE_SPARKLE_BIN` to the official Sparkle 2.10.0 release's `bin` directory.
The update-signing key lives in Keychain under account `io.github.theyluvenething.awake`;
`AWAKE_UPDATE_KEY_ACCOUNT` overrides the account. The script rejects a mismatched key.
`./release.sh --skip-notarize` makes a clearly named check build without a cask.

Awake was extracted from [scripts](https://github.com/theyluvEnething/scripts) (then toybox),
with its source history and MIT license preserved.
