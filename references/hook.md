# The SessionStart hook

What `stk hook` injects, clause by clause, and what its log says. Loaded on demand from
`SKILL.md`, "SessionStart hook".

`stk hook` comes from the plugin (`hooks/hooks.json`); a copy of the hook in the node's
`settings.json` would inject the context twice, and `stk doctor` reports it (see "Node setup"). On `source`
in `{startup, resume, clear, fork}` and with no intent recorded yet, it injects an `additionalContext`
made of the **clauses enabled in the node's config** (`hook_ask_intent`, `naming_policy`,
`hook_tmux_tab`, `hook_placement`, `hook_primary_check`, `hook_transcript_expiry`, `hook_memory_index`, plus the text of
`hook_extra_context_file` at the end; see the README, "Node configuration"). `stk init` writes
that file (the keys passed are active, the others commented with their default) and `stk doctor`
says what is configured and where the config is broken: a key with a typo, a value out of its
domain, a relative path, a `naming_map` declared but missing; exit 1 on errors, no network. With
the product defaults only the name proposal is on (`naming_policy=warn`). With
`hook_ask_intent=on` it asks Claude to record the goal on the first turn through `stk note
--session <id> --allow-unknown --kind intent` (the id comes from the harness, so the note is kept
even where the shell does not find the transcript); with `naming_policy` other than `off`, if the title is not yet
canonical, to **propose `/rename wip-<name>` as soon as the theme is clear** (per
`references/naming.md`): the name proposal applies to **every fresh session, startup included**,
not only to branches. The `wip-` marker says the session is not closed, and drops at the close,
where `--name` gets the same value without it. Inside tmux, with `hook_tmux_tab=on`, it adds the
clause on the window, per `references/naming.md` "tmux window". To the name request the hook
appends the **naming context resolved from the payload's `cwd`** (`helpers/naming.py context
--text`): the `contexts` row of `naming-map.yaml` that applies to that folder **with its
comment** (or the `path_overrides` or `kb_orgs` entry), the subject that follows, the set of actions read from
`references/naming.md`, and the request to read the two files anyway and cite the row in the
proposal. On a `real-target` repo it says the subject is not the repo; on a cwd unknown to the
map it says so instead of inventing; with no map at all it says to apply the generic rules only.
If the helper cannot run (no `uv` in the hook's PATH, a crash) the hook still injects the rest,
says in the text that the naming context was not resolved, and marks the log line
`degraded:naming-context:<reason>`. It also adds, on every fresh session, with
`hook_placement=on` the **placement clause** (after the intent: `stk where --current`, propose
`cd` / `ssh` / `/branch` only if `verdict=elsewhere` with enough confidence; see "Placement") and
with `hook_primary_check=on` the **primary-check clause** (if the declared ownership has a
primary other than the current node, consider `stk primary-check --current --human` and report
any `issues`; see "Primary check"). On `resume` / `clear` / `fork` it always adds the clause to register a
possible branch (`stk branch --register --current`, no-op if it is not one): it is core, it has no
switch. With no clause on it emits nothing (`skip:nothing-to-inject` in the log). It skips
`compact` and the other sources. By design the hook neither parses nor writes records (no race
with the transcript flush, no grep-versus-jq hazard): it only injects, the writes are done by
Claude on the first turn with the complete transcript. Not interactive: the question is asked by
Claude. Diagnostic log in `$STK_LOCAL/hook.log`.

## What Claude Code is about to drop

`hook_transcript_expiry=on`: Claude Code deletes a transcript `cleanupPeriodDays` days after its last write, without a message. The
hook counts the open sessions **of the current project** within 7 days of that, with the date and up to three names, and asks Claude to
tell the user in one line and to do nothing about them. The project is the repository, with its subfolders and worktrees (once removed, those that were inside it, unless the repository is the home folder); outside git,
the folder. The sessions of the other projects are not named, or every session would open with a warning about somewhere else:
`stk doctor` counts them all, and `stk dashboard --triage` has the date of each. Which sessions count is the same as in `doctor`, except the one
that is starting and those whose record has no folder.

`hook_memory_index=on`: of the `MEMORY.md` of a project Claude Code loads the first 200 lines or 25,000 characters, whichever comes first,
and the rest does not reach a session. Claude is told (when it writes the file, since 2.1.210, and in its context when the file is loaded), the user is not. The hook asks Claude
to tell the user from 80% of either limit, 160 lines or 20,000 characters, while there is room to shorten it calmly. It counts what Claude Code
counts: characters and not bytes, without the frontmatter and the HTML comments that start a line, which are not loaded. An indented comment counts, because inside an entry it is loaded. The index is the one of the main checkout, also from a
subfolder or a worktree, unless `autoMemoryDirectory` or `CLAUDE_CODE_PROJECT_DIR_NAME` say otherwise. `stk doctor` says the same for the current folder.

These checks add nothing to the text when there is nothing to say. They run in `helpers/limits.py` with plain `python3`, so
they need neither `uv` nor the network, and give up after 5 seconds. When one could not look, the text says nothing and the log says why.
They go out with the other clauses, so not in a session that already has an intent.

## How long the text is

Every fresh session pays for this text, on the model of its main loop. With every clause on it is about 820 tokens at
`startup` and 880 at `resume`, `clear` and `fork`; with the defaults about 375 and 435. Up to 2.4.0 it was half as long again. The path and the comment of the map row, and `hook_extra_context_file`, come on top, and so does what Claude Code is about to drop: about 150 tokens for the transcripts and 120 for the memory index, only in the sessions that have something to hear. So a clause says once what to do and
when, points to `references/` for the rest, and leaves the name of the skill to the first clause that needs it; a check
of the suite fails if the text grows past a limit. A shorter wording can also be followed less: before changing one,
try it in real sessions, old text against new, and look at the commands that they run.

## What the log says

One tab-separated line per call: time, the session id (its first eight characters once the
id and the source passed the checks; the full id on a skipped source; `?` when missing), the
`source`, and a decision. Decisions: `inject:<source>`, with ` degraded:naming-context:<reason>`
appended when the naming helper could not run; `skip:source=<source>` (compact and the others);
`skip:no-sid`; `skip:intent-exists`; `skip:nothing-to-inject`; `inject:<source>:branch-only` (an
intent exists, but at `resume`, `clear` or `fork` the branch registration clause still goes out). Warnings on their own line:
`warn:<key>=<value> invalid (on|off), counts as off` for the hook switches and
`warn:naming_policy=<value> invalid (off|warn|error), counts as warn`, written only when the
clause is evaluated (the tmux one only inside tmux and with `naming_policy` other than `off`);
`warn:<key>=<value> relative: config paths are absolute or start with ~/` for
every relative path of the config, which the hook also states at the start of the injected text
("Invalid session-tracker config") and never reads; `warn:hook_extra_context_file=<path>
unreadable`; `unchecked:hook_transcript_expiry <reason>` when a settings file of Claude Code cannot be read, `unchecked:hook_memory_index <reason>` when there is no index to look at (none written yet, auto
memory off, a variable that moves its folder, a file that cannot be read, a path of more than 200 characters, whose folder has a name of Claude Code's own), and
`unchecked:limits helper-rc=<n>` when the helper failed or took too long (142): without such a line, a check that is on did look. With a relative `data_dir` the log cannot be written there and goes to stderr. A
payload without `cwd` falls back to the hook's working directory.
