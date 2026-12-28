# Re-homing a session to another project

A session started in the wrong folder shows up in the wrong resume picker and stays classified under the wrong project.
There are two ways to move it, by whether it is open:

- **open in a tab**: type `/cd <folder>` in it. It is a command of Claude Code, which moves the session by itself; the
  record follows at the next pass.
- **closed**: `stk rehome`. `claude -p` has no `/cd`, so without this command the session has to be resumed first.

```bash
stk rehome --session <sid> --to <folder>            # says what it would do, changes nothing
stk rehome --session <sid> --to <folder> --apply    # does it
stk publish                                         # the record, to the canon
```

`<sid>` can be a prefix. `<folder>` must exist; that Claude was never opened there is not a problem (it asks whether to trust the
folder at the first start, as always). The command works on the node where the session is: through `-u` it is refused, run it there.

This is the only command of `stk` that writes in the home of Claude Code.

## What it does

It leaves on disk what `/cd` leaves, measured on Claude Code 2.1.355:

1. **The transcript** `<claude>/projects/<old project>/<sid>.jsonl` goes to the project folder of the new path, which is what
   decides in which picker the session appears. The name of that folder is the path with every character that is not a letter
   or a digit replaced by `-` (`project_folder` in `helpers/limits.py`, the one place that has the rule).
2. **The folder beside it**, `<sid>/`: `custom-title.json`, `subagents/`, `tool-results/`.
3. **One line more at the end of the transcript**, `{"type":"relocated","sessionId":...,"relocatedCwd":"<folder>"}`. Without it the
   picker that shows every project (Ctrl+A) still gives the old path, and so do `scan`, `note` and `close`.
4. **The record**: `project` and `project_path`. In a worktree under `.claude/worktrees/`
   of the same repo `project` stays the repo's. Status, name, digest, links and notes stay, and so does the folder where the record is, in the staging and
   in the canon (`schema.md`, "Per-session record"): there is nothing to delete in the canon, on this host or on another.

**The lines already in the transcript are not rewritten.** Their `cwd` says where each thing happened, and a session that has
worked in more than one folder has more than one. The last line counts, for Claude Code and for `stk`.

**The date of the transcript stays the one it was**, because Claude Code goes by it to delete old transcripts (`cleanupPeriodDays`)
and to sort the picker. So a move does not give a session more time: if it is about to be deleted, resume it.
(Killed in the instant between the line and the date, it has the date of that moment: it lives longer.)

The links with other sessions (`children`, `pilots`, `forked_from`) are by node and session id, and do not change.

## What it refuses, and what happens if it is stopped

Refused before anything is changed: a session that is open, or that is running the command; one of another node, or without a transcript
here; two transcripts, or two folders beside them, for one session; a link in place of one of them; a record that cannot be read; a folder that does not exist, or with a path so long that the name of its
project folder is over 200 characters (Claude Code then adds a hash of its own); a project folder on another disk or without permission to write.

The transcript is renamed, never copied: at every moment there is one, with every byte it had. If the command is stopped halfway (killed, disk
full), **run it again with the same arguments**: it looks at what is there and does what is missing. The same for a transcript that was
moved by hand without the rest. A session that is already in place gives "nothing to do".

"is OPEN now" and no tab has it: after a crash `<claude>/sessions/<pid>.json` stays, and another program can have got that pid. Check with
`ps -p <pid>`; if it is not Claude Code, delete that file.

Do not resume the session while the command runs: it looks for an open tab once, at the start. And do not move one between the `stk scan` and the
merge of a pass that has it: the merge writes the project that the scan saw. If it happened, the same `rehome` again corrects the record.

## What stays where it was

`/cd` leaves these too.

- **The prompt history**, `<claude>/history.jsonl`: up-arrow recall goes by the folder where each prompt was typed. Every live
  session appends to that file, so do not edit it while one is open.
- **The scratchpad**, `<tmp>/claude-<uid>/<old project>/<sid>/`: the conversation names its files by their path.
- **The memories** of the old project, `<claude>/projects/<old project>/memory/`: they are of the project, not of the session. If this session wrote
  some that belong to the new one, move them by hand, with their line of `MEMORY.md`.
- **Paths in the conversation.** Of a large output Claude reads the file by the path written there, in the old project folder: after the move it is
  under the new one, with the same name.

Not tried: transcripts of Claude Desktop and Cowork, whose applications keep a list of sessions of their own.

## Checks

```bash
stk scan --all | grep -e "<sid>"      # project_path and encoded_project both new. Without --all a session already read is not listed
```

The picker is looked at rendered: `claude --resume` in the new folder shows the session, in the old one it does not. For a
script, in a pty (util-linux; on macOS `script -q /dev/null claude --resume`):

```bash
cd <folder> && COLUMNS=200 timeout 12 script -qec "claude --resume" /tmp/r.raw </dev/null
sed -r 's/\x1b\[[0-9;?]*[a-zA-Z]//g' /tmp/r.raw
```

## Two records for one session

Up to 2.3.0 a session that changed folder got a second record. `stk index` keeps one row for it and names the other record on
stderr and in the `duplicates` field of the row (`schema.md`, "`index.jsonl` (derived)"). `rehome` writes the new project in both. To list them:

```bash
jq -r 'select(.duplicates) | [.node, .session_id, (.duplicates | join(" "))] | @tsv' <canon>/index.jsonl
```

For each one, on its node: `stk sync pull`; copy what only the record in `duplicates` has (the lines of `## user_notes`, tags,
links, dates, a digest) into the other one, in the staging; then delete it in both copies, `<data_dir>/shard/<folder>/<sid>.md` and
`<canon>/<node>/<folder>/<sid>.md`, and `stk publish` (with `canon_git=auto` it commits the removal too). `publish` does not
delete, so a record that is left in one of the two comes back: another session's `publish` or `pull` between the two deletions does it, so check that
both are gone. The events need nothing: they are filed by session.
