#!/usr/bin/python3
"""Menu Bar for Jira engine: polls a Jira Cloud board and raises a macOS notification for new
tickets, new comments (not your own) and status changes. A LaunchAgent wakes it every
minute; the Menu Bar for Jira menu bar app writes config.json and reads state.json.

  (no args)    poll once, if the configured interval has passed
  --now        poll even if the interval has not passed
  --resync     re-read the board under the current config without notifying
  --meta       print the board's issue types, statuses and assignees as JSON
  --mark-read  clear the unread counter
  --test       send a test notification
"""

import base64
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

KEYCHAIN_SERVICE = "mbfj"
HERE = Path(__file__).resolve().parent
STATE_DIR = Path.home() / "Library/Application Support/mbfj"
STATE_FILE = STATE_DIR / "state.json"
CONFIG_FILE = STATE_DIR / "config.json"
DEFAULT_CONFIG = {
    "site": "",
    "email": "",
    "board": 0,
    "types": [],
    "statuses": [],
    "people": [],
    "unassigned": False,
    "sound": "Submarine",
    "interval": 2,
    "icon": "ladybug",
}
NOTIFY_STATUS_CHANGES = True
MAX_EVENTS = 30
CATEGORY_ORDER = {"new": 0, "indeterminate": 1, "done": 2}


class NoToken(Exception):
    pass


class NotSetUp(Exception):
    pass


def log(msg):
    print(f"{datetime.now():%Y-%m-%d %H:%M:%S} {msg}", file=sys.stderr, flush=True)


# --- Localization: reads the same Localizable.strings files as the app. ---

STRINGS_LINE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', re.M)
ESCAPES = {"n": "\n", "t": "\t", '"': '"', "\\": "\\"}
_strings = None


def unescape(text):
    return re.sub(r"\\(.)", lambda m: ESCAPES.get(m.group(1), m.group(1)), text)


def parse_strings(text):
    return {unescape(k): unescape(v) for k, v in STRINGS_LINE.findall(text)}


def load_strings(lang, root=HERE):
    """English, overlaid by the app's chosen language (passed in MBFJ_LANG)."""
    table = {}
    for name in ["en", lang]:
        path = root / f"{name}.lproj/Localizable.strings"
        if name and path.exists():
            table.update(parse_strings(path.read_text(encoding="utf-8")))
    return table


def fmt(template, *args):
    """Fills %@ and positional %1$@ placeholders, like String(format:)."""
    position = iter(range(len(args)))

    def fill(m):
        index = int(m.group(1)) - 1 if m.group(1) else next(position)
        return str(args[index])

    return re.sub(r"%(?:(\d+)\$)?@", fill, template)


def tr(key, *args):
    global _strings
    if _strings is None:
        # Inside the app the .lproj folders sit next to this script; in the repo, under Localization/.
        root = HERE if (HERE / "en.lproj").exists() else HERE / "Localization"
        _strings = load_strings(os.environ.get("MBFJ_LANG", "en"), root)
    return fmt(_strings.get(key, key), *args)


# --- Config and Jira ---


def config():
    stored = json.loads(CONFIG_FILE.read_text()) if CONFIG_FILE.exists() else {}
    return {**DEFAULT_CONFIG, **stored}


def site(cfg):
    url = (cfg.get("site") or "").rstrip("/")
    if not url.startswith("https://") or not cfg.get("email") or not cfg.get("board"):
        raise NotSetUp("Site, email and board must be set in Settings.")
    return url


def auth_header(email):
    out = subprocess.run(
        ["/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", email, "-w"],
        capture_output=True,
        text=True,
    )
    if out.returncode != 0:
        raise NoToken(f"No API token in Keychain (service '{KEYCHAIN_SERVICE}', account '{email}').")
    return "Basic " + base64.b64encode(f"{email}:{out.stdout.strip()}".encode()).decode()


