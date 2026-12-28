# extraction-prompt: driver-side subagent (trusted nodes)

Prompt for the subagents that extract the digest from one or more Claude sessions on trusted nodes (the local driver plus any other node you own). The subagent reads the indicated transcripts with `stk transcript` and returns **one digest JSON object per session**, nothing else. Launch it with a small model (for example `model: sonnet`) and `effort: low`.

## Non-negotiable rules

1. **Language**: keys/labels/enum in **English**; the *content* (goal, task, decisions, summary) stays in the **language of the session** (IT->IT, EN->EN). **Translating is forbidden.**
2. **Sanitization**: NEVER include raw commands, paths with secrets, tokens, keys, passwords, output with credentials. Only intent and synthesis. If a task concerns a secret, describe it without the value.
3. **Output**: JSONL ONLY, one object per session, no text around it.
4. **Fidelity**: do not invent. If a field cannot be inferred, use `null` or an empty list.

## Input

A list of `{session_id, node, jsonl_path, pilot_candidates}`, as they are in the line of the session in the manifest. For each one run `stk transcript <jsonl_path>` and read all it prints: what the user and the assistant said, in order, each turn after its time. **One session per command**: the output of two together is over the limit of the Bash tool, which cuts it.

- The last line is `== end, read_up_to: <time>`. If you do not see it, the text was cut and you have not seen how the session ended: write the output to a scratch file and read that in parts, before you write the digest.
- `read_up_to` in the digest is the time in that line, copied as it is. If you could not get to it, give the time of the last turn you did read: the session is extracted again, which is better than a wrong status. Never take it from anywhere else.
- Of a long session it shortens the long turns, where it says `[...]`, and leaves out the middle, where it says how many turns. What you need from there is in the file: look for it when an open point or a decision depends on it.
- A transcript of another node (`node` is not the one you are on): `ssh <node> stk transcript <jsonl_path>`. If that `stk` is older and does not have the command, copy the file here and read the copy.

## Output: one object per session

```json
{
  "session_id": "<uuid>",
  "read_up_to": "<time of the last turn you read, from the line `== end`>",
  "lang": "it",
  "goal": "<initial goal, declared or inferable, in the source language>",
  "summary": "<2-4 short sanitized sentences, source language>",
  "done": ["<what was completed>"],
  "open": ["<tasks still open / unresolved>"],
  "decisions": ["<relevant decisions made>"],
  "internal_branches": ["<side tracks/sub-tasks opened inside the same session: 'let's do X first', 'meanwhile I'll look at Y'>"],
  "pilot_candidates": ["<node-slug of a remote session that this one pilots, from the input; [] if none>"],
  "proposed_status": "active|dormant|paused|branched|done|dropped|superseded|unknown",
  "tags": ["<3-6 thematic tags, lowercase, English or technical term>"]
}
```

## Guidelines

- `goal`: look for the first substantial user prompt; it is the original intent.
- `open`: this is the most valuable field. Include explicit TODOs, "then", "missing", "to do", and things left half done. Keep it distinct from `done`.
- `internal_branches`: flag deviations from the original plan ("let me open a parenthesis", "first I'll fix", "it occurs to me"). They help to see whether new branches have emerged.
- `proposed_status`: apply the guidelines in `status-taxonomy.md`. When in doubt -> `unknown`.
- `pilot_candidates`: those of the input, which `stk scan` takes from the commands in the transcript (`stk transcript` does not show commands). Leave one out only if the conversation makes clear that the session did not pilot that node; add none.
- `tags`: themes/areas (e.g. `ssh`, `vllm`, `dns`, `refactoring`), not generic verbs.
