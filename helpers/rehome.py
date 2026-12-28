#!/usr/bin/env python3
"""rehome.py — `stk rehome`: a closed session moves to the project of another folder, as /cd moves an open one.

What /cd leaves on disk was measured on Claude Code 2.1.355: the transcript and the folder beside it are in the project
folder of the new path, the lines already written are as they were, with their old `cwd`, and a line of type `relocated`
says where the session is now. The same here, plus the record. The transcript is renamed, never copied: at every moment
there is one, with every byte it had, whatever stops the program. Each step looks at what is there, so the same command
run again does the ones that are missing.
"""
import argparse, glob, json, mmap, os, shlex, sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import config as stkconfig  # noqa: E402
import limits  # noqa: E402


def refuse(why):
    sys.exit(f"stk: rehome: {why}. Nothing changed")


def last_folder(path):
    """the folder where a transcript says that its session is: the last `cwd` or `relocated` line, as `scan` reads it
    (JQ_FOLDER in bin/stk) in the lines that Claude Code writes, one object each. From the end, because a transcript can be of hundreds of megabytes. None if no line says it."""
    if not os.path.getsize(path):
        return None
    with open(path, "rb") as fh, mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ) as m:
        end = len(m)
        while end > 0:
            start = m.rfind(b"\n", 0, end) + 1
            line = m[start:end]
            end = start - 1
            if b'"cwd"' in line or b'"relocatedCwd"' in line:
                try:
                    entry = json.loads(line.decode(errors="replace"))
                except (ValueError, RecursionError):   # cut short, by a crash
                    continue
                folder = entry.get("relocatedCwd" if entry.get("type") == "relocated" else "cwd") if isinstance(entry, dict) else None
                if folder is not None:
                    return folder
    return None


def project_of(fm, folder):
    """the `project` of a record whose session is in that folder. A worktree that Claude Code made is not a project: the
    record keeps the one of its repo, as in the merge of a pass"""
    repo, in_worktree, _ = folder.partition("/.claude/worktrees/")
    return fm["project"] if in_worktree and fm.get("project") == os.path.basename(repo) else os.path.basename(folder)


