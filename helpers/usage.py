#!/usr/bin/env python3
# stk usage helper: writes the token consumption of each session in the `usage` field of its
# record (references/schema.md). Run by `stk publish` on the local shard, before the sync:
#   uv run --with pyyaml --python 3.12 -q python usage.py --shard <dir> --projects <dir>
# Only the records whose transcript exists and changed since `measured_at` are measured, and once more
# those with counts and no `by_hour`, measured up to 2.5.0. `stk usage` (usage_report.py) measures with the same rules.
#
# The tokens come from the transcript, the cost from the `cost-state` line the harness writes at
# exit. Neither source is always complete (measured in issue #39), so they stay apart:
#   - a request spans several `assistant` lines: the LAST one per requestId counts (in subagent
#     files the earlier ones may be partial);
#   - a forked session copies the parent's calls, which are skipped. `/branch` marks them `forkedFrom`,
#     but not in the subagent files, whose lines keep the `sessionId` of the parent; `--fork-session` marks
#     nothing (Claude Code 2.1.355), so they are the ones that the transcript of the parent has too.
#     Without that transcript they cannot be told apart, and `parent_calls` says so;
#   - without the expected keys the source is `unknown-format`, never a zero.
import argparse, glob, io, json, os, sys, tempfile
from concurrent.futures import ProcessPoolExecutor
from datetime import datetime, timezone
import yaml

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import config as stkconfig  # noqa: E402
import rehome  # noqa: E402

# name in the record -> key in the transcript, key in cost-state's modelUsage
FIELDS = {"input": ("input_tokens", "inputTokens"),
          "output": ("output_tokens", "outputTokens"),
          "cache_read": ("cache_read_input_tokens", "cacheReadInputTokens"),
          "cache_write": ("cache_creation_input_tokens", "cacheCreationInputTokens")}


def is_num(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool)


def epoch(iso):
    return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()


def hour(stamp):
    """the UTC hour of a timestamp, as ISO 8601 writes it, or "unknown": a call without a date belongs to no day"""
    try:
        return datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone(timezone.utc).strftime("%Y-%m-%dT%HZ")
    except (AttributeError, ValueError, OverflowError):
        return "unknown"


def total(rows):
    rows = list(rows)   # read once per field: a generator would be empty from the second on
    return {f: sum(r[f] for r in rows) for f in FIELDS}


def lines(path):
    """the `assistant`, `cost-state` and `derived-from` entries of a transcript, in order"""
    with open(path, "rb") as fh:
        for raw in fh:
            if b'"assistant"' not in raw and b'"cost-state"' not in raw and b'"derived-from"' not in raw:
                continue
            try:
                d = json.loads(raw)
            except ValueError:   # the last line of a live session may be half written
                continue
            if isinstance(d, dict) and d.get("type") in ("assistant", "cost-state", "derived-from"):
                yield d


def subagent_files(path):
    return sorted(glob.glob(os.path.join(glob.escape(path[:-6]), "**", "*.jsonl"), recursive=True))


def message(d):
    return d["message"] if isinstance(d.get("message"), dict) else {}


def call_id(d):
    return d.get("requestId") or message(d).get("id")


def fork_parent(d, sid):
    """the session that a `derived-from` entry says `sid` was forked from, or None: JQ_FROM_FORK of bin/stk"""
    steps = d["sessions"] if isinstance(d.get("sessions"), list) else []
    ids = [s.get("id") for s in steps if isinstance(s, dict) and s.get("via") in ("fork", "branch")]
    return next((i for i in reversed(ids) if isinstance(i, str) and i != sid), None)


def is_fork(path):
    """whether the first lines of a transcript say that the session was forked from another one"""
    with open(path, "rb") as fh:
        head = fh.read(65536).split(b"\n")
    for raw in head:
        if b'"forkedFrom"' in raw or b'"derived-from"' in raw:
            try:
                d = json.loads(raw)
            except ValueError:   # the last one, cut by the read
                continue
            if isinstance(d, dict) and (d.get("forkedFrom") or (d.get("type") == "derived-from" and fork_parent(d, os.path.basename(path)[:-6]))):
                return True
    return False


def calls_of(sid, projects):
    """the ids of the calls in the transcript of a session and of its subagents; None without a transcript"""
    paths = glob.glob(os.path.join(glob.escape(projects), "*", glob.escape(sid) + ".jsonl"))
    return {call_id(d) for main in paths for p in [main] + subagent_files(main)
            for d in lines(p) if d["type"] == "assistant"} if paths else None


