# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/) and live in `.claude-plugin/plugin.json`.

## [2.6.0] - 2027-01-01

### Added

- `stk usage [<day> | --since <day> --until <day>] [--json]` says how many tokens were used in a day or in a range of days, by model and by project,
  on every node. `usage` in a record has a new field, `by_hour`, the counts by UTC hour: until now those of a session could only go to its last day.
  The first `stk publish` after the update measures once more every session whose transcript is still there, and rewrites its record.
  For the others the day stays unknown, and the command says how many they are. It says also when the records of a node come from an older `stk`.
- `usage.incomplete` in a record: the transcript is now of a format that stk does not know, and the counts are the ones of before.
- `stk publish` keeps also the tokens of the sessions without a record (those started by a program, for one), in `<node>/usage.jsonl`, and `stk usage`
  counts them: until now only as long as their transcript was there. It holds counts and the name of the project, and stays out of git.
- `stk search <word or phrase>...` says when something was talked about, in which session and in which words: what was said in the conversations
  of this node, and the names, notes and digests of all. The first run makes `<data_dir>/search.db` (readable by its owner alone), which keeps the
  text after Claude Code deletes the conversations; `publish` updates it, and never sends it anywhere. Without a first `stk search` nothing is kept.
  In the skill it takes the place of the `jq` line on goals and summaries. See `references/search.md`.
- `timezone` in the config (`STK_TIMEZONE`): the time zone of those days. Empty, the default, is the one of the system. `stk doctor` checks it.

### Fixed

