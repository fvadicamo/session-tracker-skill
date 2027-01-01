#!/usr/bin/env python3
"""search.py — `stk search`: when something was talked about, in which session, and in which words.

Two sources. What was said in the conversations of this node is in <data_dir>/search.db, which this file fills from the
transcripts before every answer: a transcript is deleted after some time, and its text stays there. Names, notes and
digests are read from the records, of every node, at every question. References: references/search.md.

A word is matched in the same way in both: by the `unicode61` tokenizer of SQLite FTS5, without accents and case.
"""
import argparse, glob, hashlib, json, os, re, shlex, shutil, sqlite3, stat, subprocess, sys, time, unicodedata
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import date, datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import config as stkconfig  # noqa: E402
import usage_report  # noqa: E402

VERSION = 1   # of the schema, in `user_version`. The text of a deleted transcript is nowhere else: a new one migrates
SCHEMA = """
create table transcript(session_id text primary key, read_bytes integer, tail_hash text, entrypoint text, cwd text, program text, known integer, strange integer, other integer);
create table turn(id integer primary key, session_id text, uuid text, at text, who text, text text, unique(session_id, uuid));
create virtual table turn_fts using fts5(text, content='turn', content_rowid='id', tokenize='unicode61 remove_diacritics 2');
create trigger turn_insert after insert on turn begin insert into turn_fts(rowid, text) values (new.id, new.text); end;
create trigger turn_update after update of text on turn begin insert into turn_fts(turn_fts, rowid, text) values ('delete', old.id, old.text); insert into turn_fts(rowid, text) values (new.id, new.text); end
"""
# one line for each turn, and a last one that says of which session they are. `known`: the entries of the types that a
# conversation has; `strange`: those of them where what is said may be in a form that `turn` does not read, and the lines
# that are no JSON; `other`: the entries of other types that could be a message
READ = """def strange: (.timestamp | type) != "string" or ((try .message.content catch null) | if type == "array"
        then any(.[]; type != "object" or (.type | type) != "string" or (.type == "text") != ((.text | type) == "string")) else type != "string" end);
    foreach ((inputs | if type == "string" then select(test("\\\\S")) | fromjson? // {broken: true} else . end | objects), null) as $e
    ({entrypoint: null, cwd: null, known: 0, strange: 0, other: 0};
     if $e == null then . else .entrypoint //= ($e.entrypoint | strings // null) | .cwd = ((try ($e | folder | strings) catch null) // .cwd)
        | if $e.type == "user" or $e.type == "assistant" then .known += 1 | if $e | strange then .strange += 1 else . end
          elif $e.type == "system" then .known += 1 elif $e.broken == true then .strange += 1
          elif ($e.type | type) != "string" or $e.message != null then .other += 1 else . end end;
     if $e == null then . else ([$e | turn?] | first | values | .uuid = ($e.uuid | strings // null)) end)"""
TAIL = 1024
ROWS = {"past": "note", "present": "note", "future": "note", "intent": "note", "placement": "note",
        "decisions": "decision", "open": "open", "goal": "goal", "summary": "summary", "done": "done"}


def refuse(why):
    sys.exit(f"stk: search: {why}")


def say(text):
    print(f"[stk] search: {text}", file=sys.stderr, flush=True)


# -- the text of the conversations of this node
def connect(path):
    """the database, made if it is not there: readable by its owner alone, whatever the folder and the umask"""
    wait = float(os.environ.get("STK_LOCK_WAIT") or 10)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
        os.fchmod(fd, stat.S_IRUSR | stat.S_IWUSR)   # one that comes back from a backup may have another mode
        os.close(fd)
        db = sqlite3.connect(path, timeout=wait, isolation_level=None)
        if not db.execute("pragma user_version").fetchone()[0]:
            db.execute("begin immediate")
            if not db.execute("pragma user_version").fetchone()[0]:   # another stk may have made it meanwhile
                for statement in re.split(r";\n", SCHEMA.strip()):
                    db.execute(statement)
                db.execute(f"pragma user_version = {VERSION}")
            db.execute("commit")
        found = db.execute("pragma user_version").fetchone()[0]
    except (OSError, sqlite3.Error) as e:
        refuse(f"{path} cannot be used ({e}). It may hold text that is nowhere else: nothing was changed")
    if found > VERSION:
        refuse(f"{path} was written by a newer version of stk (schema {found}, this one knows {VERSION}): update stk")
    return db