def measure(path):
    """the `usage` field for the transcript <project>/<sid>.jsonl and its subagents"""
    sid = os.path.basename(path)[:-6]
    parent, marked, copied = None, set(), []   # who it was forked from; who `forkedFrom` names; dates of the unmarked copies
    req, known = {}, True      # requestId -> (model, is_sub, counts, timestamp)
    cost, after = None, False  # last cost-state of the main transcript; requests after it
    for p in [path] + subagent_files(path):
        for d in lines(p):
            if d["type"] == "cost-state":
                if p == path:
                    cost, after = d, False
                continue
            if d["type"] == "derived-from":
                parent = parent or (fork_parent(d, sid) if p == path else None)
                continue
            msg = message(d)
            if d.get("forkedFrom"):
                marked.add(d["forkedFrom"].get("sessionId") if isinstance(d["forkedFrom"], dict) else None)
                continue
            if msg.get("model") == "<synthetic>":
                continue
            if p != path and (d.get("sessionId") or sid) != sid:
                copied.append(d.get("timestamp"))
                continue
            u = msg.get("usage") if isinstance(msg.get("usage"), dict) else {}
            rid = call_id(d)
            if not rid or not msg.get("model") or not all(is_num(u.get(k)) for k, _ in FIELDS.values()):
                known = False
                continue
            if p == path:
                after = True
            elif rid in req and not req[rid][1]:   # a call of the main transcript repeated in a subagent file, with a partial count
                continue
            req[rid] = (msg["model"], p != path, {f: u[k] for f, (k, _) in FIELDS.items()}, d.get("timestamp"))
    theirs = set()
    if parent and parent not in marked:
        theirs = calls_of(parent, os.path.dirname(os.path.dirname(path)))
        for rid in [r for r in req if r in (theirs or ())]:
            copied.append(req.pop(rid)[3])
    mixed = theirs is None and bool(req)
    out = {"source": "transcript" if req else "no-requests"}
    if parent or marked or is_fork(path):
        out["parent_calls"] = "included" if mixed else "excluded"
    if not known:
        out["source"] = "unknown-format"
    elif req:
        out["by_model"] = {m: total(c for m2, _, c, _ in req.values() if m2 == m)
                           for m in sorted({r[0] for r in req.values()})}
        # the hour of the last line of the call, the one whose counts are taken. Hours and not days: what a day is
        # depends on who asks, and once the transcript is gone it cannot be measured again
        hours = {}
        for m, _, c, at in req.values():
            hours.setdefault(hour(at), {}).setdefault(m, []).append(c)
        out["by_hour"] = {h: {m: total(hours[h][m]) for m in sorted(hours[h])} for h in sorted(hours)}
        if any(r[1] for r in req.values()):
            out["subagents"] = total(c for _, sub, c, _ in req.values() if sub)
    out["cost_state"] = cost_state(cost, after, req, known, copied, mixed)
    return out


def cost_state(cost, after, req, known, copied, mixed):
    if cost is None:
        return {"coverage": "absent"}
    models = cost.get("modelUsage")
    try:
        theirs = {f: sum(m[k] for m in models.values()) for f, (_, k) in FIELDS.items()}
        usd, start = cost["totalCostUSD"] + 0, cost["startTime"] / 1000
        early = any(epoch(r[3]) < start for r in req.values())
        # `--fork-session` goes on from the cost of the parent, and keeps its start; `/branch` starts from zero
        inherited = any(epoch(t) >= start for t in copied if t) or (mixed and not early)
    except (AttributeError, KeyError, TypeError, ValueError):
        return {"coverage": "unknown-format"}
    ours = total(r[2] for r in req.values())
    partial = (after or early or not known or bool(cost.get("hasUnknownModelCost"))
               or any(ours[f] > theirs[f] for f in FIELDS))
    return {"coverage": "includes-parent" if inherited else "partial" if partial else "complete", "cost_usd": round(usd, 4)}


def stringify_datetimes(o):
    if isinstance(o, dict): return {k: stringify_datetimes(v) for k, v in o.items()}
    if isinstance(o, list): return [stringify_datetimes(v) for v in o]
    if isinstance(o, datetime):
        s = o.isoformat()
        return s[:-6] + "Z" if s.endswith("+00:00") else s
    return o


