#!/usr/bin/env python3
"""config.py — node configuration shared by the Python helpers.

Same contract as `_cfg_get` / `_cfg_resolve` in `bin/stk` (keep the two in step):
  file        ${XDG_CONFIG_HOME:-~/.config}/session-tracker/config, `key=value` lines,
              `#` comments only at the start of a line, optional single or double quotes
              around the value; a leading `~/` is expanded on local paths only (data_dir,
              naming_map, hook_extra_context_file, and canon_path when canon_mode is local:
              with ssh the remote shell expands it)
  precedence  environment (STK_*) > file > default; an empty variable counts as unset
  lists       comma- or whitespace-separated
  on/off      the hook_* switches; any other value is treated as off by the hook (logged)
  paths       data_dir, naming_map, hook_extra_context_file and canon_path (local mode) are
              absolute or start with `~/`; a relative one is a config error (path_errors):
              it would resolve against the caller's cwd, a different folder for every session

Defaults are neutral: local store under data_dir, no remote host, git untouched, empty
node and alias lists, hook clauses off, naming policy `warn` (the hook proposes a name,
`close` reports a non-conforming one but accepts it). Nothing here names a real node.
"""
import os

HOME = os.path.expanduser("~")

# key -> (environment variable, default). The defaults of canon_path and naming_map depend on
# data_dir and are filled in by load().
KEYS = {
    "data_dir":                ("STK_LOCAL",                   os.path.join(HOME, ".local", "session-tracker")),
    "node":                    ("STK_NODE",                    ""),
    "canon_mode":              ("STK_CANON_MODE",              "local"),
    "canon_host":              ("STK_CANON_HOST",              ""),
    "canon_path":              ("STK_CANON_PATH",              ""),
    "canon_git":               ("STK_CANON_GIT",               "off"),
    "known_nodes":             ("STK_KNOWN_NODES",             ""),
    "remote_aliases":          ("STK_REMOTE_ALIASES",          ""),
    "pilot_commands":          ("STK_PILOT_COMMANDS",          ""),
    "doctor_remotes":          ("STK_DOCTOR_REMOTES",          ""),
    "timezone":                ("STK_TIMEZONE",                ""),
    "naming_policy":           ("STK_NAMING_POLICY",           "warn"),
    "naming_map":              ("STK_NAMING_MAP",              ""),
    "hook_ask_intent":         ("STK_HOOK_ASK_INTENT",         "off"),
    "hook_placement":          ("STK_HOOK_PLACEMENT",          "off"),
    "hook_primary_check":      ("STK_HOOK_PRIMARY_CHECK",      "off"),
    "hook_tmux_tab":           ("STK_HOOK_TMUX_TAB",           "off"),
    "hook_transcript_expiry":  ("STK_HOOK_TRANSCRIPT_EXPIRY",  "off"),
    "hook_memory_index":       ("STK_HOOK_MEMORY_INDEX",       "off"),
    "hook_extra_context_file": ("STK_HOOK_EXTRA_CONTEXT_FILE", ""),
}
LIST_KEYS = ("known_nodes", "remote_aliases", "pilot_commands", "doctor_remotes")
# local paths: a leading ~/ is expanded (canon_path only when canon_mode is local, see load)
LOCAL_PATH_KEYS = ("data_dir", "naming_map", "hook_extra_context_file")
# paths that must be absolute (after the ~/ expansion); canon_path only in local mode
PATH_KEYS = ("data_dir", "canon_path", "naming_map", "hook_extra_context_file")


def config_path():
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config")
    return os.path.join(base, "session-tracker", "config")


# the same explicit ASCII set bin/stk trims (never the locale's [:space:]: U+00A0 stays on every platform)
WS = " \t\r\n"


def read_file(path):
    """Parse a key=value file. Unknown keys are kept (the caller decides). Missing file -> {}.
    Bytes that are not UTF-8 are replaced, not fatal: bash reads the same file byte by byte."""
    out = {}
    if not path or not os.path.isfile(path):
        return out
    with open(path, encoding="utf-8", errors="replace") as fh:
        for ln in fh:
            ln = ln.strip(WS)
            if not ln or ln.startswith("#") or "=" not in ln:
                continue
            k, v = ln.split("=", 1)
            k, v = k.strip(WS), v.strip(WS)
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            out[k] = v
    return out


def split_list(value):
    return [t for t in (value or "").replace(",", " ").split() if t]


def declared(key, raw=None):
    """True when the key's value comes from the environment or the file, not from the default.
    `naming_map` declared but missing is a config error (the guard must not pass as if the map
    were simply absent); the default path missing just means the generic rules apply."""
    raw = read_file(config_path()) if raw is None else raw
    return bool(os.environ.get(KEYS[key][0]) or raw.get(key))


def path_errors(cfg):
    """One message per relative path in PATH_KEYS (same rule as `_paths_errors` in bin/stk)."""
    out = []
    for key in PATH_KEYS:
        v = cfg.get(key) or ""
        if key == "canon_path" and cfg.get("canon_mode") != "local":
            continue
        if v and not v.startswith("/"):
            out.append(f"{key}={v} relative: config paths are absolute or start with ~/")
    return out


