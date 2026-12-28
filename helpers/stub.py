#!/usr/bin/env python3
# stk branch --register helper: writes/updates the STUB of a child session
# just born from /branch (or /fork, /rewind). Sets `forked_from` (authoritative
# edge, derived by the dispatcher from the fields of the JSONL) + `name`
# (auto, from the custom-title), leaving status=auto so the next pass
# refines the record. yaml-safe upsert: `## user_notes` and `## extracted`
# preserved byte for byte, user overrides (name_source=user) untouched.
# Invoked via:
#   uv run --with pyyaml --python 3.12 -q python stub.py <md> [opts]
# Output: one JSON line with created / forked_from / name.
import sys, os, json, argparse
import re

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import config as stkconfig  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("md_path")
ap.add_argument("--session", required=True)
ap.add_argument("--node", required=True)
ap.add_argument("--project-path", default="", dest="project_path")
ap.add_argument("--forked-from", required=True, dest="forked_from")  # sid of the parent (same node)
ap.add_argument("--name", default=None)                              # custom-title of the child
ap.add_argument("--started-at", default="", dest="started_at")              # first and last timestamp of the
ap.add_argument("--last-activity-at", default="", dest="last_activity_at")  # transcript; empty: none to read
a = ap.parse_args()


fm: dict = {}
extracted = ""
user_notes = ""
created = False

try:
    lock = stkconfig.lock_staging()   # held to the end of the process: from the read to the write
except TimeoutError as e:
    sys.exit(f"stub.py: {e}")
stkconfig.restore_record(a.md_path, a.node)
if os.path.exists(a.md_path):
    try:
        fm, extracted, user_notes = stkconfig.read_record(a.md_path)
    except ValueError as e:
        sys.exit(f"stub.py: {e}")
else:
    created = True

if created or not fm:
    fm = {
        "schema": "v0",
        "session_id": a.session,
        "node": a.node,
        "project": os.path.basename(a.project_path) if a.project_path else "",
        "project_path": a.project_path,
        "lang": (fm.get("lang", "en") if fm else "en"),
        "name": "",
        "name_source": "auto",
        "class": "task",
        "status": "active",
        "status_source": "auto",
        "tags": [],
        "forked_from": None,
        "children": [],
        "pilots": [],
        "piloted_by": [],
    }
    created = True

if a.project_path.startswith("/") and not fm.get("project_path"):   # written before the session had a transcript
    fm["project"] = os.path.basename(a.project_path)
    fm["project_path"] = a.project_path

# forked_from: authoritative edge, always rewritten (truth comes from the JSONL)
fm["forked_from"] = {"node": a.node, "session_id": a.forked_from}

# name: only if it is not a user override and not already set
if a.name and fm.get("name_source") != "user" and not (fm.get("name") or "").strip():
    fm["name"] = stkconfig.title_name(a.name)
    fm["name_source"] = "auto"

if a.started_at:
    fm["started_at"] = a.started_at
if a.last_activity_at:
    fm["last_activity_at"] = a.last_activity_at

stkconfig.write_record(a.md_path, stkconfig.record_text(fm, extracted, user_notes))

print(json.dumps({
    "created": created,
    "forked_from": fm["forked_from"],
    "name": fm.get("name", ""),
}, ensure_ascii=False))
