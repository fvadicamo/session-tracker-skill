#!/usr/bin/env python3
# stk close, edit and branch (trunk side) helper: edits the YAML frontmatter of the session record in a
# yaml-safe way (keeps `## user_notes` sacred). Invoked via:
#   uv run --with pyyaml --python 3.12 -q python close.py <md> [opts]
# Output: one JSON line with prev_status / new_status / tags_added / links_added / created.
import sys, os, json, argparse
import re

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import config as stkconfig  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("md_path")
ap.add_argument("--status", default=None, choices=["done", "dropped", "superseded", "branched"])   # none: left as it is
ap.add_argument("--session", required=True)
ap.add_argument("--node", required=True)
ap.add_argument("--project-path", default="", dest="project_path")
ap.add_argument("--add-tag", action="append", default=[], dest="add_tag")
ap.add_argument("--add-link", action="append", default=[], dest="add_link")
ap.add_argument("--summary", default=None)
ap.add_argument("--name", default=None)                       # canonical name (see references/naming.md)
ap.add_argument("--class", default=None, dest="session_class")  # task | distill
ap.add_argument("--distill-target", default=None, dest="distill_target")  # only class=distill
ap.add_argument("--started-at", default="", dest="started_at")              # first and last timestamp of the
ap.add_argument("--last-activity-at", default="", dest="last_activity_at")  # transcript; empty: none to read
a = ap.parse_args()


try:
    lock = stkconfig.lock_staging()   # held to the end of the process: from the read to the write
except TimeoutError as e:
    sys.exit(f"close.py: {e}")
# Every record that the session has, the one of md_path first: up to 2.3.0 a session that changed
# folder got a second one, and one left open would show a closed session among the open ones. All are
# read before any is written.
shard, project = os.path.split(os.path.dirname(a.md_path))
paths = [a.md_path] + [os.path.join(shard, d, os.path.basename(a.md_path))
                       for d in stkconfig.record_folders(shard, a.node, a.session, project) if d != project]
records = []
for path in paths:
    stkconfig.restore_record(path, a.node)
    try:
        records.append((path, not os.path.exists(path), *(stkconfig.read_record(path) if os.path.exists(path) else ({}, "", ""))))
    except ValueError as e:
        sys.exit(f"close.py: {e}")

report = None
for path, created, fm, extracted, user_notes in records:
    if created:
        fm = {
            "schema": "v0",
            "session_id": a.session,
            "node": a.node,
            "project": "",
            "project_path": "",
            "lang": fm.get("lang", "en"),
            "name": fm.get("name", ""),
            "name_source": fm.get("name_source", "auto"),
            "class": fm.get("class", "task"),
            "status": "unknown",
            "status_source": "auto",
            "tags": [],
            "forked_from": None,
            "children": [],
            "pilots": [],
            "piloted_by": [],
        }
    # new, or written before the session had a transcript. Without one the caller passes what the record has, `""` for none
    if a.project_path.startswith("/") and not fm.get("project_path"):
        fm["project"] = os.path.basename(a.project_path)
        fm["project_path"] = a.project_path

    prev_status = fm.get("status", "unknown")

    old_tags = list(fm.get("tags") or [])
    new_tags = list(old_tags)
    tags_added = []
    for t in a.add_tag:
        if t not in new_tags:
            new_tags.append(t)
            tags_added.append(t)

    old_links = list(fm.get("links") or [])
    new_links = list(old_links)
    links_added = []
    for l in a.add_link:
        if l not in new_links:
            new_links.append(l)
            links_added.append(l)

    if a.status:
        fm["status"] = a.status
        fm["status_source"] = "user"
        fm["dormancy_risk"] = "low"  # closed = low
    fm["tags"] = new_tags
    if new_links:
        fm["links"] = new_links

    # canonical name / class: user override (name_source=user -> not overwritable by the merge)
    if a.name is not None:
        fm["name"] = a.name
        fm["name_source"] = "user"
    if a.session_class is not None:
        fm["class"] = a.session_class
    if a.distill_target is not None:
        fm["distill_target"] = a.distill_target

    # At every close, not only when the record is created: a date read while the session was open is old
    # by now. Never `last_indexed_*`: those say that the pass has read the transcript, and `scan` would
    # then skip the session.
    if a.started_at:
        fm["started_at"] = a.started_at
    if a.last_activity_at:
        fm["last_activity_at"] = a.last_activity_at

    if a.summary is not None:
        out_lines = []
        replaced = leftover = False
        for ln in extracted.splitlines():
            if ln.startswith("summary:") and not replaced:
                out_lines.append(f"summary: {stkconfig.one_line(a.summary)}")
                replaced = leftover = True
                continue
            # up to 2.3.0 a summary could span several lines: the rest of the old one ends at the next field
            leftover = leftover and not re.match(r"(goal|done|open|decisions|internal_branches):", ln)
            if not leftover:
                out_lines.append(ln)
        if not replaced:
            out_lines.append(f"summary: {stkconfig.one_line(a.summary)}")
        extracted = "\n".join(out_lines)

    stkconfig.write_record(path, stkconfig.record_text(fm, extracted, user_notes))
    report = report or {
        "prev_status": prev_status,
        "new_status": a.status or prev_status,
        "name": fm.get("name", ""),
        "class": fm.get("class", ""),
        "tags_added": tags_added,
        "links_added": links_added,
        "created": created,
    }

if len(paths) > 1:
    print(f"[stk] {a.session} has {len(paths)} records, all {'closed' if a.status else 'edited'}: {', '.join(paths)}", file=sys.stderr)
print(json.dumps(report, ensure_ascii=False))
