#!/usr/bin/env python3
"""usage_report.py — `stk usage`: the tokens used in a day, or in a range of days, by model and by project.

The numbers are those that `stk publish` wrote in the records (`usage.by_hour`, references/schema.md), of every node, as
the global index has them, and those of the sessions without a record, in <node>/usage.jsonl. A transcript of this node
that is newer than them, or that is in neither, is measured now with the rules of usage.py. Nothing is written.

What is not in the numbers is said, never shown as a zero: sessions whose hours nobody kept, nodes whose last measure is
older than the end of the range, sessions whose transcript was gone before anybody measured it.
"""
import argparse, glob, json, os, re, sys
from concurrent.futures import ProcessPoolExecutor
from datetime import date, datetime, timedelta, timezone
from zoneinfo import ZoneInfo

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import usage  # noqa: E402

FIELDS = ("output", "input", "cache_write", "cache_read")
TOP = 12          # projects shown; the others are one line, and --json has them all
QUIET_DAYS = 30   # a node with no sign of life for longer than this before the range is not named in the notes


def refuse(why):
    sys.exit(f"stk: usage: {why}")


def when(stamp):
    """a date of the index as an aware datetime, None when it is not one"""
    try:
        at = datetime.fromisoformat(str(stamp).replace("Z", "+00:00"))
        if not 1970 <= at.year < 9999:   # no time zone can move it out of the calendar
            return None
        return at if at.tzinfo else at.replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def day_of(text, flag, today, refuse=refuse):
    """YYYY-MM-DD, `today`, `yesterday`; for --since also <n>d, as in `stk scan`"""
    back = re.fullmatch(r"([0-9]{1,5})d", text) if flag == "--since" else None
    try:
        if text in ("today", "yesterday") or back:
            return today - timedelta(days=int(back[1]) if back else text == "yesterday")
        if re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", text):
            return date.fromisoformat(text)
    except (ValueError, OverflowError):
        pass
    refuse(f"{flag or 'the day'} '{text}' is not a day (YYYY-MM-DD, today, yesterday{', <n>d' if flag == '--since' else ''})")


def counts_of(row):
    """the `usage` of a row; what is not in the form that usage.py writes is a format not known"""
    u = row.get("usage") or {}
    return u if usage.well_formed(u) else {"source": "unknown-format"}


def zone_of(name, refuse=refuse):
    """(time zone, how to call it); the time zone is None for the one of the system"""
    try:
        zone = ZoneInfo(name) if name else None
    except (KeyError, ValueError, OSError):
        refuse(f"timezone '{name}' is not a time zone of this system (a name like Europe/Rome, in the config or STK_TIMEZONE)")
    return zone, name or f"{datetime.now().astimezone().tzname()}, the time zone of the system"


def read_index(path):
    """the rows of the index by session id; None without an index. Of a session that two nodes have, the row
    with more tokens: one of the two went on, and the calls before that are in both"""
    output = lambda r: sum(c["output"] for c in (counts_of(r).get("by_model") or {}).values())
    try:
        with open(path, encoding="utf-8") as fh:
            return {r["session_id"]: r for r in sorted(map(json.loads, filter(str.strip, fh)), key=output)}
    except FileNotFoundError:
        return None