def stamp(path):
    st = os.stat(path)
    return st.st_ino, st.st_size, st.st_mtime_ns


def read_record(md):
    """(frontmatter dict, body, stamp of the file read); ValueError without a usable frontmatter"""
    st = stamp(md)
    parts = stkconfig.split_frontmatter(open(md, encoding="utf-8").read())
    fm = yaml.load(parts[0], Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) if parts else None   # the same rules in C, ten times faster
    if not isinstance(fm, dict):
        raise ValueError("no frontmatter")
    return fm, parts[1], st


def write_record(md, fm, body, st):
    """False, and nothing written, when the record changed after it was read"""
    text = yaml.safe_dump(stringify_datetimes(fm), allow_unicode=True, sort_keys=False,
                          default_flow_style=None, width=1000)
    # exclusive temporary file, then an atomic rename that keeps the mode (same rule as close.py)
    fd, tmp = tempfile.mkstemp(prefix=f".{os.path.basename(md)}.", suffix=".tmp", dir=os.path.dirname(md))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("---\n" + text + "---\n" + body)
        os.chmod(tmp, os.stat(md).st_mode & 0o777)
        # the caller holds the lock of the staging, which an editor does not take: what it wrote
        # meanwhile wins, and the next publish measures the session again
        if stamp(md) != st:
            return False
        os.replace(tmp, md)
        return True
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def is_fresh(usage, transcript):
    """measured after the last write of the transcript and of its subagents (the same second
    counts as not)"""
    try:
        at = epoch(str(stringify_datetimes(usage["measured_at"])))
    except (KeyError, TypeError, ValueError):
        return False
    return all(int(os.path.getmtime(p)) < at for p in [transcript] + subagent_files(transcript))


def well_formed(usage):
    """whether its counts have the form that this file writes: a record can be edited by hand"""
    try:
        for c in [c for models in (usage.get("by_hour") or {}).values() for c in models.values()] + list((usage.get("by_model") or {}).values()):
            sum(c[f] for f in FIELDS)
        return all(isinstance(h, str) for h in usage.get("by_hour") or {})
    except (AttributeError, KeyError, TypeError):
        return False


def keep_gone(old, new):
    """the new measure, with what only the old one has: Claude Code deletes the files of the subagents one by one,
    and a transcript can get shorter. Of an hour the larger count stays. A call that goes on past the hour, measured
    in the middle, is then counted in both: one in a thousand crosses an hour, and a record has no ids to tell it by"""
    if "by_model" not in new or not well_formed(old) or new.get("parent_calls") == "excluded" != old.get("parent_calls"):   # the last: what it had may be the parent's
        return new
    if old.get("parent_calls") == "excluded" != new.get("parent_calls"):   # the parent's transcript is gone: its calls are in `new` again, all from before the old measure
        since = str(stringify_datetimes(old.get("measured_at")))[:13] + "Z"
        late = {h: models for h, models in new["by_hour"].items() if since <= h != "unknown"}
        new = {**new, "parent_calls": "excluded", "by_hour": late, "by_model": {m: total(c[m] for c in late.values() if m in c) for m in sorted({m for c in late.values() for m in c})}}
    zero = dict.fromkeys(FIELDS, 0)
    before = old.get("by_hour") or {"unknown": {m: {f: c[f] - new["by_model"].get(m, zero)[f] for f in FIELDS}
                                                for m, c in (old.get("by_model") or {}).items()}}   # measured up to 2.5.0
    hours = {h: dict(models) for h, models in new["by_hour"].items()}
    for h, models in before.items():
        for m, c in models.items():
            now = hours.get(h, {}).get(m, zero)
            if any(c[f] > now[f] for f in FIELDS):
                hours.setdefault(h, {})[m] = {f: max(c[f], now[f]) for f in FIELDS}
    if hours == new["by_hour"]:
        return new
    models = sorted({m for cells in hours.values() for m in cells})
    out = {**new, "by_model": {m: total(cells[m] for cells in hours.values() if m in cells) for m in models},
           "by_hour": {h: {m: hours[h][m] for m in sorted(hours[h])} for h in sorted(hours)}}
    was = old["subagents"] if isinstance(old.get("subagents"), dict) and all(is_num(old["subagents"].get(f)) for f in FIELDS) else zero
    whole = {name: total(u["by_model"].values()) for name, u in (("old", old), ("new", new), ("out", out))}
    now = new.get("subagents", zero)
    main = {f: max(whole["old"][f] - was[f], whole["new"][f] - now[f]) for f in FIELDS}
    subs = {f: min(was[f] + now[f], max(was[f], whole["out"][f] - main[f])) for f in FIELDS}   # what is not of the main conversation
    return {**out, "subagents": subs} if any(subs.values()) else out


