# Search: what was said, and when

`stk search <word or phrase>...` (`helpers/search.py`) answers "when did we talk about it?". Two sources:

- **The text of the conversations of this node**, in `<data_dir>/search.db`: what the user typed and what Claude answered, the same
  turns that `stk scan` counts and `stk transcript` prints. Not tools, thinking, subagents.
- **The records of every node**, read at each question: name, notes (also those not published yet), and the lines of the digest (goal,
  summary, done, decisions, open points). Never out of date, and not copied in `search.db`.

The text of another node is on that node: `stk -u <alias> search ...`.

## What it finds

- Each argument is a word, or a phrase in quotes; `*` at its end takes what begins so (`invoic*`). There is no other syntax. Case and
  accents do not count. A word is a run of letters and digits: `git-crypt` is the phrase `git crypt`. In a language written without
  spaces a whole run is one word, so what is in the middle of it is **not found**.
- All the arguments have to be in the same turn, the same note or the same line. When a session has them apart, a line says how many do.
- The latest session first: the question is "when". The date is the one of its last passage, in the `timezone` of the config.
- `--who user` leaves out what only Claude said; `--project` is the project of the record, or the folder of a session without one.
- Sessions started by a program (their `entrypoint` begins with `sdk`) are left out and counted; `--all` takes them in.
- A message copied by a fork is in each session that has it.
- The last lines say where it looked and what it could not read. **No result is an answer only together with them.** A conversation with
  a broken line, or with something in a form that `stk` does not know, is reported as NOT read: Claude Code may have changed its format. A version of `stk` that
  knows the new form reads again the conversations that are still there. Not every change can be seen: an entry or a block of a new type is not.
- The digest of a session of this node is the one of the staging, also if it is not published yet; its name and status are those of the
  last `stk publish`. One changed in the canon by another installation with the same slug is seen after `stk sync pull`.

## `search.db` keeps text that is nowhere else

- **It keeps the text beyond the day on which Claude Code deletes a conversation** (`cleanupPeriodDays`). That is its purpose, and the
  reason why it does not exist until the first `stk search`, which says that it made it.
- **Deleting it loses the text of the conversations that are gone.** The rest comes back at the next `stk search`, which reads the
  transcripts again. For the same reason a new version of its schema migrates the file, and an older `stk` refuses a newer file.
- **To turn it off**, delete the file, and do not use `stk search`: `publish` updates it only where it exists.
- It can hold anything that was said, credentials included. It is made readable by its owner alone (`0600`), whatever the folder and the
  umask. It is outside `shard/` and the canon, the only folders that `sync` and `publish` carry, so it does not leave the node. A backup of
  the home takes it, like the transcripts.
- To forget one conversation, and not take it in again (`uv run` because Python is what `stk` has already). It wants the whole id, and it
  says how many turns are gone; a fork has its own copy of the turns before it, and is forgotten with its own id:

```
uv run --no-project python - <data_dir>/search.db <session id> <<'EOF'
import sqlite3, sys
db = sqlite3.connect(f"file:{sys.argv[1]}?mode=rw", uri=True, isolation_level=None)
db.execute("insert or ignore into transcript(session_id) values (?)", sys.argv[2:])
db.execute("update transcript set read_bytes = null where session_id = ?", sys.argv[2:])
print(db.execute("delete from turn where session_id = ?", sys.argv[2:]).rowcount, "turns forgotten")
db.execute("insert into turn_fts(turn_fts) values ('rebuild')")
db.execute("vacuum")
EOF
```

## How it is updated

At every `stk search`, before the answer, and at every `stk publish` if the file exists. With neither of the two, what Claude Code
deletes meanwhile is not in it. The first run reads everything (under a minute for 30 GB, on a workstation), the next ones only what was added.

- A turn enters once for each session and never goes: a transcript that is deleted, cut or moved (`/cd`, `stk rehome`) takes nothing away.
- If the text before the point of the last read is not the same any more, or this `stk` reads the conversations in another way, the
  transcript is read whole again. So two versions of `stk` used in turn on the same file may read everything each time.
- A line half written waits for the next time. Two updates at once: one waits for the other (`STK_LOCK_WAIT`), and if it waits too long
  the answer comes from the text already there, and says so. Stopped halfway, the next run goes on.
- Transcripts restored from a backup in another folder, with the same layout: `CLAUDE_DIR=<folder> stk search ...` adds them.

## Schema

SQLite with FTS5; `user_version` is the version of the schema.

- `transcript(session_id, read_bytes, tail_hash, entrypoint, cwd, program, known, strange, other)`: up to where each one was read (null: forgotten),
  with which program, and how many entries it has of the known types, in a form that is not known, and of other types that could be a message.
- `turn(id, session_id, uuid, at, who, text)`: one row for each turn of each session.
- `turn_fts`: the index of the words of `turn.text`. It can be made again from `turn`: `insert into turn_fts(turn_fts) values ('rebuild')`.