- A record no longer loses tokens when its session is measured again after Claude Code deleted the file of a subagent, or after the transcript got shorter (#94).
- A session born from a fork no longer takes the calls of its parent when the transcript of the parent is deleted after the fork was measured.

### Changed

- `stk index` and `stk publish` read the records with the C loader of PyYAML where there is one: on 4,700 records a publish takes a quarter of the time.

## [2.5.0] - 2026-12-31

### Added

- `stk <subcommand> --help` (or `-h`) prints the lines of `stk -h` about that subcommand and runs nothing (#56).
  It answers before the config is read, so also when the config is broken, and with `-u` without the network.
- `doctor_remotes` in the config (`STK_DOCTOR_REMOTES`) names the hosts where `stk doctor --remote` looks for `stk` (#36).
  An alias that you only pilot, or that no longer exists, stays in `remote_aliases` and gives no warning on every run.
  Without the key nothing changes: the hosts are `remote_aliases` and `known_nodes`.
- `stk doctor` says how many open sessions of this node are about to lose their transcript, and the nearest date (#50):
  Claude Code deletes a transcript 30 days after its last write (`cleanupPeriodDays`), and then the session can be neither
  resumed nor scanned. It counts the sessions within 7 days of the limit that are not closed, except those where a pass
  found nothing open and no `future` note was added, and those of Claude Desktop and Cowork, which Claude Code keeps. The period is read from the settings in effect, `.claude/settings.local.json` of the main checkout included. If a settings file cannot be read
  or has a value that is not valid, it says so instead of assuming 30.
- `hook_transcript_expiry` in the config (`STK_HOOK_TRANSCRIPT_EXPIRY`), off by default: the `SessionStart` hook names the open sessions of the
  current project that are within 7 days of losing their transcript, with the date and the ways out (#50). With nothing to say it adds nothing.
  `stk dashboard --triage` gives the date for every session of this node that can be resumed; `stk dashboard` does not, because it runs where the canon is and
  the date depends on the file and on the settings of the node of the session.
- `hook_memory_index` in the config (`STK_HOOK_MEMORY_INDEX`), off by default: the hook says when the `MEMORY.md` of the project is near or over what
  Claude Code loads of it, 200 lines or 25,000 characters (#33). Past that the end of the index does not reach a session, and only Claude is told.
  `stk doctor` has a line `memory_index` for the project of the current folder, whatever the key is. When there is no index to look at, both say so: the hook in its log.
- `stk edit (--current | --session <id>)` with `--name`, `--add-tag`, `--add-link` gives a session its name, tags and links and
  leaves its status as it is (#22): for one that goes on, which so far had to be closed or marked `branched`, and for a closed one.
  The name passes the guard of `close --name`, and is the user's from then on: a later `/rename` changes the title alone. It also runs
  through `-u`, if the other node has this version. `hygiene` no longer takes for empty a record that has only tags or links.
- `stk rehome --session <id> --to <folder>` moves a closed session that was started in the wrong folder to the project of the right one (#14),
  where the resume picker shows it from then on. It says what it would do, and does it with `--apply`: the transcript, the folder beside it (title,
  subagents, large outputs) and the project in the record. For an open session there is `/cd` of Claude Code, and `rehome` leaves on disk what that
  does. The transcript is renamed and gets one line more; no line of it is rewritten, and its date stays. Stopped halfway, the same command ends the work.
  `references/rehome.md` had this as a procedure of six places to do by hand, two of which are not needed.
- `stk transcript <file>` prints what the user and the assistant said in a transcript, for whoever extracts its digest (#20): without tool
  calls, their output, subagents and thinking. It stays under 30000 bytes, where the Bash tool of Claude Code cuts an output: of a long
  conversation it shortens the long turns, then leaves out the middle. The extraction prompts now read with it, and take `pilot_candidates` from the manifest. The lines of `scan` have two more fields, `n_turns` and `last_turn_at`.
- The merge of a pass leaves out a digest that was made without the end of its conversation (#20). Such a digest looks like a good one, and a session
  left halfway went in as `done`. The digest now reports in `read_up_to` the time of the last turn that it was made from, and in a session of more than 20
  turns the merge compares it with `last_turn_at`. **`merge.py` then exits 1**, after writing the others, and names the sessions to extract again;
  their records do not change, so the next `scan` lists them too. A digest without `read_up_to`, from an older prompt or one of yours, goes in
  as before, with a line on stderr; one with the manifest of an older `scan` is not checked. See "Digests and the end of the session" in `references/schema.md`.
- `references/naming.md` says why a tmux window is not to be pointed at by its name (#32): two sessions on one issue have windows
  with the same name, and `tmux -t <name>` may reach the other one, exit 0. The id of the window (`#{window_id}`) is unique.

### Changed

- The text that the `SessionStart` hook adds to every fresh session is about a third shorter (#28): from about 1190 to
  820 tokens with every clause on, from 560 to 375 with the defaults. The clauses are the same and ask for the same
  things; what they repeated is gone. The text of `hook_extra_context_file` is not touched.
- `index`, `dashboard`, `sync`, `scan` and `repo-status` refuse an argument they do not know, exit 1, as the other
  subcommands do (#56): `stk index` with a typo rebuilt the index, `stk sync pull --dry-run` pulled for real. `note`
  refuses a second text: without quotes around it, only the last word was recorded.
- `stk branch` checks the names of the trunk and of the child as `close --name` does (#29). **With `naming_policy=error` a name with
  the wrong subject or action, accepted so far, is now refused**, and nothing is written: fix it, or pass `--force`, new here. With `warn` it is
  reported and accepted. `--name wip-...` and characters outside the lexicon are refused with both, `--force` included;
  `--child` may have its `wip-`. The `/rename` and the `/branch` that it prints now have `wip-` in front of both names, because neither
  session is closed. With `off` the names are not checked and are printed as given.
- With `canon_mode=local`, the default, `sync pull` no longer copies the whole store in `<data_dir>/canon/` (#8): it
  was one round behind and could be taken for the real index. `--session` looked there for the sessions of the other nodes, which it refuses:
  now it looks in the store, as every other command, so it also knows a session that came in after the last pull. What stays is the node's own part, which
  the merge works on. The copy already on your disk is not deleted and no longer changes: `stk doctor` names it, and you can
  delete the folder. A script of yours that reads `canon/index.jsonl` must read the one in `canon_path`. With `ssh` nothing changes.

- `where` looks up the sessions of every subject that the naming map gives a folder, not of the first alone (#13). A repo that hosts several
  skills is declared with a list, `<repo>: [<subject>, <skill>, ...]`, as the guard on the names already reads it: the sessions of a
  skill are then found from the root of the repo. The home does not follow a skill into a repo of its own. A map without lists changes
  nothing, except that `{N}` in a subject is now a number here too: `exp{N}` finds the sessions `exp4-...`.

### Fixed

- `scan`, `note`, `close`, `edit`, `branch` and `where` see that a session was moved with `/cd` also before its next message (#14): until then they
  had it in the project of the old folder.
- A record out of the ordinary no longer stops the views of the whole store (#53). `index` writes as text an
  id, a name or a project made only of digits, as they are in the file; takes the node and the id from the path
  of a record that lacks them; and leaves out, naming it on stderr, a record whose frontmatter is missing, has
  no closing `---`, is not a list of `key: value` lines or has a value that JSON cannot hold. It and `publish` still exit 0. Before, `dashboard`
  and `dashboard --triage` ended with a traceback, and with a frontmatter that is only a number `index` did
  too. `note` writes the id in quotes. Run `stk index` once after the update if a view stops today.
- `scan` no longer loses, without a word, a session whose transcript has a line cut short by a live session
  or by a crash (#58): it reads the other lines. If none can be read, the session is left out and named on
  stderr. `branch --register` and `where` read such a transcript too; before, the first lost the title,
  and the second ended with exit 5 and no message.
- A session born from a fork gets the context of the `SessionStart` hook (#2). Claude Code starts it with
  `source=fork`, which the hook skipped: the session had no intent, no proposed name and no link to its
  parent. It is treated like `resume`: the intent is asked only if missing, and the clause that registers the
  link is always there.
- `branch --register`, `scan` and `where` find the parent of a session born from `--fork-session` (#2). Its
  transcript names it in a `derived-from` line and no longer in `forkedFrom`, so the session read as "not a
  branch"; the fork of a fork was linked to the first session instead of its own parent.
- Two `hygiene --apply` at once no longer end one of them with a traceback (#64): a stub that the other run
  has already removed is reported as such, and the run goes on.
- A record whose `tags`, `links`, `children`, `pilots` or `piloted_by` is not a list no longer stops `where` for
  every folder (#70): `index` writes a list with that value, as it is in the file. `tags: ops` is the tag `ops`;
  before, `where` read it as three tags of one letter. Run `stk index` once if `where` stops today.
- A line cut short in `events.jsonl`, by a crash in the middle of a write, no longer hides the events after it from
  the hook and from `where` (#69): at every start the hook asked again for the intent of a session that has one.
  The next event is no longer written on the end of that line, where it was lost. The merge of a pass goes on too when
  the cut is inside a character. On a log of 17,000 lines the hook takes 20 ms instead of 55.
- The `usage` of a session born from a fork no longer holds the calls of its parent, which a sum counted twice (#68):
  all of them after `--fork-session`, those of the subagents after `/branch`. The new field `parent_calls` says
  `excluded`, or `included` when the parent has no transcript any more and its calls cannot be told apart. The cost
  that Claude Code carries over from the parent after `--fork-session` has `coverage: includes-parent`, no longer
  `complete`. The next `stk publish` corrects the records already written, if their transcript is still there.
- `close`, `branch`, the merge of a pass and `sync` no longer break up a `tags` or `links` edited by hand that is not
  a list (#72): `tags: ops` is the tag `ops`, where `close --add-tag x` wrote `[o, p, s, x]` and lost it; `tags: 5`
  stopped `close` with a traceback.
- A value of one word that starts with a dash is no longer taken for an option of a helper (#74): `close --summary "-fix"`
  left the session open, and `branch --register` lost the link with the parent when the title given with `/rename` was
  such a word. The guard on `close --name` and `where --intent` take one too.
- Without network the commands that use a helper work, and the `SessionStart` hook no longer holds the start of a
  session (#79). `uv` asks PyPI about pyyaml again every ten minutes, and with no answer `close`, `index`, `publish`, `where`,
  `doctor` and the others ended with an error after about seven seconds. Now they go to the network only when the cache of `uv` does not have
  what they need: on the first use, or without a Python 3.12. Where it was never downloaded and there is no network,
  the hook does not retry: it gives up at once, or after 10 seconds instead of 45 on a network that loses the packets. The pyyaml in the cache stays the one it is: for a newer one run
  `uv cache clean pyyaml`.
- A record that takes its name from the title of the session, at `branch --register` or in a pass, no longer keeps the `wip-` in front
  of it, whatever the `naming_policy` (#29): that marker belongs to the title, and in the index one session had two spellings.
- With `canon_mode=ssh` a `canon_path` with a space, or another character that a shell reads, works with every rsync (#82).
  With the one of macOS, and with the versions before 3.2.4, `sync` and `publish` stopped with an error, after they had copied
  into the local mirror the folder that has the name before the space, if there was one.
  A path with an accent also reaches a host whose login shell is `dash` when `stk` runs with `LC_ALL=C`:
  `sync pull` took that canon for a missing one and said "first round".
- What `stk -u <alias>` passes on reaches a node whose login shell is `dash` as it was typed (#84). An accent in a note or in a `close --summary`
  was recorded there as `$caff\303\250`, exit 0, with `LC_ALL=C` here or with bash 3.2, the one of macOS; a text of two lines as `$one\ntwo`, always.
  Whatever that shell is, a text that starts with `~` no longer gets the home of the other node (from bash 3.2), nor one that starts
  with `=` an error (from zsh there). The texts already recorded stay as they are.
- `stk link` works with `jq` 1.6, the one of Debian 12 (#85): it stopped with a syntax error, exit 3, and recorded nothing.
- `where` no longer proposes to `cd` to a folder of another repository (#21). The home of a project comes from its sessions, and after a move or
  a new clone it was the old folder until enough sessions came in from the new one. From a worktree it no longer proposes the main clone, nor the other
  way round. The ownership block of the repository you are in still sends to another clone, because it says so on purpose. The rule holds
  also for a home found from the words of the intent, in a `real-target` repository: on this node it is no longer proposed. When a folder cannot be checked
  (it is not on this disk, git does not answer) the confidence is low. A `Primary` path written with `~`, or through a symbolic link, is now read as that folder:
  at the primary itself `where` could say `elsewhere`, to the same folder.
- `note` and `branch` refuse a second session, and `link` a second `--pilot` or `--piloted`, before they write anything (#87). They acted on the last
  one, said nothing about the first, and exited 0. `--current` next to `--session` counts as two. `close` still takes several.

## [2.4.0] - 2026-12-28

### Added

- `path_overrides` in the naming map gives a subject to a folder by its path, and to everything below
  it. It is for a knowledge base folder with the same name as an entry of `contexts`, which was forced
  to the subject of that entry: the hook, `close --name` and `where` now take the declared one. A
  malformed entry stops the guard with exit 2. A map without the section works as before, and an
  older version ignores the section. `stk doctor` counts the entries (#55).

### Fixed

- Edge cases of the subject taken from the folder (#31):
  - under an org without an entry in `kb_orgs`, a repo whose `.git` is a file (worktree, submodule)
    counts as a repo: its subject is now `<contexts[org]>-<repo>`, no longer the org's;
  - a worktree `<repo>-<slug>` that fits two entries of `contexts` takes the one of its own repo, read
    from its `.git` file; without that file the longest entry wins, as before;
  - a list of subjects works for an org without an entry in `kb_orgs`, and as a value of `kb_orgs`;
    before, no correct name was accepted there;
  - a nested list in `contexts` is reported as an entry without a valid subject, also from a worktree
    of it and from the folders of an org; before, its text was taken as a subject;
  - at the root of a tier the hook no longer proposes an empty area.
- `references/naming.md` has the known limits of the subject resolver (#31).
- `references/naming.md` says how to name the sessions of a chain:
  `<subject>-<theme>-<n>-<action>`. The guard already accepted the form.
- Records created by `close`, `note` and `branch` no longer miss from the queries by time (#46).
  `close` and `branch` write `started_at` and `last_activity_at` from the transcript, also in a record
  that already exists; `index` dates the other records from the event log of their node (last note,
  otherwise last status change) and says so in the new field `last_activity_source`.
- `index` compares `last_activity_at` as a date and writes it in one form, `YYYY-MM-DDTHH:MM:SSZ`; a
  value that is not a date goes last (#46).
- On a session whose transcript ends with a half-written line, `note` and `branch` no longer stop with
  exit 5, no message and nothing written, and `close` no longer loses the project path.
- A `--summary` of several lines is written on one line, so the index has all of it and a second
  `close` replaces all of it. `merge` does the same with the texts of a digest (#48). For the records an
  earlier version wrote, `close --summary` drops what follows the `summary:` line up to the next field
  (`goal:`, `done:`, `open:`, `decisions:`, `internal_branches:`), text added there by hand included.
- `publish` with `canon_git=auto` exits 1 and says that nothing is committed when `git add` fails; before,
  it said "no changes to commit" and exited 0. The same when git cannot open the canon's repository
  (it read as "not in a git repo") or cannot answer the check on `.gitattributes` (#52).
- A note with a line that starts with `## ` no longer makes the next `close`, `branch` or `merge` drop
  the rest of that note and every later one (#57). `note` writes its text on one line of the record, the
  event keeps it as typed; in the records already written, all that follows `## user_notes` is notes.
- `close`, `note`, `branch` and `merge` on a session whose record is in the canon and no longer in this
  node's staging restore it and say so, instead of starting an empty one that the next `publish` put
  over the full one (#54). It comes from the canon itself with `canon_mode=local`, from the mirror of the
  last `sync pull` with `ssh`.
- Two commands that write the same record at the same moment no longer lose what the first one wrote
  (#16). `close`, `note`, `branch`, `merge`, the usage step of `publish` and `hygiene --apply` hold one
  lock, `<data_dir>/shard.lock`, from the read to the write; it needs no `flock` program, and a killed
  process releases it. If it does not come free in 10 seconds (`STK_LOCK_WAIT`) the command says so and
  exits 1 without writing the record; `publish` goes on and leaves the usage to the next one. `merge`
  writes a record whole, no longer in place, and `publish` leaves out the temporary file of a killed writer.
- `index` replaces `index.jsonl` in one step, so `where` and `dashboard` never read half of it while
  another session reindexes, and an index that fails midway leaves the previous one (#17). Its mode and group stay.
- `close`, `branch` and `merge` on a record whose frontmatter cannot be read (no closing `---`, a merge
  conflict, invalid YAML) exit 1, name it and leave it as it is; before, they wrote an empty record over it
  (#62). `merge` goes on with the other records.
- `sync pull` no longer replaces a note, a status or an event written in the same second as the last
  publish with the canon's older copy (#61). It merges the two copies field by field, against what they
  were at the last exchange, which the new folder `<data_dir>/base/` keeps: the dates of the files no longer
  decide what stays.
- `sync publish` does the same merge before it writes, so a staging that is behind (a second installation
  with the same node slug, a record from an old mirror, a backup put back) takes nothing away from the canon
  (#15). It sends records and the event log only. `references/schema.md`, "Pull and publish", has the rules.
- Upgrading: to remove or change a note edit the staging; in the canon alone the old one comes back at the
  next sync. The first sync writes `base/`, about as large as the node's records.
- A session that changes folder, for one into a git worktree, keeps its record (#18). `note`, `close`,
  `branch` and `merge` write in the record there is, wherever the transcript has moved, instead of starting a
  second one that left the first open; `scan` compares with that one. In a worktree made by Claude Code the
  record keeps the `project` of its repo. `close` and `branch` write in all the records of a session that
  has more than one from before, and name them.
- `index` writes one row for a session with two records (#19): the one whose status the user set, a closed
  one before the others, then the latest, completed with what the other has. The new field `duplicates` has
  the paths of the records set aside, also named on stderr. `references/rehome.md`, "Two records for one
  session", says how to go back to one.
- Upgrading: a session closed in one of its two records is no longer listed among the open ones, also when
  the other one has open items: `jq 'select(.duplicates)'` on `index.jsonl` finds them. A record may be in
  another folder than its transcript: look for `<node>/*/<session-id>.md`.
- Upgrading: `stk index` or `stk publish` dates the existing records in the index, no record is
  rewritten. As with 2.3.0, upgrade every node: one left behind rebuilds the index without those dates.
- Upgrading: with a canon that its own repository ignores, `publish` now exits 1 at every run and commits
  nothing; before, it exited 0 and left the new records out. Take the canon out of that `.gitignore`, or
  set `canon_git=off`.

## [2.3.0] - 2026-12-25

### Changed

- `--session` in `close`, `note`, `branch` and `link --pilot` needs the id of a known session of
  this node, or a unique prefix of one. Unknown and ambiguous ids, and sessions that only another
  node has, are refused with exit 1 and nothing is written; before, they silently created a stray
  record (#9). `close` and `note` accept `--allow-unknown` to create a stub on purpose; `--current`
  is unchanged. In a batch `close`, an unresolved id is skipped and the exit is 1.
- Upgrading: do not `close` a stray record that a shortened id left behind, because the short id now
  names the real session and would close that. How to remove one: README, below the `--session` rules.
- `publish` exits 3 when the commit is done and the push failed (#35). A failed `rsync` in
  `sync publish` exits 1 instead of rsync's own code, so that 3 has one meaning.

### Fixed

- `index.jsonl` carries `goal` and `summary` of each record, so the documented "where did I discuss
  Y" query finds them; before, it matched nothing and read as "never discussed". The query in
  `SKILL.md` is now a compact list, dated records newest first and undated ones after them, that
  says when rows were cut and how many of those have no date (#34).
- Upgrading: `stk index` or `stk publish` covers the existing records. Every publish rebuilds the
  whole index with the version of the node that runs it: upgrade every node, or one still on 2.2.0
  drops the two fields again.
- `stk dashboard` on a store without `index.jsonl` says what to run instead of printing a
  traceback (#3).
- `helpers/naming.py check` without `--naming-map` exits 2 and says that the subject was not
  checked, instead of 0. `stk close` always passes the map and does not change (#1).
- A stub under `_unindexed` whose id is the beginning of a real session's id no longer takes that
  session's place in `close` and `note` (#9).
- `branch` no longer writes a second record for a session whose transcript is gone, and a subagent
  file is not accepted as a session.
- `publish` commits and exits 0 with a notice when git has nowhere to push (no remote, detached HEAD,
  or no upstream and no setting that pushes without one), instead of failing at every run (#4).
  Stores that push without an upstream keep pushing.
- A failed push says "committed, not pushed" after git's own messages, and to fix the cause and rerun
  `publish`. Messages from ssh or a hook are visible while the push waits, and the retry by an
  unchanged publish also works when the upstream's remote-tracking ref does not exist (#35).
- `publish` no longer says `push ok` when git succeeds without sending HEAD.
- Two relative paths in the config could end `stk` with exit 141 and no message; now it is always the
  first error and exit 1.

## [2.2.0] - 2026-12-24

### Added

- Each record carries what its session consumed, in the new `usage` field, and `index.jsonl` with
  it: tokens by model from the transcript, subagents included, and next to them the cost Claude
  Code estimates, with how much of the session it covers. `publish` measures the sessions of the
  node whose transcript changed since the last time, so the first one after the upgrade fills
  every record that still has a transcript. The numbers stay when Claude Code deletes it. Limits of
  the two sources: `references/schema.md` (#39).
- Upgrading: a pass run by 2.1.0 on a record drops the field; the next `publish` from 2.2.0 puts
  it back if the transcript is still there.

## [2.1.0] - 2026-12-22

### Changed

- `publish` with `canon_git=auto` no longer commits `index.jsonl` and `<node>/events.jsonl`: they
  stay on disk, where every reader finds them as before, and are gitignored. The commit carries
  the events split per session, `<node>/events/<xx>/<session-id>.jsonl`. Both files were
  rewritten at every publish, and in a repo that encrypts them (git-crypt) each publish added a
  full copy to the history.
- Upgrading: the first publish untracks the two files, in a commit of its own; with a merge or a
  rebase in progress it stops. If `.gitattributes` encrypts `<node>/events.jsonl` by name, extend
  the rule to `<node>/events/**` first: publish refuses until you do. Other clones of that repo
  lose their copy of the two files at the next `git pull`; the history keeps the old versions
  until you rewrite it. Upgrade every node: one still on 2.0.0 can publish to the same canon, but
  it may put back an older copy of its shards, which the next publish from 2.1.0 completes.

## [2.0.0] - 2026-12-07

### Changed

- **Breaking**: the skill is now called `stk`, the name of the dispatcher, so in Claude Code it is
  `/stk` (full name `/session-tracker:stk`); it was `session-tracker`
  (`/session-tracker:session-tracker`), which no longer resolves. Commands, config, data and hook
  are unchanged. The `SessionStart` context names it `session-tracker:stk`, which stays
  unambiguous when another skill on the machine is called `stk`.
- Upgrading from 1.0.0: `claude plugin marketplace update session-tracker-skill`, then
  `claude plugin update session-tracker@session-tracker-skill` (a marketplace pinned to a tag
  moves to the new tag first, from the source its settings entry lists). Anything of yours that
  names `session-tracker:session-tracker` (a skill, a `CLAUDE.md`, the file set in
  `hook_extra_context_file`, a permission rule) needs `session-tracker:stk` instead.

### Fixed

- README: the terminal command that installs the shim read the install record under this repo's
  marketplace only, and printed `null/bin/stk` for an install from another catalogue; it now
  selects the record by plugin name and stops with a message when the plugin is not installed
  (#37).

## [1.0.0] - 2026-11-21

First public release of session-tracker as a Claude Code plugin.

### Added

- Plugin packaging: `.claude-plugin/plugin.json`, a self-marketplace (`marketplace.json`,
  source `./`) and the `SessionStart` hook in `hooks/hooks.json`.
- `stk shim install`: a shim for the ssh and terminal PATH that resolves the installed
  plugin on every call.
- `stk init` (writes a commented config file) and `stk doctor` (what is configured, what is
  broken, where the hook comes from, what `stk` resolves to in PATH; `--remote` probes the
  ssh targets).
- Node configuration file with neutral defaults: local store, no remote host, git untouched,
  hook clauses off, naming policy `warn`.
- Naming policy driven by a data file (`naming-map.yaml`): the hook proposes a canonical
  name, `close --name` checks it (`off | warn | error`). With `warn` the subject and the action
  are reported and accepted; the `wip-` marker and characters outside the lexicon are refused
  with any policy other than `off`, `--force` included, because they guard the record and not a
  convention.
- Placement (`stk where`) and primary check (`stk primary-check`) for multi-node setups.
- Lifecycle marker `wip-` on the harness title of a live session.
- `kb_layout` in the naming map: the folder names of a knowledge base (root, orgs folder,
  subject token) are data, not literals in the resolver.