def settle(old, usage):
    """(what to write, whether the earlier counts stay), from what was written and a later measure"""
    # a fork that has made no call of its own is a measure: what it had was the parent's, unless `excluded` says no
    none = usage["source"] == "no-requests" and "parent_calls" in usage and old.get("parent_calls") != "excluded"
    kept = bool(old.get("by_model")) and "by_model" not in usage and not none
    if kept:   # no counts any more: the earlier ones stay, the cost is the one of now
        whose = {"parent_calls": "included"} if "parent_calls" in usage else {}   # a fork measured up to 2.4.0
        usage = {**whose, **{k: old[k] for k in ("source", "parent_calls", "by_model", "by_hour", "subagents") if k in old},
                 **({"incomplete": usage["source"]} if usage["source"] == "unknown-format" else {}),   # calls that the counts do not have
                 "cost_state": usage["cost_state"], "measured_at": usage["measured_at"]}
    else:
        usage = keep_gone(old, usage)
    same = lambda u: {k: v for k, v in u.items() if k != "measured_at"}
    return (old if same(old) == same(usage) else usage), kept     # only the time would change: a publish without news writes nothing


def update(md, usage):
    """writes the measure in the record: "updated", "unchanged", "kept" or "busy" """
    fm, body, st = read_record(md)   # read now, not before measuring: a close may have written meanwhile
    old = fm.get("usage") if isinstance(fm.get("usage"), dict) else {}
    usage, kept = settle(old, usage)
    if usage is old:
        return "unchanged"
    fm["usage"] = usage
    if not write_record(md, fm, body, st):
        return "busy"
    return "kept" if kept else "updated"


def job(path):
    """(measure, error): one unreadable transcript does not stop the others"""
    at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")   # before reading: what is written meanwhile is measured next time
    try:
        return {**measure(path), "measured_at": at}, None
    except Exception as e:
        return None, e


# -- the sessions without a record: <node>/usage.jsonl, a line for each, with the same `usage` as a record
COUNTS = "usage.jsonl"
KEYS = {"source", "cost_state", "measured_at"}   # in every measure


def join(a, b):
    """one line from two of the same session: two copies of the file, or what was written and a later measure, `b`"""
    old, new = sorted((a, b), key=lambda r: str(r["usage"].get("measured_at")))
    usage, _ = settle(old["usage"], new["usage"])
    project = old.get("project") if new.get("project") == "(unknown)" else new.get("project")
    return {**new, "project": project, "last_activity_at": max(str(r.get("last_activity_at") or "") for r in (a, b)),
            "usage": {**usage, "measured_at": new["usage"]["measured_at"]}}


def read_counts(path):
    """({session id: line}, the lines that are not in this form: they are kept as they are)"""
    rows, odd = {}, []
    with open(path, "rb") if os.path.exists(path) else io.BytesIO() as fh:
        for raw in filter(bytes.strip, fh.read().split(b"\n")):
            try:
                row = json.loads(raw)
                sid, u = row["session_id"], row["usage"]
                if not (isinstance(sid, str) and isinstance(row["project"], str) and well_formed(u) and KEYS <= u.keys() and ("by_model" in u) == ("by_hour" in u)
                        and all(isinstance(u.get(k, {}), dict) for k in ("by_model", "by_hour")) and all(is_num(u["subagents"][f]) for f in FIELDS if "subagents" in u)):
                    raise ValueError
            except (ValueError, KeyError, TypeError):
                odd.append(raw)
                continue
            rows[sid] = join(rows[sid], row) if sid in rows else row
    return rows, odd


