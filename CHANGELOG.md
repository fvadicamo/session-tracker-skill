# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/) and live in `.claude-plugin/plugin.json`.

## [2.1.0] - 2026-12-22

### Changed

- `publish` with `canon_git=auto` no longer commits `index.jsonl` and `<node>/events.jsonl`: they
  stay on disk, where every reader finds them as before, and are gitignored. The commit carries
  the events split per session, `<node>/events/<xx>/<session-id>.jsonl`. Both files were
  rewritten at every publish, and in a repo that encrypts them (git-crypt) each publish added a
  full copy to the history.
- Upgrading: nothing to do by hand. The first publish untracks the two files, in a commit of its
  own. Other clones of that repo lose their copy of them at the next `git pull`; the history keeps
  the old versions until you rewrite it. Nodes on 2.0.0 and 2.1.0 can publish to the same canon.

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
