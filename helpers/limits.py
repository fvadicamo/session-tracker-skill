#!/usr/bin/env python3
"""limits.py — what Claude Code drops without telling the user, said while there is still time.

  transcripts    deleted `cleanupPeriodDays` days after their last write: the open sessions about to lose theirs
  memory index   of a project's MEMORY.md only the first 200 lines or 25,000 characters are loaded

Read by `stk doctor`, by `stk dashboard --triage` and by `stk hook`, which runs it as a program. Standard library
alone: at the start of a session there may be no uv and no network. How Claude Code behaves here was measured on 2.1.355.

CLI (the hook): limits.py --cwd=<p> --settings=<f> [--shard=<dir> --session=<id>] [--memory]
  one line per thing to say, `say<TAB>text` for the context or `log<TAB>text` for hook.log: what was not checked, and why
"""
import argparse, glob, json, os, re, signal, sys, time, unicodedata

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import config as stkconfig  # noqa: E402

HOME = os.path.realpath(stkconfig.HOME)
MANAGED_DIR = "/Library/Application Support/ClaudeCode" if sys.platform == "darwin" else "/etc/claude-code"
# `entrypoint` of the lines that Claude Desktop and Cowork write. The cleanup keeps a transcript when the first one
# in its first 64 KiB, or the last one in its last 64 KiB, is among these: a line that does not fit there whole does
# not count (measured on Claude Code 2.1.355, like the date it goes by, which is the one of the file)
DESKTOP = ("claude-desktop", "claude-desktop-3p", "local-agent", "local_agent")
DESKTOP_WINDOW = 65536
NOTICE_DAYS = 7
INDEX_LINES, INDEX_CHARS = 200, 25000   # what is loaded of a MEMORY.md, whichever comes first
INDEX_NOTICE = 0.8


def main_folder(path):
    """the folder that stands for a project: the main checkout of its repository, from any folder or worktree of it,
    or the path itself outside git. Claude Code goes by it for the memory and for settings.local.json. Read from
    the files of git and not asked of git, which refuses the clone of another user and may be slow or missing."""
    top = path = os.path.realpath(path)
    while not os.path.exists(os.path.join(top, ".git")):
        if top == os.path.dirname(top):
            return path
        top = os.path.dirname(top)
    own = os.path.join(top, ".git")
    if os.path.isdir(own):
        return top
    try:   # a file: the one of a worktree leads to a folder with `commondir`, the one of a submodule does not
        with open(own, encoding="utf-8") as fh:
            own = os.path.join(top, fh.read().partition("gitdir:")[2].strip())
        with open(os.path.join(own, "commondir"), encoding="utf-8") as fh:
            common = os.path.realpath(os.path.join(own, fh.read().strip()))
    except (OSError, ValueError):
        return top
    return os.path.dirname(common) if os.path.basename(common) == ".git" else common   # the repository itself, if bare


def project_folder(path):
    """the name of the folder of `projects/` where Claude Code keeps what is of `path`, "" when it is not known: over
    200 characters it is cut and gets a hash"""
    own = os.environ.get("CLAUDE_CODE_PROJECT_DIR_NAME", "") if os.environ.get("CLAUDE_CONFIG_DIR") else ""
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", own):   # Claude Code ignores any other value
        own = ""
    name = own or re.sub(r"[^A-Za-z0-9]", lambda m: "-" * utf16(m[0]), unicodedata.normalize("NFC", path))
    return name if len(name) <= 200 else ""


# ---- settings of Claude Code ----------------------------------------------------
def managed_files():
    return [os.path.join(MANAGED_DIR, "managed-settings.json"),
            *sorted(glob.glob(os.path.join(glob.escape(MANAGED_DIR), "managed-settings.d", "*.json")))]


def project_files(cwd):
    """the settings files of a project, the last one wins: settings.json is read from the folder of the session
    alone, settings.local.json from the main checkout too"""
    main = main_folder(cwd)
    return [os.path.join(cwd, ".claude", "settings.json"), os.path.join(cwd, ".claude", "settings.local.json"),
            *([os.path.join(main, ".claude", "settings.local.json")] if main not in (os.path.realpath(cwd), HOME) else [])]


def read_settings(path):
    try:
        with open(path, encoding="utf-8-sig") as fh:
            data = json.loads(fh.read().strip() or "{}")   # a blank file sets nothing
    except (FileNotFoundError, NotADirectoryError):
        return {}
    except (OSError, ValueError) as e:
        raise ValueError(f"{path} cannot be read ({e.__class__.__name__})") from None
    if not isinstance(data, dict):
        raise ValueError(f"{path} is not a JSON object")
    return data