def load(path=None):
    """Resolved configuration: every key of KEYS, env > file > default; lists as lists."""
    raw = read_file(path or config_path())
    cfg = {}
    for key, (env, default) in KEYS.items():
        # An empty environment variable counts as unset, as `${VAR:-}` does in bin/stk.
        cfg[key] = os.environ.get(env) or raw.get(key) or default
    def _tilde(v):
        return os.path.join(HOME, v[2:]) if v.startswith("~/") else v
    for key in LOCAL_PATH_KEYS:
        cfg[key] = _tilde(cfg[key])
    # the store default holds on-host only: with ssh the path is the host's and stays unset
    if cfg["canon_mode"] == "local":
        cfg["canon_path"] = _tilde(cfg["canon_path"]) or os.path.join(cfg["data_dir"], "store")
    # the map lands where `sync pull` copies it from the canon, next to the mirror
    cfg["naming_map"] = cfg["naming_map"] or os.path.join(cfg["data_dir"], "naming-map.yaml")
    for key in LIST_KEYS:
        cfg[key] = split_list(cfg[key])
    return cfg


FRONTMATTER_RE = r"(?m)^---[ \t]*$\n?"


def split_frontmatter(raw):
    """-> (frontmatter_text, body) of a record, or None when there is no frontmatter.
    The delimiter is a LINE of three dashes: a `---` inside a value (a name, a path, a note)
    is data. The index script in bin/stk and dashboard.py carry the same regex inline,
    because they run on the canon host where this module is not available."""
    import re
    parts = re.split(FRONTMATTER_RE, raw, maxsplit=2)
    if len(parts) < 3:
        return None
    return parts[1], parts[2]


def split_body(body):
    """-> (extracted, user_notes): the text of the two sections of a record's body, headings and
    trailing newlines excluded. `## user_notes` is the last section, so all that follows its heading
    is notes, a line that starts with `## ` included: a rewrite must not drop it. Lines end at \\n
    alone, or the notes would not come back byte for byte."""
    import re
    parts = re.split(r"(?m)^## [^\S\n]*user_notes[^\S\n]*$\n?", body, maxsplit=1)
    head = re.split(r"(?m)^## [^\S\n]*extracted[^\S\n]*$\n?", parts[0], maxsplit=1)
    return tuple(p[1].rstrip("\n") if len(p) > 1 else "" for p in (head, parts))


def stringify_datetimes(o):
    """the same value with every datetime as ISO 8601 text, `Z` for UTC: YAML reads a bare date as one"""
    from datetime import datetime
    if isinstance(o, dict):
        return {k: stringify_datetimes(v) for k, v in o.items()}
    if isinstance(o, list):
        return [stringify_datetimes(v) for v in o]
    if isinstance(o, datetime):
        s = o.isoformat()
        return s[:-6] + "Z" if s.endswith("+00:00") else s
    return o


LIST_FIELDS = ("tags", "links", "children", "pilots", "piloted_by")   # as `lists` in the index script of bin/stk


def read_record(md_path):
    """-> (frontmatter dict, extracted, user_notes) of a record that exists. ValueError, with its path,
    when the frontmatter cannot be read: a writer must stop there, because the record it would start
    instead replaces everything the damaged one still holds. A field of lists edited by hand may hold one
    value: it is a list with that value, as it is in the file (`tags: ops`, which a writer would take for
    three tags of one letter; 007 is not 7)."""
    import yaml
    try:
        with open(md_path, encoding="utf-8") as fh:
            raw = fh.read()
        parts = split_frontmatter(raw) if raw.startswith("---") else None
        fm = yaml.safe_load(parts[0]) if parts else None
        why = "no frontmatter between two `---` lines" if not isinstance(fm, dict) else ""
    except (ValueError, yaml.YAMLError) as e:   # ValueError: not UTF-8, or a date like 2026-13-45
        why = " ".join(str(e).split())
    if why:
        raise ValueError(f"{md_path}: unreadable record, left as it is ({why}): repair it by hand, then run this again")
    single = [k for k in LIST_FIELDS if not isinstance(fm.get(k), (list, type(None)))]
    if single:
        typed = yaml.load(parts[0], Loader=yaml.BaseLoader)
        fm.update((k, [fm[k]] if isinstance(fm[k], dict) else [typed[k]] if typed.get(k) else []) for k in single)
    return (stringify_datetimes(fm), *split_body(parts[1]))


def record_text(fm, extracted, user_notes):
    """the text of a record, from what read_record gives"""
    import yaml
    # one key per line also when no value is a list, where None would give one `{...}` line: bin/stk reads lines
    flow = None if any(isinstance(v, (list, dict)) for v in fm.values()) else False
    text = yaml.safe_dump(fm, allow_unicode=True, sort_keys=False, default_flow_style=flow, width=1000)
    return (f"---\n{text}---\n" + (f"## extracted\n{extracted}\n\n" if extracted else "## extracted\n\n")
            + (f"## user_notes\n{user_notes}\n" if user_notes else "## user_notes\n"))


