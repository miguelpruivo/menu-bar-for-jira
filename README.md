# Menu Bar for Jira

A small macOS menu bar app that watches a Jira Cloud board and tells you about new tickets, new comments
and status changes — filtered by ticket type, status and assignee.

<p align="center"><img src="docs/screenshot.png" width="600" alt="Menu Bar for Jira menu showing recent activity and updated tickets (sample data)"></p>

- Notifications for new tickets, comments from other people, and status changes
- A menu with the latest activity and the most recently updated tickets (click one to open it)
- Pick any of the board's ticket types, statuses and assignees
- Choose the menu bar icon; it turns red when there is something new
- Follows your Mac's language: English, Português (Portugal), Português (Brasil), Español, Français, Deutsch, Italiano
- No dependencies: Swift + the Python that ships with Apple's Command Line Tools
- Your API token stays in the macOS Keychain

> Menu Bar for Jira is an independent project, not affiliated with or endorsed by Atlassian. Jira is a trademark of Atlassian.

## Requirements

- macOS 14 or later (Apple silicon or Intel)
- A Jira **Cloud** site (`*.atlassian.net`) and an [API token](https://id.atlassian.com/manage-profile/security/api-tokens)
- `/usr/bin/python3` — macOS offers to install the Command Line Tools the first time it is needed
- Optional: [`terminal-notifier`](https://github.com/julienXX/terminal-notifier) (`brew install terminal-notifier`),
  so clicking a notification opens the ticket

## Install

Build it yourself (needs the Command Line Tools for `swiftc`):

```sh
git clone https://github.com/miguelpruivo/menu-bar-for-jira.git
cd menu-bar-for-jira
./build.sh                    # builds ~/Applications/Menu\ Bar\ for\ Jira.app
open ~/Applications/Menu\ Bar\ for\ Jira.app
```

Or download `menu-bar-for-jira.zip` from [Releases](https://github.com/miguelpruivo/menu-bar-for-jira/releases), unzip it and move `Menu Bar for Jira.app` to Applications.
The app is not notarized, so the first time right-click it → **Open** → **Open**
(or System Settings → Privacy & Security → **Open Anyway**).

## Set up

The Settings window opens on first launch:

1. **Jira site** — `your-team`, `your-team.atlassian.net` or any link from your site.
2. **Email** — your Atlassian account email.
3. **API token** — click **Create token…**, create one and paste it. It is saved in the Keychain.
4. **Board** — the board number, or paste the board's link.
5. Click **Connect and load options**, tick the ticket types, statuses and people you care about, and **Save**.

Notifications without `terminal-notifier` come from **Script Editor**: allow them in
System Settings → Notifications → Script Editor.

Menu Bar for Jira starts at login and keeps checking Jira with the menu closed.

## How it works

```
launchd ──every 60 s──▶ mbfj.py ──▶ Jira REST (agile board API + api/2, api/3)
                            │  ├─▶ macOS notification (terminal-notifier if installed, else osascript)
                            │  └─▶ state.json (under a file lock)
Menu Bar for Jira.app ──reads every 15 s──▶ state.json / config.json
      └─ runs the script for: --now (Refresh now), --resync (after Save), --meta (Settings), --mark-read (menu closed)
```

The app never calls Jira itself; all network and Keychain reads go through the script.

| File | Role |
|---|---|
| `main.swift` | The menu bar app (AppKit, no Xcode project): status item, menu, Settings window, agent installer. |
| `mbfj.py` | The engine: polls Jira, sends notifications, writes `state.json`. Standard library only; runs on Python 3.9. |
| `Localization/<lang>.lproj/Localizable.strings` | Translations, read by both the app and the script. |
| `build.sh` | Compiles a universal binary with `swiftc`, assembles the `.app`, ad-hoc signs it. Pushing a `v*` tag runs it in CI and publishes the zip as a release. |
| `tests/` | Python tests: `/usr/bin/python3 -m unittest discover tests` |

### Script flags

| Flag | What it does |
|---|---|
| *(none)* | Poll if `interval` minutes have passed since `last_run` (launchd wakes it every minute). |
| `--now` | Poll regardless of the interval. |
| `--resync` | Clear `issues` and re-read the last 24 h under the current config **without notifying**. |
| `--meta` | Print JSON with `me`, the board name, its projects' issue types and statuses, and assignees (last 180 days). |
| `--mark-read` | `unread = 0`, `read_at = now`. |
| `--test` | Send one test notification. |

### Files at runtime

| Path | Content |
|---|---|
| `~/Library/Application Support/mbfj/config.json` | Settings, written by the app. |
| `~/Library/Application Support/mbfj/state.json` | What the script has seen; read by the app. |
| `~/Library/Logs/mbfj.log` | Every notification and error. |
| `~/Library/LaunchAgents/<bundle id>.poller.plist` | Runs the script every 60 s. Written by the app on launch. |
| `~/Library/LaunchAgents/<bundle id>.login.plist` | Starts the app at login. Written by the app on launch. |
| Keychain, service `mbfj`, account = email | The API token. |

`config.json`:
```json
{
  "site": "https://your-team.atlassian.net", "email": "…", "board": 42,
  "interval": 2, "sound": "Submarine", "icon": "ladybug",
  "types": ["Bug"], "statuses": ["To Do"],
  "people": [{"accountId": "…", "name": "…"}], "unassigned": false
}
```
Empty `types` / `statuses` / `people` = all. `sound: ""` = silent. Missing keys fall back to defaults on both sides
(`DEFAULT_CONFIG` in the script, `Config.init(from:)` in the app), so adding a key never breaks an old file.

## Design notes

Some rules look odd but are deliberate:

- **Types and people filter in JQL; statuses filter in Python.** The script must keep tracking a ticket in every
  status to know its previous one — otherwise `Done → Reopened` would look like a ticket it never saw and stay
  silent. It only *alerts* when the current status is selected.
- **First run and `--resync` never notify**; they only seed what has been seen. A ticket it has not seen alerts
  as new only if it was created after `last_run − 5 min`.
- **The poll window is relative** (`updated >= -Nm`), so time zones never matter and a Mac that slept for hours
  catches up on wake.
- **Comments** alert when they are newer than the last one seen and not yours. They are read through
  `/rest/api/2`, so the body is plain text.
- **Errors are codes** (`auth`, `offline`, `http:500`, …) in `state.json`; the app translates them.
- **The language** is the one macOS picks for the app from your preferred languages. The app passes it to the
  script in `MBFJ_LANG`, so notifications match the menu.
- **Interval gating lives in the script**, not in the launchd plist, so changing the frequency never touches launchd.
- **Status colours** come from Jira's status category (to do = blue, in progress = orange, done = green), with
  "reopen" red, "blocked"/"on hold" brown and "cancelled"/"rejected" grey.
- **Single instance:** a second launch exits at once.

## Security

- The API token is stored in the login Keychain. It is written through `security -i` with the command on stdin,
  so it never appears in a process list.
- It is stored with `/usr/bin/security` as a trusted app, so the background script can read it without a
  Keychain prompt. The trade-off: **any program running as your user can read it** with
  `security find-generic-password -s mbfj -w`. Use a token you can revoke, and revoke it if in doubt.
- Jira text (summaries, comments, names) reaches the notification tools only as separate arguments, never
  through a shell or inside script text.
- The script only talks to the `https://` site in your settings.

## Add a language

1. Copy `Localization/en.lproj` to `Localization/<code>.lproj` (e.g. `nl`, `ja`, `zh-Hans`).
2. Translate the right-hand side of every line. Keep `%@` / `%1$@` placeholders.
3. Run `/usr/bin/python3 -m unittest discover tests` (it checks that every language has every key and the same
   placeholders) and add the code to the test's `LANGUAGES` list.
4. `./build.sh`. macOS picks the language from System Settings → General → Language & Region.

## Known limitations

- Jira Cloud only (Jira Server / Data Center use a different login).
- Ad-hoc signed, not notarized: the first launch on a Mac needs right-click → Open.
- Notifications are posted by Script Editor or terminal-notifier, not by the app itself. Posting them with
  `UNUserNotificationCenter` would need a signed app.
- The people list comes from the board's tickets of the last 180 days; anyone older shows up once they get a ticket
  again (saved selections are always kept).

## Uninstall

```sh
launchctl bootout gui/$(id -u)/io.github.miguelpruivo.mbfj.poller
rm ~/Library/LaunchAgents/io.github.miguelpruivo.mbfj.{poller,login}.plist
rm -rf ~/Library/Application\ Support/mbfj ~/Library/Logs/mbfj.log
security delete-generic-password -s mbfj
pkill -x mbfj; rm -rf ~/Applications/Menu\ Bar\ for\ Jira.app
```

## License

[MIT](LICENSE). Provided as is, without warranty.