def add_lines(rows, canon):
    """adds to the rows the sessions that only a <node>/usage.jsonl has. Where there is a record too, born later, the line
    is what the session had used by then -> {node: the last activity of the line that ends first}"""
    oldest = {}
    for path in sorted(glob.glob(os.path.join(glob.escape(canon), "*", usage.COUNTS))):
        node = os.path.basename(os.path.dirname(path))
        lines, odd = usage.read_counts(path)
        if odd:
            print(f"[stk] usage: {len(odd)} lines of {path} cannot be read, not counted", file=sys.stderr)
        for sid, line in lines.items():
            row, u = rows.get(sid), line["usage"]
            hours = sorted(filter(None, (when(h.replace("Z", ":00:00Z")) for h in u.get("by_hour", {}))))
            last = when(line.get("last_activity_at"))
            if last:
                oldest[node] = min(last, oldest.get(node, last))
            if row is None:
                rows[sid] = {"session_id": sid, "node": node, "project": line.get("project"), "usage": u, "line": True,
                             "started_at": hours[0].isoformat() if hours else None, "last_activity_at": line.get("last_activity_at")}
                continue
            had = counts_of(row)
            if row.get("line"):   # two nodes without a record
                row["usage"] = usage.join({"usage": had}, {"usage": u})["usage"]
            elif not usage.KEYS <= had.keys():
                row["usage"] = had if had.get("by_model") else u
            elif "by_hour" in had or "by_model" not in had:
                row["usage"] = usage.settle(u, had)[0]
    return oldest


def short(n):
    return f"{n / 1e6:,.2f}M" if n >= 1e6 else f"{n / 1e3:.1f}k" if n >= 1000 else str(n)


def many(n, word="session"):
    return f"{n:,} {word}{'' if n == 1 else 's'}"