# ---- transcripts ----------------------------------------------------------------
def retention(user_settings, cwd=None):
    """-> (days a transcript is kept, days for one of Desktop or Cowork or None for ever, where the first comes
    from). ValueError when a settings file cannot be read or has a value that is not valid: Claude Code
    then pauses its cleanup, and the default would be a guess. A managed value holds whatever the others are."""
    def read(path):
        data = read_settings(path)
        for key, least in (("cleanupPeriodDays", 1), ("desktopSessionCleanupPeriodDays", 0)):
            v = data.get(key, least)
            if type(v) not in (int, float) or v != v // 1 or v < least:   # 60.0 is a whole number there too
                raise ValueError(f"{path}: {key} is not a whole number from {least} up")
        return data
    managed, desktop = {}, None
    for path in managed_files():
        data = read(path)
        desktop = data.get("desktopSessionCleanupPeriodDays", desktop)
        if "cleanupPeriodDays" in data:
            managed = {"days": int(data["cleanupPeriodDays"]), "source": path}
    if managed:
        return managed["days"], managed["days"], managed["source"]
    user = read(user_settings)
    days, source = 30, "the default"
    for path, data in ((user_settings, user), *((p, read(p)) for p in project_files(cwd or os.getcwd()))):
        if "cleanupPeriodDays" in data:   # the last one wins
            days, source = int(data["cleanupPeriodDays"]), path
    if desktop is None:
        desktop = user.get("desktopSessionCleanupPeriodDays", 0)
    return days, max(days, desktop) if desktop else None, source


def field(frontmatter, key):
    """a field of a record that holds one word or one line, read without yaml"""
    m = re.search(rf"(?m)^{key}:[ \t]+(.*?)[ \t]*$", frontmatter)
    v = m[1] if m and m[1] not in ("null", "~") else ""
    return v[1:-1].replace("''", "'") if v[:1] == "'" else v[1:-1] if v[:1] == '"' else v


def read_open(records):
    """-> the frontmatter (text) of a session that is not closed, or None. One where a pass found nothing open, and
    without a `future` note, counts as closed. One that no pass has read is open: its transcript is all there is to
    read. So is one with a damaged record."""
    found = None
    for path in records:
        try:
            with open(path, encoding="utf-8") as fh:
                raw = fh.read()
        except (OSError, ValueError):
            raw = ""
        parts = stkconfig.split_frontmatter(raw) if raw.startswith("---") else None
        if not parts:
            found = found or ""
            continue
        if field(parts[0], "status").partition(" ")[0] in ("done", "dropped", "superseded"):
            return None
        extracted, notes = stkconfig.split_body(parts[1])
        if "open: []" not in extracted.splitlines() or "(future):" in notes:
            found = found or parts[0]
    return found


def from_desktop(path):
    def entrypoint(lines):
        for ln in lines:
            if b'"entrypoint"' in ln:
                try:
                    return json.loads(ln)["entrypoint"]
                except (ValueError, KeyError, TypeError):   # cut short, or the word is in a text
                    pass
    with open(path, "rb") as fh:
        head = fh.read(DESKTOP_WINDOW)
        fh.seek(max(0, os.fstat(fh.fileno()).st_size - DESKTOP_WINDOW))
        tail = fh.read()
    return entrypoint(head.split(b"\n")) in DESKTOP or entrypoint(reversed(tail.split(b"\n"))) in DESKTOP


def transcripts(home):
    """{session: (last write, path)}, the last written one if a session has more"""
    last = {}
    for path in glob.iglob(os.path.join(glob.escape(home), "projects", "*", "*.jsonl")):
        sid = os.path.basename(path)[:-6]
        try:
            last[sid] = max(last.get(sid, (0, "")), (os.path.getmtime(path), path))
        except OSError:   # gone meanwhile
            pass
    return last


def goes_at(written, path, days, desktop_days):
    """when the cleanup may take a transcript, None if never"""
    keep = desktop_days if desktop_days != days and from_desktop(path) else days
    return written + keep * 86400 if keep else None


def expiring(home, shard, days, desktop_days, until, project=None):
    """[(when, session, name)] of the open sessions whose transcript goes before `until`, the first to go first.
    With `project`, a main_folder, only its sessions, those of its worktrees and subfolders included."""
    old = {sid: (w, p) for sid, (w, p) in transcripts(home).items() if w + days * 86400 <= until}
    records, folders, out = {}, {}, []
    within = project + os.sep if project and project != HOME and os.path.exists(os.path.join(project, ".git")) else None
    for path in glob.iglob(os.path.join(glob.escape(shard), "*", "*.md")) if old else ():
        records.setdefault(os.path.basename(path)[:-3], []).append(path)
    for sid, (written, path) in old.items():
        fm = read_open(records.get(sid, ()))
        if fm is None:
            continue
        if project:
            at = field(fm, "project_path")
            if at not in folders:
                # of a folder that is gone (a worktree removed) only the place is left to go by, inside a repository
                folders[at] = main_folder(at) == project if os.path.isdir(at) else bool(within) and at.startswith(within)
            if not folders[at]:
                continue
        try:
            when = goes_at(written, path, days, desktop_days)
        except OSError:
            continue
        if when and when <= until:
            out.append((when, sid, field(fm, "name")))
    return sorted(out)


