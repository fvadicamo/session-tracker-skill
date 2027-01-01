#!/usr/bin/env python3
# stk sync helper: brings the staging and the node's slice of the canon together, record by record and
# event by event, so that neither copy replaces what only the other one has. Run by `stk sync`, on a
# local copy of the slice; `publish` lays in <outgoing> what the caller then sends to the canon:
#   uv run --with pyyaml --python 3.12 -q python sync.py pull <staging> <canon slice> <base>
#   uv run --with pyyaml --python 3.12 -q python sync.py publish <staging> <canon slice> <base> <outgoing>
# It is a three-way merge, as in git. The base is every record as it was at the last exchange: the
# side that differs from it is the one that changed. Dates do not tell that: two writes can fall in the
# same second, and a late write can start from an old copy.
import argparse, json, os, shutil, sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import config as stkconfig  # noqa: E402
import usage  # noqa: E402

# fields that only make sense together: they are taken from one side, all of them. Where the second one
# is a `*_source`, a value of the user is never replaced by an automatic one.
GROUPS = (("status", "status_source", "dormancy_risk"), ("name", "name_source"), ("class", "distill_target"))
INDEXED = ("last_indexed_at", "last_indexed_uuid", "n_events")   # with the digest: what it was read up to
SAID = ("status", "name", "class", "digest")   # what is said when both sides changed it and one is left out
NO_BASE = object()


class Copy(dict):
    """the records of one copy of the slice: <folder>/<file> -> its os.stat"""
    def __init__(self, root):
        self.root = root
        for d in os.scandir(root) if os.path.isdir(root) else ():
            for f in os.scandir(d.path) if d.is_dir() else ():
                if f.name.endswith(".md") and not f.name.startswith(".") and f.is_file():
                    try:
                        self[f"{d.name}/{f.name}"] = f.stat()
                    except FileNotFoundError:   # removed meanwhile (`stk hygiene`)
                        pass

    def path(self, rel):
        return os.path.join(self.root, rel)


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


def same(rel, a, b):
    """by content: two sessions that write at once leave two files of one size with one date, to the nanosecond"""
    return rel in a and rel in b and a[rel].st_size == b[rel].st_size and read(a.path(rel)) == read(b.path(rel))