def main():
    ap = argparse.ArgumentParser(prog="stk usage", allow_abbrev=False)
    ap.add_argument("--index", required=True)
    ap.add_argument("--projects", required=True)
    ap.add_argument("--node", required=True)
    ap.add_argument("--hint", required=True, help="the command that brings the index here")
    ap.add_argument("--timezone", default="")
    ap.add_argument("--day", default="")
    ap.add_argument("--since", default="")
    ap.add_argument("--until", default="")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    sys.stdout.reconfigure(errors="backslashreplace")

    zone, zone_name = zone_of(a.timezone)
    now = datetime.now(timezone.utc).astimezone(zone)
    today = now.date()
    if a.day or not (a.since or a.until):
        since = until = day_of(a.day or "today", "", today)
    else:
        since = day_of(a.since, "--since", today) if a.since else date(2000, 1, 1)
        until = day_of(a.until, "--until", today) if a.until else today
    if since > today:
        refuse(f"{since} is still to come (today is {today}, {zone_name})")
    if since > until:
        refuse(f"the range ends ({until}) before it starts ({since})")

    local = lambda at: at.astimezone(zone).date()

    def hour_day(h):
        at = when(h.replace("Z", ":00:00Z"))
        return local(at) if at else None

    rows = read_index(a.index)
    notes = []
    if rows is None:
        rows = {}
        notes.append(f"No index of the records here ({a.index}): only the transcripts of this node. To have it: {a.hint}")
    lines_from = add_lines(rows, os.path.dirname(a.index))

    # -- what to measure now: the transcripts of this node written since the range began, newer than their record
    paths = {os.path.basename(p)[:-6]: p for p in glob.glob(os.path.join(glob.escape(a.projects), "*", "*.jsonl"))
             if not os.path.basename(p).startswith("agent-")}   # a subagent, where old versions of Claude Code put it
    todo, oldest = [], None
    size = lambda p: os.path.getsize(p) if os.path.exists(p) else 0
    for sid, path in sorted(paths.items(), key=lambda kv: -size(kv[1])):   # the longest first, or one of them is waited for at the end
        row = rows.get(sid)
        had = counts_of(row or {})
        if row and row.get("node") != a.node and had.get("by_model") and not row.get("line"):   # the same session, counted by another node
            continue
        try:
            written = max(os.path.getmtime(p) for p in [path] + usage.subagent_files(path))
            oldest = min(written, oldest or written)
            if local(datetime.fromtimestamp(written, timezone.utc)) < since:
                continue
            if row and usage.is_fresh(had, path) and ("by_hour" in had or "by_model" not in had):
                continue
        except OSError:   # gone meanwhile: its record, if there is one, has what there was
            continue
        todo.append((sid, path))
    now_read = {}
    if todo:
        with ProcessPoolExecutor(min(8, os.cpu_count() or 1, len(todo))) as ex:
            for (sid, path), (got, error, project, _) in zip(todo, ex.map(usage.measure_now, [p for _, p in todo])):
                if error:
                    print(f"[stk] usage: {sid} not measured: {type(error).__name__}: {error}", file=sys.stderr)
                    got = {"source": "unreadable"}
                now_read[sid] = got, project

    # -- the sums
    cells, sessions = {}, {"record": set(), "line": set(), "transcript": set()}   # (day, model, project) -> tokens
    unplaced, shared = [], 0          # (node, first and last activity, output tokens | why there are none); calls of a parent
    no_hours, last_measure, last_seen = {}, {}, {}   # node -> whether none of its records has hours; its last measure, activity
    latest = lambda d, node, at: d.__setitem__(node, max(filter(None, (at, d.get(node))), default=None))
    for sid in rows.keys() | now_read.keys():
        row = rows.get(sid) or {}
        node, u, project, source = row.get("node") or a.node, counts_of(row), row.get("project") or "(unknown)", "line" if row.get("line") else "record"
        first, last = when(row.get("started_at")), when(row.get("last_activity_at"))
        if row:
            if u.get("source") == "no-requests":   # a session without calls has no hours in any version
                no_hours.setdefault(node, None)
            else:
                no_hours[node] = no_hours.get(node) is not False and "by_hour" not in u
            latest(last_measure, node, when(u.get("measured_at")))
            latest(last_seen, node, last)
        if sid in now_read:
            last = None   # it goes on after what the record says
            got, folder = now_read[sid]
            if got["source"] == "no-requests" and (not u.get("by_model") or ("parent_calls" in got and u.get("parent_calls") != "excluded")):
                continue   # no calls, or those that the record of a fork had were the parent's
            if "by_model" in got:   # otherwise the record keeps what it had, as `publish` does
                u, source, project = usage.keep_gone(u, got), "transcript", not row.get("line") and row.get("project") or folder
            else:
                if got["source"] != "no-requests":
                    unplaced.append((node, first, last, "unread"))
        inside = False
        for h, models in (u.get("by_hour") or {}).items():
            day = hour_day(h)
            if day and not since <= day <= until:
                continue
            if day is None:
                unplaced.append((node, first, last, sum(c["output"] for c in models.values())))
                continue
            inside = True
            for model, c in models.items():
                cell = cells.setdefault((day, model, project), dict.fromkeys(FIELDS, 0))
                for f in FIELDS:
                    cell[f] += c[f]
        if inside:
            sessions[source].add(sid)
            shared += u.get("parent_calls") == "included"
        if u.get("incomplete") and sid not in now_read:
            begin = max(filter(None, (when(h.replace("Z", ":00:00Z")) for h in u.get("by_hour") or {})), default=first)   # the last call that it counted
            unplaced.append((node, begin, max(filter(None, (last, when(u.get("measured_at")))), default=None), "unread"))
        if u.get("by_model") and "by_hour" not in u:
            unplaced.append((node, first, last, sum(c["output"] for c in u["by_model"].values())))
        elif "by_model" not in u and sid not in now_read and u.get("source") != "no-requests":
            unplaced.append((node, first, last, "unread" if u.get("source") == "unknown-format" else "never"))

    # -- what is not in them, and only what can regard these days: between the first and the last activity of the session
    counted, later, without = {}, 0, {"never": 0, "unread": 0}
    for node, first, last, output in unplaced:
        if (last and local(last) < since) or (first and local(first) > until):
            continue
        if last and local(last) > until and not first:
            later += 1
        elif output in without:
            without[output] += 1
        else:
            counted.setdefault(node, []).append(output)
    for node in sorted(no_hours):
        mine, at = counted.get(node, []), last_measure.get(node)
        tokens = f"{many(len(mine))} active in these days, {short(sum(mine))} output in all"
        seen = max(filter(None, (at, last_seen.get(node))), default=None)
        other = node != a.node and (seen is None or (since - local(seen)).days <= QUIET_DAYS)
        if other and no_hours[node]:
            notes.append(f"{node}: NOT counted. None of its records has the hours: its stk is of an older version, or what it published since the update is not here"
                         + (f" ({tokens})" if mine else ""))
            continue
        if mine:
            notes.append(f"{node}: {tokens}, not counted: their records do not say on which day")
        if other and (at is None or local(at) <= until):
            notes.append(f"{node}: as of its last measure, {at.astimezone(zone).strftime('%Y-%m-%d %H:%M') if at else 'of unknown date'}: what it used later, if anything, is not here")
    if later:
        notes.append(f"{many(later)} without the hours ended after these days, and when they began is not known: some of their tokens may be of these days")
    if without["never"]:
        notes.append(f"{many(without['never'])} of these days never measured: there is a record, and no count of the tokens")
    if without["unread"]:
        notes.append(f"{many(without['unread'])} whose transcript cannot be read, or is of a format that stk does not know: what they used since their last measure is not counted")
    if shared:
        notes.append(f"{many(shared)} born from a fork may count some calls of the parent too")
    begin = min(filter(None, (datetime.fromtimestamp(oldest, timezone.utc) if oldest else None, lines_from.get(a.node))), default=None)
    begin = local(begin) if begin else None
    if not begin or since < begin:
        notes.append(f"{a.node} has no transcript {f'and no count older than {begin}' if begin else 'here'}: a session without a record{' that ended before' if begin else ''} is not counted")

    def table(key):
        out = {}
        for k, c in cells.items():
            t = out.setdefault(key(k), dict.fromkeys(FIELDS, 0))
            for f in FIELDS:
                t[f] += c[f]
        return out

    first = min((k[0] for k in cells), default=until) if a.until and not a.since else since
    if a.json:
        print(json.dumps({"timezone": a.timezone or now.tzname(), "since": str(first), "until": str(until),
                          "sessions": {k: len(v) for k, v in sessions.items()},
                          "rows": [{"day": str(d), "model": m, "project": p, **cells[d, m, p]} for d, m, p in sorted(cells)],
                          "notes": notes}, ensure_ascii=False))
        return
    days, models, projects = table(lambda k: str(k[0])), table(lambda k: k[1]), table(lambda k: k[2])
    printable = lambda name: "".join(c if c.isprintable() else "?" for c in name[:38])   # a folder can have any name
    line = lambda name, c: print(f"  {printable(name):38}" + "".join(f"{short(c[f]):>13}" for f in FIELDS))
    print(f"Tokens, {first}{'' if first == until else f' to {until}'} ({zone_name})")
    if cells:
        print(f"  {'':38}" + "".join(f"{f:>13}" for f in FIELDS))
        line("total", table(lambda k: 0)[0])
        by_output = lambda t: sorted(t.items(), key=lambda kv: (-kv[1]["output"], kv[0]))
        for title, part in (("day", sorted(days.items()) if first != until else []), ("model", by_output(models)), ("project", by_output(projects))):
            if part:
                print(f"by {title}")
            shown = part[:TOP] if title == "project" and len(part) > TOP + 1 else part
            for name, c in shown:
                line(name, c)
            if len(shown) < len(part):
                line(f"{len(part) - len(shown)} more", {f: sum(c[f] for _, c in part[TOP:]) for f in FIELDS})
    else:
        print("  no call found in these days")
    print(f"{many(sum(map(len, sessions.values())))}: {len(sessions['record'])} from the records, " + (f"{len(sessions['line'])} without a record, " if sessions["line"] else "") + f"{len(sessions['transcript'])} measured now from the transcripts of {a.node}")
    for n in notes:
        print(f"- {n}")


if __name__ == "__main__":
    main()