def on_day(when, now):
    if when >= 253402300800:   # a period that means never
        return "after the year 9999"
    return "at its next cleanup" if when <= now else "on " + time.strftime("%Y-%m-%d", time.gmtime(when))


# ---- memory index ---------------------------------------------------------------
def memory_index(cwd, user_settings):
    """-> (path of the MEMORY.md that a session in cwd loads, "") or ("", why there is none to look at)"""
    def setting(key):
        value = None
        for path in (user_settings, *project_files(cwd), *managed_files()):
            try:
                value = read_settings(path).get(key, value)
            except ValueError:   # Claude Code leaves out the whole file
                pass
        return value
    off = os.environ.get("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "").lower()
    if off in ("1", "true", "yes", "on") or (not off and setting("autoMemoryEnabled") is False):
        return "", "auto memory is off"
    for var in ("CLAUDE_COWORK_MEMORY_PATH_OVERRIDE", "CLAUDE_CODE_REMOTE_MEMORY_DIR"):
        if os.environ.get(var):
            return "", f"{var} moves the memory folder"
    folder = setting("autoMemoryDirectory")
    if isinstance(folder, str) and folder.startswith(("/", "~/")):
        folder = os.path.expanduser(folder)
    else:
        name = project_folder(main_folder(cwd))
        if not name:
            return "", "the path of the project is too long to know its memory folder"
        folder = os.path.join(os.path.dirname(user_settings), "projects", name, "memory")
    path = os.path.join(folder, "MEMORY.md")
    return (path, "") if os.path.isfile(path) else ("", f"no {path}")


def utf16(text):
    """its length as JavaScript has it: an emoji is two"""
    return len(text.encode("utf-16-le", "surrogatepass")) // 2


def index_size(path):
    """-> (lines, characters) that count for the limit: without the frontmatter and the comments, which are not loaded.
    A comment that does not start its line may be inside an entry, where it is loaded: it counts."""
    with open(path, encoding="utf-8-sig", errors="replace") as fh:
        text = fh.read()
    text = re.sub(r"\A---[ \t]*\n(.*?\n)?---[ \t]*(\n|\Z)", "", text, flags=re.S)
    text = re.sub(r"^<!--.*?-->", "", text, flags=re.S | re.M).strip()
    return text.count("\n") + 1 if text else 0, utf16(text)


def index_report(path):
    """-> ("over" the limit, "near" it or "", what to say)"""
    lines, chars = index_size(path)
    over = lines > INDEX_LINES or chars > INDEX_CHARS
    near = lines > INDEX_LINES * INDEX_NOTICE or chars > INDEX_CHARS * INDEX_NOTICE
    return ("over" if over else "near" if near else "",
            f"{path} has {lines} lines and {chars} characters, and Claude Code loads the first {INDEX_LINES} lines or {INDEX_CHARS} characters"
            + (": its end does not reach a session" if over else ""))


# ---- the hook -------------------------------------------------------------------
def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False)
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--settings", required=True, help="settings.json of the user; its folder is the home of Claude Code")
    ap.add_argument("--shard", default="", help="look for the open sessions of this project about to lose their transcript")
    ap.add_argument("--session", default="", help="the one that is starting: it is about to be written, so it is left out")
    ap.add_argument("--memory", action="store_true", help="look at the size of the memory index of this project")
    a = ap.parse_args()
    signal.alarm(5)   # a session does not wait for this: past it the program ends, and the hook logs it
    def out(kind, text):
        print(kind, " ".join(text.split()), sep="\t", flush=True)
    if a.shard:
        try:
            days, desktop_days, _ = retention(a.settings, a.cwd)
        except ValueError as e:
            out("log", f"unchecked:hook_transcript_expiry {e}")
        else:
            now = time.time()
            soon = [s for s in expiring(os.path.dirname(a.settings), a.shard, days, desktop_days, now + NOTICE_DAYS * 86400, main_folder(a.cwd))
                    if s[1] != a.session]
            if soon:
                many, which = len(soon) > 1, ", ".join(f"{sid[:8]} {name}".strip() for _, sid, name in soon[:3]) + (f" and {len(soon) - 3} more" if len(soon) > 3 else "")
                out("say", f"{len(soon)} open session{'s' * many} of this project will lose {'their transcripts' if many else 'its transcript'} to the cleanup "
                           f"of Claude Code (cleanupPeriodDays: {days}), {'the first ' * many}{on_day(soon[0][0], now)}: {which}. In your first turn tell the user in one line, "
                           "with the ways out: resume it, close it with its open points written down, or raise cleanupPeriodDays. Do none of them unless asked.")
    if a.memory:
        path, why = memory_index(a.cwd, a.settings)
        try:
            state, text = index_report(path) if path else ("", "")
        except OSError as e:
            state, why = "", f"{path} cannot be read ({e.__class__.__name__})"
        if why:
            out("log", f"unchecked:hook_memory_index {why}")
        if state:
            out("say", f"The memory index of this project is {state} its limit: {text}. In your first turn tell the user in one line; "
                       "shorten it only if asked.")


if __name__ == "__main__":
    main()