def append(path, line):
    """adds a line to a transcript, whole or not at all. The date of the file stays: Claude Code goes by it when it
    deletes the old transcripts and when it lists them, and a move is not use."""
    before = os.stat(path)
    fd = os.open(path, os.O_RDWR | os.O_APPEND)
    try:
        ended = not before.st_size or os.pread(fd, 1, before.st_size - 1) == b"\n"
        data = (b"" if ended else b"\n") + line
        try:
            if os.write(fd, data) != len(data):
                raise OSError("the disk is full")
            os.fsync(fd)
        except OSError:
            os.ftruncate(fd, before.st_size)
            raise
    finally:
        os.close(fd)
        os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False)
    ap.add_argument("--session", required=True)
    ap.add_argument("--node", required=True)
    ap.add_argument("--to", required=True)
    ap.add_argument("--projects", required=True, help="the `projects` folder of Claude Code")
    ap.add_argument("--shard", required=True)
    ap.add_argument("--apply", action="store_true")
    a = ap.parse_args()
    sid = a.session
    sys.stdout.reconfigure(errors="backslashreplace")   # a path in an old line can be anything

    # the path without links, as Claude Code has it for a session started there
    to = os.path.realpath(a.to)
    if not os.path.isdir(to):
        refuse(f"--to {a.to} is not a folder on this node")
    try:
        to.encode()
    except UnicodeEncodeError:
        refuse(f"the name of {os.fsencode(to)!r} is not UTF-8, and a transcript cannot hold it")
    name = limits.project_folder(to)
    if not name:
        refuse(f"{to} is too long to know the name that Claude Code gives to its project folder")
    dest = os.path.join(a.projects, name)
    line = (json.dumps({"type": "relocated", "sessionId": sid, "relocatedCwd": to}, ensure_ascii=False, separators=(",", ":")) + "\n").encode()

    if a.apply:
        try:
            lock = stkconfig.lock_staging()   # noqa: F841  held to the end: no other writer of the record in between
        except TimeoutError as e:
            sys.exit(f"stk: rehome: {e}")
    found = glob.glob(os.path.join(glob.escape(a.projects), "*", glob.escape(sid) + ".jsonl"))
    if len(found) != 1:
        refuse(f"{sid} has {len(found)} transcripts, and one is needed{': ' * bool(found)}{', '.join(sorted(found))}")
    path, = found
    src = os.path.dirname(path)
    beside = glob.glob(os.path.join(glob.escape(a.projects), "*", glob.escape(sid)))
    for p in (path, *beside):   # a relative link would point nowhere from the new folder
        if os.path.islink(p) or os.path.isdir(p) == (p == path):
            refuse(f"{p} is {'a link' if os.path.islink(p) else 'not what Claude Code puts there'}: put the real {'file' if p == path else 'folder'} in its place")
    if len(beside) > 1:
        refuse(f"{sid} has {len(beside)} folders beside its transcript, and only one can go there: {', '.join(sorted(beside))}")
    beside = [d for d in beside if os.path.dirname(d) != dest]

    for d in {src, a.projects, *([dest] if os.path.lexists(dest) else []), *beside, *map(os.path.dirname, beside)}:
        if not os.path.isdir(d) or not os.access(d, os.W_OK | os.X_OK):
            refuse(f"{d} is not a folder where this user can write")
        if os.stat(d).st_dev != os.stat(src).st_dev:
            refuse(f"{d} is on another disk than {src}, and a transcript is moved only by renaming it")
    if not os.access(path, os.R_OK | os.W_OK):
        refuse(f"{path} cannot be read and written by this user")

    records = []
    for folder in stkconfig.record_folders(a.shard, a.node, sid, os.path.basename(src)):
        md = os.path.join(a.shard, folder, f"{sid}.md")
        try:
            record = stkconfig.read_record(md if os.path.exists(md) else os.path.join(stkconfig._canon_root(a.node), folder, f"{sid}.md"))
        except (OSError, ValueError) as e:
            refuse(str(e))
        if (record[0].get("project"), record[0].get("project_path")) != (project_of(record[0], to), to):
            records.append((md, record))

    says = last_folder(path)
    steps = []
    if src != dest:
        steps.append(f"transcript   {path} ({os.path.getsize(path) / 1e6:.1f} MB)\n            -> {dest}/{'' if os.path.isdir(dest) else ' (new)'}")
    for d in beside:
        steps.append(f"its folder   {d}/\n            -> {dest}/")
    if says != to:
        steps.append(f"one line     added to the transcript: the session is in {to}, no longer in {says}")
    for md, (fm, _, _) in records:
        steps.append(f"record       {md}\n             project {fm.get('project') or '(none)'} -> {project_of(fm, to)}, project_path {fm.get('project_path') or '(none)'} -> {to}")
    if not steps:
        print(f"[stk] rehome: {sid} is already in {to}, nothing to do")
        return
    print(f"[stk] rehome: {sid} -> {to}{'' if a.apply else ' (dry run: nothing changed, --apply to do it)'}")
    print("\n".join("  " + s for s in steps), flush=True)
    if not a.apply:
        return

    # First what needs room on the disk, last the transcript, which is what Claude Code looks for in a folder
    try:
        os.makedirs(dest, exist_ok=True)
        if says != to:
            append(path, line)
        for md, (fm, extracted, notes) in records:
            fm["project"], fm["project_path"] = project_of(fm, to), to
            stkconfig.write_record(md, stkconfig.record_text(fm, extracted, notes))
        for d in beside:
            os.rename(d, os.path.join(dest, sid))
        if src != dest:
            os.rename(path, os.path.join(dest, os.path.basename(path)))
    except OSError as e:
        sys.exit(f"stk: rehome: stopped before the end ({e}). The transcript is whole. Remove the cause and run the same command again: it does what is missing")
    print(f"[stk] rehome: done. Resume it with: cd {shlex.quote(to)} && claude -r {sid}"
          + ("\n  The record goes to the canon at the next stk publish" if records else ""))


if __name__ == "__main__":
    main()