def copy(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = os.path.join(os.path.dirname(dst), f".{os.path.basename(dst)}.{os.getpid()}.tmp")
    shutil.copy2(src, tmp)
    os.replace(tmp, dst)


def entries(notes):
    """the notes one by one: a line that starts with `- `, and what follows it up to the next"""
    out = []
    for ln in notes.split("\n") if notes else ():
        if out and not ln.startswith("- "):
            out[-1] += "\n" + ln
        else:
            out.append(ln)
    return [e.rstrip() for e in out]


def union(m, t, b):
    """the items of both, in the order of the canon, or two copies would go on reordering each other. One
    that I removed goes; one that only the canon lacks stays: a canon can go back to an old state."""
    if t == b:
        return m
    return [x for x in t if x in m or x not in b] + [x for x in m if x not in t]


def merge(mine, theirs, base, newer):
    """(frontmatter, extracted, user_notes) of the staging, of the canon and of the base (None: no base)
    -> (merged, what was left out, whether the user had set it). What one side changed is taken; what both
    changed is the user's, then the one of the newer file (`newer`: it is mine)."""
    left, users = [], False

    def pick(what, m, t, b):
        first = lambda v: v[0] if isinstance(v, tuple) else v
        if m == t or t == b:
            return m
        keep, drop = (m, t) if newer and m != b else (t, m)
        if m != b and not first(keep):
            keep, drop = drop, keep
        user = what in ("status", "name") and "user" in drop
        if first(drop) and first(drop) != first(keep) and what in SAID and (m != b or user):
            nonlocal users
            users = users or user
            left.append(what if what == "digest" else f"{what} '{first(drop)}'")
        return keep

    (mf, me, mn), (tf, te, tn), (bf, be, bn) = mine, theirs, base or ({}, NO_BASE, "")
    fm = {}
    grouped = {}
    for g in GROUPS:
        m, t, b = (tuple(f.get(k) for k in g) for f in (mf, tf, bf))
        if g[1].endswith("_source") and (m[1] == "user") != (t[1] == "user"):
            v = m if m[1] == "user" else t
        else:
            v = pick(g[0], m, t, b if base else NO_BASE)
        grouped.update(zip(g, v))
    digest, *read_to = pick("digest", *((d, *(f.get(k) for k in INDEXED)) for d, f in ((me, mf), (te, tf))),
                            (be, *(bf.get(k) for k in INDEXED)) if base else NO_BASE)
    grouped.update(zip(INDEXED, read_to))
    for k in [*mf, *(k for k in tf if k not in mf)]:
        m, t, b = mf.get(k), tf.get(k), bf.get(k)
        if k in grouped:
            v = grouped[k]
        elif isinstance(m, list) or isinstance(t, list):
            v = union(m or [], t or [], b or [])
        else:
            v = pick(k, m, t, b if base else NO_BASE)
        if v is not None or None in (mf.get(k, 0), tf.get(k, 0)):
            fm[k] = v
    joined = union(*map(entries, (mn, tn, bn)))
    notes = mn if tn == bn else tn if joined == entries(tn) else "\n".join(joined)   # one side as it is, if it has all
    return (fm, digest, notes), left, users


def put_back(rel, staging, base):
    """a record of the staging that differs from the base and is older: it comes from a backup, and what it
    lacks was not removed. Then the base says nothing."""
    return rel in staging and rel in base and staging[rel].st_mtime_ns < base[rel].st_mtime_ns and not same(rel, staging, base)


def take(rel, staging, canon, base):
    """the canon's changes to a record, into the staging. The base follows last: a run that is killed
    before finds the same work to do, and doing it twice changes nothing."""
    path = staging.path(rel)
    with stkconfig.lock_staging():
        if not os.path.exists(path):
            copy(canon.path(rel), path)
        else:
            staging[rel] = os.stat(path)   # again, under the lock: it may have been written since the listing
            here = not same(rel, staging, base)
            theirs = stkconfig.read_record(canon.path(rel))
            try:
                mine = stkconfig.read_record(path)
            except ValueError:
                if here:
                    raise
                mine = theirs   # damaged as it came from the canon, which has a good one now
            try:
                old = stkconfig.read_record(base.path(rel)) if rel in base and not put_back(rel, staging, base) else None
            except ValueError:
                old = None
            merged, left, users = merge(mine, theirs, old, os.stat(path).st_mtime_ns >= canon[rel].st_mtime_ns)
            if merged == theirs:
                copy(canon.path(rel), path)
            elif merged != mine:
                stkconfig.write_record(path, stkconfig.record_text(*merged))
            if users or (here and (merged != mine or (old and left))):
                print(f"[stk] sync: {os.path.basename(rel)[:-3]}: changed {'here and ' * here}in the canon since the last sync, merged"
                      + (f" (left out: {', '.join(left)})" if left else ""), file=sys.stderr)
    copy(canon.path(rel), base.path(rel))


def lines(path):
    """the lines of a log, newline included; a last one that is not a whole event is a write in progress"""
    parts = read(path).split(b"\n") if os.path.exists(path) else [b""]
    return [ln + b"\n" for ln in parts[:-1]] + [ln + b"\n" * is_event(ln) for ln in parts[-1:] if ln]


def is_event(line):
    try:
        return isinstance(json.loads(line), dict)
    except ValueError:
        return False


def take_events(staging, canon):
    """adds to the staging's log the events that only the canon's has: a log only gains lines"""
    log = os.path.join(staging, "events.jsonl")
    theirs = lines(os.path.join(canon, "events.jsonl"))
    have = set(lines(log))
    if all(ln in have for ln in theirs):
        return
    with stkconfig.lock_staging():
        mine = lines(log)
        have = set(mine)
        new = [ln for ln in theirs if ln not in have and ln.endswith(b"\n") and is_event(ln)]
        if new:
            with open(log, "ab") as fh:   # appended in one write: `link` and `close` add their line without the lock
                fh.write((b"\n" if mine and not read(log).endswith(b"\n") else b"") + b"".join(new))


def take_counts(staging, canon):
    """adds to the staging's counts of the sessions without a record what the canon's have more"""
    theirs, odd = usage.read_counts(os.path.join(canon, usage.COUNTS))
    if theirs or odd:
        usage.add_counts(staging, theirs, odd)


def pull(staging, canon, base):
    for rel in canon:
        try:
            if same(rel, staging, canon):
                if not same(rel, canon, base):
                    copy(canon.path(rel), base.path(rel))
            elif rel not in staging or not same(rel, canon, base) or put_back(rel, staging, base):
                take(rel, staging, canon, base)
        except ValueError as e:
            print(f"[stk] sync: {e}", file=sys.stderr)
    take_events(staging.root, canon.root)
    take_counts(staging.root, canon.root)


def publish(staging, canon, base, out):
    busy = False
    for rel in staging:
        path = staging.path(rel)
        try:
            if same(rel, staging, canon):
                if not same(rel, canon, base):
                    copy(canon.path(rel), base.path(rel))
                continue
            if rel in canon and (not same(rel, canon, base) or put_back(rel, staging, base)):
                if busy:
                    continue
                take(rel, staging, canon, base)
                staging[rel] = os.stat(path)
                if same(rel, staging, canon):
                    continue
            elif rel in canon:
                stkconfig.read_record(path)   # a damaged record does not replace a good one
            copy(path, os.path.join(out, rel))
        except ValueError as e:
            print(f"[stk] sync: {e}", file=sys.stderr)
        except FileNotFoundError:   # removed meanwhile (`stk hygiene`)
            pass
        except TimeoutError as e:   # the others that need a merge would wait as long
            busy = True
            print(f"[stk] sync: {e}; the records changed on both sides are left to the next publish", file=sys.stderr)
    log = os.path.join(staging.root, "events.jsonl")
    theirs = [ln for ln in lines(os.path.join(canon.root, "events.jsonl")) if ln.endswith(b"\n")]
    have = set(theirs)
    new = [ln for ln in lines(log) if ln not in have and ln.endswith(b"\n")]
    if new:
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, "events.jsonl"), "wb") as fh:
            fh.writelines(theirs + new)
        shutil.copystat(log, fh.name)
    try:
        take_counts(staging.root, canon.root)
    except TimeoutError as e:
        print(f"[stk] sync: {e}; {usage.COUNTS} is left to the next publish", file=sys.stderr)
    else:
        counts = [os.path.join(c.root, usage.COUNTS) for c in (staging, canon)]
        if os.path.exists(counts[0]) and not (os.path.exists(counts[1]) and read(counts[0]) == read(counts[1])):
            copy(counts[0], os.path.join(out, usage.COUNTS))
    if os.path.isdir(out):   # rsync gives the folders of the canon the mode of these
        for d in os.scandir(out):
            if d.is_dir():
                shutil.copystat(os.path.join(staging.root, d.name), d.path)
        shutil.copystat(staging.root, out)


def main():
    ap = argparse.ArgumentParser(allow_abbrev=False)
    ap.add_argument("mode", choices=["pull", "publish"])
    ap.add_argument("staging")
    ap.add_argument("canon")
    ap.add_argument("base")
    ap.add_argument("outgoing", nargs="?")
    a = ap.parse_args()
    if (a.mode == "publish") != bool(a.outgoing):
        ap.error("publish takes <outgoing>, pull does not")
    copies = Copy(a.staging), Copy(a.canon), Copy(a.base)
    try:
        publish(*copies, a.outgoing) if a.outgoing else pull(*copies)
    except TimeoutError as e:
        sys.exit(f"[stk] sync: {e}")


if __name__ == "__main__":
    main()