def lock_staging():
    """The lock that every writer of a record of the staging holds from its read to its write, or the
    last of two would drop what the other wrote. Closing the returned file releases it, and so does the
    end of the process, killed or not: nothing is left behind to clean. One lock for the whole staging,
    because it is held for a few milliseconds. TimeoutError when another process keeps it for
    STK_LOCK_WAIT seconds. `_staging_lock` in bin/stk is the same for `note`."""
    import fcntl, time
    data_dir = load()["data_dir"]
    os.makedirs(data_dir, exist_ok=True)
    fh = open(os.path.join(data_dir, "shard.lock"), "a")
    wait = float(os.environ.get("STK_LOCK_WAIT") or 10)
    end = time.monotonic() + wait
    while True:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fh
        except BlockingIOError:
            if time.monotonic() >= end:
                raise TimeoutError(f"another stk process holds {fh.name} for more than {wait:g} s: record not written, run it again") from None
            time.sleep(0.01)
        except OSError:   # a filesystem without locks: the write goes on without, as it did before there was one
            return fh


def write_record(md_path, text):
    """writes a record whole: a reader sees the old one or the new one"""
    import tempfile
    os.makedirs(os.path.dirname(md_path), exist_ok=True)
    # an exclusive temporary file in the record's folder (mkstemp: created, never followed, so a
    # pre-existing symlink of a predictable name cannot redirect the write), then an atomic rename
    fd, tmp = tempfile.mkstemp(prefix=f".{os.path.basename(md_path)}.", suffix=".tmp", dir=os.path.dirname(md_path))
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(text)
    # mkstemp creates 0600: a rewritten record keeps the mode it had, a new one takes the umask's
    # (a shared canon is read by other accounts after rsync -a)
    try:
        mode = os.stat(md_path).st_mode & 0o777
    except FileNotFoundError:
        umask = os.umask(0); os.umask(umask)
        mode = 0o666 & ~umask
    os.chmod(tmp, mode)
    os.replace(tmp, md_path)


def _canon_root(node):
    """the node's slice of the canon as this host sees it: the canon itself, or the mirror of a remote one"""
    cfg = load()
    return os.path.join(cfg["canon_path"] if cfg["canon_mode"] == "local" else os.path.join(cfg["data_dir"], "canon"), node)


def record_project(fm, path, project):
    """the `project` of a record whose session is in `path`. A worktree that Claude Code made is not a project: the record
    keeps the one of its repo"""
    repo, in_worktree, _ = path.partition("/.claude/worktrees/")
    return fm["project"] if in_worktree and fm.get("project") == os.path.basename(repo) else project


def record_folders(shard, node, sid, folder):
    """every folder that has a record of the session, the one to write in first: the staging's before the
    canon's, `folder` (the one of the transcript) before the others, _unindexed last. A session has one
    record, which stays where it was first written; up to 2.3.0 it could end up with more. `_find_record`
    in bin/stk is the same for the writers in bash."""
    found = []
    for root in (shard, _canon_root(node)):
        # in the order of the paths in bytes, which is the one of the shell's glob there: `a-b/` before `a/`
        folders = sorted((d.name for d in os.scandir(root) if d.is_dir() and not d.name.startswith(".")),
                         key=lambda d: os.fsencode(d + "/")) if os.path.isdir(root) else []
        found += [d for d in sorted(folders, key=lambda d: d != folder) if d not in found and os.path.isfile(os.path.join(root, d, f"{sid}.md"))]
    return sorted(found, key=lambda d: d == "_unindexed")


def restore_record(md_path, node):
    """a record that the staging lost and the canon has goes back in its place, or the caller would
    start an empty one and the next publish would put it over the full one. From the canon itself when
    it is on this host (what it no longer has was removed on purpose), otherwise from the mirror, as old
    as the last `sync pull`. `_restore_record` in bin/stk is the same for `note`."""
    import shutil, sys
    if os.path.exists(md_path):
        return
    project, name = os.path.split(md_path)
    src = os.path.join(_canon_root(node), os.path.basename(project), name)
    if os.path.isfile(src):
        os.makedirs(project, exist_ok=True)
        tmp = os.path.join(project, f".{name}.{os.getpid()}.tmp")
        shutil.copy(src, tmp)
        os.replace(tmp, md_path)
        print(f"[stk] {name[:-3]}: not in the staging, record restored from {src}", file=sys.stderr)


def one_line(text):
    """a value of `## extracted` on the one line its readers take: they stop at the end of the line,
    and a second line that starts with `## ` or `open:` would read as a heading or as a field."""
    return " ".join(p.strip() for p in str("" if text is None else text).splitlines() if p.strip())


def title_name(title):
    """the name a record takes from the title of its session: without the `wip-` marker, which says in the title
    that the session is not closed. In a record `status` says it (references/naming.md)."""
    return title[4:] if title.startswith("wip-") else title