def add_counts(folder, rows, odd=()):
    """puts these lines in the file, each in the place of the one of its session: it grows with the sessions, not with
    the publishes -> how many changed"""
    path = os.path.join(folder, COUNTS)
    with stkconfig.lock_staging():
        have, broken = read_counts(path)
        new = {sid: join(have[sid], r) if sid in have else r for sid, r in rows.items()}
        changed = sum(have.get(sid) != r for sid, r in new.items())
        text = b"".join([json.dumps(r).encode() + b"\n" for _, r in sorted({**have, **new}.items())] + [raw + b"\n" for raw in sorted({*broken, *odd})])
        if not os.path.exists(path) or open(path, "rb").read() != text:
            os.makedirs(folder, exist_ok=True)   # the first publish of a node
            tmp = f"{path}.{os.getpid()}.tmp"
            with open(tmp, "wb") as fh:
                fh.write(text)
            os.replace(tmp, path)
    return changed


def measure_now(path):
    """(measure, error, project, last write) of a transcript"""
    got, error = job(path)
    folder, written = "", None
    try:
        written = datetime.fromtimestamp(os.path.getmtime(path), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        folder = os.path.basename(rehome.last_folder(path) or "")
    except (OSError, ValueError, TypeError):
        pass
    return got, error, folder or "(unknown)", written


def without_record(shard, transcripts, failed):
    """measures the sessions that have no record here, if their transcript changed -> how many lines changed"""
    have, _ = read_counts(os.path.join(shard, COUNTS))
    todo = []
    for sid, path in transcripts.items():
        try:
            if not sid.startswith("agent-") and not (sid in have and is_fresh(have[sid]["usage"], path)):   # a subagent, where old versions of Claude Code put it
                todo.append((sid, path))
        except OSError:   # gone meanwhile
            pass
    rows = {}
    if todo:
        with ProcessPoolExecutor(min(8, os.cpu_count() or 1, len(todo))) as ex:
            for (sid, _), (usage, error, project, written) in zip(todo, ex.map(measure_now, [p for _, p in todo], chunksize=4)):
                if error:
                    failed(sid, error)
                elif sid in have or usage["source"] != "no-requests":   # many have no call at all
                    rows[sid] = {"session_id": sid, "project": project, "last_activity_at": written, "usage": usage}
    return add_counts(shard, rows) if rows else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--shard", required=True)
    ap.add_argument("--projects", required=True)
    a = ap.parse_args()
    transcripts = {os.path.basename(p)[:-6]: p for p in glob.glob(os.path.join(glob.escape(a.projects), "*", "*.jsonl"))}
    todo, count = [], {"updated": 0, "failed": 0}

    def failed(md, why):
        count["failed"] += 1
        print(f"[stk] usage: {os.path.basename(md).removesuffix('.md')} not measured: {type(why).__name__}: {' '.join(str(why).split())}", file=sys.stderr)

    records = sorted(glob.glob(os.path.join(glob.escape(a.shard), "*", "*.md")))
    for md in records:
        path = transcripts.get(os.path.basename(md)[:-3])
        if not path:
            continue
        try:
            usage = read_record(md)[0].get("usage")
            if not is_fresh(usage, path) or ("by_model" in usage and "by_hour" not in usage):
                todo.append((md, path))
        except Exception as e:   # a broken record is reported and does not stop the others
            failed(md, e)
    if todo:
        with ProcessPoolExecutor(min(8, os.cpu_count() or 1, len(todo))) as ex:
            for (md, _), (usage, err) in zip(todo, ex.map(job, [p for _, p in todo])):
                try:
                    if err:
                        raise err
                    with stkconfig.lock_staging():
                        done = update(md, usage)
                except TimeoutError as e:   # the lock: the next record would wait as long
                    failed(md, e)
                    break
                except Exception as e:
                    failed(md, e)
                    continue
                count[done] = count.get(done, 0) + 1
                if done in ("kept", "busy"):
                    why = f"transcript now {usage['source']}, earlier token counts kept" if done == "kept" else "record written meanwhile, left to the next publish"
                    print(f"[stk] usage: {os.path.basename(md)[:-3]}: {why}", file=sys.stderr)
    try:
        others = without_record(a.shard, {sid: transcripts[sid] for sid in transcripts.keys() - {os.path.basename(md)[:-3] for md in records}}, failed)
    except (OSError, TimeoutError) as e:
        others = 0
        failed(COUNTS, e)
    print(f"[stk] usage: {count['updated']} records updated" + (f", {others} sessions without a record" if others else "") + (f", {count['failed']} failed" if count["failed"] else ""))
    return 1 if count["failed"] else 0


if __name__ == "__main__":
    sys.exit(main())