def whole_lines(fh, size):
    """where the last whole line ends: a line may still be half written"""
    end = size
    while end > 0:
        start = max(0, end - 65536)
        fh.seek(start)
        at = fh.read(end - start).rfind(b"\n")
        if at >= 0:
            return start + at + 1
        end = start
    return 0


def tail_hash(fh, end):
    fh.seek(max(0, end - TAIL))
    return hashlib.sha256(fh.read(min(TAIL, end))).hexdigest()


def mark(program):
    return hashlib.sha256(program.encode()).hexdigest()[:16]


def read(path, known, program):
    """what a transcript has beyond what was read: None if nothing, or (from the beginning?, end, hash, turns, session)"""
    with open(path, "rb", buffering=0) as fh:   # jq goes on from where this is: a buffer would be ahead of it
        end = whole_lines(fh, os.fstat(fh.fileno()).st_size)
        offset, was, by = known or (0, None, None)
        if known and offset is None:   # the user made it forgotten
            return None
        if known and (by != mark(program) or offset > end or tail_hash(fh, offset) != was):
            # this stk reads the conversations in another way, or this one is shorter or has another text: all of it again
            offset = 0
        elif offset == end and known:
            return None
        fh.seek(offset)
        run = subprocess.run(["jq", "-cn", program], stdin=fh, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if run.returncode:   # a line that is no JSON, or is half written: line by line, and the whole ones alone
            fh.seek(offset)
            run = subprocess.run(["jq", "-cRn", program], input=fh.read(end - offset), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if run.returncode:
            raise ValueError("jq cannot read it")
        *turns, session = map(json.loads, run.stdout.splitlines())
        if not session:
            raise ValueError("no end in what jq says")
        return offset == 0, end, tail_hash(fh, end), turns, session


def update(db, projects, program):
    """adds to the database what the transcripts have and it has not -> the number of transcripts that cannot be read.
    Nothing is ever taken away. The turns of a transcript and the point up to which it was read are in one transaction:
    stopped at any moment, the next run goes on from there."""
    if not shutil.which("jq"):
        refuse("jq is not in the PATH, and without it no conversation can be read")
    known = {sid: k for sid, *k in db.execute("select session_id, read_bytes, tail_hash, program from transcript")}
    paths = [p for p in glob.glob(os.path.join(glob.escape(projects), "*", "*.jsonl")) if not os.path.basename(p).startswith("agent-")]
    size = lambda p: os.path.getsize(p) if os.path.exists(p) else 0
    if not known and paths:
        say(f"first run, reading the {len(paths):,} conversations of this node ({sum(map(size, paths)) / 1e9:.1f} GB)")
    elif any(n is not None and by != mark(program) for n, _, by in (known[s] for s in known.keys() & {os.path.basename(p)[:-6] for p in paths})):
        say("this version reads the conversations in another way: reading again those that are still there")

    def store(batch):   # many together, or the disk would be waited for at each
        db.execute("begin immediate")
        for sid, (whole, end, tail, turns, session) in batch:
            if db.execute("select 1 from transcript where session_id = ? and read_bytes is null", (sid,)).fetchone():
                continue   # forgotten while it was being read
            db.executemany("insert into turn(session_id, uuid, at, who, text) values (?, ?, ?, ?, ?) "
                           "on conflict do update set text = excluded.text where instr(excluded.text, text) and excluded.text != text",
                           [(sid, t["uuid"] or hashlib.sha256(json.dumps([t["at"], t["who"], t["text"]]).encode()).hexdigest(),
                             t["at"], t["who"], t["text"]) for t in turns])
            db.execute("""insert into transcript values (?, ?, ?, ?, ?, ?, ?, ?, ?) on conflict do update set read_bytes = excluded.read_bytes,
                tail_hash = excluded.tail_hash, entrypoint = coalesce(entrypoint, excluded.entrypoint), cwd = coalesce(excluded.cwd, cwd),
                program = excluded.program, known = excluded.known + iif(?, 0, known), strange = excluded.strange + iif(?, 0, strange),
                other = excluded.other + iif(?, 0, other)""",
                       (sid, end, tail, session["entrypoint"], session["cwd"], mark(program), session["known"], session["strange"], session["other"], whole, whole, whole))
        db.execute("commit")
    failed, batch, began = 0, [], time.monotonic()
    with ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
        jobs = {pool.submit(read, p, known.get(os.path.basename(p)[:-6]), program): p for p in sorted(paths, key=size, reverse=True)}
        try:
            for job in as_completed(jobs):
                sid = os.path.basename(jobs.pop(job))[:-6]
                try:
                    got = job.result()
                except FileNotFoundError:   # deleted or moved meanwhile
                    continue
                except Exception as e:   # one that cannot be read does not stop the others
                    failed += 1
                    say(f"{sid} not read: {type(e).__name__}: {e}")
                    continue
                if got:
                    batch.append((sid, got))
                if batch and time.monotonic() - began > 0.5:
                    store(batch)
                    batch, began = [], time.monotonic()
            if batch:
                store(batch)
        except BaseException:
            pool.shutdown(wait=False, cancel_futures=True)
            raise
    return failed


# -- the records of every node
def record_texts(path):
    """(kind, day or None, text) of what a record says: the lines of its digest, and its notes"""
    with open(path, encoding="utf-8", errors="replace") as fh:
        parts = stkconfig.split_frontmatter(fh.read())
    digest, notes = stkconfig.split_body(parts[1]) if parts else ("", "")
    key = None
    for line in digest.split("\n"):
        m = re.match(r"(?:([a-z_]+):|  - )\s*(.*)", line)
        if not m:
            continue
        key = m[1] or key
        if key in ROWS and m[2].strip() not in ("", "[]"):
            yield ROWS[key], None, m[2].strip()
    for line in notes.split("\n"):
        m = re.match(r"- ([0-9]{4}-[0-9]{2}-[0-9]{2}) \(([a-z]+)\): (.*?)(?:\s*<!-- nid:\S* -->)?$", line)
        if m:
            yield ROWS.get(m[2], "note"), m[1], m[3]


def read_records(canon, shard, node):
    """rows of the index by session id, and the texts of the records: [session id, kind, day, text]. Of this node also
    those of the staging, which has the notes that are not published yet"""
    rows = {}
    try:
        with open(os.path.join(canon, "index.jsonl"), encoding="utf-8") as fh:
            for r in map(json.loads, filter(str.strip, fh)):
                if r["session_id"] not in rows or r.get("node") == node:
                    rows[r["session_id"]] = r
    except FileNotFoundError:
        pass
    texts, digests = {}, set()   # texts as keys: a record is the same in the staging and in the canon
    for path in glob.glob(os.path.join(glob.escape(shard), "*", "*.md")) + glob.glob(os.path.join(glob.escape(canon), "*", "*", "*.md")):
        sid = os.path.basename(path)[:-3]
        try:
            of_record = [(sid, *t) for t in record_texts(path)]
        except OSError:
            continue
        if path.startswith(os.path.join(shard, "")):
            digests.update(sid for _, _, day, _ in of_record if not day)
        elif os.path.basename(os.path.dirname(os.path.dirname(path))) == node and sid in digests:
            of_record = [t for t in of_record if t[2]]   # published before the one of the staging: its digest is an old one
        texts.update(dict.fromkeys(of_record))
    texts.update(dict.fromkeys((sid, "name", None, r["name"]) for sid, r in rows.items() if r.get("name")))
    return rows, list(texts)


# -- the question
def query_of(word):
    """an argument as FTS5 wants it: a word or a phrase, never its syntax; `*` at the end takes what begins so"""
    text = word.encode("utf-8", "replace").decode().rstrip("*")
    if not re.search(r"\w", text.replace("_", "")):
        refuse(f"'{word}' has no letter and no digit")
    return '"' + text.replace('"', '""') + '"' + ("*" if word.endswith("*") else "")


def clean(text):
    """on one line, and without the characters that a terminal obeys: a conversation can have quoted them"""
    text = re.sub(r"\s+", " ", re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", str(text or "")))
    return printable(text).strip()


def printable(text):
    return "".join(c for c in str(text or "") if unicodedata.category(c)[0] != "C")


def main():
    ap = argparse.ArgumentParser(prog="stk search", allow_abbrev=False)
    for name in ("--db", "--projects", "--turn", "--canon", "--shard", "--node"):
        ap.add_argument(name, required=True)
    for name in ("--hint", "--timezone", "--project", "--who", "--since", "--until"):
        ap.add_argument(name, default="")
    ap.add_argument("--limit", default="10")
    for name in ("--all", "--json", "--update"):
        ap.add_argument(name, action="store_true")
    ap.add_argument("words", nargs="*")
    a = ap.parse_args()
    sys.stdout.reconfigure(errors="backslashreplace")
    program = a.turn + READ

    if a.update:   # from `publish`: no question
        update(connect(a.db), a.projects, program)
        return
    if not a.words:
        refuse("what? One or more words, or phrases in quotes")
    if a.who not in ("", "user", "assistant"):
        refuse(f"--who '{a.who}' is not user or assistant")
    if not re.fullmatch(r"[1-9][0-9]{0,5}", a.limit):
        refuse(f"--limit '{a.limit}' is not a number of sessions")
    queries = [query_of(w) for w in a.words]
    zone, zone_name = usage_report.zone_of(a.timezone, refuse)
    today = datetime.now(timezone.utc).astimezone(zone).date()
    since = usage_report.day_of(a.since, "--since", today, refuse) if a.since else date(2000, 1, 1)
    until = usage_report.day_of(a.until, "--until", today, refuse) if a.until else date(9000, 1, 1)
    if since > until:
        refuse(f"the range ends ({until}) before it starts ({since})")
    since, until = max(since, date(2000, 1, 1)), min(max(until, date(1999, 1, 1)), date(9000, 1, 1))   # no session is out of these

    made = not os.path.exists(a.db)
    db, notes = connect(a.db), []
    try:
        failed = update(db, a.projects, program)
    except sqlite3.OperationalError as e:
        if db.in_transaction:
            db.execute("rollback")
        failed = 0
        notes.append(f"The text is the one of the last update, and not of now: {e}")
    rows, texts = read_records(a.canon, a.shard, a.node)
    sessions = {sid: (entry or "", cwd) for sid, entry, cwd in db.execute("select session_id, entrypoint, cwd from transcript where read_bytes is not null")}
    here = {os.path.basename(p)[:-6] for p in glob.glob(os.path.join(glob.escape(a.projects), "*", "*.jsonl"))}

    def local(at):
        when = usage_report.when(at)
        return when.astimezone(zone) if when else None

    def start_of(day):   # as the transcripts write it
        return datetime(day.year, day.month, day.day, tzinfo=zone).astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    between = (start_of(since), start_of(until + timedelta(days=1)))

    project_of = lambda sid: rows.get(sid, {}).get("project") or os.path.basename((sessions.get(sid) or ("", ""))[1] or "") or "(unknown)"
    by_program = lambda sid: (sessions.get(sid) or ("",))[0].startswith("sdk")
    wanted = lambda sid: not a.project or project_of(sid).casefold() == a.project.casefold()

    # the names, the notes and the digests in a table of their own, in memory: one rule for what a word is
    memory = sqlite3.connect(":memory:")
    memory.execute("create virtual table record_fts using fts5(text, tokenize='unicode61 remove_diacritics 2')")
    if not a.who:   # who wrote a note is not known
        memory.executemany("insert into record_fts(rowid, text) values (?, ?)", ((i, t[3]) for i, t in enumerate(texts)))

    def day_of_text(i):
        sid, _, day, _ = texts[i]
        at = None if day else local(rows.get(sid, {}).get("last_activity_at"))
        return day or (at.date().isoformat() if at else "")

    def found(match):
        """the sessions where one turn, note or line of a digest has it: id -> {who: (turns, first, last, id of the last)}, texts"""
        out = {}
        for sid, who, n, first, last in db.execute(
                "select session_id, who, count(*), min(at), max(at || ' ' || id) from turn_fts join turn on turn.id = turn_fts.rowid "
                "where turn_fts match ? and at >= ? and at < ? and (? = '' or who = ?) group by session_id, who", (match, *between, a.who, a.who)):
            out.setdefault(sid, ({}, []))[0][who] = (n, first, *last.rsplit(" ", 1))
        for (i,) in memory.execute("select rowid from record_fts where record_fts match ? order by rowid", (match,)):
            if str(since) <= (day_of_text(i) or "1999") <= str(until) or not (a.since or a.until):
                out.setdefault(texts[i][0], ({}, []))[1].append(i)
        return {sid: v for sid, v in out.items() if wanted(sid)}

    match = " AND ".join(queries)
    hits = found(match)
    apart = set.intersection(*(set(found(q)) for q in queries)) - set(hits) if len(queries) > 1 else set()
    programs = 0
    if not a.all:
        programs = sum(map(by_program, hits))
        hits = {sid: v for sid, v in hits.items() if not by_program(sid)}
        apart = {sid for sid in apart if not by_program(sid)}

    def days_of(sid):
        turns, others = hits[sid]
        at = [local(x) for _, first, last, _ in turns.values() for x in (first, last)]
        return [d.date().isoformat() for d in at if d] + [d for d in map(day_of_text, others) if d]
    latest = lambda sid: (max(days_of(sid), default=""), max((t[2] for t in hits[sid][0].values()), default=""), sid)
    order = sorted(hits, key=latest, reverse=True)
    shown = order[:int(a.limit)]

    def passage(table, source, rowid):
        return clean(source.execute(f"select snippet({table}, 0, '[', ']', '...', 16) from {table} where {table} match ? and rowid = ?", (match, rowid)).fetchone()[0])[:500]

    out = []
    for sid in shown:
        row, (turns, others) = rows.get(sid, {}), hits[sid]
        cwd = (sessions.get(sid) or ("", None))[1] or row.get("project_path") or ""
        said = [{"kind": who, "at": last, "text": passage("turn_fts", db, rowid)} for who, (_, _, last, rowid) in sorted(turns.items(), key=lambda t: t[1][2])]
        said += [{"kind": texts[i][1], "at": day_of_text(i), "text": passage("record_fts", memory, i)} for i in others]
        out.append({"session_id": sid, "node": clean(row.get("node") or a.node), "project": clean(project_of(sid)), "name": clean(row.get("name")) or None,
                    "status": clean(row.get("status")) or None, "first": min(days_of(sid), default=None), "last": max(days_of(sid), default=None),
                    "turns": sum(t[0] for t in turns.values()), "cwd": printable(cwd), "transcript": sid in here, "text_here": sid in sessions, "passages": said,
                    **{k: [clean(t[3]) for t in texts if t[0] == sid and t[1] == k] for k in ("decision", "open")}})

    nodes = sorted({str(r.get("node")) for r in rows.values()} - {a.node})
    unread = sum(sid in here for (sid,) in db.execute("select session_id from transcript where read_bytes is not null and (strange or other and not known)")) + failed
    if programs:
        notes.append(f"Left out: {usage_report.many(programs)} started by a program (--all)")
    if apart:
        notes.append(f"{usage_report.many(len(apart))} more with all the words, but not in the same turn, note or line")
    if a.project and not any(project_of(sid).casefold() == a.project.casefold() for sid in rows.keys() | sessions.keys()):
        notes.append(f"No session has the project '{clean(a.project)}'")
    if unread:
        notes.append(f"{usage_report.many(unread)} NOT read, or not in full: some of what was said is in a broken line, or in a form that stk does not know (a new format?)")
    if not rows:
        notes.append(f"No index of the records here: no names and no other nodes. To have it: {a.hint}")
    searched = f"Searched: the text of {len(sessions):,} sessions of {a.node}"
    searched += f"; not the notes, because of --who {a.who}" if a.who else f"; names, notes and digests of {len({t[0] for t in texts}):,} ({', '.join([a.node, *map(clean, nodes)])})"
    notes.append(searched + (f". The text of the other nodes: stk -u {clean(nodes[0]) if len(nodes) == 1 else '<node>'} search ..." if nodes else ""))
    if made:
        notes.append(f"Made now: {a.db}. It keeps the text of the conversations also after Claude Code deletes them; to turn this off, delete it")

    ends = sorted(d for sid in hits for d in days_of(sid))
    by_user = sum("user" in turns for turns, _ in hits.values())
    if a.json:
        print(json.dumps({"query": a.words, "timezone": zone_name, "found": len(hits), "by_user": by_user, "first": ends[0] if ends else None, "last": ends[-1] if ends else None,
                          "sessions": out, "left_out": {"programs": programs, "apart": len(apart), "unread": unread}, "notes": notes}, ensure_ascii=False))
        return
    asked = ", ".join(clean(w) for w in a.words)
    print(f"{asked}: {usage_report.many(len(hits))}" + ("" if not ends else f", on {ends[0]}" if ends[0] == ends[-1] else f", from {ends[0]} to {ends[-1]}")
          + (f"; in {by_user:,} of them you wrote it yourself" if hits and not a.who else ""))
    for s in out:
        print(f"{s['last'] or '(no date)'}  {s['name'] or '(no name) ' + s['session_id'][:8]}  ({', '.join(x for x in (s['node'], s['project'], s['status']) if x)})"
              + (f"  {usage_report.many(s['turns'], 'turn')}" if s["turns"] else ""))
        passages = s["passages"]
        for p in passages[:4]:
            at = local(p["at"]) if "T" in p["at"] else None
            print(f"    {({'user': 'you', 'assistant': 'claude'}).get(p['kind'], p['kind']):9} {at.strftime('%Y-%m-%d %H:%M') if at else p['at'] if p['kind'] == 'note' else '':16}  {p['text']}")
        if len(passages) > 4:
            print(f"    ... {len(passages) - 4} more in its notes and digest")
        for kind in ("decision", "open"):
            if s[kind] and not any(p["kind"] == kind for p in passages[:4]):
                print(f"    {kind:9} {'':16}  {s[kind][-1][:160]}")
        if s["transcript"]:
            print("    " + (f"cd {shlex.quote(s['cwd'])} && " if s["cwd"] else "") + f"claude -r {s['session_id']}")
        else:
            print(f"    session {s['session_id']}" + (", its transcript is gone: the text is kept in search.db alone" if s["text_here"] else "" if s["node"] == a.node else f" on {s['node']}"))
    if len(out) < len(hits):
        print(f"... {len(hits) - len(out):,} more: --limit {min(len(hits), 2 * int(a.limit))}, or a narrower question")
    for n in notes:
        print(n)


if __name__ == "__main__":
    try:
        main()
    except sqlite3.Error as e:   # what was being written is undone, what was there stays
        refuse(f"search.db: {e}")