class Jira:
    def __init__(self, cfg):
        self.site = site(cfg)
        self.auth = auth_header(cfg["email"])

    def get(self, path, params=None):
        url = self.site + path + ("?" + urllib.parse.urlencode(params) if params else "")
        req = urllib.request.Request(url, headers={"Authorization": self.auth, "Accept": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.load(resp)

    def board_issues(self, board, jql, fields):
        issues, start = [], 0
        while True:
            page = self.get(f"/rest/agile/1.0/board/{board}/issue", {"jql": jql, "fields": fields, "startAt": start, "maxResults": 100})
            issues += page.get("issues", [])
            start += len(page.get("issues", []))
            if not page.get("issues") or start >= page.get("total", 0):
                return issues

    def board_projects(self, board):
        projects, start = [], 0
        while True:
            page = self.get(f"/rest/agile/1.0/board/{board}/project", {"startAt": start, "maxResults": 50})
            projects += page.get("values", [])
            start += len(page.get("values", []))
            if page.get("isLast", True) or not page.get("values"):
                return projects

    def recent_comments(self, key):
        page = self.get(f"/rest/api/2/issue/{key}/comment", {"orderBy": "-created", "maxResults": 20})
        return page.get("comments", [])


def parse(ts):
    return datetime.strptime(ts, "%Y-%m-%dT%H:%M:%S.%f%z")


def stamp(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "+0000"


def quoted(values):
    return ", ".join(json.dumps(v) for v in values)


def config_jql(cfg):
    clauses = []
    if cfg["types"]:
        clauses.append(f"issuetype in ({quoted(cfg['types'])})")
    people = [p["accountId"] for p in cfg["people"]]
    who = []
    if people:
        who.append(f"assignee in ({quoted(people)})")
    if cfg["unassigned"]:
        who.append("assignee is EMPTY")
    if who:
        clauses.append("(" + " OR ".join(who) + ")")
    return " AND ".join(clauses)


def type_icon(kind):
    return "🐞" if "bug" in kind.lower() else "🆕"


def notify(title, subtitle, message, url):
    sound = config()["sound"]
    notifier = shutil.which("terminal-notifier") or next(
        (p for p in ("/opt/homebrew/bin/terminal-notifier", "/usr/local/bin/terminal-notifier") if Path(p).exists()), None
    )
    if notifier:
        subprocess.run(
            [notifier, "-title", title, "-subtitle", subtitle, "-message", message or " ", "-open", url, "-group", f"mbfj-{url}-{message[:20]}"]
            + (["-sound", sound] if sound else []),
            check=False,
        )
    else:
        # Every value goes in as an argument, never into the script text.
        script = [
            "on run argv",
            "if item 4 of argv is \"\" then",
            "display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)",
            "else",
            "display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv) sound name (item 4 of argv)",
            "end if",
            "end run",
        ]
        args = ["/usr/bin/osascript"] + sum((["-e", line] for line in script), []) + [title, subtitle, message or " ", sound or ""]
        subprocess.run(args, check=False)
    log(f"notified: {title} | {subtitle} | {message}")


def oneline(text, limit=140):
    text = " ".join((text or "").split())
    return text if len(text) <= limit else text[: limit - 1] + "…"


def load_state():
    return json.loads(STATE_FILE.read_text()) if STATE_FILE.exists() else {}


def save_state(state):
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=1, ensure_ascii=False))
    tmp.replace(STATE_FILE)


def board_options(jira, board):
    """Every issue type and status of the board's projects, plus anything seen on its tickets lately."""
    types, statuses = set(), {}
    for project in jira.board_projects(board):
        try:
            for issue_type in jira.get(f"/rest/api/3/project/{project['key']}/statuses"):
                types.add(issue_type["name"])
                for status in issue_type.get("statuses", []):
                    statuses[status["name"]] = status.get("statusCategory", {}).get("key", "indeterminate")
        except urllib.error.HTTPError as e:
            log(f"statuses of {project.get('key')}: HTTP {e.code}")
    return types, statuses


def meta():
    cfg = config()
    jira = Jira(cfg)
    me = jira.get("/rest/api/3/myself")
    board = jira.get(f"/rest/agile/1.0/board/{cfg['board']}")
    types, statuses = board_options(jira, cfg["board"])
    people = {}
    for issue in jira.board_issues(cfg["board"], "updated >= -180d", "issuetype,assignee,status"):
        f = issue["fields"]
        types.add(f["issuetype"]["name"])
        statuses.setdefault(f["status"]["name"], f["status"]["statusCategory"]["key"])
        if f.get("assignee"):
            people[f["assignee"]["accountId"]] = f["assignee"]["displayName"]
    print(
        json.dumps(
            {
                "me": {"accountId": me["accountId"], "name": me["displayName"]},
                "board": board.get("name", str(cfg["board"])),
                "types": sorted(types, key=str.lower),
                "statuses": [
                    {"name": name, "category": category}
                    for name, category in sorted(statuses.items(), key=lambda s: (CATEGORY_ORDER.get(s[1], 1), s[0].lower()))
                ],
                "people": sorted(({"accountId": k, "name": v} for k, v in people.items()), key=lambda p: p["name"].lower()),
            },
            ensure_ascii=False,
        )
    )


def run(state, seed):
    cfg = config()
    jira = Jira(cfg)
    me = jira.get("/rest/api/3/myself")["accountId"]

    now = datetime.now(timezone.utc)
    quiet = seed or "last_run" not in state
    last_run = parse(state["last_run"]) if "last_run" in state else now
    if seed:
        state["issues"] = {}
    known = state.setdefault("issues", {})
    events = state.setdefault("events", [])

    def alert(kind, icon, title, subtitle, text, key, category=None):
        notify(f"{icon} {title}", subtitle, text, f"{jira.site}/browse/{key}")
        event = {"at": stamp(datetime.now(timezone.utc)), "kind": kind, "icon": icon, "key": key, "title": title, "text": text}
        if category:
            event["category"] = category
        events.insert(0, event)
        state["unread"] = state.get("unread", 0) + 1

    minutes = 60 * 24 if quiet else int((now - last_run).total_seconds() // 60) + 5
    jql = " AND ".join(filter(None, [config_jql(cfg), f"updated >= -{minutes}m"])) + " ORDER BY updated DESC"
    for issue in jira.board_issues(cfg["board"], jql, "summary,status,created,updated,reporter,issuetype"):
        key, f = issue["key"], issue["fields"]
        summary = oneline(f.get("summary"), 100)
        status = f["status"]["name"]
        category = f["status"].get("statusCategory", {}).get("key")
        kind = f["issuetype"]["name"]
        seen = known.get(key)
        loud = not quiet and (not cfg["statuses"] or status in cfg["statuses"])

        if loud and seen is None and parse(f["created"]) >= last_run - timedelta(minutes=5):
            reporter = (f.get("reporter") or {}).get("displayName", "?")
            alert("new", type_icon(kind), tr("notify.new", kind, key), reporter, summary, key)
        elif loud and NOTIFY_STATUS_CHANGES and seen and seen.get("status") != status:
            alert("status", "🔄", f"{key} → {status}", seen.get("status", "?") + " → " + status, summary, key, category)

        comments = jira.recent_comments(key)
        max_seen = (seen or {}).get("max_comment", 0)
        if loud:
            for c in reversed(comments):
                cid = int(c["id"])
                if cid <= max_seen or parse(c["created"]) < last_run - timedelta(minutes=5):
                    continue
                if c.get("author", {}).get("accountId") == me:
                    continue
                author = c.get("author", {}).get("displayName", "?")
                alert("comment", "💬", f"{key} · {author}", summary, oneline(c.get("body")), key)

        known[key] = {
            "type": kind,
            "status": status,
            "category": category,
            "summary": summary,
            "updated": f["updated"],
            "max_comment": max([max_seen] + [int(c["id"]) for c in comments]),
            "last_comment": next(
                (
                    {
                        "author": c.get("author", {}).get("displayName", "?"),
                        "at": c["created"],
                        "text": oneline(c.get("body"), 300),
                        "mine": c.get("author", {}).get("accountId") == me,
                    }
                    for c in comments[:1]
                ),
                None,
            ),
        }

    del events[MAX_EVENTS:]
    if "last_run" not in state or not seed:
        state["last_run"] = stamp(now)
    state.pop("error", None)
    if quiet:
        log(f"seeded {len(known)} issues ({jql}), no notifications")


def guarded(action):
    """Runs action; returns None or an error code the app translates (error.<code>)."""
    try:
        action()
        return None
    except urllib.error.HTTPError as e:
        log(f"HTTP {e.code}: {e.read()[:300]!r}")
        return "auth" if e.code in (401, 403) else f"http:{e.code}"
    except urllib.error.URLError as e:
        log(f"network: {e.reason}")
        return "offline"
    except NoToken as e:
        log(str(e))
        return "no_token"
    except NotSetUp as e:
        log(str(e))
        return "setup"


def main():
    if "--test" in sys.argv:
        cfg = config()
        notify("🐞 Menu Bar for Jira", tr("notify.test_subtitle"), tr("notify.test_message"), cfg["site"] or "https://www.atlassian.com/software/jira")
        return
    if "--meta" in sys.argv:
        error = guarded(meta)
        if error:
            print(error, file=sys.stderr)
            sys.exit(1)
        return
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with open(STATE_DIR / "lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = load_state()
        if "--mark-read" in sys.argv:
            state["unread"] = 0
            state["read_at"] = stamp(datetime.now(timezone.utc))
            save_state(state)
            return
        seed = "--resync" in sys.argv
        if not seed and "--now" not in sys.argv and "last_run" in state and not state.get("error"):
            elapsed = datetime.now(timezone.utc) - parse(state["last_run"])
            if elapsed < timedelta(minutes=config()["interval"], seconds=-15):
                return
        error = guarded(lambda: run(state, seed=seed))
        if error:
            state["error"] = error
        save_state(state)
        if error:
            sys.exit(1)


if __name__ == "__main__":
    main()
