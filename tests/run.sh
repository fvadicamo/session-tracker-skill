#!/usr/bin/env bash
# session-tracker — deterministic test suite (black-box, hermetic).
# Exercises `stk` + helpers against synthetic fixtures in temporary dirs; does NOT touch
# the real canon nor ~/.claude. Covers the deterministic logic (scan/merge/
# close/index); the LLM derivation of the name at close is NOT here (judgement, not code).
#
# Usage: bash tests/run.sh
# Deps:  bash, jq, python3, uv (downloads pyyaml in an ephemeral env). Exit != 0 on failure.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)   # physical paths: macOS puts the temp root and /tmp behind symlinks, and doctor reports realpaths
STK="$HERE/../bin/stk"
H="$HERE/../helpers"
[ -x "$STK" ] || { echo "stk not found/executable: $STK"; exit 2; }

T=$(cd "$(mktemp -d)" && pwd -P)
# the config block of bin/stk, extracted once to a FILE for the bash/python parity checks:
# bash 3.2 (the one macOS ships) cannot `source` a process substitution, it reads nothing
CFGBLOCK="$T/cfgblock.sh"; sed -n "/^# ---- config/,/^SHARD=/p" "$STK" > "$CFGBLOCK"
trap 'rm -rf "$T"' EXIT
export STK_LOCAL="$T/local" STK_NODE=testnode STK_CANON_PATH="$T/canon" CLAUDE_DIR="$T/claude"
# node config: the suite does not read the host's (XDG in the empty temporary dir) and
# starts without inherited STK_* beyond the ones above. Section AA proves it with its own file.
export XDG_CONFIG_HOME="$T/xdg"
unset STK_CANON_MODE STK_CANON_HOST STK_KNOWN_NODES STK_REMOTE_ALIASES STK_DOCTOR_REMOTES STK_TIMEZONE
# sections E, F and V measure the commit and push of publish: it is the behaviour with canon_git=auto
# (a node whose canon lives in a git repository); the product default is off, proved in AA.
export STK_CANON_GIT=auto
# sections J, W, X, Y, Z measure the hook with all the clauses and the guard that refuses: it is the
# behaviour with hook_*=on and naming_policy=error (a node with every clause on); the product defaults
# (clauses off, naming warn) are proved in AB.
export STK_HOOK_ASK_INTENT=on STK_HOOK_PLACEMENT=on STK_HOOK_PRIMARY_CHECK=on STK_HOOK_TMUX_TAB=on STK_NAMING_POLICY=error
unset STK_NAMING_MAP STK_HOOK_EXTRA_CONTEXT_FILE STK_HOOK_TRANSCRIPT_EXPIRY STK_HOOK_MEMORY_INDEX
# where the memory of a project is (section BJ), and whether there is one
unset CLAUDE_CODE_DISABLE_AUTO_MEMORY CLAUDE_CODE_PROJECT_DIR_NAME CLAUDE_COWORK_MEMORY_PATH_OVERRIDE CLAUDE_CODE_REMOTE_MEMORY_DIR
# section AD reads the plugin records from $CLAUDE_DIR/plugins: the Claude Code variables that
# would move that folder, and the shim's pin, must not come from the host's environment
unset CLAUDE_CONFIG_DIR CLAUDE_CODE_PLUGIN_CACHE_DIR STK_PLUGIN_ROOT
mkdir -p "$STK_LOCAL" "$STK_CANON_PATH" "$CLAUDE_DIR/projects" "$XDG_CONFIG_HOME"

# uv asks the package index again when its answer is older than ten minutes, and fails if the network does:
# whichever command runs then is the one that fails, a different check each time (issue 78). One call here fills the cache (or finds
# it full, without network), the others stay off the network. Some checks change HOME: the folders of uv stay these.
unset UV_NO_CACHE UV_EXCLUDE_NEWER   # with them the cache is not enough
UV_CACHE_DIR=$(uv cache dir) && UV_PYTHON_INSTALL_DIR=$(uv python dir) || { echo "uv not found, or it does not run"; exit 2; }
export UV_CACHE_DIR UV_PYTHON_INSTALL_DIR
uvyaml(){ env ${1+"$@"} uv run --no-project --with pyyaml --python 3.12 -q python -c 'import yaml'; }
uvyaml || uvyaml UV_OFFLINE=1 || { echo "uv cannot prepare python 3.12 with pyyaml: see above"; exit 2; }
export UV_OFFLINE=1

P=0; F=0; K=0
ok(){ printf '  PASS  %s\n' "$1"; P=$((P+1)); }
ko(){ printf '  FAIL  %s\n' "$1"; F=$((F+1)); }
# a check that cannot run here is declared: SKIP is not PASS, and the total counts it separately
skip(){ printf '  SKIP  %s\n' "$1"; K=$((K+1)); }
eq(){ if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (got='$2' want='$3')"; fi; }

PY='uv run --with pyyaml --python 3.12 -q python'
fmget(){ $PY -c "import yaml,sys;d=yaml.safe_load(open(sys.argv[1]).read().split('---')[1]);print(d.get(sys.argv[2],''))" "$1" "$2"; }
fmhas(){ $PY -c "import yaml,sys;d=yaml.safe_load(open(sys.argv[1]).read().split('---')[1]);sys.exit(0 if sys.argv[3] in (d.get(sys.argv[2]) or []) else 1)" "$1" "$2" "$3"; }
fmget_forked(){ $PY -c "import yaml,sys;d=yaml.safe_load(open(sys.argv[1]).read().split('---')[1]);f=d.get('forked_from') or {};print(f.get('session_id',''))" "$1"; }

# canon_mode=ssh without a host: "${ONHOST[@]}" <command> runs it with an ssh that does what sshd does, joins its words and
# gives them to a shell, here. rsync is the real one, on both sides
mkdir -p "$T/onhost"; printf '#!/bin/sh\nwhile [ "$1" = -o ]; do shift 2; done; shift; exec sh -c "$*"\n' > "$T/onhost/ssh"; chmod +x "$T/onhost/ssh"
ONHOST=(env PATH="$T/onhost:$PATH" STK_CANON_MODE=ssh STK_CANON_HOST=hubx)

echo "== UV: the suite does not depend on the network once it has started (issue 78) =="
# an index of ours, whose answers expire at once: it serves two packages until the cache has them, then it is gone.
# One is empty, the other is the pure Python part of the real pyyaml, for the commands of stk (UV2)
UV="$T/uv"; mkdir -p "$UV"; cat > "$UV/index.py" <<'PYX'
import http.server, io, signal, socketserver, sys, zipfile
signal.alarm(120)   # it does not outlive a suite that is interrupted
b = io.BytesIO(); d = "stkprobe-1.0.dist-info/"
with zipfile.ZipFile(b, "w") as z:
    z.writestr("stkprobe.py", ""); z.writestr(d + "METADATA", "Metadata-Version: 2.1\nName: stkprobe\nVersion: 1.0\n")
    z.writestr(d + "WHEEL", "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n"); z.writestr(d + "RECORD", "")
files = {"/stkprobe-1.0-py3-none-any.whl": b.getvalue(), "/pyyaml-9.0-py3-none-any.whl": open(sys.argv[2], "rb").read()}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        whl = self.path in files; f = next((f for f in files if self.path.startswith("/simple" + f.split("-")[0])), "")
        body = files[self.path] if whl else f'<a href="{f}">{f[1:]}</a>'.encode()
        self.send_response(200); self.send_header("Content-Type", "application/octet-stream" if whl else "text/html")
        self.send_header("Cache-Control", "max-age=0"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_HEAD = do_GET
    def log_message(self, *a): pass
# not HTTPServer: before it listens it looks up the name of the host, and where that is slow the port comes too late
s = socketserver.TCPServer(("127.0.0.1", 0), H); open(sys.argv[1], "w").write(str(s.server_address[1])); s.serve_forever()
PYX
$PY - "$UV/pyyaml.whl" <<'PYX' || ko "uv UV2: the package of the test was not built"
import glob, os, sys, yaml, zipfile
d = "pyyaml-9.0.dist-info/"
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for f in glob.glob(os.path.dirname(yaml.__file__) + "/*.py"): z.write(f, "yaml/" + os.path.basename(f))
    z.writestr(d + "METADATA", "Metadata-Version: 2.1\nName: pyyaml\nVersion: 9.0\n"); z.writestr(d + "RECORD", "")
    z.writestr(d + "WHEEL", "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n")
PYX
python3 "$UV/index.py" "$UV/port" "$UV/pyyaml.whl" & UVPID=$!
for _ in {1..300}; do [ -s "$UV/port" ] && break; sleep 0.1; done
[ -s "$UV/port" ] || ko "uv UV1: the index of the test did not start in 30 seconds"
uvprobe(){ env ${1+"$@"} UV_CACHE_DIR="$UV/cache" UV_HTTP_RETRIES=0 NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 uv run --no-project --with stkprobe \
  --default-index "http://127.0.0.1:$(cat "$UV/port")/simple" --python 3.12 -q python -c 'import stkprobe' 2>"$UV/err"; }
if uvprobe -u UV_OFFLINE; then ok "uv UV1: control, with the index up the package arrives"; else ko "uv UV1: control: $(cat "$UV/err")"; fi
# UV2 (issue 79): the commands of stk use the network only for what the cache of uv does not have. The uv of the test
# writes down each call, with the retries it was given; $UVC is the cache, $UVSTK the stk under test
mkdir -p "$UV/bin"; printf '#!/bin/sh\necho "retries=${UV_HTTP_RETRIES:-} $*" >> "%s/calls"\nexec "%s" "$@"\n' "$UV" "$(command -v uv)" > "$UV/bin/uv"; chmod +x "$UV/bin/uv"
uvstk(){ : > "$UV/calls"; env -u UV_OFFLINE -u UV_HTTP_RETRIES -u UV_INDEX -u UV_EXTRA_INDEX_URL ${UVENV:-UVENV=} PATH="$UV/bin:$PATH" UV_CACHE_DIR="$UV/$UVC" UV_DEFAULT_INDEX="http://127.0.0.1:$(cat "$UV/port")/simple" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 \
  STK_LOCAL="$UV/local" STK_CANON_PATH="$UV/canon" STK_NAMING_POLICY=warn bash "${UVSTK:-$STK}" "$@" 2>"$UV/err"; }
uvclose(){ uvstk close --session "$1" --allow-unknown --status done >/dev/null; }
uvstarts(){ grep -c -- '-q python ' "$UV/calls"; }   # how many times a helper was started
UVC=c-close; if uvclose uv1 && [ "$(uvstarts)" = 1 ]; then ok "uv UV2: first use, with nothing in the cache the package is downloaded and the helper starts once"; else ko "uv UV2: first use: $(cat "$UV/calls" "$UV/err")"; fi
# the program of index arrives on stdin: the call that asks uv about the cache must not eat it
UVC=c-index; uvclose uv1; uvstk sync publish >/dev/null; UVC=c-index2; if uvstk index >/dev/null && [ "$(uvstarts)" = 1 ]; then ok "uv UV2: first use, index gets its program whole"; else ko "uv UV2: first use, index: $(cat "$UV/calls" "$UV/err")"; fi
eq "uv UV2: first use, index wrote its row" "$(jq -r .session_id "$UV/canon/index.jsonl")" "uv1"
kill "$UVPID"; wait "$UVPID" 2>/dev/null; sleep 1.5   # max-age counts whole seconds
if uvprobe; then ok "uv UV1: an expired answer and an index that is down do not stop a command"; else ko "uv UV1: $(cat "$UV/err")"; fi
if uvprobe -u UV_OFFLINE; then ko "mutation UV1: uv did not ask the index, UV1 measures nothing"; else ok "mutation UV1: without UV_OFFLINE the same command fails"; fi
uvhook(){ printf '{"session_id":"uvh","source":"startup","cwd":"/x"}' | uvstk hook | jq -r '.hookSpecificOutput.additionalContext // empty'; }
UVC=c-close
if uvclose uv2 && [ "$(uvstarts)" = 1 ]; then ok "uv UV2: an expired answer and an index that is down do not stop close"; else ko "uv UV2: close without network: $(cat "$UV/err")"; fi
if uvstk index >/dev/null && uvstk where --cwd /x --node testnode >/dev/null && uvstk hygiene >/dev/null; then ok "uv UV2: nor index, where and hygiene"; else ko "uv UV2: without network: $(cat "$UV/err")"; fi
uvstk doctor >"$UV/doctor"; if grep -q '^ok ' "$UV/doctor"; then ok "uv UV2: nor doctor"; else ko "uv UV2: doctor without network: $(cat "$UV/err")"; fi
UVO=$(uvhook); if [[ "$UVO" == *"Naming context"* && "$UVO" != *"NOT resolved"* ]]; then ok "uv UV2: nor the hook, which reads the naming map"; else ko "uv UV2: hook without network: $UVO"; fi
# index and dashboard on the canon host: a fake ssh runs here the command it is given, as the shell of the host would
printf '#!/bin/sh\nshift\nexec sh -c "$*"\n' > "$UV/bin/ssh"; printf '#!/bin/sh\nshift\nexec "$@"\n' > "$UV/bin/flock"; chmod +x "$UV/bin/ssh" "$UV/bin/flock"
UVENV="STK_CANON_MODE=ssh STK_CANON_HOST=hubx"; rm "$UV/canon/index.jsonl"
if uvstk index >/dev/null && [ "$(jq -r .session_id "$UV/canon/index.jsonl")" = uv1 ] && uvstk dashboard >/dev/null; then ok "uv UV2: nor index and dashboard on the canon host"; else ko "uv UV2: on the canon host: $(cat "$UV/err")"; fi; unset UVENV
# a helper that ends with an error is not started again: the error is its own, not a package that is missing
mkdir -p "$UV/local/shard/_unindexed"; echo 'no frontmatter' > "$UV/local/shard/_unindexed/uv3.md"
if uvclose uv3; then ko "uv UV2: close accepted a record without frontmatter, the check measures nothing"; else eq "uv UV2: a helper that fails runs once" "$(uvstarts)" 1; fi
# never downloaded and no network: a command says why, the hook does not hold the session for the retries of uv
UVC=c-none; if uvclose uv4; then ko "uv UV2: close worked with nothing in the cache and no index"; elif grep -q pyyaml "$UV/err"; then ok "uv UV2: with nothing in the cache close fails, and the error names the package"; else ko "uv UV2: nothing in the cache: $(cat "$UV/err")"; fi
UVO=$(uvhook); if [[ "$UVO" == *"NOT resolved"* ]] && grep -q '^retries=0 .*-q python ' "$UV/calls"; then ok "uv UV2: there the hook injects the rest, and uv does not retry"; else ko "uv UV2: hook, nothing in the cache: $(cat "$UV/calls")"; fi
UVENV=UV_HTTP_RETRIES=1; uvhook >/dev/null; if grep -q '^retries=1 .*-q python ' "$UV/calls"; then ok "uv UV2: the hook leaves a UV_HTTP_RETRIES of the user as it is"; else ko "uv UV2: UV_HTTP_RETRIES: $(cat "$UV/calls")"; fi; unset UVENV
mkdir -p "$UV/mut/bin"; ln -s "$(cd "$H" && pwd)" "$UV/mut/helpers"; sed "s/^RUN_PY='if .*; fi; exec/RUN_PY='exec/" "$STK" > "$UV/mut/bin/stk"
if cmp -s "$STK" "$UV/mut/bin/stk"; then ko "mutation UV2: sed changed nothing"; fi
# every command that needs pyyaml goes through RUN_PY: a call to uv of its own would work here and fail without network
uvown(){ grep -n 'uv run .*--with pyyaml' "$1" | grep -v ":RUN_PY='"; }
if [ "$(grep -c "^RUN_PY='.*uv run .*--with pyyaml" "$STK")" = 1 ] && ! uvown "$STK"; then ok "uv UV2: no command calls uv on its own"; else ko "uv UV2: calls to uv outside RUN_PY: $(uvown "$STK")"; fi
sed 's/^    _py "$helpers\/hygiene.py"/    uv run --no-project --with pyyaml python "$helpers\/hygiene.py"/' "$STK" > "$UV/mut/own"; if uvown "$UV/mut/own" >/dev/null; then ok "mutation UV2: such a call is seen"; else ko "mutation UV2: a call to uv outside RUN_PY is not seen"; fi
UVC=c-close; UVSTK="$UV/mut/bin/stk"; UVENV=UV_HTTP_RETRIES=0; if uvclose uv5; then ko "mutation UV2: without the question to the cache close still works, UV2 measures nothing"; else ok "mutation UV2: without the question to the cache close fails"; fi; unset UVSTK UVENV

echo "== A: scan captures custom_title (custom-title > ai-title > null) =="
EPA="-pa"; mkdir -p "$CLAUDE_DIR/projects/$EPA"
SA=aaaaaaaa-0000-0000-0000-000000000001
cat > "$CLAUDE_DIR/projects/$EPA/$SA.jsonl" <<EOF
{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/pa","gitBranch":"main","uuid":"u1"}
{"type":"ai-title","aiTitle":"Auto A","sessionId":"$SA"}
{"type":"custom-title","customTitle":"my-rename-a","sessionId":"$SA"}
EOF
SB=bbbbbbbb-0000-0000-0000-000000000002
cat > "$CLAUDE_DIR/projects/$EPA/$SB.jsonl" <<EOF
{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/pa","uuid":"u1"}
{"type":"ai-title","aiTitle":"Auto B","sessionId":"$SB"}
EOF
SC=cccccccc-0000-0000-0000-000000000003
cat > "$CLAUDE_DIR/projects/$EPA/$SC.jsonl" <<EOF
{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/pa","uuid":"u1"}
EOF
OUT=$(bash "$STK" scan --all 2>/dev/null)
eq "custom-title wins over ai-title" "$(echo "$OUT" | jq -r --arg s "$SA" 'select(.session_id==$s).custom_title')" "my-rename-a"
eq "fallback ai-title"             "$(echo "$OUT" | jq -r --arg s "$SB" 'select(.session_id==$s).custom_title')" "Auto B"
eq "null if no title"         "$(echo "$OUT" | jq -r --arg s "$SC" 'select(.session_id==$s).custom_title')" "null"

echo "== B: merge auto-name + preservation of the user override across passes =="
EP="-test-proj"; SID=11111111-0000-0000-0000-000000000001
MD="$STK_LOCAL/shard/$EP/$SID.md"
mkmanifest(){ cat > "$STK_LOCAL/manifest.jsonl" <<EOF
{"session_id":"$SID","encoded_project":"$EP","project":"proj","project_path":"/p","git_branch":"main","started_at":"2026-06-07T08:00:00Z","last_activity_at":"2026-06-07T09:00:00Z","last_uuid":"u1","n_events":5,"forked_from":null,"pilot_candidates":[],"custom_title":"$1"}
EOF
}
mkdigest(){ cat > "$T/dg.jsonl" <<EOF
{"session_id":"$SID","lang":"it","goal":"g","summary":"$1","done":[],"open":["x"],"decisions":[],"internal_branches":[],"pilot_candidates":[],"proposed_status":"active","tags":["$2"]}
EOF
}
mkmanifest "wip-auto-name-1"; mkdigest "s1" "t-auto"
$PY "$H/merge.py" "$T/dg.jsonl" >/dev/null 2>&1
eq "merge: auto name from custom_title, without its wip-" "$(fmget "$MD" name)" "auto-name-1"
eq "merge: name_source auto"          "$(fmget "$MD" name_source)" "auto"
eq "merge: class default task"        "$(fmget "$MD" class)" "task"

$PY "$H/close.py" "$MD" --status done --session "$SID" --node testnode --project-path /p \
    --name "user-canonical" --class distill --distill-target bot-skill --add-tag t-user >/dev/null 2>&1
eq "close: name_source user" "$(fmget "$MD" name_source)" "user"
printf -- '- 2026-06-07 (future): remember-X  <!-- nid:tnote1 -->\n' >> "$MD"

mkmanifest "HARNESS-CHANGED"; mkdigest "s2" "t-new"
$PY "$H/merge.py" "$T/dg.jsonl" >/dev/null 2>&1
eq "re-merge: name preserved"          "$(fmget "$MD" name)" "user-canonical"
eq "re-merge: name_source user"         "$(fmget "$MD" name_source)" "user"
eq "re-merge: class preserved"         "$(fmget "$MD" class)" "distill"
eq "re-merge: distill_target preserved" "$(fmget "$MD" distill_target)" "bot-skill"
eq "re-merge: status preserved"        "$(fmget "$MD" status)" "done"
eq "re-merge: status_source user"       "$(fmget "$MD" status_source)" "user"
if fmhas "$MD" tags t-user; then ok "re-merge: user tag preserved"; else ko "re-merge: user tag lost"; fi
if fmhas "$MD" tags t-new;  then ok "re-merge: digest tag merged";     else ko "re-merge: digest tag lost"; fi
if grep -q 'nid:tnote1' "$MD"; then ok "re-merge: user_notes preserved"; else ko "re-merge: user_notes lost"; fi

echo "== C: stk close (dispatcher) created-branch + edge =="
SIDC=22222222-0000-0000-0000-000000000002
bash "$STK" close --allow-unknown --session "$SIDC" --status done --name "demo-dev-setup-sk-distill-2026-06-07" --class distill --distill-target bot-skill >/dev/null 2>&1
MDC="$STK_LOCAL/shard/_unindexed/$SIDC.md"
if [ -f "$MDC" ]; then ok "close: created branch creates the record"; else ko "close: record not created"; fi
eq "close: user name"   "$(fmget "$MDC" name)" "demo-dev-setup-sk-distill-2026-06-07"
eq "close: class distill"  "$(fmget "$MDC" class)" "distill"
SIDD=33333333-0000-0000-0000-000000000003
# --force: the name is outside the lexicon on purpose (it proves the yaml-safety of close.py, not the guard: see N)
STK_NAMING_POLICY=off bash "$STK" close --allow-unknown --session "$SIDD" --status done --name 'weird: name: colon #2' --class task --force >/dev/null 2>&1   # off: the lexicon invariant would refuse it, and the point here is the yaml
eq "close: name with special characters is yaml-safe" "$(fmget "$STK_LOCAL/shard/_unindexed/$SIDD.md" name)" "weird: name: colon #2"
if bash "$STK" close --session zzz --status done --class bogus >/dev/null 2>&1; then ko "close: --class bogus accepted"; else ok "close: --class bogus rejected"; fi

echo "== D: stk index projects name/class/distill_target =="
EPD="-idx-proj"; mkdir -p "$STK_CANON_PATH/testnode/$EPD"; cp "$MD" "$STK_CANON_PATH/testnode/$EPD/$SID.md"
bash "$STK" index >/dev/null 2>&1
if $PY -c "import json,sys;r=[json.loads(l) for l in open(sys.argv[1])];r=r[0] if r else {};sys.exit(0 if ('name' in r and 'class' in r) else 1)" "$STK_CANON_PATH/index.jsonl"; then ok "index: name+class present"; else ko "index: fields missing"; fi
eq "index: name correct" "$($PY -c "import json,sys;print([json.loads(l) for l in open(sys.argv[1])][0].get('name',''))" "$STK_CANON_PATH/index.jsonl")" "user-canonical"

echo "== E: stk publish (batch commit of the canon, idempotent) =="
GR="$STK_CANON_PATH"   # in this harness the git repo coincides with the canon
git -C "$GR" init -q
git -C "$GR" config user.email t@t; git -C "$GR" config user.name t
# --no-push here: sections E/F test commit/index/lock, not the push (see V for the default push)
bash "$STK" publish --no-push >/dev/null 2>&1
N1=$(git -C "$GR" rev-list --count HEAD 2>/dev/null || echo 0)
if [ "${N1:-0}" -ge 1 ]; then ok "publish: creates a commit when the subtree changes"; else ko "publish: no commit created"; fi
bash "$STK" publish --no-push >/dev/null 2>&1
N2=$(git -C "$GR" rev-list --count HEAD 2>/dev/null || echo 0)
eq "publish: no-op when the subtree is clean" "$N2" "$N1"
GR2="$T/nogit"; mkdir -p "$GR2"
if STK_CANON_PATH="$GR2" bash "$STK" publish --no-push >/dev/null 2>&1; then ok "publish: non-git repo -> commit skipped without error"; else ko "publish: non-git repo -> error"; fi
echo "== F: stk publish concurrent and serialized (flock) =="
if command -v flock >/dev/null 2>&1; then
    printf -- '- 2026-06-07 (future): conc-test  <!-- nid:cc1 -->\n' >> "$MD"
    bash "$STK" publish --no-push >"$T/F1.out" 2>&1 & pF1=$!
    bash "$STK" publish --no-push >"$T/F2.out" 2>&1 & pF2=$!
    wait $pF1; rF1=$?; wait $pF2; rF2=$?
    if [ "$rF1" = 0 ] && [ "$rF2" = 0 ]; then ok "concurrent publish: both rc=0 (no git index.lock collision)"; else ko "concurrent publish: rc=($rF1,$rF2)"; fi
    if $PY -c "import json,sys;[json.loads(l) for l in open(sys.argv[1]) if l.strip()]" "$STK_CANON_PATH/index.jsonl" 2>/dev/null; then ok "concurrent publish: index.jsonl intact"; else ko "concurrent publish: index.jsonl corrupted"; fi
    if git -C "$GR" ls-files --error-unmatch .stk.lock >/dev/null 2>&1; then ko "publish: .stk.lock tracked"; else ok "publish: .stk.lock not tracked (gitignored)"; fi
else
    echo "  SKIP  flock not available on this OS (serialization not testable)"
fi

echo '== G: sync pull mirrors the global canon into $STK_LOCAL/canon with canon_mode=ssh, not with local =='
mkdir -p "$STK_CANON_PATH/othernode/-o"; printf -- '---\nsession_id: other\nnode: othernode\n---\n' > "$STK_CANON_PATH/othernode/-o/other.md"
bash "$STK" sync pull >/dev/null 2>&1; rc=$?
if [ -f "$STK_CANON_PATH/index.jsonl" ]; then eq "pull: with the canon on this host canon/ has the node's slice alone (issue 8)" "$rc|$(ls -A "$STK_LOCAL/canon")" "0|testnode"; else ko "pull: no index.jsonl in the store, nothing to leave out"; fi
"${ONHOST[@]}" bash "$STK" sync pull >/dev/null 2>&1
if [ -f "$STK_LOCAL/canon/othernode/-o/other.md" ]; then ok "pull: records of the other nodes mirrored in canon/"; else ko "pull: othernode not in canon/"; fi
rm -r "$STK_CANON_PATH/othernode" "$STK_LOCAL/canon/othernode"
if [ -f "$STK_LOCAL/canon/index.jsonl" ]; then ok "pull: global index.jsonl in canon/"; else ko "pull: canon/index.jsonl missing"; fi
if ls "$STK_LOCAL/canon/testnode/"*/*.md >/dev/null 2>&1; then ok "pull: node records mirrored in canon/"; else ko "pull: records not in canon/"; fi
if $PY "$H/dashboard.py" "$STK_LOCAL/canon" >/dev/null 2>&1; then ok "pull: dashboard.py runs on canon/"; else ko "pull: dashboard.py fails on canon/"; fi

echo "== H: stk dashboard (live view on the canon) =="
OUT=$(bash "$STK" dashboard 2>&1); rc=$?
if [ "$rc" = 0 ] && printf '%s' "$OUT" | grep -q "OPEN:"; then ok "dashboard: runs on the canon and produces the open-items view"; else ko "dashboard: rc=$rc unexpected output"; fi
if printf '%s' "$OUT" | grep -q $'\033'; then ko "dashboard: ANSI in capture (non-tty)"; else ok "dashboard: no ANSI in capture (non-tty)"; fi
OUTHC=$(FORCE_COLOR=1 bash "$STK" dashboard 2>&1)
if printf '%s' "$OUTHC" | grep -q $'\033'; then ok "dashboard: FORCE_COLOR propagated (stk -> dashboard.py)"; else ko "dashboard: FORCE_COLOR not propagated"; fi

echo "== I: stk branch (trunk checkpoint + child register) =="
SIDP=44444444-0000-0000-0000-000000000004
mkdir -p "$CLAUDE_DIR/projects/-trunk"; echo '{"type":"user","cwd":"/trunk","uuid":"u1"}' > "$CLAUDE_DIR/projects/-trunk/$SIDP.jsonl"
bash "$STK" branch --session "$SIDP" --name "trunk-name-fix" --child "wip-trunk-child-check" --add-tag t-branch > "$T/branch.out" 2>&1
MDP="$STK_LOCAL/shard/-trunk/$SIDP.md"
if [ -f "$MDP" ]; then ok "branch: checkpoint creates the trunk record"; else ko "branch: trunk record not created"; fi
eq "branch: trunk status branched"    "$(fmget "$MDP" status)" "branched"
eq "branch: trunk status_source user" "$(fmget "$MDP" status_source)" "user"
eq "branch: trunk name_source user"   "$(fmget "$MDP" name_source)" "user"
eq "branch: trunk name"               "$(fmget "$MDP" name)" "trunk-name-fix"
eq "branch: the titles it proposes both carry wip-, once" "$(grep -E '^  /(rename|branch) ' "$T/branch.out" | tr '\n' '|')" "  /rename wip-trunk-name-fix|  /branch wip-trunk-child-check|"
if fmhas "$MDP" tags t-branch; then ok "branch: tag on the trunk"; else ko "branch: tag missing"; fi
if jq -e --arg s "$SIDP" 'select(.session_id==$s and .event=="status_change" and .to=="branched")' "$STK_LOCAL/shard/events.jsonl" >/dev/null 2>&1; then ok "branch: status_change -> branched in events"; else ko "branch: status_change missing"; fi

EPF="-fork-proj"; mkdir -p "$CLAUDE_DIR/projects/$EPF"
SIDF=55555555-0000-0000-0000-000000000005
PARENT44=44444444-0000-0000-0000-000000000004
cat > "$CLAUDE_DIR/projects/$EPF/$SIDF.jsonl" <<EOF
{"type":"user","timestamp":"2026-06-11T08:00:00Z","cwd":"/pf","forkedFrom":{"sessionId":"$PARENT44","messageUuid":"m1"}}
{"type":"custom-title","customTitle":"wip-child-name","sessionId":"$SIDF"}
EOF
bash "$STK" branch --register --session "$SIDF" >/dev/null 2>&1
MDF="$STK_LOCAL/shard/$EPF/$SIDF.md"
if [ -f "$MDF" ]; then ok "branch --register: creates the child stub"; else ko "branch --register: stub not created"; fi
eq "branch --register: forked_from session_id" "$(fmget_forked "$MDF")" "$PARENT44"
eq "branch --register: name from the custom-title, without its wip-"  "$(fmget "$MDF" name)" "child-name"
eq "branch --register: status auto (active)"   "$(fmget "$MDF" status)" "active"
eq "branch --register: status_source auto"     "$(fmget "$MDF" status_source)" "auto"

printf -- '- 2026-06-11 (intent): goal-x  <!-- nid:fnote1 -->\n' >> "$MDF"
bash "$STK" branch --register --session "$SIDF" >/dev/null 2>&1
if grep -q 'nid:fnote1' "$MDF"; then ok "branch --register: idempotent, user_notes preserved"; else ko "branch --register: user_notes lost"; fi
eq "branch --register: forked_from stable"    "$(fmget_forked "$MDF")" "$PARENT44"

SIDN=66666666-0000-0000-0000-000000000006
cat > "$CLAUDE_DIR/projects/$EPF/$SIDN.jsonl" <<EOF
{"type":"user","timestamp":"2026-06-11T08:00:00Z","cwd":"/pf","uuid":"u1"}
EOF
bash "$STK" branch --register --session "$SIDN" >/dev/null 2>&1
if [ -f "$STK_LOCAL/shard/$EPF/$SIDN.md" ]; then ko "branch --register: wrote a stub for a non-branch"; else ok "branch --register: no-op if no forkedFrom"; fi

SIDB=77777777-0000-0000-0000-000000000007
if bash "$STK" close --allow-unknown --session "$SIDB" --status branched >/dev/null 2>&1; then ok "close: --status branched accepted"; else ko "close: --status branched rejected"; fi

echo "== J: stk hook (injection at startup/resume/clear, /rename on every fresh one, branch clause only at resume/clear) =="
HSID=88888888-0000-0000-0000-000000000008
OUTH=$(printf '{"session_id":"%s","source":"startup"}' "$HSID" | bash "$STK" hook 2>/dev/null)
if printf '%s' "$OUTH" | jq -e '.hookSpecificOutput.additionalContext | test("stk note")' >/dev/null 2>&1; then ok "hook startup: injects the intent request"; else ko "hook startup: no intent injection"; fi
if printf '%s' "$OUTH" | jq -e '.hookSpecificOutput.additionalContext | test("stk branch --register")' >/dev/null 2>&1; then ko "hook startup: branch clause present (it must not be)"; else ok "hook startup: no branch clause"; fi
if printf '%s' "$OUTH" | jq -e '.hookSpecificOutput.additionalContext | test("/rename")' >/dev/null 2>&1; then ok "hook startup: proposes /rename (canonical name)"; else ko "hook startup: /rename clause missing"; fi
if printf '%s' "$OUTH" | jq -e '.hookSpecificOutput.additionalContext | test("stk where")' >/dev/null 2>&1; then ok "hook startup: placement clause (stk where)"; else ko "hook startup: placement clause missing"; fi

HSID2=aaaaaaaa-9999-9999-9999-000000000009
OUTH=$(printf '{"session_id":"%s","source":"resume"}' "$HSID2" | bash "$STK" hook 2>/dev/null)
if printf '%s' "$OUTH" | jq -e '.hookSpecificOutput.additionalContext | test("stk branch --register")' >/dev/null 2>&1; then ok "hook resume: branch clause present"; else ko "hook resume: branch clause missing"; fi
if printf '%s' "$OUTH" | jq -e '.hookSpecificOutput.additionalContext | test("/rename")' >/dev/null 2>&1; then ok "hook resume: rename clause present"; else ko "hook resume: rename clause missing"; fi

OUTH=$(printf '{"session_id":"%s","source":"compact"}' "$HSID2" | bash "$STK" hook 2>/dev/null)
eq "hook compact: no injection" "$OUTH" ""

bash "$STK" note --allow-unknown --session "$HSID2" --kind intent "already-recorded" >/dev/null 2>&1
OUTH=$(printf '{"session_id":"%s","source":"startup"}' "$HSID2" | bash "$STK" hook 2>/dev/null)
eq "hook: skip if intent already present (startup)" "$OUTH" ""
OUTH=$(printf '{"session_id":"%s","source":"resume"}' "$HSID2" | bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if [[ "$OUTH" == *"stk branch --register --current"* && "$OUTH" != *"stk note"* ]]; then ok "hook: with an intent, resume injects the branch clause alone"; else ko "hook: resume with intent: [$OUTH]"; fi

echo "== K: sync pull does not clobber local changes =="
EPK="-pullprot"; SIDK=cafe0000-0000-0000-0000-000000000010
mkdir -p "$STK_CANON_PATH/testnode/$EPK" "$STK_LOCAL/shard/$EPK"
# canon: old version (no forked_from), old mtime
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nstatus: unknown\nstatus_source: auto\n---\n## extracted\n\n## user_notes\n' "$SIDK" > "$STK_CANON_PATH/testnode/$EPK/$SIDK.md"
touch -t 202601010000 "$STK_CANON_PATH/testnode/$EPK/$SIDK.md"
# local: UNpublished change (forked_from), more recent mtime
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nstatus: unknown\nstatus_source: auto\nforked_from: {node: testnode, session_id: parentsid}\n---\n## extracted\n\n## user_notes\n' "$SIDK" > "$STK_LOCAL/shard/$EPK/$SIDK.md"
touch -t 202612310000 "$STK_LOCAL/shard/$EPK/$SIDK.md"
bash "$STK" sync pull >/dev/null 2>&1
if grep -q 'forked_from' "$STK_LOCAL/shard/$EPK/$SIDK.md"; then ok "sync pull: more recent local change preserved"; else ko "sync pull: local change clobbered"; fi
# counter-proof: a MORE RECENT canon is still pulled
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nstatus: done\nstatus_source: user\n---\n## extracted\n\n## user_notes\n' "$SIDK" > "$STK_CANON_PATH/testnode/$EPK/$SIDK.md"
touch -t 202601010000 "$STK_LOCAL/shard/$EPK/$SIDK.md"          # old local
touch -t 202606010000 "$STK_CANON_PATH/testnode/$EPK/$SIDK.md"  # more recent canon
bash "$STK" sync pull >/dev/null 2>&1
if grep -q 'status: done' "$STK_LOCAL/shard/$EPK/$SIDK.md"; then ok "sync pull: more recent canon is still pulled"; else ko "sync pull: more recent canon not pulled"; fi

echo "== L: stk where (deterministic placement: ownership > prose > cluster) =="
WNM="$T/wnm.yaml"; cat > "$WNM" <<'YML'
schema: v0
contexts:
  acme-site: acme
  infra: real-target
YML
WIDX="$T/widx.jsonl"; cat > "$WIDX" <<'JSONL'
{"session_id":"w-mer-1","node":"alpha","project_path":"/home/u/code/acme-site","name":"acme-deploy-setup","name_source":"user","class":"task","status":"active","tags":["acme"],"last_activity_at":"2026-06-20T10:00:00Z","dormancy_risk":"low"}
JSONL
W(){ bash "$STK" where --index "$WIDX" --naming-map "$WNM" "$@"; }
# L1: cluster home on another node -> elsewhere + relocate-node
J=$(W --node bravo --cwd /Users/x/acme-site)
eq "where L1: verdict elsewhere (cluster)" "$(echo "$J"|jq -r .verdict)" "elsewhere"
eq "where L1: kind relocate-node"          "$(echo "$J"|jq -r '.candidates[0].kind')" "relocate-node"
eq "where L1: home node alpha"             "$(echo "$J"|jq -r '.candidates[0].node')" "alpha"
# L2: structured ownership block, wrong node -> high + secondary-here
mkdir -p "$T/wb/sub"; cat > "$T/wb/CLAUDE.md" <<'MD'
## Node ownership
- Primary: alpha (`/home/u/code/x`)
- Secondaries: bravo (`/Users/x/x`)
MD
J=$(W --node bravo --cwd "$T/wb/sub")
eq "where L2: verdict elsewhere (block)"   "$(echo "$J"|jq -r .verdict)" "elsewhere"
eq "where L2: confidence high"             "$(echo "$J"|jq -r '.candidates[0].confidence')" "high"
eq "where L2: ownership source block"      "$(echo "$J"|jq -r '.current.ownership.source')" "block"
eq "where L2: secondary-here true"         "$(echo "$J"|jq -r '.current.ownership.is_secondary_here')" "true"
# L3: same primary node, wrong folder -> relocate-folder
J=$(W --node alpha --cwd "$T/wb/sub")
eq "where L3: verdict elsewhere (folder)"  "$(echo "$J"|jq -r .verdict)" "elsewhere"
eq "where L3: kind relocate-folder"        "$(echo "$J"|jq -r '.candidates[0].kind')" "relocate-folder"
# L4: ambiguous subject (real-target) + no home -> unknown
J=$(W --node bravo --cwd /Users/x/code/infra)
eq "where L4: verdict unknown"             "$(echo "$J"|jq -r .verdict)" "unknown"
# L5: at home (home==current) with a live trunk in the cluster -> here + branch-from-trunk
J=$(W --node alpha --cwd /home/u/code/acme-site)
eq "where L5: verdict here"                "$(echo "$J"|jq -r .verdict)" "here"
eq "where L5: offers branch-from-trunk"     "$(echo "$J"|jq -r '.candidates[0].kind')" "branch-from-trunk"
eq "where L5: trunk sid correct"          "$(echo "$J"|jq -r '.candidates[0].trunk.session_id')" "w-mer-1"
# L6: child (forked_from) at home -> here, NEVER branch-from-trunk towards its own lineage
J=$(W --node alpha --cwd /home/u/code/acme-site --forked-from w-mer-1)
eq "where L6: child verdict here"          "$(echo "$J"|jq -r .verdict)" "here"
eq "where L6: child no branch-from-trunk" "$(echo "$J"|jq '[.candidates[]|select(.kind=="branch-from-trunk")]|length')" "0"
# L7: dispatcher rejects an unknown flag
if W --node x --cwd /y --bogus >/dev/null 2>&1; then ko "where L7: bogus flag accepted"; else ok "where L7: bogus flag rejected"; fi
# L8: declared primary that is not a known node (display name with a typo, zero for
# o, in place of the slug) -> not verifiable: confidence low, no read-only bump
mkdir -p "$T/wbx"
printf '## Node ownership\n- Primary: BRAV0 (`%s`)\n- Secondaries: alpha (`/home/u/x`)\n' "$T/wbx" > "$T/wbx/CLAUDE.md"
J=$(W --node bravo --cwd "$T/wbx")
eq "where L8: primary_known false"         "$(echo "$J"|jq -r '.current.ownership.primary_known')" "false"
eq "where L8: confidence low"              "$(echo "$J"|jq -r '.candidates[0].confidence')" "low"
eq "where L8: score 40 (no bump)"      "$(echo "$J"|jq -r '.candidates[0].score')" "40"
# counter-proof: same block with the correct slug -> known primary and you are at home
printf '## Node ownership\n- Primary: bravo (`%s`)\n- Secondaries: alpha (`/home/u/x`)\n' "$T/wbx" > "$T/wbx/CLAUDE.md"
J=$(W --node bravo --cwd "$T/wbx")
eq "where L8: correct slug -> known primary" "$(echo "$J"|jq -r '.current.ownership.primary_known')" "true"
eq "where L8: correct slug -> verdict here" "$(echo "$J"|jq -r .verdict)" "here"

echo "== M: stk close batch (several --session; per-session fields rejected) =="
SIDM1=88880000-0000-0000-0000-00000000000a
SIDM2=88880000-0000-0000-0000-00000000000b
bash "$STK" close --allow-unknown --session "$SIDM1" --session "$SIDM2" --status dropped --add-tag batch-t --rationale "cleanup" >/dev/null 2>&1
MDM1="$STK_LOCAL/shard/_unindexed/$SIDM1.md"; MDM2="$STK_LOCAL/shard/_unindexed/$SIDM2.md"
eq "batch close: sid1 dropped" "$(fmget "$MDM1" status)" "dropped"
eq "batch close: sid2 dropped" "$(fmget "$MDM2" status)" "dropped"
if fmhas "$MDM1" tags batch-t && fmhas "$MDM2" tags batch-t; then ok "batch close: tag on both"; else ko "batch close: tag missing"; fi
NSC=$(jq -r 'select(.event=="status_change" and (.session_id=="'"$SIDM1"'" or .session_id=="'"$SIDM2"'") and .to=="dropped")|.session_id' "$STK_LOCAL/shard/events.jsonl" | sort -u | wc -l | tr -d ' ')
eq "batch close: two distinct status_change" "$NSC" "2"
if bash "$STK" close --session "$SIDM1" --session "$SIDM2" --status done --name x >/dev/null 2>&1; then ko "batch close: --name with batch accepted"; else ok "batch close: --name with batch rejected"; fi
if bash "$STK" close --session "$SIDM1" --session "$SIDM2" --status done --summary y >/dev/null 2>&1; then ko "batch close: --summary with batch accepted"; else ok "batch close: --summary with batch rejected"; fi

echo "== N: stk hygiene (empty stubs: dry-run vs --apply, full record preserved) =="
EPN="-hyg"; mkdir -p "$STK_LOCAL/shard/$EPN"
SIDNE=99990000-0000-0000-0000-00000000000e   # empty stub -> to remove
SIDNF=99990000-0000-0000-0000-00000000000f   # record with goal -> to preserve
SIDNG=99990000-0000-0000-0000-00000000001a   # empty but name_source user -> preserve
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nstatus: unknown\nstatus_source: auto\nname: ""\nname_source: auto\nforked_from: null\n---\n## extracted\n\n## user_notes\n' "$SIDNE" > "$STK_LOCAL/shard/$EPN/$SIDNE.md"
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nstatus: unknown\nstatus_source: auto\nname: ""\nname_source: auto\nforked_from: null\n---\n## extracted\ngoal: something\nsummary: x\n\n## user_notes\n' "$SIDNF" > "$STK_LOCAL/shard/$EPN/$SIDNF.md"
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nstatus: unknown\nstatus_source: auto\nname: keep-me\nname_source: user\nforked_from: null\n---\n## extracted\n\n## user_notes\n' "$SIDNG" > "$STK_LOCAL/shard/$EPN/$SIDNG.md"
OUTN=$(bash "$STK" hygiene 2>/dev/null)
if printf '%s' "$OUTN" | grep -q "$SIDNE"; then ok "hygiene dry-run: detects the empty stub"; else ko "hygiene dry-run: stub not detected"; fi
if printf '%s' "$OUTN" | grep -q "$SIDNF"; then ko "hygiene dry-run: false positive on record with goal"; else ok "hygiene dry-run: record with goal ignored"; fi
if printf '%s' "$OUTN" | grep -q "$SIDNG"; then ko "hygiene dry-run: false positive on name_source user"; else ok "hygiene dry-run: name_source user ignored"; fi
if [ -f "$STK_LOCAL/shard/$EPN/$SIDNE.md" ]; then ok "hygiene dry-run: does not remove without --apply"; else ko "hygiene dry-run: removed without --apply"; fi
bash "$STK" hygiene --apply >/dev/null 2>&1
if [ -f "$STK_LOCAL/shard/$EPN/$SIDNE.md" ]; then ko "hygiene --apply: empty stub not removed"; else ok "hygiene --apply: empty stub removed"; fi
if [ -f "$STK_LOCAL/shard/$EPN/$SIDNF.md" ]; then ok "hygiene --apply: record with goal preserved"; else ko "hygiene --apply: record with goal removed"; fi
if [ -f "$STK_LOCAL/shard/$EPN/$SIDNG.md" ]; then ok "hygiene --apply: name_source user preserved"; else ko "hygiene --apply: name_source user removed"; fi

echo "== O: triage.py (resumable clusters / other nodes) =="
echo testnode > "$STK_LOCAL/node"
TROOT="$T/troot"; mkdir -p "$TROOT"
SIDO1=0a000000-0000-0000-0000-0000000000a1   # local, resumable (jsonl present)
SIDO2=0b000000-0000-0000-0000-0000000000b2   # other node
cat > "$TROOT/index.jsonl" <<EOF
{"session_id":"$SIDO1","node":"testnode","project_path":"/p/o1","name":"triage-local-one","status":"active","last_activity_at":"2026-06-20T10:00:00Z"}
{"session_id":"$SIDO2","node":"otherhost","project_path":"/p/o2","name":"triage-remote-one","status":"dormant","last_activity_at":"2026-06-19T10:00:00Z"}
EOF
mkdir -p "$CLAUDE_DIR/projects/-p-o1"
echo '{"type":"user","cwd":"/p/o1"}' > "$CLAUDE_DIR/projects/-p-o1/$SIDO1.jsonl"
OUTO=$($PY "$H/triage.py" "$TROOT" 2>&1)
if printf '%s' "$OUTO" | grep -q "RESUMABLE"; then ok "triage: RESUMABLE section"; else ko "triage: RESUMABLE missing"; fi
if printf '%s' "$OUTO" | grep -q "claude -r $SIDO1"; then ok "triage: resume command for the local one"; else ko "triage: resume command missing"; fi
if printf '%s' "$OUTO" | grep -q "OTHER NODES"; then ok "triage: OTHER NODES section"; else ko "triage: OTHER NODES missing"; fi
if printf '%s' "$OUTO" | grep -q "ssh otherhost"; then ok "triage: ssh for the remote node"; else ko "triage: remote ssh missing"; fi
# colour: absent in capture (non-tty), present with FORCE_COLOR
if printf '%s' "$OUTO" | grep -q $'\033'; then ko "triage: ANSI codes in capture (non-tty)"; else ok "triage: no ANSI in capture (non-tty)"; fi
OUTOC=$(FORCE_COLOR=1 $PY "$H/triage.py" "$TROOT" 2>&1)
if printf '%s' "$OUTOC" | grep -q $'\033'; then ok "triage: ANSI with FORCE_COLOR"; else ko "triage: FORCE_COLOR does not colour"; fi

echo "== P: close guard on a live tab (refuse single, --force, batch skip) =="
# live pid that is NOT an ancestor of stk (a background sleep): that way the session counts as
# "open" but NOT "current" -> the guard fires. ($$ would be an ancestor => self-close.)
sleep 300 & GP=$!
EPP="-guard"; mkdir -p "$STK_LOCAL/shard/$EPP" "$CLAUDE_DIR/sessions"
SIDP1=ab000000-0000-0000-0000-00000000aa01   # live tab
SIDP3=ab000000-0000-0000-0000-00000000aa03   # live tab (batch)
SIDP2=ab000000-0000-0000-0000-00000000aa02   # normal (batch)
mkrec(){ printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nstatus: unknown\nstatus_source: auto\n---\n## extracted\n\n## user_notes\n' "$1" > "$STK_LOCAL/shard/$EPP/$1.md"; }
mkrec "$SIDP1"; mkrec "$SIDP3"
printf '{"sessionId":"%s","pid":%s}' "$SIDP1" "$GP" > "$CLAUDE_DIR/sessions/$SIDP1.json"
printf '{"sessionId":"%s","pid":%s}' "$SIDP3" "$GP" > "$CLAUDE_DIR/sessions/$SIDP3.json"
if bash "$STK" close --session "$SIDP1" --status done >/dev/null 2>&1; then ko "guard: close of a live tab NOT refused"; else ok "guard: close of a live tab refused"; fi
eq "guard: record not closed (stays unknown)" "$(fmget "$STK_LOCAL/shard/$EPP/$SIDP1.md" status)" "unknown"
bash "$STK" close --session "$SIDP1" --status done --force >/dev/null 2>&1
eq "guard: --force closes anyway" "$(fmget "$STK_LOCAL/shard/$EPP/$SIDP1.md" status)" "done"
bash "$STK" close --allow-unknown --session "$SIDP3" --session "$SIDP2" --status dropped >/dev/null 2>&1 || true
eq "guard batch: live tab skipped (stays unknown)" "$(fmget "$STK_LOCAL/shard/$EPP/$SIDP3.md" status)" "unknown"
eq "guard batch: normal session closed"            "$(fmget "$STK_LOCAL/shard/_unindexed/$SIDP2.md" status)" "dropped"
kill "$GP" 2>/dev/null || true

echo "== Q: _resolve_encoded (note/close on a sid with a pruned JSONL -> existing record, never _unindexed) =="
EPQ="-realproj"; mkdir -p "$STK_LOCAL/shard/$EPQ"
SIDQ=de000000-0000-0000-0000-00000000ee01     # no live JSONL, but a record in the shard
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nproject: realproj\nproject_path: /real/proj\nstatus: unknown\nstatus_source: auto\n---\n## extracted\n\n## user_notes\n' "$SIDQ" > "$STK_LOCAL/shard/$EPQ/$SIDQ.md"
bash "$STK" note --session "$SIDQ" --kind future "note-resolve-x" >/dev/null 2>&1
if grep -q 'note-resolve-x' "$STK_LOCAL/shard/$EPQ/$SIDQ.md"; then ok "resolve: note appended to the existing record"; else ko "resolve: note not on the existing record"; fi
if [ -e "$STK_LOCAL/shard/_unindexed/$SIDQ.md" ]; then ko "resolve: note created an _unindexed orphan"; else ok "resolve: no _unindexed orphan from note"; fi
bash "$STK" close --session "$SIDQ" --status done >/dev/null 2>&1
eq "resolve: close updates the existing record" "$(fmget "$STK_LOCAL/shard/$EPQ/$SIDQ.md" status)" "done"
if [ -e "$STK_LOCAL/shard/_unindexed/$SIDQ.md" ]; then ko "resolve: close created an _unindexed orphan"; else ok "resolve: no _unindexed orphan from close"; fi

echo "== R: dashboard includes the unknown ones + EV column (anti under-report) =="
DROOT="$T/droot"; mkdir -p "$DROOT/testnode/-dp"
SIDR=cd000000-0000-0000-0000-00000000dd01
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nproject: dp\nstatus: unknown\nstatus_source: auto\ndormancy_risk: medium\nn_events: 7\nname: ""\nlast_activity_at: 2026-06-20T10:00:00Z\n---\n## extracted\ngoal: stuff\nopen:\n  - x\n\n## user_notes\n' "$SIDR" > "$DROOT/testnode/-dp/$SIDR.md"
printf '{"session_id":"%s","node":"testnode","project":"dp","status":"unknown","dormancy_risk":"medium","n_events":7,"name":"","last_activity_at":"2026-06-20T10:00:00Z"}\n' "$SIDR" > "$DROOT/index.jsonl"
OUTR=$($PY "$H/dashboard.py" "$DROOT" 2>&1)
# the dashboard prints only the 8-char prefix of the sid
if printf '%s' "$OUTR" | grep -q "${SIDR:0:8}.*unknown\|unknown.*${SIDR:0:8}"; then ok "dashboard: includes the unknown status"; else ko "dashboard: unknown hidden (under-report)"; fi
if printf '%s' "$OUTR" | grep -q " EV "; then ok "dashboard: EV column present"; else ko "dashboard: EV column missing"; fi
if printf '%s' "$OUTR" | grep -q "1 unknown/not extracted"; then ok "dashboard: header counts the unknown ones"; else ko "dashboard: header does not count the unknown ones"; fi
if printf '%s' "$OUTR" | grep -q $'\033'; then ko "dashboard: ANSI in capture (non-tty)"; else ok "dashboard: no ANSI in capture"; fi
OUTRC=$(FORCE_COLOR=1 $PY "$H/dashboard.py" "$DROOT" 2>&1)
if printf '%s' "$OUTRC" | grep -q $'\033'; then ok "dashboard: ANSI with FORCE_COLOR"; else ko "dashboard: FORCE_COLOR does not colour"; fi

echo "== S: -u allowlist (rejects the non-whitelisted subcommands, no ssh) =="
if bash "$STK" -u somehost index 2>/dev/null;        then ko "-u: index accepted (must reject)"; else ok "-u: index rejected pre-ssh"; fi
if bash "$STK" -u somehost where --cwd /x 2>/dev/null; then ko "-u: where accepted (must reject)"; else ok "-u: where rejected pre-ssh"; fi
if bash "$STK" -u somehost primary-check --cwd /x 2>/dev/null; then ko "-u: primary-check accepted (must reject, see the double-hop comment)"; else ok "-u: primary-check rejected pre-ssh"; fi
ERRS=$(bash "$STK" -u somehost hook 2>&1 >/dev/null || true)
if printf '%s' "$ERRS" | grep -q "scan close edit note publish search dashboard repo-status"; then ok "-u: message lists the updated allowlist"; else ko "-u: allowlist message missing/not updated"; fi
# repo-status must PASS the allowlist (it fails later, on the actual ssh attempt)
ERRS2=$(bash "$STK" -u somehost repo-status /tmp 2>&1 >/dev/null || true)
if printf '%s' "$ERRS2" | grep -q "supported only with: scan"; then ko "-u: repo-status rejected by the allowlist (it should not be)"; else ok "-u: repo-status passes the allowlist"; fi

echo "== T: stk repo-status (pure bash, dirty/ahead/behind, structured errors) =="
mkdir -p "$T/rs/clean" && (cd "$T/rs/clean" && git init -q && git config user.email t@t && git config user.name t && echo a > a.txt && git add a.txt && git commit -qm init)
J=$(bash "$STK" repo-status "$T/rs/clean")
eq "repo-status T1: dirty=0 on a clean repo"    "$(echo "$J"|jq -r .dirty)" "0"
eq "repo-status T1: has_upstream=false (no remote)" "$(echo "$J"|jq -r .has_upstream)" "false"

echo b >> "$T/rs/clean/a.txt"
J=$(bash "$STK" repo-status "$T/rs/clean")
eq "repo-status T2: dirty=1 on a dirty repo"    "$(echo "$J"|jq -r .dirty)" "1"
(cd "$T/rs/clean" && git checkout -q -- a.txt)

J=$(bash "$STK" repo-status "$T/rs/does-not-exist")
eq "repo-status T3: path-not-found"            "$(echo "$J"|jq -r .error)" "path-not-found"

J=$(bash "$STK" repo-status "$T")
eq "repo-status T4: not-a-git-repo"            "$(echo "$J"|jq -r .error)" "not-a-git-repo"

echo "== U: stk primary-check (applicable, issues, cache) =="
mkdir -p "$T/pc/sub"; cat > "$T/pc/CLAUDE.md" <<'MD'
## Node ownership
- Primary: alpha (`/home/u/code/x`)
- Secondaries: testnode (`/Users/x/x`)
MD
mkdir -p "$T/pcbogus/sub"; cat > "$T/pcbogus/CLAUDE.md" <<'MD'
## Node ownership
- Primary: stk-test-bogus-host-xyzzy (`/nowhere`)
- Secondaries: testnode (`/here`)
MD
PC(){ bash "$STK" primary-check "$@"; }

# U1: current node is already the primary -> not applicable, no ssh
J=$(PC --node alpha --cwd "$T/pc/sub")
eq "primary-check U1: applicable false (you are the primary)" "$(echo "$J"|jq -r .applicable)" "false"

# U2: ownership not declared -> not applicable
J=$(PC --node testnode --cwd "$T")
eq "primary-check U2: applicable false (no ownership)"   "$(echo "$J"|jq -r .applicable)" "false"

# U3: primary unreachable (nonexistent ssh alias) -> issue primary-unreachable, no crash
J=$(PC --node testnode --cwd "$T/pcbogus/sub")
eq "primary-check U3: applicable true"                    "$(echo "$J"|jq -r .applicable)" "true"
eq "primary-check U3: remote error unreachable"           "$(echo "$J"|jq -r '.remote.error')" "unreachable"
eq "primary-check U3: issues contains primary-unreachable" "$(echo "$J"|jq -r '.issues|index("primary-unreachable")!=null')" "true"

# U4: cache hit — pre-seed a fake fresh entry, verify that it does NOT try ssh (otherwise it would return unreachable)
KEY=$(printf '%s:%s' "stk-test-bogus-host-xyzzy" "/nowhere" | tr -c 'A-Za-z0-9_.-' '_')
mkdir -p "$STK_LOCAL/primary-check"
cat > "$STK_LOCAL/primary-check/$KEY.json" <<JSON
{"ts":"2026-01-01T00:00:00Z","ts_epoch":$(date +%s),"primary_node":"stk-test-bogus-host-xyzzy","primary_path":"/nowhere","remote":{"path":"/nowhere","branch":"main","dirty":0,"has_upstream":true,"ahead":0,"behind":0}}
JSON
J=$(PC --node testnode --cwd "$T/pcbogus/sub")
eq "primary-check U4: cache hit, remote.dirty from the cache" "$(echo "$J"|jq -r '.remote.dirty')" "0"
eq "primary-check U4: no primary-unreachable (cache, no ssh)" "$(echo "$J"|jq -r '.issues|index("primary-unreachable")!=null')" "false"

# U5: STK_PRIMARY_CHECK_TTL=0 forces the miss even with a fresh cache -> retries ssh -> unreachable
J=$(STK_PRIMARY_CHECK_TTL=0 PC --node testnode --cwd "$T/pcbogus/sub")
eq "primary-check U5: TTL=0 forces a miss, returns unreachable" "$(echo "$J"|jq -r '.remote.error')" "unreachable"

# U6: --force bypasses the cache even with the default TTL and a fresh cache -> retries ssh -> unreachable
cat > "$STK_LOCAL/primary-check/$KEY.json" <<JSON
{"ts":"2026-01-01T00:00:00Z","ts_epoch":$(date +%s),"primary_node":"stk-test-bogus-host-xyzzy","primary_path":"/nowhere","remote":{"path":"/nowhere","branch":"main","dirty":0,"has_upstream":true,"ahead":0,"behind":0}}
JSON
J=$(PC --force --node testnode --cwd "$T/pcbogus/sub")
eq "primary-check U6: --force bypasses a fresh cache, returns unreachable" "$(echo "$J"|jq -r '.remote.error')" "unreachable"

echo "== V: stk publish pushes by default; --no-push skips it (--push is accepted as the default) =="
BARE="$T/pub-bare.git"; git init -q --bare "$BARE"
git -C "$GR" remote add origin "$BARE" 2>/dev/null || git -C "$GR" remote set-url origin "$BARE"
git -C "$GR" branch -M main 2>/dev/null || true
git -C "$GR" push -q -u origin main 2>/dev/null || true  # baseline: aligns origin/main to the current HEAD of GR (already populated by E/F)

printf -- '- 2026-06-07 (future): push-default-test  <!-- nid:pd1 -->\n' >> "$MD"
bash "$STK" publish >/dev/null 2>&1
LHEAD1=$(git -C "$GR" rev-parse HEAD)
RHEAD1=$(git -C "$BARE" rev-parse main 2>/dev/null || echo none)
eq "publish V1: default pushes (bare remote aligned)" "$RHEAD1" "$LHEAD1"

printf -- '- 2026-06-07 (future): no-push-test  <!-- nid:np1 -->\n' >> "$MD"
bash "$STK" publish --no-push >/dev/null 2>&1
LHEAD2=$(git -C "$GR" rev-parse HEAD)
RHEAD2=$(git -C "$BARE" rev-parse main 2>/dev/null || echo none)
if [ "$LHEAD2" != "$LHEAD1" ]; then ok "publish V2: --no-push still commits locally"; else ko "publish V2: --no-push did not commit"; fi
if [ "$RHEAD2" = "$RHEAD1" ]; then ok "publish V2: --no-push does not push (bare remote behind)"; else ko "publish V2: --no-push pushed anyway"; fi

printf -- '- 2026-06-07 (future): explicit-push-test  <!-- nid:ep1 -->\n' >> "$MD"
bash "$STK" publish --push >/dev/null 2>&1
LHEAD3=$(git -C "$GR" rev-parse HEAD)
RHEAD3=$(git -C "$BARE" rev-parse main 2>/dev/null || echo none)
eq "publish V3: explicit --push pushes (a synonym of the default)" "$RHEAD3" "$LHEAD3"

echo "== W: naming (hook: context from the cwd; close --name: guard on the positive, on the negative and by mutation) =="
# test naming-map in the suite's STK_LOCAL: the hook and the guard read it (default path)
cat > "$STK_LOCAL/naming-map.yaml" <<'YML'
schema: v0
contexts:
  foo-repo:  foo              # test subject
                              # a story session -> foo-<slug>-<action>
  infra:     real-target
  acme-tool: acm              # wiki/alpha/acme-tool -> acm (not wk-al-acme-tool)
  nul:
  # block at the end of the section: it does not belong to the nul entry
  acme:          acme-c          # product monorepo of the test org
  acme-internal: [acme-i, acme-c] # a story session: theme = worktree slug, action from intent
  customer-desk: acme-cs
  lab-game:  "exp{N}"
window_prefix:
  acme: a
kb_layout:                    # the folder names of the test kb: data, not code
  root: wiki
  orgs_dir: teams
  token: wk
kb_tiers:
  alpha: al                   # the folders not listed (e.g. beta) are not tiers
kb_orgs:
  acme:
    umbrella: acme-kb-meta
    repos:
      product: acme-kb-product
      admin:   acme-kb-admin
      infra:   acme-kb-infra
      brand:   acme-kb-brand
YML
hookctx(){ printf '{"session_id":"%s","source":"startup","cwd":"%s"}' "$1" "$2" | env -u TMUX_PANE bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext'; }
has(){ case "$1" in *"$2"*) return 0;; *) return 1;; esac; }
# portable forms (the suite runs on Linux and macOS): BSD sed has no `-i` without a suffix, BSD
# stat has no `-c`, BSD wc pads its count, `timeout` is GNU coreutils
sedi(){ local f="${@: -1}"; sed "${@:1:$#-1}" "$f" > "$f.sedi" && cat "$f.sedi" > "$f" && rm -f "$f.sedi"; }
fmode(){ $PY -c "import os,sys;print(oct(os.stat(sys.argv[1]).st_mode&0o777)[2:])" "$1"; }
tmo(){ if command -v timeout >/dev/null 2>&1; then timeout "$@"; elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$@"; else perl -e 'alarm shift; exec @ARGV' "$@"; fi; }
# W1: cwd that maps to a known context -> map row, subject, entry comment, set of actions from naming.md
OUTW=$(hookctx 99999999-0000-0000-0000-000000000011 /x/foo-repo)
if has "$OUTW" 'row `foo-repo: foo`'; then ok "hook W1: cites the applied map row"; else ko "hook W1: map row missing"; fi
if has "$OUTW" 'starts with `foo-`'; then ok "hook W1: subject foo from the context"; else ko "hook W1: subject missing"; fi
if has "$OUTW" 'a story session -> foo-<slug>-<action>'; then ok "hook W1: entry comment injected"; else ko "hook W1: entry comment missing"; fi
if has "$OUTW" 'foo-<slug>-<action>. <name> is'; then ok "hook W1: a full stop between the comment and the form of the name"; else ko "hook W1: the comment runs into the form of the name"; fi
if has "$OUTW" 'test subject'; then ok "hook W1: also the comment on the key's line"; else ko "hook W1: comment on the key's line lost"; fi
if has "$OUTW" 'setup | fix | update | migration'; then ok "hook W1: set of actions read from naming.md"; else ko "hook W1: set of actions missing"; fi
if has "$OUTW" 'read references/naming.md and'; then ok "hook W1: asks to read naming.md and the map"; else ko "hook W1: read command missing"; fi
if has "$OUTW" '<subject>-<issue number without #, if there is an issue>-<theme>-<action>'; then ok "hook W1: the issue number after the subject"; else ko "hook W1: issue number not named"; fi
# W2: real-target -> the subject is NOT the repo
OUTW=$(hookctx 99999999-0000-0000-0000-000000000012 /x/infra)
if has "$OUTW" 'infra: real-target' && has "$OUTW" 'is NOT `infra`'; then ok "hook W2: real-target, the subject is not the repo"; else ko "hook W2: real-target clause missing"; fi
if has "$OUTW" 'issue number without #'; then ok "hook W2: the issue number also holds on real-target"; else ko "hook W2: issue number missing on real-target"; fi
# W3: cwd unknown to the map -> it says so, does not invent
OUTW=$(hookctx 99999999-0000-0000-0000-000000000013 /x/zzz-unknown)
if has "$OUTW" 'is not an entry of contexts'; then ok "hook W3: unknown cwd declared"; else ko "hook W3: unknown cwd not declared"; fi
if has "$OUTW" 'row `'; then ko "hook W3: invents a map row"; else ok "hook W3: no row invented"; fi
OUTW=$(hookctx 99999999-0000-0000-0000-000000000015 /x/nul)
if has "$OUTW" 'block at the end of the section'; then ko "hook W3b: trailing comment attributed to the last entry"; else ok "hook W3b: trailing comment not attributed"; fi
if has "$OUTW" 'without a valid subject'; then ok "hook W3b: entry without a value declared, not 'None'"; else ko "hook W3b: entry without a value not declared"; fi
OUTW=$(hookctx 99999999-0000-0000-0000-000000000016 /h/wiki/alpha/acme-tool)
if has "$OUTW" 'row `acme-tool: acm`'; then ok "hook W3c: inside kb the declared entry wins over the tier rule"; else ko "hook W3c: kb rule overrode the map"; fi
# W4: payload without cwd -> fallback to PWD, clause still present
OUTW=$(printf '{"session_id":"%s","source":"startup"}' 99999999-0000-0000-0000-000000000014 | bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext')
if has "$OUTW" 'Naming context'; then ok "hook W4: without cwd in the payload the clause is still there"; else ko "hook W4: clause missing without cwd"; fi

# guard on stk close --name: sessions with cwd in the transcript
mkw(){ local ep; ep=$(printf '%s' "$2" | tr '/' '-'); mkdir -p "$CLAUDE_DIR/projects/$ep"
       printf '{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"%s","uuid":"u1"}\n' "$2" > "$CLAUDE_DIR/projects/$ep/$1.jsonl"; printf '%s' "$ep"; }
# returns 0 if close ACCEPTS; stderr in $WERR
tryclose(){ WERR=$(bash "$STK" close --session "$1" --status done "${@:2}" 2>&1 >/dev/null); }
WS=99999999-0000-0000-0000-00000000002
EPW=$(mkw "${WS}1" /x/foo-repo)
if tryclose "${WS}1" --name foo-thing-fix; then ok "guard W5: compliant name accepted"; else ko "guard W5: compliant name rejected: $WERR"; fi
eq "guard W5: name written in the record" "$(fmget "$STK_LOCAL/shard/$EPW/${WS}1.md" name)" "foo-thing-fix"
if has "$WERR" "compliant (naming-map.yaml contexts: foo-repo: foo"; then ok "guard W5: the confirmation cites the rule"; else ko "guard W5: confirmation without a rule: $WERR"; fi
mkw "${WS}2" /x/foo-repo >/dev/null
if tryclose "${WS}2" --name bar-thing-fix; then ko "guard W6: wrong subject ACCEPTED"; else ok "guard W6: wrong subject rejected"; fi
if has "$WERR" "foo-repo: foo"; then ok "guard W6: the rejection names the map row"; else ko "guard W6: rejection without a rule: $WERR"; fi
if [ -e "$STK_LOCAL/shard/$EPW/${WS}2.md" ]; then ko "guard W6: record written despite the rejection"; else ok "guard W6: no write on rejection"; fi
mkw "${WS}3" /x/foo-repo >/dev/null
if tryclose "${WS}3" --name foo-thing-release; then ko "guard W7: action outside the set ACCEPTED"; else ok "guard W7: action outside the set rejected"; fi
if has "$WERR" "closed set"; then ok "guard W7: the rejection names the closed set"; else ko "guard W7: rejection without a rule: $WERR"; fi
# cwd unknown to the map: that way the subject check cannot reject in place of the wip- one
mkw "${WS}3w" /x/zzz-unknown >/dev/null
if tryclose "${WS}3w" --name wip-zzz-thing-fix; then ko "guard W8: wip- ACCEPTED"; else ok "guard W8: wip- rejected"; fi
if has "$WERR" "starts with 'wip-'"; then ok "guard W8: the rejection names the wip- rule"; else ko "guard W8: rejection for another rule: $WERR"; fi
mkw "${WS}4" /x/infra >/dev/null
if tryclose "${WS}4" --name infra-hardening-fix; then ko "guard W9: name of the real-target repo ACCEPTED"; else ok "guard W9: name of the real-target repo rejected"; fi
if tryclose "${WS}4" --name node-a-hardening-setup; then ok "guard W9: real target accepted"; else ko "guard W9: real target rejected: $WERR"; fi
mkw "${WS}4w" /x/infra-wt >/dev/null
if tryclose "${WS}4w" --name infra-hardening-fix; then ko "guard W9b: worktree of a real-target with the repo's name ACCEPTED"; else ok "guard W9b: worktree of a real-target with the repo's name rejected"; fi
mkw "${WS}5" /h/wiki/alpha/acme/sub >/dev/null
if tryclose "${WS}5" --name acme-report-check; then ko "guard W10: kb without the wk-al prefix ACCEPTED"; else ok "guard W10: kb without the wk-al prefix rejected"; fi
if tryclose "${WS}5" --name wk-al-acme-report-check; then ok "guard W10: wk-al-<area> accepted"; else ko "guard W10: wk-al-<area> rejected: $WERR"; fi
mkw "${WS}5k" /h/wiki/alpha/acme-tool >/dev/null
if tryclose "${WS}5k" --name acm-report-check; then ok "guard W10b: declared entry inside kb accepted (acm-)"; else ko "guard W10b: declared entry inside kb rejected: $WERR"; fi
if tryclose "${WS}5k" --name wk-al-acme-tool-report-check; then ko "guard W10b: wk-al- on a declared entry ACCEPTED"; else ok "guard W10b: wk-al- on a declared entry rejected"; fi
mkw "${WS}6" /x/zzz-unknown >/dev/null
if tryclose "${WS}6" --name anything-goes-release; then ko "guard W11: unknown cwd, action outside the set ACCEPTED"; else ok "guard W11: unknown cwd, action still checked"; fi
if tryclose "${WS}6" --name anything-goes-check; then ok "guard W11: unknown cwd, subject not checked -> passes"; else ko "guard W11: unknown cwd rejected: $WERR"; fi
if tryclose "${WS}6" --name fix; then ko "guard W11b: single-action name ACCEPTED"; else ok "guard W11b: single-action name rejected"; fi
mkw "${WS}7" /x/foo-repo >/dev/null
if tryclose "${WS}7" --class distill --name foo-thing-fix; then ko "guard W12: distill without suffix ACCEPTED"; else ok "guard W12: distill without suffix rejected"; fi
if tryclose "${WS}7" --class distill --name foo-thing-fix-sk-distill-2026-10-17; then ok "guard W12: distill with suffix accepted"; else ko "guard W12: distill with suffix rejected: $WERR"; fi
mkw "${WS}8" /x/foo-repo >/dev/null
if tryclose "${WS}8" --name bar-thing-fix --force; then ok "guard W13: --force passes"; else ko "guard W13: --force does not pass: $WERR"; fi
eq "guard W13: forced name written" "$(fmget "$STK_LOCAL/shard/$EPW/${WS}8.md" name)" "bar-thing-fix"
# W14: guard not runnable (naming.md missing) -> exit 2, not 0
$PY "$H/naming.py" check --cwd /x/foo-repo --name foo-thing-fix --naming-map "$STK_LOCAL/naming-map.yaml" --naming-md "$T/nonexistent.md" >/dev/null 2>&1; RC=$?
eq "guard W14: naming.md missing -> exit 2 (never a silent pass)" "$RC" "2"
printf 'contexts: [a, b\n' > "$T/bad.yaml"
$PY "$H/naming.py" check --cwd /x/foo-repo --name bar-a-fix --naming-map "$T/bad.yaml" >/dev/null 2>&1; RC=$?
eq "guard W14b: malformed naming-map -> exit 2 (not a pass with an empty map)" "$RC" "2"
printf 'contexts:\n  - a\n' > "$T/bad2.yaml"
$PY "$H/naming.py" check --cwd /x/foo-repo --name bar-a-fix --naming-map "$T/bad2.yaml" >/dev/null 2>&1; RC=$?
eq "guard W14c: contexts non-mapping -> exit 2 (not a crash read as a rejection)" "$RC" "2"
OUTW=$($PY "$H/naming.py" context --text --cwd /x/foo-repo --naming-map "$T/bad.yaml" 2>/dev/null)
if has "$OUTW" "NOT resolvable"; then ok "hook W14d: with a malformed map the text says so"; else ko "hook W14d: malformed map not declared"; fi
# W15: MUTATION — copy of stk without the guard block: the wrong name must PASS,
# otherwise W6 measures something else. Canary: the sed really removed lines.
mkdir -p "$T/mut/bin"; ln -s "$(cd "$H" && pwd)" "$T/mut/helpers"
sed '/# naming-guard-begin/,/# naming-guard-end/d' "$STK" > "$T/mut/bin/stk"; chmod +x "$T/mut/bin/stk"
NL_ORIG=$(wc -l < "$STK"); NL_MUT=$(wc -l < "$T/mut/bin/stk")
if [ "$NL_MUT" -lt "$NL_ORIG" ] && ! grep -q 'naming.py" check' "$T/mut/bin/stk"; then ok "mutation W15: the copy is without the guard ($NL_ORIG -> $NL_MUT lines)"; else ko "mutation W15: sed did not remove the guard"; fi
mkw "${WS}9" /x/foo-repo >/dev/null
if bash "$T/mut/bin/stk" close --session "${WS}9" --status done --name bar-thing-fix >/dev/null 2>&1; then ok "mutation W15: without the guard the wrong subject passes (W6 measures the guard)"; else ko "mutation W15: the mutant rejects even without the guard: W6 does not measure the guard"; fi
mkw "${WS}0" /x/foo-repo >/dev/null
if bash "$T/mut/bin/stk" close --session "${WS}0" --status done --name foo-thing-fix >/dev/null 2>&1; then ok "mutation W15: control, the compliant name passes in both"; else ko "mutation W15: the mutant rejects the compliant name"; fi

echo "== X: subjects per repo (contexts acme-c/-i/-cs, kb_orgs for umbrella and function repo) and issue number =="
ctxt(){ $PY "$H/naming.py" context --text --cwd "$1" --naming-map "$STK_LOCAL/naming-map.yaml" 2>/dev/null; }
# X1: context --text cites the map row and the subject for the three repos and the five kb cwds
for spec in "/x/acme|row \`acme: acme-c\`|acme-c" "/x/acme-internal|row \`acme-internal: [acme-i, acme-c]\`|acme-i" \
            "/x/customer-desk|row \`customer-desk: acme-cs\`|acme-cs" \
            "/h/wiki/teams/acme|kb_orgs: acme: umbrella: acme-kb-meta|acme-kb-meta" \
            "/h/wiki/teams/acme/product|kb_orgs: acme: repos: product: acme-kb-product|acme-kb-product" \
            "/h/wiki/teams/acme/admin|kb_orgs: acme: repos: admin: acme-kb-admin|acme-kb-admin" \
            "/h/wiki/teams/acme/infra|kb_orgs: acme: repos: infra: acme-kb-infra|acme-kb-infra" \
            "/h/wiki/teams/acme/brand|kb_orgs: acme: repos: brand: acme-kb-brand|acme-kb-brand"; do
  c=${spec%%|*}; r=${spec#*|}; r=${r%|*}; sj=${spec##*|}
  OUTX=$(ctxt "$c")
  if has "$OUTX" "$r" && has "$OUTX" "starts with \`$sj-\`"; then ok "context X1: $c -> $sj"; else ko "context X1: $c does not cite '$r' / subject $sj: $OUTX"; fi
done
# on a function repo with .git the resolver without kb_orgs composed contexts[org]+fn: here it must fall
for fn in product admin infra media; do mkdir -p "$T/h/wiki/teams/acme/$fn/.git"; done
OUTX=$(ctxt "$T/h/wiki/teams/acme/product")
if has "$OUTX" 'acme-c-product'; then ko "context X1b: wiki/teams/acme/product composed from contexts+fn (acme-c-product)"; else ok "context X1b: no contexts+fn composition"; fi
if has "$OUTX" 'starts with `acme-kb-product-`'; then ok "context X1b: repo with .git -> subject from kb_orgs"; else ko "context X1b: repo with .git not resolved on kb_orgs: $OUTX"; fi
OUTX=$(ctxt "$T/h/wiki/teams/acme/infra")
if has "$OUTX" 'real-target'; then ko "context X1b: wiki/teams/acme/infra mistaken for the infra real-target repo"; else ok "context X1b: wiki/teams/acme/infra is not the infra repo"; fi
# repo under the org without a value in repos: subject not checked, NEVER the umbrella
OUTX=$(ctxt "$T/h/wiki/teams/acme/media")
if has "$OUTX" 'acme-kb-meta'; then ko "context X1d: undeclared repo mistaken for the umbrella"; else ok "context X1d: undeclared repo does not take the umbrella"; fi
if has "$OUTX" 'the repo media has no subject in repos'; then ok "context X1d: undeclared repo declared as such"; else ko "context X1d: undeclared repo not reported: $OUTX"; fi
if has "$OUTX" 'do not use the basename `media`'; then ok "context X1d: undeclared repo, no basename proposed as subject"; else ko "context X1d: the text proposes the basename: $OUTX"; fi
mkdir -p "$T/h/wiki/teams/acme/media/assets/logo"
CHK=$($PY "$H/naming.py" context --cwd "$T/h/wiki/teams/acme/media/assets/logo" --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .kind)
eq "context X1d: deep subfolder of an undeclared repo -> unknown" "$CHK" "unknown"
mkdir -p "$T/h/wiki/teams/acme/wt"; printf 'gitdir: /x\n' > "$T/h/wiki/teams/acme/wt/.git"
CHK=$($PY "$H/naming.py" context --cwd "$T/h/wiki/teams/acme/wt" --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .kind)
eq "context X1d: undeclared repo with .git file (worktree/submodule) -> unknown" "$CHK" "unknown"
printf 'contexts: {}\nkb_layout: {root: wiki, orgs_dir: teams, token: wk}\nkb_orgs:\n  acme:\n    umbrella: acme-kb-meta\n    repos:\n      product:\n' > "$T/emptyrepo.yaml"
CHK=$($PY "$H/naming.py" check --cwd /h/wiki/teams/acme/product --name acme-kb-meta-quotes-update --naming-map "$T/emptyrepo.yaml" | jq -r '.context.kind')
eq "context X1d: repos with an empty value -> unknown, not umbrella" "$CHK" "unknown"
printf 'contexts: {}\nkb_orgs:\n  acme: acme-kb-meta\n' > "$T/badkbo.yaml"
$PY "$H/naming.py" check --cwd /x/zzz --name zzz-a-fix --naming-map "$T/badkbo.yaml" >/dev/null 2>&1; RC=$?
eq "guard X1e: malformed kb_orgs -> exit 2 (not a pass with an ignored section)" "$RC" "2"
printf 'contexts: {}\nkb_orgs:\n  acme:\n    umbrella: acme-kb-meta\n    repos: [product]\n' > "$T/badrepos.yaml"
$PY "$H/naming.py" check --cwd /x/zzz --name zzz-a-fix --naming-map "$T/badrepos.yaml" >/dev/null 2>&1; RC=$?
eq "guard X1e: repos non-mapping -> exit 2 (not a crash inside the resolver)" "$RC" "2"
# empty org entry in kb_orgs: the org stays in kb_orgs (unknown), NEVER the contexts[org]+fn composition
printf 'contexts:\n  acme: acme-c\nkb_layout: {root: wiki, orgs_dir: teams, token: wk}\nkb_orgs:\n  acme:\n' > "$T/nullorg.yaml"
CHK=$($PY "$H/naming.py" context --cwd "$T/h/wiki/teams/acme/product" --naming-map "$T/nullorg.yaml" | jq -r '"\(.kind) \(.subject)"')
eq "context X1f: empty org entry -> unknown, not the contexts+fn composition (acme-c-product)" "$CHK" "unknown null"
OUTX=$(ctxt /h/wiki/teams/acme/decisions)
if has "$OUTX" 'umbrella: acme-kb-meta'; then ok "context X1c: non-repo folder of the umbrella -> umbrella"; else ko "context X1c: umbrella folder not resolved on the umbrella: $OUTX"; fi
# X2: guard on the positive and on the negative, per subject (the old forms and the prefix neighbours fall)
XS=99999999-0000-0000-0000-00000000003
xcase(){ # $1 sfx, $2 cwd, $3 name expected accepted, $4.. names expected rejected
  local sfx=$1 c=$2 good=$3 bad; shift 3; mkw "${XS}$sfx" "$c" >/dev/null
  for bad in "$@"; do
    if tryclose "${XS}$sfx" --name "$bad"; then ko "guard X2: $c ACCEPTS $bad"; else ok "guard X2: $c rejects $bad"; fi
  done
  if tryclose "${XS}$sfx" --name "$good"; then ok "guard X2: $c accepts $good"; else ko "guard X2: $c rejects $good: $WERR"; fi
}
xcase a1 /x/acme                 acme-c-thing-fix               acme-thing-fix acme-cs-thing-fix acme-i-thing-fix
xcase a2 /x/acme-internal        acme-i-monitor-rows-fix        acme-thing-fix acme-cs-thing-fix acme-internal-thing-fix acme-kb-product-1-x-setup
xcase a3 /x/customer-desk        acme-cs-thing-check            acme-c-thing-check customer-desk-thing-check
xcase a4 /x/acme-internal-rows   acme-i-rows-fix                acme-cs-rows-fix
xcase k1 /h/wiki/teams/acme         acme-kb-meta-handbook-update   acme-c-handbook-update acme-handbook-update
xcase k2 /h/wiki/teams/acme/product acme-kb-product-512-invoice-layout-update acme-c-product-quotes-update acme-kb-meta-quotes-update
xcase k3 /h/wiki/teams/acme/admin   acme-kb-admin-payroll-check    acme-c-admin-payroll-check acme-kb-product-payroll-check
xcase k4 /h/wiki/teams/acme/infra   acme-kb-infra-dns-fix          acme-c-infra-dns-fix infra-dns-fix
xcase k5 /h/wiki/teams/acme/brand   acme-kb-brand-logo-update      acme-c-brand-logo-update acme-kb-meta-logo-update brand-logo-update
# X3: issue number after the subject: allowed, and subject and action remain checked
xcase i1 /x/acme-internal        acme-i-3307-build-tool-setup acme-cs-3307-build-tool-setup acme-i-3307-build-tool-release acme-i-#3307-build-tool-setup 3307-acme-i-tool-setup
RSN=$($PY "$H/naming.py" check --cwd /x/acme-internal --name acme-i-3307-build-tool-setup --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .reason)
if has "$RSN" 'issue 3307'; then ok "guard X3: the confirmation reports the issue number"; else ko "guard X3: issue not reported: $RSN"; fi
CHK=$($PY "$H/naming.py" check --cwd /x/acme-internal --name acme-i-3307-build-tool-setup --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r '.checks | index("issue") != null')
eq "guard X3: check records the issue token" "$CHK" "true"
CHK=$($PY "$H/naming.py" check --cwd /x/acme-internal --name acme-i-build-tool-setup --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r '.checks | index("issue") != null')
eq "guard X3: without an issue no issue token (the number is optional)" "$CHK" "false"
CHK=$($PY "$H/naming.py" check --cwd /h/wiki/alpha/acme/sub --name wk-al-12-sub-fix --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r '.checks | index("issue") != null')
eq "guard X3: in kb-tier the token after the tier token is not annotated as an issue (it is the area)" "$CHK" "false"
# X4: MUTATION of the guard in stk (same copy as W15): the new wrong names pass without the guard
mkw "${XS}m1" /x/acme-internal >/dev/null
if bash "$T/mut/bin/stk" close --session "${XS}m1" --status done --name acme-cs-3307-thing-fix >/dev/null 2>&1; then ok "mutation X4: without the guard the wrong subject with issue passes"; else ko "mutation X4: the mutant rejects even without the guard"; fi
mkw "${XS}m2" /h/wiki/teams/acme/product >/dev/null
if bash "$T/mut/bin/stk" close --session "${XS}m2" --status done --name acme-c-product-quotes-update >/dev/null 2>&1; then ok "mutation X4: without the guard the composed kb subject passes"; else ko "mutation X4: the mutant rejects the composed kb subject"; fi
# X5: MUTATION of the resolver: without the kb_orgs branch the X2 negative on product must fall
# (contexts acme-c + fn), while the control on the known repo stays the same
mkdir -p "$T/mut2"; sed 's/rest\[0\] == orgs_dir and rest\[1\] in kbo:/rest[0] == orgs_dir and False:/' "$H/naming.py" > "$T/mut2/naming.py"
# canary on the POSITIVE: the mutation is in the copy (the absence of the old form proves nothing)
if grep -q 'rest\[0\] == orgs_dir and False:' "$T/mut2/naming.py" && ! cmp -s "$H/naming.py" "$T/mut2/naming.py"; then ok "mutation X5: the copy is without the kb_orgs branch"; else ko "mutation X5: sed did not apply the mutation"; fi
mchk(){ $PY "$1" check --cwd "$2" --name "$3" --naming-map "$STK_LOCAL/naming-map.yaml" --naming-md "$H/../references/naming.md" >/dev/null 2>&1; echo $?; }
eq "mutation X5: with the kb_orgs branch acme-c-product is rejected" "$(mchk "$H/naming.py" "$T/h/wiki/teams/acme/product" acme-c-product-quotes-update)" "1"
eq "mutation X5: without the kb_orgs branch acme-c-product passes (X2 measures the branch)" "$(mchk "$T/mut2/naming.py" "$T/h/wiki/teams/acme/product" acme-c-product-quotes-update)" "0"
eq "mutation X5: control, acme-c-thing-fix on /x/acme passes in both" "$(mchk "$T/mut2/naming.py" /x/acme acme-c-thing-fix)$(mchk "$H/naming.py" /x/acme acme-c-thing-fix)" "00"

echo "== Y: contexts entry with several allowed subjects ([default, other]): the subject is decided by the worktree's repo =="
# Y1: from a folder with two subjects (acme-internal) both subjects pass, no other
xcase y1 /x/acme-internal        acme-c-4201-sync-report-rows-fix acme-kb-product-1-x-setup acme-cs-4201-rows-fix
xcase y2 /x/acme-internal        acme-i-3307-build-tool-setup  acme-kb-product-1-x-setup
xcase y3 /x/acme-internal-rows   acme-c-rows-fix                 acme-cs-rows-fix
# Y2: from the product repo (single-subject entry) only its own passes
xcase y4 /x/acme                 acme-c-4201-sync-report-rows-fix acme-i-4201-sync-report-rows-fix
CHK=$($PY "$H/naming.py" context --cwd /x/acme-internal --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r '"\(.subject) \(.subjects|join(","))"')
eq "context Y3: default = first of the list (where.py uses subject)" "$CHK" "acme-i acme-i,acme-c"
OUTY=$(ctxt /x/acme-internal)
if has "$OUTY" 'Allowed subjects: `acme-i` (default) and `acme-c`' && has "$OUTY" "the repo the session actually works on"; then ok "context Y3: the text says allowed subjects and who decides"; else ko "context Y3: allowed subjects rule missing: $OUTY"; fi
OUTY=$(ctxt /x/acme)
if has "$OUTY" 'Allowed subjects'; then ko "context Y3: allowed subjects on a single-subject entry"; else ok "context Y3: single-subject entry without the allowed subjects rule"; fi
# Y4: invalid list (empty or with real-target) -> entry without a valid subject, not a pass on the first element
printf 'contexts:\n  bad1: []\n  bad2: [real-target, x]\n' > "$T/badlist.yaml"
for b in bad1 bad2; do CHK=$($PY "$H/naming.py" context --cwd "/x/$b" --naming-map "$T/badlist.yaml" | jq -r .kind); eq "context Y4: list $b invalid -> unknown" "$CHK" "unknown"; done
# Y5: MUTATION: the guard that reads only the default subject must reject acme-c- from acme-internal
mkdir -p "$T/mut3"; sed 's/allowed = ctx.get("subjects") or \[ctx\["guard_prefix"\]\]/allowed = [ctx["guard_prefix"]]/' "$H/naming.py" > "$T/mut3/naming.py"
if grep -q 'allowed = \[ctx\["guard_prefix"\]\]' "$T/mut3/naming.py"; then ok "mutation Y5: the copy reads only the default"; else ko "mutation Y5: sed did not apply the mutation"; fi
eq "mutation Y5: without the list acme-c-4201 from acme-internal is rejected (Y1 measures the list)" "$(mchk "$T/mut3/naming.py" /x/acme-internal acme-c-4201-sync-report-rows-fix)" "1"
eq "mutation Y5: control, acme-i-3307 passes in both" "$(mchk "$T/mut3/naming.py" /x/acme-internal acme-i-3307-build-tool-setup)$(mchk "$H/naming.py" /x/acme-internal acme-i-3307-build-tool-setup)" "00"

echo "== AM: subject of one folder by its path (path_overrides, issue 55), edge cases of the resolver (issue 31), names of a chain =="
AM="$T/am"; mkdir -p "$AM"
cat > "$AM/map.yaml" <<'YML'
schema: v0
contexts:
  acme: acme-c
  tool: [tl, tl-x]
  infra: real-target
path_overrides:
  wiki/areas/acme: wiki-a-acme   # the kb folder, not the product repo
  acme/labs: wiki-a-labs
  wiki/orgs/globex/site: gx-site
  code/shared: [sh-a, sh-b]
kb_layout: {root: wiki, orgs_dir: orgs, token: wiki}
kb_tiers: {areas: a}
kb_orgs:
  globex: {umbrella: gx, repos: {site: gx-old, docs: [gx-d, gx-e]}}
window_prefix: {wiki-a: wa}
YML
sed -e '/^path_overrides:/,/^kb_layout:/{/^kb_layout:/!d;}' "$AM/map.yaml" > "$AM/map-23.yaml"   # the same map as 2.3.0 knew it
amk(){ $PY "${AMNM:-$H/naming.py}" context --cwd "$1" --naming-map "${2:-$AM/map.yaml}" 2>/dev/null | jq -r '"\(.kind) \(.subjects // [] | join(","))"'; }
amc(){ $PY "${AMNM:-$H/naming.py}" check --cwd "$1" --name "$2" --naming-map "${3:-$AM/map.yaml}" --naming-md "$H/../references/naming.md" >/dev/null 2>&1; echo $?; }
amt(){ $PY "$H/naming.py" context --text --cwd "$1" --naming-map "${2:-$AM/map.yaml}" 2>/dev/null; }
# AM1: the reproduction of the issue, then the folder below it
eq "override AM1: wiki/areas/acme accepts the name of the folder" "$(amc /h/wiki/areas/acme wiki-a-acme-notes-check)" "0"
eq "override AM1: ... and rejects the one of the repo with the same name" "$(amc /h/wiki/areas/acme acme-c-notes-check)" "1"
eq "override AM1: ... and another area of the tier: the whole subject is checked" "$(amc /h/wiki/areas/acme wiki-a-other-notes-check)" "1"
eq "override AM1: a deeper folder, even one that contexts declares" "$(amk /h/wiki/areas/acme/docs/2026) / $(amk /h/wiki/areas/acme/infra)" "map wiki-a-acme / map wiki-a-acme"
eq "override AM1: the product repo keeps its subject" "$(amk /x/acme) / $(amk /x/acme-rows)" "map acme-c / prefix acme-c"
eq "override AM1: a folder whose name only begins like the key is not covered" "$(amk /h/wiki/areas/acme2) / $(amk /h/mywiki/areas/acme)" "kb-tier wiki-a / map acme-c"
# AM2: precedence: the deepest declared folder, then kb_orgs too is overridden
eq "override AM2: of two entries the deepest folder wins, not the longest key" "$(amk /h/wiki/areas/acme/labs/x)" "map wiki-a-labs"
eq "override AM2: it wins over kb_orgs, for that repo only" "$(amk /h/wiki/orgs/globex/site/pages) / $(amk /h/wiki/orgs/globex)" "map gx-site / kb-org gx"
eq "override AM2: a list of subjects: both pass, no other" "$(amc /y/code/shared sh-a-x-fix)$(amc /y/code/shared sh-b-x-fix)$(amc /y/code/shared shared-x-fix)" "001"
printf 'contexts: {}\npath_overrides: {areas/acme: short, wiki/areas/acme: long, a/a: twice, a/a/b: deep}\n' > "$AM/tie.yaml"
eq "override AM2: two keys for the same folder: the longest" "$(amk /h/wiki/areas/acme/x "$AM/tie.yaml") / $(amk /h/areas/acme "$AM/tie.yaml")" "map long / map short"
eq "override AM2: a key without the root holds in a worktree of the kb" "$(amk /h/wiki/.claude/worktrees/w/areas/acme "$AM/tie.yaml") / $(amk /h/wiki-w/areas/acme "$AM/tie.yaml")" "map short / map short"
eq "override AM2: a key that occurs twice in the path counts where it is deepest" "$(amk /a/a/b/a/a "$AM/tie.yaml")" "map twice"
# AM3: the three consumers: hook, close, where
OUTM=$(STK_NAMING_MAP="$AM/map.yaml" hookctx 99999999-0000-0000-0000-0000000000a1 /h/wiki/areas/acme/docs)
if has "$OUTM" 'row `wiki/areas/acme: wiki-a-acme` of path_overrides' && has "$OUTM" 'starts with `wiki-a-acme-`'; then ok "override AM3: the hook cites the row and its section"; else ko "override AM3: hook: $OUTM"; fi
if has "$OUTM" 'the kb folder, not the product repo'; then ok "override AM3: the hook injects the comment of the entry"; else ko "override AM3: comment of the entry lost: $OUTM"; fi
mkw 99999999-0000-0000-0000-0000000000a2 /h/wiki/areas/acme >/dev/null
export STK_NAMING_MAP="$AM/map.yaml"
if tryclose 99999999-0000-0000-0000-0000000000a2 --name acme-c-notes-check; then ko "override AM3: close ACCEPTS the repo's subject"; else ok "override AM3: close rejects the repo's subject"; fi
if tryclose 99999999-0000-0000-0000-0000000000a2 --name wiki-a-acme-notes-check; then ok "override AM3: close accepts the folder's subject"; else ko "override AM3: close rejects the folder's subject: $WERR"; fi
unset STK_NAMING_MAP
amw(){ bash "$STK" where --index "$WIDX" --naming-map "$AM/map.yaml" --node bravo --cwd "$1" | jq -r .current.subject; }
eq "override AM3: where takes the same subject, at the folder and below it" "$(amw /h/wiki/areas/acme) $(amw /h/wiki/areas/acme/docs) $(amw /x/acme)" "wiki-a-acme wiki-a-acme acme-c"
OUTM=$($PY "$H/naming.py" context --text --cwd /h/wiki/areas/acme --naming-map "$AM/map.yaml" --window-auto=1 --window-name=zsh 2>/dev/null)
if has "$OUTM" '"$TMUX_PANE" wa-<issue number>'; then ok "override AM3: the tmux prefix follows the subject"; else ko "override AM3: tmux prefix: $OUTM"; fi
# AM4: a map without the section behaves as before: the name declared in contexts wins inside the kb
eq "override AM4: without the section contexts wins inside the kb" "$(amk /h/wiki/areas/acme "$AM/map-23.yaml") / $(amk /h/wiki/orgs/globex/site "$AM/map-23.yaml")" "map acme-c / kb-org gx-old"
printf 'contexts: {acme: acme-c}\npath_overrides:\n' > "$AM/empty.yaml"
eq "override AM4: an empty section is no section" "$(amk /h/wiki/areas/acme "$AM/empty.yaml")" "map acme-c"
# AM5: a malformed entry is an error that names it, for every cwd, never a skipped line
ambad(){ printf 'contexts: {}\npath_overrides: %s\n' "$2" > "$AM/bad.yaml"
  OUTM=$($PY "$H/naming.py" check --cwd /x/zzz --name zzz-a-fix --naming-map "$AM/bad.yaml" 2>/dev/null); RC=$?
  if [ "$RC" -eq 2 ] && has "$OUTM" 'path_overrides' && has "$OUTM" "$3"; then ok "override AM5: $1 -> exit 2, and the reason names it"; else ko "override AM5: $1: rc=$RC $OUTM"; fi; }
ambad "not a mapping" '[a/b]' 'is not a mapping'
ambad "a bare folder name" '{acme: x}' "'acme' is not a folder path"
ambad "an absolute path" '{/h/acme: x}' "'/h/acme' is not a folder path"
ambad "a path from the home" '{"~/wiki/acme": x}' "'~/wiki/acme' is not a folder path"
ambad "a trailing slash" '{wiki/acme/: x}' "'wiki/acme/' is not a folder path"
ambad "a parent folder" '{../acme: x}' "'../acme' is not a folder path"
ambad "the same folder" '{./acme: x}' "'./acme' is not a folder path"
ambad "the home of a user" '{"~u/acme": x}' "'~u/acme' is not a folder path"
ambad "a variable" '{"$HOME/acme": x}' "'\$HOME/acme' is not a folder path"
ambad "a wildcard" '{"wiki/*": x}' "'wiki/*' is not a folder path"
ambad "a one-character wildcard" '{"wiki/acm?": x}' "'wiki/acm?' is not a folder path"
ambad "a character class" '{"wiki/[ab]": x}' "'wiki/[ab]' is not a folder path"
ambad "an empty list" '{wiki/acme: []}' "wiki/acme: [] is not a subject"
ambad "no subject" '{wiki/acme: }' 'wiki/acme: None is not a subject'
ambad "a subject outside the lexicon" '{wiki/acme: Wiki_A}' "wiki/acme: 'Wiki_A' is not a subject"
ambad "real-target" '{wiki/acme: real-target}' "wiki/acme: 'real-target' is not a subject"
ambad "a nested list" '{wiki/acme: [a, [b]]}' "wiki/acme: ['a', ['b']] is not a subject"
printf 'contexts: {}\npath_overrides: {lab/game: "exp{N}"}\n' > "$AM/n.yaml"
eq "override AM5: control, a subject with {N} is valid" "$(amc /x/lab/game exp3-map-fix "$AM/n.yaml")$(amc /x/lab/game exp-map-fix "$AM/n.yaml")" "01"
if has "$(STK_NAMING_MAP="$AM/map.yaml" bash "$STK" doctor 2>&1)" ' 4 path_overrides,'; then ok "override AM5: doctor counts the entries (a misspelled section shows as 0)"; else ko "override AM5: doctor does not count the entries"; fi
# AM6: a function repo whose .git is a file (worktree, submodule), under an org named only in contexts
printf 'contexts: {acme: acme-c, duo: [d-i, d-c]}\nkb_layout: {root: wiki, orgs_dir: orgs, token: wiki}\n' > "$AM/ctxorg.yaml"
mkdir -p "$AM/wiki/orgs/acme/dir/.git" "$AM/wiki/orgs/acme/file" "$AM/wiki/orgs/acme/plain" "$AM/wiki/orgs/duo/fn/.git"
printf 'gitdir: /x/.git/modules/file\n' > "$AM/wiki/orgs/acme/file/.git"
eq "edge AM6: .git file -> function repo, like a .git folder" "$(amk "$AM/wiki/orgs/acme/file" "$AM/ctxorg.yaml") / $(amk "$AM/wiki/orgs/acme/dir" "$AM/ctxorg.yaml")" "kb-org acme-c-file / kb-org acme-c-dir"
eq "edge AM6: control, a folder without .git stays on the org" "$(amk "$AM/wiki/orgs/acme/plain" "$AM/ctxorg.yaml")" "kb-org acme-c"
# AM7: an org whose value is a list
eq "edge AM7: list value: the subjects, not the text of the list" "$(amk /h/wiki/orgs/duo "$AM/ctxorg.yaml") / $(amk "$AM/wiki/orgs/duo/fn" "$AM/ctxorg.yaml")" "kb-org d-i,d-c / kb-org d-i-fn,d-c-fn"
eq "edge AM7: the guard accepts each of them and no other" "$(amc /h/wiki/orgs/duo d-i-x-fix "$AM/ctxorg.yaml")$(amc /h/wiki/orgs/duo d-c-x-fix "$AM/ctxorg.yaml")$(amc /h/wiki/orgs/duo duo-x-fix "$AM/ctxorg.yaml")" "001"
if has "$(amt /h/wiki/orgs/duo "$AM/ctxorg.yaml")" 'Allowed subjects: `d-i` (default) and `d-c`'; then ok "edge AM7: the text lists the allowed subjects"; else ko "edge AM7: text: $(amt /h/wiki/orgs/duo "$AM/ctxorg.yaml")"; fi
printf 'contexts: {}\nkb_layout: {root: wiki, orgs_dir: orgs, token: wiki}\nkb_orgs: {hub: {umbrella: [h-a, h-b]}}\n' > "$AM/umb.yaml"
eq "edge AM7: a list in kb_orgs too, for a repo and for the umbrella" "$(amk /h/wiki/orgs/globex/docs) / $(amk /h/wiki/orgs/hub "$AM/umb.yaml")" "kb-org gx-d,gx-e / kb-org h-a,h-b"
if has "$(amt /h/wiki/orgs/globex)" 'The subject is `gx`: <name> starts with `gx-`.'; then ok "edge AM7: control, one subject: the text does not list alternatives"; else ko "edge AM7: text of a single subject: $(amt /h/wiki/orgs/globex)"; fi
# AM8: a worktree whose slug begins with the rest of another entry: its .git file says the repo
printf 'contexts: {acme: acme-c, acme-internal: acme-i, acme-bad: [a, [b]], acme-nil: , shop-web: shop}\n' > "$AM/wt.yaml"
amwt(){ mkdir -p "$AM/$1"; printf 'gitdir: %s\n' "$2" > "$AM/$1/.git"; }
amwt acme-internal-x /x/acme/.git/worktrees/acme-internal-x
amwt acme-internal-y /x/acme-internal/.git/worktrees/acme-internal-y
amwt acme-internal-r ../acme/.git/worktrees/acme-internal-r
amwt acme-internal-z /x/renamed/.git/worktrees/acme-internal-z
eq "edge AM8: worktree of acme with slug internal-x -> acme" "$(amk "$AM/acme-internal-x" "$AM/wt.yaml")" "prefix acme-c"
eq "edge AM8: ... also with a relative gitdir" "$(amk "$AM/acme-internal-r" "$AM/wt.yaml")" "prefix acme-c"
eq "edge AM8: worktree of acme-internal with slug y -> acme-internal" "$(amk "$AM/acme-internal-y" "$AM/wt.yaml")" "prefix acme-i"
eq "edge AM8: repo not declared, or no .git on this disk -> the longest entry" "$(amk "$AM/acme-internal-z" "$AM/wt.yaml") / $(amk /x/acme-internal-x "$AM/wt.yaml")" "prefix acme-i / prefix acme-i"
amwt acme-internal-s /x/shop-web/.git/worktrees/acme-internal-s
amwt acme-internal-m /x/acme/.git/modules/acme-internal-m
mkdir -p "$AM/acme-internal-b"; printf 'gitdir: \377\376\n' > "$AM/acme-internal-b/.git"
eq "edge AM8: a declared repo that does not fit the name, a submodule, an unreadable .git -> the longest entry" "$(amk "$AM/acme-internal-s" "$AM/wt.yaml") / $(amk "$AM/acme-internal-m" "$AM/wt.yaml") / $(amk "$AM/acme-internal-b" "$AM/wt.yaml")" "prefix acme-i / prefix acme-i / prefix acme-i"
eq "edge AM8: the candidate theme is what follows the entry chosen" "$($PY "$H/naming.py" context --cwd "$AM/acme-internal-x" --naming-map "$AM/wt.yaml" | jq -r .theme_hint)" "internal-x"
eq "edge AM8: a real worktree made by git" "$(git init -q "$AM/r/acme" && git -C "$AM/r/acme" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m x && git -C "$AM/r/acme" worktree add -q "$AM/r/acme-internal-x" 2>/dev/null; amk "$AM/r/acme-internal-x" "$AM/wt.yaml")" "prefix acme-c"
# AM9: the root of a tier has no area; a nested list is not a subject, and its worktrees do not fall on another entry
OUTM=$(amt /h/wiki/areas)
if has "$OUTM" '``'; then ko "edge AM9: empty area in the text: $OUTM"; else ok "edge AM9: no empty area at the root of a tier"; fi
if has "$OUTM" 'starts with `wiki-a-<area>`, with the area taken from the content of the work'; then ok "edge AM9: the text says where the area comes from"; else ko "edge AM9: text at the tier root: $OUTM"; fi
if has "$(amt /h/wiki/areas/net/deep)" '(here `net`; deeper levels go in the theme)'; then ok "edge AM9: control, below the root the area is the folder"; else ko "edge AM9: area text changed"; fi
eq "edge AM9: nested list -> entry without a valid subject" "$(amk /x/acme-bad "$AM/wt.yaml" | cut -d' ' -f1)" "unknown"
eq "edge AM9: a worktree of that entry does not take the shorter entry" "$(amk /x/acme-bad-x "$AM/wt.yaml" | cut -d' ' -f1)" "unknown"
if has "$(amt /x/acme-bad-x "$AM/wt.yaml")" "contexts: acme-bad: entry without a valid subject"; then ok "edge AM9: ... and the text names the malformed entry"; else ko "edge AM9: malformed entry not named"; fi
printf 'contexts: {acme: [a, [b]], nil: , site: shop}\nkb_layout: {root: wiki, orgs_dir: orgs, token: wiki}\n' > "$AM/badorg.yaml"
eq "edge AM9: nor do the folders of that org take the entry of a repo with their name" "$(amk /h/wiki/orgs/acme/site "$AM/badorg.yaml" | cut -d' ' -f1) / $(amk /h/wiki/orgs/acme "$AM/badorg.yaml" | cut -d' ' -f1)" "unknown / unknown"
eq "edge AM9: control, an empty entry behaves as in 2.3.0" "$(amk /x/acme-nil-x "$AM/wt.yaml") / $(amk /h/wiki/orgs/nil/site "$AM/badorg.yaml")" "prefix acme-c / map shop"
# AM10: the names of a chain of sessions: the position goes before the action
eq "chain AM10: <subject>-<theme>-<n>-<action> accepted, <action>-<n> rejected" "$(amc /x/acme acme-c-rows-2-fix)$(amc /x/acme acme-c-rows-fix-2)" "01"
# AM11: MUTATIONS: each test above falls without the code it measures, and a control does not move
ammut(){ mkdir -p "$AM/$1"; sed "$2" "$H/naming.py" > "$AM/$1/naming.py"; AMNM="$AM/$1/naming.py"
  if grep -qF -- "$3" "$AMNM" && ! cmp -s "$H/naming.py" "$AMNM"; then ok "mutation AM11 $1: applied"; else ko "mutation AM11 $1: sed did not apply"; fi; }
ammut no-override 's/^    if key is not None:$/    if False:  # mut/' 'if False:  # mut'
eq "mutation AM11: without the override branch the folder's name is rejected, the repo's one passes" "$(amc /h/wiki/areas/acme wiki-a-acme-notes-check)$(amc /h/wiki/areas/acme acme-c-notes-check)$(amc /x/acme acme-c-x-fix)" "100"
ammut key-length 's/found.append((end, len(segs), key))/found.append((len(segs), end, key))/' 'found.append((len(segs), end, key))'
eq "mutation AM11: ranking by key length takes the wrong folder" "$(amk /h/wiki/areas/acme/labs/x) / $(amk /h/wiki/areas/acme)" "map wiki-a-acme / map wiki-a-acme"
ammut git-dir 's/os.path.exists(os.path.join(root, \*parts\[:kb_i + 4\], ".git"))/os.path.isdir(os.path.join(root, *parts[:kb_i + 4], ".git"))/' 'os.path.isdir('
eq "mutation AM11: with isdir a .git file is not a repo" "$(amk "$AM/wiki/orgs/acme/file" "$AM/ctxorg.yaml") / $(amk "$AM/wiki/orgs/acme/dir" "$AM/ctxorg.yaml")" "kb-org acme-c / kb-org acme-c-dir"
ammut no-worktree 's/^        repo = worktree_repo(cwd)$/        repo = ""/' 'repo = ""'
eq "mutation AM11: without the .git file the longest entry wins" "$(amk "$AM/acme-internal-x" "$AM/wt.yaml") / $(amk "$AM/acme-internal-y" "$AM/wt.yaml")" "prefix acme-i / prefix acme-i"
unset AMNM

echo "== Z: tmux window (the hook decides from the current name, with a fake tmux; mutation on the predicate) =="
mkdir -p "$T/ftmux"
cat > "$T/ftmux/tmux" <<'SH'
#!/bin/sh
[ -n "$FAKE_WIN" ] || exit 1
printf '%s\n' "$FAKE_WIN"
SH
chmod +x "$T/ftmux/tmux"
ZN=30
# zctx <cwd> <"auto name"> [pane] [stk]: the default pane is %1; "-" leaves it empty
zctx(){ ZN=$((ZN+1)); local pane="${3:-%1}"; [ "$pane" = "-" ] && pane=""
  printf '{"session_id":"99999999-0000-0000-0000-0000000000%s","source":"startup","cwd":"%s"}' "$ZN" "$1" \
    | PATH="$T/ftmux:$PATH" FAKE_WIN="$2" TMUX_PANE="$pane" bash "${4:-$STK}" hook 2>/dev/null \
    | jq -r '.hookSpecificOutput.additionalContext'; }
RN='tmux rename-window -t "$TMUX_PANE"'
zyes(){ local o; o=$(zctx "$2" "$3"); if has "$o" "$RN $4"; then ok "tmux $1"; else ko "tmux $1: rename to $4 missing"; fi; }
zno(){ local o; o=$(zctx "$2" "$3"); if has "$o" "$RN"; then ko "tmux $1: asks to rename"; elif has "$o" 'Do not rename it'; then ok "tmux $1"; else ko "tmux $1: prohibition missing"; fi; }
zyes "Z1: never named, renamed with the subject" /x/foo-repo "1 claude" 'foo-<issue number>, or foo-<short slug>'
zyes "Z2: <prefix>-<number>, renamed" /x/foo-repo "0 foo-123" 'foo-<issue number>'
zno "Z3: the prefix alone stays" /x/foo-repo "0 foo"
zno "Z4: <prefix>-<slug> stays" /x/foo-repo "0 foo-chief"
zno "Z5: name with another prefix stays" /x/foo-repo "0 c-380"
zno "Z6: free name with a space stays" /x/foo-repo "0 my window"
zno "Z6b: the name is read in full, even if it ends in the form" /x/foo-repo "0 my foo-12"
zno "Z7: a number that follows the form only in part stays" /x/foo-repo "0 foo-123-bis"
zyes "Z8: window_prefix shortens the subject, even with several allowed subjects" /x/acme-internal "1 claude" 'a-<issue number>, or a-<short slug>'
zyes "Z9: window_prefix applies to the <key>-* subjects" /x/customer-desk "0 a-12" 'a-<issue number>'
zno "Z10: with window_prefix the long subject is no longer the form" /x/acme-internal "0 acme-i-12"
OUTZ=$(zctx /x/acme-internal "1 claude"); if has "$OUTZ" 'acme-i-<issue' || has "$OUTZ" ' or a-<issue'; then ko "tmux Z8b: two prefixes for the same abbreviation"; else ok "tmux Z8b: a single prefix"; fi
zyes "Z11: real-target, never named: the session derives the subject" /x/infra "1 claude" '<subject>-<issue number>'
zno "Z12: real-target, existing name: stays" /x/infra "0 infra-12"
OUTZ=$(zctx /x/foo-repo "0 foo"); if has "$OUTZ" 'A new window that you open for this project is called foo-<issue number>'; then ok "tmux Z13: the form of the new windows arrives even if the current one stays"; else ko "tmux Z13: form of the new windows missing"; fi
OUTZ=$(hookctx 99999999-0000-0000-0000-000000000051 /x/foo-repo); if has "$OUTZ" 'rename-window' || has "$OUTZ" 'A new window'; then ko "tmux Z14: clause outside tmux"; elif has "$OUTZ" 'Naming context'; then ok "tmux Z14: outside tmux no clause"; else ko "tmux Z14: hook without context"; fi
OUTZ=$(zctx /x/foo-repo ""); if has "$OUTZ" 'rename-window' || has "$OUTZ" 'Do not rename it'; then ko "tmux Z15: clause with failed tmux"; else ok "tmux Z15: tmux failed, no clause"; fi
if has "$OUTZ" 'Naming context'; then ok "tmux Z15: the rest of the context stays"; else ko "tmux Z15: naming context lost"; fi
OUTZ=$(zctx /x/foo-repo "1 claude" -); if has "$OUTZ" 'rename-window'; then ko "tmux Z16: empty \$TMUX_PANE queries tmux"; elif has "$OUTZ" 'Naming context'; then ok "tmux Z16: empty \$TMUX_PANE, no clause"; else ko "tmux Z16: hook without context"; fi
printf 'contexts: {foo-repo: foo}\nwindow_prefix: [a]\n' > "$T/badwp.yaml"
OUTZ=$($PY "$H/naming.py" context --text --cwd /x/foo-repo --naming-map "$T/badwp.yaml" --window-auto=1 --window-name=claude 2>/dev/null)
if has "$OUTZ" 'window_prefix' && ! has "$OUTZ" 'rename-window'; then ok "tmux Z17: malformed window_prefix declared, no rename"; else ko "tmux Z17: malformed window_prefix not handled"; fi
zyes "Z20: kb-tier, never named: the session derives the subject" /h/wiki/alpha/acme/sub "1 claude" '<subject>-<issue number>'
zno "Z20: kb-tier, existing name: stays" /h/wiki/alpha/acme/sub "0 wk-al-12"
zyes "Z26: worktree <entry>-<slug>, the prefix is the entry's" /x/acme-internal-foo "0 a-12" 'a-<issue number>'
zyes "Z27: kb-org, the prefix is the org's" /h/wiki/teams/acme "0 a-12" 'a-<issue number>'
OUTZ=$(zctx /x/foo-repo "1 claude"); if has "$OUTZ" "or foo-<short slug> if there is no issue"; then ok "tmux Z29: the slug only if there is no issue"; else ko "tmux Z29: criterion between number and slug missing"; fi
zyes "Z25: unknown folder, never named: the session derives the subject" /x/zzz-unknown "1 claude" '<subject>-<issue number>'
zno "Z25: unknown folder, existing name: stays" /x/zzz-unknown "0 zzz-unknown-12"
zyes "Z21: {N} in the subject counts as a number" /x/lab-game "0 exp3-12" 'exp{N}-<issue number>'
zno "Z21: {N} does not apply to a name without a number" /x/lab-game "0 expX-12"
zmap(){ printf '%s\n' "$1" > "$T/wp.yaml"; $PY "$H/naming.py" context --text --cwd "$2" --naming-map "$T/wp.yaml" --window-auto="$3" --window-name="$4" 2>/dev/null; }
OUTZ=$(zmap 'contexts: {nest: acme-kb-meta}
window_prefix: {acme: a, acme-kb: k}' /x/nest 1 claude); if has "$OUTZ" "$RN k-<issue"; then ok "tmux Z22: nested keys, the longest wins"; else ko "tmux Z22: short key chosen"; fi
OUTZ=$(zmap 'contexts: {nest: acme-kb-meta}
window_prefix: {acme-kb: k, acme: a}' /x/nest 1 claude); if has "$OUTZ" "$RN k-<issue"; then ok "tmux Z22: also with the keys reversed"; else ko "tmux Z22: the order in the file decides"; fi
OUTZ=$(zmap 'contexts: {multi: [x, y]}' /x/multi 0 y-12); if has "$OUTZ" "$RN x-<issue number>, or x-<short slug> or y-<issue"; then ok "tmux Z23: the second allowed subject counts too"; else ko "tmux Z23: only the first subject counts"; fi
for v in 'foo: ""' 'foo: 7' 'foo: true' 'foo: [a, b]' 'foo: ~' '7: a' 'true: a' 'foo: "$(id)"' 'foo: "f g"'; do
  OUTZ=$(zmap "contexts: {foo-repo: foo}
window_prefix: {$v}" /x/foo-repo 1 claude)
  if has "$OUTZ" 'window_prefix' && has "$OUTZ" 'Naming context' && ! has "$OUTZ" 'rename-window'; then ok "tmux Z24: window_prefix {$v} declared, the rest of the context stays"; else ko "tmux Z24: {$v} not handled"; fi
  if $PY "$H/naming.py" check --cwd /x/foo-repo --name foo-thing-fix --naming-map "$T/wp.yaml" --naming-md "$H/../references/naming.md" >/dev/null 2>&1; then ok "tmux Z24: {$v} does not stop the guard on the name"; else ko "tmux Z24: {$v} stops the guard on the name"; fi
done
OUTZ=$(zmap 'contexts: {x: foo}
window_prefix: {foo: f}' /x/x 0 f-12); if has "$OUTZ" "$RN f-<issue"; then ok "tmux Z28: subject equal to the key"; else ko "tmux Z28: subject equal to the key ignored"; fi
OUTZ=$(zmap 'contexts: {x: foobar}
window_prefix: {foo: f}' /x/x 1 claude); if has "$OUTZ" "$RN foobar-<issue"; then ok "tmux Z28: the key does not capture a subject that starts the same"; else ko "tmux Z28: key without hyphen"; fi
OUTZ=$(zmap 'contexts: [a]' /x/foo-repo 1 claude); if has "$OUTZ" "NOT resolvable" && ! has "$OUTZ" 'rename-window'; then ok "tmux Z30: broken map, no clause on the window"; else ko "tmux Z30: clause with the broken map"; fi
# Z18: MUTATION of the predicate: without the check on the name Z3 must fall, and Z1 stay the same
mkdir -p "$T/mut4/bin" "$T/mut4/helpers"; cp "$STK" "$T/mut4/bin/stk"; cp "$H"/*.py "$T/mut4/helpers/"; mkdir -p "$T/mut4/references"; cp "$H/../references/naming.md" "$T/mut4/references/"
sed -i.bak 's/if auto == "1" or numbered:/if True:/' "$T/mut4/helpers/naming.py"
if grep -q '    if True:$' "$T/mut4/helpers/naming.py"; then ok "mutation Z18: the copy is without the predicate"; else ko "mutation Z18: sed did not apply"; fi
OUTZ=$(zctx /x/foo-repo "0 foo" %1 "$T/mut4/bin/stk"); if has "$OUTZ" "$RN"; then ok "mutation Z18: without the predicate the user's name would be renamed (Z3 measures the predicate)"; else ko "mutation Z18: Z3 passes even without the predicate"; fi
OUTZ=$(zctx /x/foo-repo "1 claude" %1 "$T/mut4/bin/stk"); if has "$OUTZ" "$RN foo-"; then ok "mutation Z18: control, the never-named one is renamed in the copy too"; else ko "mutation Z18: control fell"; fi
# Z19: MUTATION of the check on an empty $TMUX_PANE: in the copy the clause must appear
mkdir -p "$T/mut5/bin"; ln -s "$T/mut4/helpers" "$T/mut5/helpers"; ln -s "$T/mut4/references" "$T/mut5/references"; cp "$H/naming.py" "$T/mut4/helpers/naming.py"
sed 's/if \[\[ -n "${TMUX_PANE:-}" \]\] && _hook_on hook_tmux_tab "$STK_HOOK_TMUX_TAB"; then/if true; then/' "$STK" > "$T/mut5/bin/stk"
if grep -q '^ *if true; then$' "$T/mut5/bin/stk"; then ok "mutation Z19: the copy is without the check"; else ko "mutation Z19: sed did not apply"; fi
OUTZ=$(zctx /x/foo-repo "1 claude" - "$T/mut5/bin/stk"); if has "$OUTZ" "$RN"; then ok "mutation Z19: without the check an empty pane queries tmux (Z16 measures the check)"; else ko "mutation Z19: Z16 passes even without the check"; fi

echo "== AA: node config (zero-config, file, precedence, canon_mode, canon_git, lists, fake ssh) =="
# Every case uses its own XDG_CONFIG_HOME: the suite's global config stays empty.
# ssh, and rsync when it has a host:path operand, are FAKE: they record the command line in
# $SSHLOG and exit 0. That way the ssh branch is proved on the positive without a network, and "no ssh"
# is measured on the log and not on a string in the output.
FAKEBIN="$T/fakebin"; SSHLOG="$T/ssh.log"; mkdir -p "$FAKEBIN"; : > "$SSHLOG"
REAL_RSYNC=$(command -v rsync)
printf '#!/usr/bin/env bash\nprintf "ssh %%s\\n" "$*" >> "%s"\ncase "$*" in *" stk - "*) cat > /dev/null;; esac   # as the real one reads the script of index\nexit 0\n' "$SSHLOG" > "$FAKEBIN/ssh"
printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *:*) printf "rsync %%s\\n" "$*" >> "%s"; exit 0;; esac; done\nexec "%s" "$@"\n' "$SSHLOG" "$REAL_RSYNC" > "$FAKEBIN/rsync"
chmod +x "$FAKEBIN/ssh" "$FAKEBIN/rsync"
PATH="$FAKEBIN:$PATH" ssh canary-host true
if grep -q '^ssh canary-host true$' "$SSHLOG"; then ok "config AA0: the fake ssh is in PATH and records"; else ko "config AA0: fake ssh does not record"; fi
: > "$SSHLOG"
# base environment of the cases: no STK_CANON_* inherited from the suite, fake tools in front
AAENV(){ env -u STK_CANON_PATH -u STK_CANON_HOST -u STK_CANON_GIT PATH="$FAKEBIN:$PATH" "$@"; }

# AA1: zero-config = working single-node: local store under data_dir, no network, no git
ZC="$T/zc"; mkdir -p "$ZC"
zc(){ AAENV STK_LOCAL="$ZC" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" "$@"; }
SIDZ=aaaa0000-0000-0000-0000-0000000000aa
zc note --allow-unknown --session "$SIDZ" --kind intent "zero config" >/dev/null 2>&1
zc publish >/dev/null 2>&1; rc=$?
eq "config AA1: zero-config publish exits 0" "$rc" "0"
if [ -f "$ZC/store/testnode/_unindexed/$SIDZ.md" ]; then ok "config AA1: the store is <data_dir>/store"; else ko "config AA1: record not in <data_dir>/store"; fi
if [ -f "$ZC/store/index.jsonl" ]; then ok "config AA1: index.jsonl in the local store"; else ko "config AA1: index.jsonl missing"; fi
if [ ! -s "$SSHLOG" ]; then ok "config AA1: no remote ssh or rsync call (empty log)"; else ko "config AA1: zero-config called: $(head -1 "$SSHLOG")"; fi
if zc dashboard >/dev/null 2>&1; then ok "config AA1: dashboard runs on the local store"; else ko "config AA1: dashboard fails"; fi
if zc dashboard --triage >/dev/null 2>&1; then ok "config AA1: dashboard --triage runs after publish"; else ko "config AA1: dashboard --triage fails"; fi
if [ ! -e "$T/canon/testnode/_unindexed/$SIDZ.md" ] && [ ! -e "$HOME/.local/session-tracker/store/testnode/_unindexed/$SIDZ.md" ]; then ok "config AA1: nothing written in the suite's canon nor in the home"; else ko "config AA1: write outside data_dir"; fi
# the default store inside a git repo that contains it (a home under git): with zero config
# publish must NOT commit nor push the records into that repo
git -C "$ZC" init -q; git -C "$ZC" config user.email t@t; git -C "$ZC" config user.name t
zc publish >/dev/null 2>&1
eq "config AA1: store inside a git repo, canon_git default off -> no commit" "$(git -C "$ZC" rev-list --count HEAD 2>/dev/null || echo 0)" "0"
# triage on a virgin store: the advice in local mode is stk index, not sync pull
OUTZ=$(AAENV STK_LOCAL="$T/zc-virgin" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" dashboard --triage 2>&1)
if printf '%s' "$OUTZ" | grep -q 'run first: stk index'; then ok "config AA1: triage on a virgin store recommends stk index"; else ko "config AA1: triage recommends something else: $OUTZ"; fi

# AA2: multi-node on a shared local store: two data_dir, two nodes, one index
MN="$T/mn"; mkdir -p "$MN"
mn(){ local n="$1"; shift; AAENV STK_LOCAL="$MN/$n" STK_NODE="$n" STK_CANON_PATH="$MN/store" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" "$@"; }
mn alpha note --allow-unknown --session aaaa0000-0000-0000-0000-0000000000a1 --kind intent "alpha" >/dev/null 2>&1
mn bravo note --allow-unknown --session aaaa0000-0000-0000-0000-0000000000b1 --kind intent "bravo" >/dev/null 2>&1
mn alpha publish >/dev/null 2>&1; mn bravo publish >/dev/null 2>&1
eq "config AA2: the index lists the two nodes" "$(jq -r .node "$MN/store/index.jsonl" | sort | paste -sd, -)" "alpha,bravo"
mn alpha sync pull >/dev/null 2>&1
eq "config AA2: pull on alpha makes no copy of bravo's records: they are in the store" "$(ls -A "$MN/alpha/canon")|$(ls "$MN/store/bravo/"*/*.md | grep -c .)" "alpha|1"
MNO=$(mn alpha close --session aaaa0000-0000-0000-0000-0000000000b1 --status done --allow-unknown 2>&1); rc=$?
if [ "$rc" = 1 ] && case "$MNO" in *"a session of node bravo"*) :;; *) false;; esac && [ -z "$(find "$MN/alpha/shard" -name '*b1.md')" ]; then ok "config AA2: alpha does not write a second record for bravo's session"; else ko "config AA2: bravo's session from alpha: rc=$rc $MNO"; fi

# AA3: config file that reproduces an on-host canon at a chosen path
CF="$T/xdg-cf/session-tracker"; mkdir -p "$CF" "$T/cf"
printf '# test config\ncanon_mode = local\ncanon_path = "%s"\nknown_nodes = charlie, delta\nremote_aliases = "zulu"\ncanon_git = auto\n' "$T/cfstore" > "$CF/config"
cf(){ AAENV STK_LOCAL="$T/cf" XDG_CONFIG_HOME="$T/xdg-cf" bash "$STK" "$@"; }
SIDF=aaaa0000-0000-0000-0000-0000000000cf
cf note --allow-unknown --session "$SIDF" --kind intent "from file" >/dev/null 2>&1
cf publish --no-push >/dev/null 2>&1
if [ -f "$T/cfstore/testnode/_unindexed/$SIDF.md" ]; then ok "config AA3: canon_path from the file (quotes removed)"; else ko "config AA3: canon_path from the file ignored"; fi
if [ ! -e "$T/cf/store" ]; then ok "config AA3: the default <data_dir>/store was not used"; else ko "config AA3: also written in the default"; fi
# precedence: the environment variable wins over the file; an EMPTY variable does not (counts as absent)
AAENV STK_LOCAL="$T/cf" STK_CANON_PATH="$T/envstore" XDG_CONFIG_HOME="$T/xdg-cf" bash "$STK" publish --no-push >/dev/null 2>&1
if [ -f "$T/envstore/testnode/_unindexed/$SIDF.md" ]; then ok "config AA3: STK_CANON_PATH wins over the file"; else ko "config AA3: env does not win over the file"; fi
SIDF2=aaaa0000-0000-0000-0000-0000000000c2
AAENV STK_LOCAL="$T/cf" STK_CANON_PATH= XDG_CONFIG_HOME="$T/xdg-cf" bash "$STK" note --allow-unknown --session "$SIDF2" --kind intent "empty env" >/dev/null 2>&1
AAENV STK_LOCAL="$T/cf" STK_CANON_PATH= XDG_CONFIG_HOME="$T/xdg-cf" bash "$STK" publish --no-push >/dev/null 2>&1
if [ -f "$T/cfstore/testnode/_unindexed/$SIDF2.md" ] && [ ! -e "$T/cf/store" ]; then ok "config AA3: empty STK_CANON_PATH = absent, the file wins"; else ko "config AA3: empty env overrode the file"; fi
# node key: applies when STK_NODE is not set
mkdir -p "$T/xdg-node/session-tracker"; printf 'node = xray\n' > "$T/xdg-node/session-tracker/config"
SIDN=aaaa0000-0000-0000-0000-0000000000de
# (not AAENV: after an assignment `env` reads `-u` as the command to run)
env -u STK_CANON_PATH -u STK_CANON_HOST -u STK_CANON_GIT -u STK_NODE PATH="$FAKEBIN:$PATH" STK_LOCAL="$T/nodecfg" XDG_CONFIG_HOME="$T/xdg-node" bash "$STK" note --allow-unknown --session "$SIDN" --kind intent "n" >/dev/null 2>&1
eq "config AA3: node key from the file (bash)"   "$(fmget "$T/nodecfg/shard/_unindexed/$SIDN.md" node)" "xray"
eq "config AA3: node key from the file (python)" "$(env -u STK_NODE XDG_CONFIG_HOME="$T/xdg-node" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; print(config.load()['node'])" "$H")" "xray"
eq "config AA3: STK_NODE wins over the node key (python)" "$(STK_NODE=envnode XDG_CONFIG_HOME="$T/xdg-node" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; print(config.load()['node'])" "$H")" "envnode"
SIDN2=aaaa0000-0000-0000-0000-0000000000df
AAENV STK_NODE=envnode STK_LOCAL="$T/nodecfg" XDG_CONFIG_HOME="$T/xdg-node" bash "$STK" note --allow-unknown --session "$SIDN2" --kind intent "n" >/dev/null 2>&1
eq "config AA3: STK_NODE wins over the node key (bash)" "$(fmget "$T/nodecfg/shard/_unindexed/$SIDN2.md" node)" "envnode"
# the node key also reaches merge.py (invoked directly by the skill) and triage.py
mkdir -p "$T/nodemerge"; printf '{"session_id":"%s","encoded_project":"-nm","project":"nm","project_path":"/nm","git_branch":"main","started_at":"2026-06-07T08:00:00Z","last_activity_at":"2026-06-07T09:00:00Z","last_uuid":"u1","n_events":5,"forked_from":null,"pilot_candidates":[],"custom_title":"nm-x"}\n' "$SIDN" > "$T/nodemerge/manifest.jsonl"
printf '{"session_id":"%s","lang":"it","goal":"g","summary":"s","done":[],"open":[],"decisions":[],"internal_branches":[],"pilot_candidates":[],"proposed_status":"active","tags":[]}\n' "$SIDN" > "$T/nodemerge/dg.jsonl"
env -u STK_NODE -u STK_CANON_PATH -u STK_CANON_HOST STK_LOCAL="$T/nodemerge" XDG_CONFIG_HOME="$T/xdg-node" $PY "$H/merge.py" "$T/nodemerge/dg.jsonl" >/dev/null 2>&1
eq "config AA3: node key read by merge.py" "$(fmget "$T/nodemerge/shard/-nm/$SIDN.md" node)" "xray"
env -u STK_CANON_PATH -u STK_CANON_HOST -u STK_CANON_GIT -u STK_NODE PATH="$FAKEBIN:$PATH" STK_LOCAL="$T/nodecfg" XDG_CONFIG_HOME="$T/xdg-node" bash "$STK" publish >/dev/null 2>&1
OUTN=$(env -u STK_CANON_PATH -u STK_CANON_HOST -u STK_CANON_GIT -u STK_NODE PATH="$FAKEBIN:$PATH" STK_LOCAL="$T/nodecfg" XDG_CONFIG_HOME="$T/xdg-node" bash "$STK" dashboard --triage 2>&1)
if printf '%s' "$OUTN" | grep -q 'local node: xray'; then ok "config AA3: node key read by triage.py"; else ko "config AA3: triage ignores the node key: $(printf '%s' "$OUTN" | grep -o 'local node: [a-z0-9]*')"; fi
# bash/Python parity on the file: non-UTF-8 bytes in a comment, trailing U+00A0, `~/` in the local
# paths (fake HOME), `~/` also from env. Same resolved value in the two parsers, and Python does not fall.
mkdir -p "$T/xdg-par/session-tracker" "$T/parhome"
printf '# caff\xe8\ncanon_mode = local\ncanon_path = ~/cp\xc2\xa0\nknown_nodes = echo\n' > "$T/xdg-par/session-tracker/config"
PARB=$(env -u STK_CANON_PATH -u STK_CANON_HOST HOME="$T/parhome" STK_LOCAL='~/dd' XDG_CONFIG_HOME="$T/xdg-par" bash -c 'source "$1"; printf "%s|%s|%s" "$STK_LOCAL" "$STK_CANON_PATH" "$STK_KNOWN_NODES"' _ "$CFGBLOCK")
PARP=$(env -u STK_CANON_PATH -u STK_CANON_HOST HOME="$T/parhome" STK_LOCAL='~/dd' XDG_CONFIG_HOME="$T/xdg-par" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; c=config.load(); print(c['data_dir']+'|'+c['canon_path']+'|'+' '.join(c['known_nodes']), end='')" "$H" 2>&1)
eq "config AA3: bash/python parity (non-UTF-8 bytes, U+00A0, local ~/)" "$PARP" "$PARB"
eq "config AA3: ~/ expanded with HOME in the local paths"  "$PARB" "$T/parhome/dd|$T/parhome/cp"$'\xc2\xa0'"|echo"

# AA4: canon_mode decides by itself, and a broken config stops only the subcommands on the canon
CB="$T/xdg-bad/session-tracker"; mkdir -p "$CB"
bad(){ AAENV STK_LOCAL="$T/bad" XDG_CONFIG_HOME="$T/xdg-bad" bash "$STK" "$@"; }
printf 'canon_mode=ssh\n' > "$CB/config"
OUTB=$(bad sync pull 2>&1); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$OUTB" | grep -q 'canon_host'; then ok "config AA4: canon_mode=ssh without canon_host rejected, and the message names the key"; else ko "config AA4: ssh without host accepted (rc=$rc: $OUTB)"; fi
printf 'canon_mode=ssh\ncanon_host=hubx\n' > "$CB/config"
OUTB=$(bad index 2>&1); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$OUTB" | grep -q 'canon_path'; then ok "config AA4: canon_mode=ssh without canon_path rejected (the local default does not apply on the host)"; else ko "config AA4: ssh without canon_path accepted (rc=$rc: $OUTB)"; fi
if [ ! -s "$SSHLOG" ]; then ok "config AA4: the incomplete config stops before any ssh"; else ko "config AA4: ssh called with an incomplete config"; fi
printf 'canon_mode=bogus\n' > "$CB/config"
OUTB=$(bad index 2>&1); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$OUTB" | grep -q 'invalid canon_mode'; then ok "config AA4: unknown canon_mode rejected"; else ko "config AA4: canon_mode bogus accepted"; fi
if bad note --allow-unknown --session aaaa0000-0000-0000-0000-0000000000b4 --kind intent "x" >/dev/null 2>&1; then ok "config AA4: note does not depend on the canon (a broken config does not stop it)"; else ko "config AA4: note stopped by a canon config"; fi
# canon folder EXISTING locally but mode=ssh: it is the mode that decides, not the folder
mkdir -p "$T/bad/existing-store"
printf 'canon_mode=ssh\ncanon_host=hubx\ncanon_path=%s\n' "$T/bad/existing-store" > "$CB/config"
: > "$SSHLOG"; bad index >/dev/null 2>&1
if grep -q '^ssh hubx ' "$SSHLOG" && [ ! -f "$T/bad/existing-store/index.jsonl" ]; then ok "config AA4: with mode=ssh the index goes to the host and does not write locally even if the folder exists"; else ko "config AA4: mode=ssh wrote locally or did not call ssh"; fi

# AA5: canon_git. Store inside a git repo that contains it: off (default) does not commit, auto does
GO="$T/gitoff"; mkdir -p "$GO/store"; git -C "$GO" init -q; git -C "$GO" config user.email t@t; git -C "$GO" config user.name t
go(){ AAENV STK_LOCAL="$GO/local" STK_CANON_PATH="$GO/store" XDG_CONFIG_HOME="$T/xdg-none" "$@"; }
go bash "$STK" note --allow-unknown --session aaaa0000-0000-0000-0000-0000000000a5 --kind intent "g" >/dev/null 2>&1
go bash "$STK" publish >/dev/null 2>&1; rc=$?
eq "config AA5: publish with the default canon_git exits 0" "$rc" "0"
eq "config AA5: canon_git default off -> no commit in the repo that contains the store" "$(git -C "$GO" rev-list --count HEAD 2>/dev/null || echo 0)" "0"
if [ -f "$GO/store/index.jsonl" ]; then ok "config AA5: the index is regenerated anyway"; else ko "config AA5: index skipped"; fi
go env STK_CANON_GIT=off bash "$STK" publish >/dev/null 2>&1
eq "config AA5: explicit canon_git=off, no commit" "$(git -C "$GO" rev-list --count HEAD 2>/dev/null || echo 0)" "0"
go env STK_CANON_GIT=auto bash "$STK" publish --no-push >/dev/null 2>&1
eq "config AA5: with canon_git=auto the commit is there" "$(git -C "$GO" rev-list --count HEAD 2>/dev/null || echo 0)" "1"
if go env STK_CANON_GIT=maybe bash "$STK" index >/dev/null 2>&1; then ko "config AA5: canon_git bogus accepted"; else ok "config AA5: canon_git bogus rejected"; fi

# AA6: known_nodes makes verifiable a primary that the index does not name
mkdir -p "$T/kn"; : > "$T/kn/empty.jsonl"
printf '## Node ownership\n- Primary: charlie (`/home/u/code/x`)\n- Secondaries: testnode (`/x`)\n' > "$T/kn/CLAUDE.md"
kn(){ AAENV STK_LOCAL="$T/cf" XDG_CONFIG_HOME="$1" bash "$STK" where --node testnode --cwd "$T/kn" --index "$T/kn/empty.jsonl" --naming-map "$T/kn/none.yaml"; }
J=$(kn "$T/xdg-cf")
eq "config AA6: known_nodes from the file -> known primary"   "$(echo "$J"|jq -r '.current.ownership.primary_known')" "true"
eq "config AA6: confidence high"                        "$(echo "$J"|jq -r '.candidates[0].confidence')" "high"
J=$(kn "$T/xdg-none")
eq "config AA6: without known_nodes -> primary not known"  "$(echo "$J"|jq -r '.current.ownership.primary_known')" "false"
J=$(AAENV STK_LOCAL="$T/cf" STK_KNOWN_NODES="charlie" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" where --node testnode --cwd "$T/kn" --index "$T/kn/empty.jsonl" --naming-map "$T/kn/none.yaml")
eq "config AA6: STK_KNOWN_NODES via env"                "$(echo "$J"|jq -r '.current.ownership.primary_known')" "true"

# AA7: remote_aliases is the allowlist of the pilots in merge.py (empty list = no pilot).
# merge.py is invoked directly, as the skill does: here the Python parser is measured.
RA="$T/ra"; mkdir -p "$RA"
SIDR=aaaa0000-0000-0000-0000-0000000000ca
cat > "$RA/manifest.jsonl" <<EOF
{"session_id":"$SIDR","encoded_project":"-ra","project":"ra","project_path":"/ra","git_branch":"main","started_at":"2026-06-07T08:00:00Z","last_activity_at":"2026-06-07T09:00:00Z","last_uuid":"u1","n_events":5,"forked_from":null,"pilot_candidates":["zulu","yankee"],"custom_title":"ra-x"}
EOF
cat > "$RA/dg.jsonl" <<EOF
{"session_id":"$SIDR","lang":"it","goal":"g","summary":"s","done":[],"open":[],"decisions":[],"internal_branches":[],"pilot_candidates":["zulu","yankee"],"proposed_status":"active","tags":[]}
EOF
pilots_of(){ $PY -c "import yaml,sys;d=yaml.safe_load(open(sys.argv[1]).read().split('---')[1]);print(','.join(p['node'] for p in d.get('pilots') or []))" "$RA/shard/-ra/$SIDR.md"; }
ra(){ AAENV STK_LOCAL="$RA" STK_NODE=testnode XDG_CONFIG_HOME="$1" "${@:2}" $PY "$H/merge.py" "$RA/dg.jsonl"; }
ra "$T/xdg-none" >/dev/null 2>&1
eq "config AA7: without remote_aliases no pilot" "$(pilots_of)" ""
rm -rf "$RA/shard"; ra "$T/xdg-cf" >/dev/null 2>&1   # remote_aliases = "zulu" in the file: yankee stays out
eq "config AA7: with remote_aliases=\"zulu\" (quotes) only zulu passes" "$(pilots_of)" "zulu"
rm -rf "$RA/shard"; ra "$T/xdg-cf" env STK_REMOTE_ALIASES= >/dev/null 2>&1
eq "config AA7: empty STK_REMOTE_ALIASES = absent, the file wins (python)" "$(pilots_of)" "zulu"
rm -rf "$RA/shard"; ra "$T/xdg-cf" env STK_REMOTE_ALIASES=yankee >/dev/null 2>&1
eq "config AA7: non-empty STK_REMOTE_ALIASES wins over the file (python)" "$(pilots_of)" "yankee"

# AA8: secondary with a remote canon: every command on the canon goes through the fake
# host and nothing is written locally
mkdir -p "$T/xdg-t2/session-tracker"
printf 'canon_mode = ssh\ncanon_host = hubx\ncanon_path = /srv/sessions\ncanon_git = auto\n' > "$T/xdg-t2/session-tracker/config"
t2(){ AAENV STK_LOCAL="$T/t2" XDG_CONFIG_HOME="$T/xdg-t2" bash "$STK" "$@"; }
: > "$SSHLOG"
t2 note --allow-unknown --session aaaa0000-0000-0000-0000-0000000000e2 --kind intent "t2" >/dev/null 2>&1
t2 sync publish >/dev/null 2>&1
if grep -q '^ssh hubx mkdir -p /srv/sessions/testnode$' "$SSHLOG"; then ok "config AA8: sync publish creates the node folder on the host"; else ko "config AA8: remote mkdir missing"; fi
if grep -q '^rsync -aI .*/t2/outgoing/ hubx:/srv/sessions/testnode/$' "$SSHLOG"; then ok "config AA8: sync publish rsync to the host"; else ko "config AA8: rsync to the host missing"; fi
: > "$SSHLOG"; t2 index >/dev/null 2>&1
if grep -q '^ssh hubx flock /srv/sessions/.stk.lock sh -c .*uv run .* stk - /srv/sessions$' "$SSHLOG"; then ok "config AA8: index runs on the host under lock"; else ko "config AA8: remote index missing: $(cat "$SSHLOG")"; fi
: > "$SSHLOG"; t2 publish --no-push >/dev/null 2>&1
if grep -q "^ssh hubx flock /srv/sessions/.stk.lock bash -s -- /srv/sessions .* 0$" "$SSHLOG"; then ok "config AA8: publish commits on the host (canon_git=auto) and --no-push reaches the host"; else ko "config AA8: remote commit missing or --no-push lost: $(cat "$SSHLOG")"; fi
: > "$SSHLOG"; t2 publish >/dev/null 2>&1
if grep -q "^ssh hubx flock /srv/sessions/.stk.lock bash -s -- /srv/sessions .* 1$" "$SSHLOG"; then ok "config AA8: without --no-push the host gets the push"; else ko "config AA8: push not requested from the host: $(cat "$SSHLOG")"; fi
: > "$SSHLOG"; AAENV STK_LOCAL="$T/t2" STK_CANON_GIT=off XDG_CONFIG_HOME="$T/xdg-t2" bash "$STK" publish >/dev/null 2>&1
if grep -q '^ssh hubx flock /srv/sessions/.stk.lock sh -c .*uv run' "$SSHLOG" && ! grep -q 'bash -s --' "$SSHLOG"; then ok "config AA8: canon_git=off in ssh: index on the host, no git"; else ko "config AA8: off in ssh touched git or skipped the index: $(cat "$SSHLOG")"; fi
# `~/` in canon_path with ssh stays literal: it is the HOST's home that must expand it
mkdir -p "$T/xdg-t3/session-tracker"; printf 'canon_mode = ssh\ncanon_host = hubx\ncanon_path = ~/sessions\n' > "$T/xdg-t3/session-tracker/config"
: > "$SSHLOG"; AAENV STK_LOCAL="$T/t3" XDG_CONFIG_HOME="$T/xdg-t3" bash "$STK" index >/dev/null 2>&1
if grep -q '^ssh hubx flock ~/sessions/.stk.lock sh -c .*uv run .* stk - ~/sessions$' "$SSHLOG"; then ok "config AA8: ~/ in canon_path with ssh is not expanded with the local home"; else ko "config AA8: ~/ expanded locally and sent to the host: $(cat "$SSHLOG")"; fi
: > "$SSHLOG"; t2 dashboard >/dev/null 2>&1
if grep -q '^ssh hubx sh -c .*uv run .* stk - /srv/sessions$' "$SSHLOG"; then ok "config AA8: dashboard runs on the host"; else ko "config AA8: remote dashboard missing"; fi
: > "$SSHLOG"; t2 sync pull >/dev/null 2>&1
if grep -qE '^rsync -ac --delete --exclude=/events/ --exclude=[*].tmp hubx:/srv/sessions/testnode/ .*/t2/canon/testnode/$' "$SSHLOG" && grep -q '^rsync -a --delete --exclude=.git --exclude=\*.jsonl.\*.tmp hubx:/srv/sessions/ ' "$SSHLOG"; then ok "config AA8: sync pull downloads the node slice and the mirror from the host"; else ko "config AA8: incomplete remote pull: $(cat "$SSHLOG")"; fi
if [ ! -e "$T/t2/store" ] && [ ! -e "/srv/sessions/testnode" ]; then ok "config AA8: in ssh no local store"; else ko "config AA8: local store created in ssh mode"; fi
OUTT=$(t2 dashboard --triage 2>&1)
if printf '%s' "$OUTT" | grep -q 'run first: stk sync pull'; then ok "config AA8: triage without a mirror recommends stk sync pull"; else ko "config AA8: triage in ssh recommends something else: $OUTT"; fi

echo "== AB: hook clauses and naming policy from the config (defaults off, warn, overlay, naming_map, kb_tiers) =="
# environment of the cases: no STK_HOOK_*/STK_NAMING_* inherited from the suite, own XDG per case
ABENV(){ env -u STK_HOOK_TRANSCRIPT_EXPIRY -u STK_HOOK_MEMORY_INDEX -u STK_HOOK_ASK_INTENT -u STK_HOOK_PLACEMENT -u STK_HOOK_PRIMARY_CHECK -u STK_HOOK_TMUX_TAB -u STK_NAMING_POLICY -u STK_NAMING_MAP -u STK_HOOK_EXTRA_CONTEXT_FILE -u STK_CANON_PATH -u STK_CANON_HOST -u STK_CANON_GIT -u TMUX_PANE "$@"; }
abhook(){ # <xdg> <sid> <source> [cwd]: additionalContext (empty if the hook emits nothing)
  printf '{"session_id":"%s","source":"%s","cwd":"%s"}' "$2" "$3" "${4:-/x/foo-repo}" | ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$1" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty'; }
mkdir -p "$T/ab" "$T/xdg-none"; cp "$STK_LOCAL/naming-map.yaml" "$T/ab/naming-map.yaml"
AB=bbbb0000-0000-0000-0000-0000000000
# AB1: zero-config at startup: no intent, placement, primary-check, tmux window; the name proposal stays (warn)
OUTB=$(abhook "$T/xdg-none" "${AB}01" startup)
if has "$OUTB" 'stk note'; then ko "hook AB1: zero-config asks for the intent"; else ok "hook AB1: zero-config does not ask for the intent"; fi
if has "$OUTB" 'stk where'; then ko "hook AB1: zero-config has the placement clause"; else ok "hook AB1: zero-config without placement"; fi
if has "$OUTB" 'primary-check'; then ko "hook AB1: zero-config has the primary-check clause"; else ok "hook AB1: zero-config without primary-check"; fi
if has "$OUTB" '/rename wip-' && has "$OUTB" 'row `foo-repo: foo`'; then ok "hook AB1: zero-config proposes the name with the context (naming_policy=warn)"; else ko "hook AB1: name proposal missing by default: $OUTB"; fi
if has "$OUTB" 'but accepts it (naming_policy=warn)'; then ok "hook AB1: the text says that close reports and accepts"; else ko "hook AB1: the text does not state the warn policy: $OUTB"; fi
if has "$OUTB" 'rejects a wrong subject or action'; then ko "hook AB1: the text says that close rejects (it is warn)"; else ok "hook AB1: the text does not promise a rejection"; fi
case "$OUTB" in "If the session title"*) ok "hook AB1: the context starts from the first clause that is on (no space or 'Finally')";; *) ko "hook AB1: the context starts badly: ${OUTB:0:40}";; esac
# AB1b: inside tmux by default the window is left alone (hook_tmux_tab=off), even if the fake says "never named"
OUTB=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AB}02" | ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-none" PATH="$T/ftmux:$PATH" FAKE_WIN="1 claude" TMUX_PANE="%1" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext')
if has "$OUTB" 'rename-window' || has "$OUTB" 'A new window'; then ko "hook AB1b: hook_tmux_tab=off but the window clause is there"; else ok "hook AB1b: hook_tmux_tab=off, no window clause inside tmux"; fi
# AB2: naming_policy=off from the file + everything off: at startup the hook emits nothing, at resume only the branch
mkdir -p "$T/xdg-off/session-tracker"; printf 'naming_policy = off\n' > "$T/xdg-off/session-tracker/config"
OUTB=$(abhook "$T/xdg-off" "${AB}03" startup)
eq "hook AB2: everything off at startup -> no injection" "$OUTB" ""
if grep -q "^.*	${AB:0:8}	startup	skip:nothing-to-inject$" "$T/ab/hook.log"; then ok "hook AB2: the log says skip:nothing-to-inject"; else ko "hook AB2: log without the decision: $(tail -1 "$T/ab/hook.log")"; fi
OUTB=$(abhook "$T/xdg-off" "${AB}04" resume)
if has "$OUTB" 'stk branch --register' && ! has "$OUTB" '/rename'; then ok "hook AB2: at resume only the branch clause (core) remains"; else ko "hook AB2: resume with everything off: $OUTB"; fi
case "$OUTB" in "Finally, if this session"*) ok "hook AB2: no leading space when it is the only clause";; *) ko "hook AB2: starts with: ${OUTB:0:30}";; esac
# AB3: keys from the file: intent on, placement on, policy error -> clauses present and rejection text
mkdir -p "$T/xdg-on/session-tracker"; printf 'hook_ask_intent = on\nhook_placement = on\nnaming_policy = error\n' > "$T/xdg-on/session-tracker/config"
OUTB=$(abhook "$T/xdg-on" "${AB}05" startup)
if has "$OUTB" "stk note --session ${AB}05 --allow-unknown --kind intent"; then ok "hook AB3: hook_ask_intent=on from the file"; else ko "hook AB3: intent missing: $OUTB"; fi
if has "$OUTB" 'stk where --current' && ! has "$OUTB" 'primary-check'; then ok "hook AB3: placement on, primary-check off"; else ko "hook AB3: wrong clauses: $OUTB"; fi
if has "$OUTB" 'rejects a wrong subject or action'; then ok "hook AB3: with error the text says that close rejects"; else ko "hook AB3: text for error missing"; fi
case "$OUTB" in "No intent recorded"*) ok "hook AB3: the intent opens the context";; *) ko "hook AB3: starts with: ${OUTB:0:30}";; esac
# AB3b: primary-check on by itself: the clause stands without the placement one
mkdir -p "$T/xdg-pc/session-tracker"; printf 'hook_primary_check = on\nnaming_policy = off\n' > "$T/xdg-pc/session-tracker/config"
OUTB=$(abhook "$T/xdg-pc" "${AB}06" startup)
if has "$OUTB" 'If stk where --current' && has "$OUTB" 'primary-check --current --human' && ! has "$OUTB" 'Then assess the placement'; then ok "hook AB3b: primary-check alone names stk where and does not depend on the placement"; else ko "hook AB3b: primary-check clause: $OUTB"; fi
# placement on without intent: the clause does not refer to an intent that nobody asks for
mkdir -p "$T/xdg-pl/session-tracker"; printf 'hook_placement = on\nnaming_policy = off\n' > "$T/xdg-pl/session-tracker/config"
OUTB=$(abhook "$T/xdg-pl" "${AB}14" startup)
case "$OUTB" in "Assess the placement: run stk where --current"*) ok "hook AB3c: placement without intent starts by itself, without 'after recording the intent'";; *) ko "hook AB3c: placement without intent: ${OUTB:0:80}";; esac
if has "$OUTB" "recording the intent"; then ko "hook AB3c: refers to the intent that is not asked for"; else ok "hook AB3c: no reference to the intent"; fi
# AB3d: the text is paid at every fresh session (issue 28): a limit on its length, without the path of the map, and
# the skill of the references named once, by the first clause that needs it
printf 'hook_ask_intent = on\nhook_placement = on\nhook_primary_check = on\nhook_tmux_tab = on\nnaming_policy = error\n' > "$T/xdg-on/session-tracker/config"
abfull(){ printf '{"session_id":"%s","source":"fork","cwd":"/x/foo-repo"}' "${AB}15" | ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$1" PATH="$T/ftmux:$PATH" FAKE_WIN="1 claude" TMUX_PANE="%1" bash "${2:-$STK}" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext' | sed "s|$T/ab/||g"; }
abskill(){ printf '%s' "$1" | grep -o 'session-tracker:stk' | grep -c .; }
OUTB=$(abfull "$T/xdg-on"); for r in 'stk note' '/rename wip-' 'rename-window' 'stk where --current' 'primary-check --current --human' 'branch --register --current' \
  'Ask only once' 'pass the same <name> to stk close --name' 'or taking the one in the title or in the record as conforming' 'cite in the proposal the map row applied' \
  'Only if it reports verdict=elsewhere with confidence medium or high' 'names a node other than this one in' ', once (ssh to the primary)'; do
  if has "$OUTB" "$r"; then ok "hook AB3d: the text keeps '$r'"; else ko "hook AB3d: every clause is on, but '$r' is missing"; fi; done
if [ "${#OUTB}" -le 2800 ]; then ok "hook AB3d: every clause on, ${#OUTB} characters (at most 2800)"; else ko "hook AB3d: every clause on, ${#OUTB} characters, more than 2800"; fi
eq "hook AB3d: the skill is named once" "$(abskill "$OUTB")" "1"
OUTB=$(abfull "$T/xdg-none"); if [ "${#OUTB}" -le 1350 ]; then ok "hook AB3d: default config, ${#OUTB} characters (at most 1350)"; else ko "hook AB3d: default config, ${#OUTB} characters, more than 1350"; fi
eq "hook AB3d: placement or primary check alone: the clause names the skill itself" "$(abskill "$(abfull "$T/xdg-pl")")$(abskill "$(abfull "$T/xdg-pc")")" "11"
mkdir -p "$T/mut-of/bin"; ln -s "$H" "$T/mut-of/helpers"; ln -s "$H/../references" "$T/mut-of/references"; sed 's/^\( *\)of=""$/\1:/; s/ of=""$//' "$STK" > "$T/mut-of/bin/stk"
eq "mutation AB3d: without emptying it every clause names the skill" "$(abskill "$(abfull "$T/xdg-on" "$T/mut-of/bin/stk")")" "3"
# AB4: value outside on|off -> counts as off, and the log says so; env wins over the file
mkdir -p "$T/xdg-typo/session-tracker"; printf 'hook_ask_intent = yes\nnaming_policy = off\n' > "$T/xdg-typo/session-tracker/config"
OUTB=$(abhook "$T/xdg-typo" "${AB}07" startup)
eq "hook AB4: hook_ask_intent=yes counts as off (no injection)" "$OUTB" ""
if grep -q 'warn:hook_ask_intent=yes invalid' "$T/ab/hook.log"; then ok "hook AB4: the log reports the invalid value"; else ko "hook AB4: typo not logged"; fi
OUTB=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AB}08" | ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-typo" STK_HOOK_ASK_INTENT=on bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if has "$OUTB" 'stk note'; then ok "hook AB4: STK_HOOK_ASK_INTENT=on wins over the file"; else ko "hook AB4: env does not win: $OUTB"; fi
mkdir -p "$T/xdg-ptypo/session-tracker"; printf 'naming_policy = strict\n' > "$T/xdg-ptypo/session-tracker/config"
OUTB=$(abhook "$T/xdg-ptypo" "${AB}09" startup)
if has "$OUTB" 'but accepts it (naming_policy=warn)' && grep -q 'warn:naming_policy=strict invalid' "$T/ab/hook.log"; then ok "hook AB4: naming_policy with a typo -> the hook counts it as warn and logs it"; else ko "hook AB4: naming_policy=strict in the hook: $OUTB"; fi
# AB5: hook_extra_context_file: text at the end; unreadable file -> the rest passes and the log says so
printf 'LOCAL RULE: answer in Piedmontese.\n' > "$T/extra.txt"
mkdir -p "$T/xdg-extra/session-tracker"; printf 'hook_ask_intent = on\nhook_extra_context_file = %s\n' "$T/extra.txt" > "$T/xdg-extra/session-tracker/config"
OUTB=$(abhook "$T/xdg-extra" "${AB}10" startup)
case "$OUTB" in "No intent"*"LOCAL RULE: answer in Piedmontese.") ok "hook AB5: the overlay text closes the context";; *) ko "hook AB5: overlay missing or out of place: ${OUTB: -60}";; esac
printf 'hook_ask_intent = on\nhook_extra_context_file = %s/missing.txt\n' "$T" > "$T/xdg-extra/session-tracker/config"
OUTB=$(abhook "$T/xdg-extra" "${AB}11" startup)
if has "$OUTB" 'stk note' && grep -q "warn:hook_extra_context_file=$T/missing.txt unreadable" "$T/ab/hook.log"; then ok "hook AB5: unreadable overlay, the rest passes and the log says so"; else ko "hook AB5: unreadable overlay: $OUTB / $(tail -1 "$T/ab/hook.log")"; fi
printf 'naming_policy = off\nhook_extra_context_file = ~/extra-home.txt\n' > "$T/xdg-extra/session-tracker/config"
mkdir -p "$T/abhome"; printf 'FROM HOME\n' > "$T/abhome/extra-home.txt"
OUTB=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AB}12" | ABENV HOME="$T/abhome" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-extra" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
eq "hook AB5: ~/ in hook_extra_context_file expanded; alone it is the whole context" "$OUTB" "FROM HOME"
# overlay of only spaces and newlines, alone: it is not a context, the hook emits nothing
printf '   \n\n' > "$T/abhome/extra-home.txt"
OUTB=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AB}13" | ABENV HOME="$T/abhome" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-extra" bash "$STK" hook 2>/dev/null)
eq "hook AB5: overlay of only spaces, alone -> no injection" "$OUTB" ""
if grep -q "^.*	${AB:0:8}	startup	skip:nothing-to-inject$" "$T/ab/hook.log"; then ok "hook AB5: the log says skip:nothing-to-inject here too"; else ko "hook AB5: log for the empty overlay: $(tail -1 "$T/ab/hook.log")"; fi
# AB6: close --name according to naming_policy (the sessions have cwd /x/foo-repo in the transcript: subject foo)
abclose(){ ABERR=$(ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$1" bash "$STK" close --session "$2" --status done "${@:3}" 2>&1 >/dev/null); }
EPB=$(mkw "${AB}21" /x/foo-repo)
if abclose "$T/xdg-none" "${AB}21" --name bar-thing-fix; then ok "close AB6: default warn, wrong subject accepted"; else ko "close AB6: default warn rejected: $ABERR"; fi
if has "$ABERR" "NOT compliant" && has "$ABERR" "foo-repo: foo" && has "$ABERR" "naming_policy=warn: accepted"; then ok "close AB6: warn reports the violated rule and says it accepts"; else ko "close AB6: warn message: $ABERR"; fi
eq "close AB6: warn writes the record with the name" "$(fmget "$T/ab/shard/$EPB/${AB}21.md" name)" "bar-thing-fix"
mkw "${AB}22" /x/foo-repo >/dev/null
if abclose "$T/xdg-none" "${AB}22" --name foo-thing-fix && has "$ABERR" "compliant (naming-map.yaml contexts: foo-repo: foo"; then ok "close AB6: warn, compliant name confirmed with the rule"; else ko "close AB6: compliant in warn: $ABERR"; fi
mkw "${AB}23" /x/foo-repo >/dev/null
if abclose "$T/xdg-off" "${AB}23" --name bar-thing-fix && has "$ABERR" "not checked (naming_policy=off)"; then ok "close AB6: off accepts and says it did not check"; else ko "close AB6: off: $ABERR"; fi
# AB6-inv: the record invariants (wip-, characters outside the lexicon) are refused with warn too:
# a closed record named wip-... contradicts its status, a name with spaces breaks the single
# spelling of the index. The subject and the action stay "report and accept" (AB6 above).
EPB7=$(mkw "${AB}64" /x/foo-repo)
if abclose "$T/xdg-none" "${AB}64" --name wip-foo-thing-fix; then ko "close AB6-inv: default warn ACCEPTED wip-"; else ok "close AB6-inv: default warn refuses wip-"; fi
if has "$ABERR" "starts with 'wip-'" && has "$ABERR" "refused with naming_policy=warn"; then ok "close AB6-inv: the refusal names the wip- rule and says warn refuses it too"; else ko "close AB6-inv: wip- message: $ABERR"; fi
if [ -e "$T/ab/shard/$EPB7/${AB}64.md" ]; then ko "close AB6-inv: record written despite the refusal"; else ok "close AB6-inv: no write on the wip- refusal"; fi
mkw "${AB}65" /x/foo-repo >/dev/null
if abclose "$T/xdg-none" "${AB}65" --name 'Foo Thing'; then ko "close AB6-inv: default warn ACCEPTED a name outside the lexicon"; else ok "close AB6-inv: default warn refuses a name outside the lexicon"; fi
if has "$ABERR" "outside the lexicon" && has "$ABERR" "refused with naming_policy=warn"; then ok "close AB6-inv: the refusal names the lexicon rule and says warn refuses it too"; else ko "close AB6-inv: lexicon message: $ABERR"; fi
if [ -e "$T/ab/shard/$EPB7/${AB}65.md" ]; then ko "close AB6-inv: record written despite the lexicon refusal"; else ok "close AB6-inv: no write on the lexicon refusal"; fi
mkw "${AB}66" /x/foo-repo >/dev/null
if abclose "$T/xdg-none" "${AB}66" --name wip-foo-thing-fix --force; then ko "close AB6-inv: --force PASSED wip-"; else ok "close AB6-inv: --force does not pass the invariant either"; fi
if has "$ABERR" "with --force too" && [ ! -e "$T/ab/shard/$EPB7/${AB}66.md" ]; then ok "close AB6-inv: the --force refusal says so and writes nothing"; else ko "close AB6-inv: --force refusal: $ABERR"; fi
if abclose "$T/xdg-none" "${AB}66" --name bar-thing-fix --force && has "$ABERR" "(naming_policy=warn: accepted)"; then ok "close AB6-inv: control, --force with a wrong subject under warn is accepted"; else ko "close AB6-inv: --force wrong subject: $ABERR"; fi
if abclose "$T/xdg-off" "${AB}66" --name wip-foo-thing-fix && has "$ABERR" "not checked (naming_policy=off)"; then ok "close AB6-inv: off does not check the invariant either"; else ko "close AB6-inv: off: $ABERR"; fi
# AB6-inv MUTATION: a copy of stk whose warn branch ignores `invariant` must ACCEPT wip- with warn,
# or the checks above measure something else; with error the mutant still refuses (control:
# the error path is not what AB6-inv measures).
mkdir -p "$T/mut-inv/bin" "$T/xdg-error/session-tracker"; ln -sfn "$(cd "$H" && pwd)" "$T/mut-inv/helpers"
printf 'naming_policy = error\n' > "$T/xdg-error/session-tracker/config"
sed 's/^\( *\)1:\*:true:\*)  die/\1never-matches)  die/' "$STK" > "$T/mut-inv/bin/stk"; chmod +x "$T/mut-inv/bin/stk"
if ! grep -q '1:\*:true:\*)' "$T/mut-inv/bin/stk" && grep -q 'never-matches)' "$T/mut-inv/bin/stk"; then ok "mutation AB6-inv: the copy ignores the invariant flag"; else ko "mutation AB6-inv: sed did not change the branch"; fi
abclose_mut(){ ABERR=$(ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$1" bash "$T/mut-inv/bin/stk" close --session "$2" --status done "${@:3}" 2>&1 >/dev/null); }
mkw "${AB}67" /x/foo-repo >/dev/null
if abclose_mut "$T/xdg-none" "${AB}67" --name wip-foo-thing-fix && has "$ABERR" "naming_policy=warn: accepted"; then ok "mutation AB6-inv: without the invariant branch warn accepts wip- (AB6-inv measures that branch)"; else ko "mutation AB6-inv: the mutant still refuses wip- with warn: AB6-inv does not measure the invariant branch: $ABERR"; fi
mkw "${AB}70" /x/foo-repo >/dev/null
if abclose_mut "$T/xdg-error" "${AB}70" --name wip-foo-thing-fix --force && has "$ABERR" "(--force: accepted)"; then ok "mutation AB6-inv: without the invariant branch --force passes wip- (the --force check measures that branch)"; else ko "mutation AB6-inv: the mutant still refuses wip- with --force: $ABERR"; fi
mkw "${AB}68" /x/foo-repo >/dev/null
if abclose_mut "$T/xdg-error" "${AB}68" --name wip-foo-thing-fix; then ko "mutation AB6-inv: control, the mutant ACCEPTS wip- with error"; else ok "mutation AB6-inv: control, with error the mutant still refuses wip-"; fi
mkw "${AB}69" /x/foo-repo >/dev/null
if abclose "$T/xdg-error" "${AB}69" --name wip-foo-thing-fix; then ko "close AB6-inv: error ACCEPTED wip-"; else ok "close AB6-inv: error refuses wip- (unchanged)"; fi
# error + --force: the conventions pass (W13), the invariants do not
EPB9=$(mkw "${AB}71" /x/foo-repo)
if abclose "$T/xdg-error" "${AB}71" --name wip-foo-thing-fix --force; then ko "close AB6-inv: error + --force ACCEPTED wip-"; else ok "close AB6-inv: error + --force still refuses wip-"; fi
if abclose "$T/xdg-error" "${AB}71" --name 'Foo Thing' --force; then ko "close AB6-inv: error + --force ACCEPTED a name outside the lexicon"; else ok "close AB6-inv: error + --force still refuses a name outside the lexicon"; fi
if [ ! -e "$T/ab/shard/$EPB9/${AB}71.md" ]; then ok "close AB6-inv: nothing written by the two forced refusals"; else ko "close AB6-inv: record written by a forced refusal"; fi
# error + map declared but missing + --force: the guard cannot run and --force writes the name unchecked, saying so
mkdir -p "$T/xdg-missing-err/session-tracker"; printf 'naming_policy = error\nnaming_map = %s/no-such-map.yaml\n' "$T" > "$T/xdg-missing-err/session-tracker/config"
mkw "${AB}72" /x/foo-repo >/dev/null
if abclose "$T/xdg-missing-err" "${AB}72" --name foo-thing-fix; then ko "close AB6-inv: error with a missing declared map ACCEPTED without --force"; else ok "close AB6-inv: error with a missing declared map stops without --force"; fi
if abclose "$T/xdg-missing-err" "${AB}72" --name foo-thing-fix --force && has "$ABERR" "(--force: name not checked)"; then ok "close AB6-inv: error with a missing declared map, --force writes the name unchecked and says so"; else ko "close AB6-inv: error + missing map + --force: $ABERR"; fi
# a stderr line from the helper's process (a python or uv warning) must not break the verdict:
# a wrapper uv that prints to stderr, then the real one. Mutant: a copy of stk that captures
# 2>&1 as before lets wip- through with warn (jq fails, invariant reads false).
mkdir -p "$T/uv-noisy"; printf '#!/usr/bin/env bash\necho "warning: a line on stderr" >&2\nexec "%s" "$@"\n' "$(command -v uv)" > "$T/uv-noisy/uv"; chmod +x "$T/uv-noisy/uv"
EPB10=$(mkw "${AB}73" /x/foo-repo)
ABERR=$(ABENV PATH="$T/uv-noisy:$PATH" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" close --session "${AB}73" --status done --name wip-foo-thing-fix 2>&1 >/dev/null); ABRC=$?
if [ "$ABRC" -ne 0 ] && has "$ABERR" "starts with 'wip-'" && [ ! -e "$T/ab/shard/$EPB10/${AB}73.md" ]; then ok "close AB6-inv: a stderr line from the helper does not break the verdict, wip- still refused"; else ko "close AB6-inv: noisy stderr: rc=$ABRC $ABERR"; fi
ABERR=$(ABENV PATH="$T/uv-noisy:$PATH" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" close --session "${AB}73" --status done --name foo-thing-fix 2>&1 >/dev/null); ABRC=$?
if [ "$ABRC" -eq 0 ] && has "$ABERR" "compliant (naming-map.yaml contexts: foo-repo: foo"; then ok "close AB6-inv: control, with the noisy uv a compliant name is accepted and the rule cited"; else ko "close AB6-inv: noisy stderr control: rc=$ABRC $ABERR"; fi
mkdir -p "$T/mut-err/bin"; ln -sfn "$(cd "$H" && pwd)" "$T/mut-err/helpers"
sed 's/ 2>"\$errf") \&\& grc=0/ 2>\&1) \&\& grc=0/' "$STK" > "$T/mut-err/bin/stk"; chmod +x "$T/mut-err/bin/stk"
if grep -q ' 2>&1) && grc=0' "$T/mut-err/bin/stk" && ! grep -q ' 2>"$errf") && grc=0' "$T/mut-err/bin/stk"; then ok "mutation AB6-inv: the copy captures stderr with the verdict again"; else ko "mutation AB6-inv: sed did not change the capture"; fi
mkw "${AB}74" /x/foo-repo >/dev/null
if ABENV PATH="$T/uv-noisy:$PATH" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-none" bash "$T/mut-err/bin/stk" close --session "${AB}74" --status done --name wip-foo-thing-fix >/dev/null 2>&1; then ok "mutation AB6-inv: with 2>&1 the noisy stderr lets wip- through (the check above measures the capture)"; else ko "mutation AB6-inv: the 2>&1 mutant still refuses wip- with the noisy uv"; fi
mkw "${AB}75" /x/foo-repo >/dev/null
if ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-none" bash "$T/mut-err/bin/stk" close --session "${AB}75" --status done --name wip-foo-thing-fix >/dev/null 2>&1; then ko "mutation AB6-inv: control, the 2>&1 mutant with a quiet uv ACCEPTED wip-"; else ok "mutation AB6-inv: control, with a quiet uv the 2>&1 mutant still refuses wip-"; fi
# BR (issue 29): stk branch gives the names of the trunk and of the child the verdicts of close --name, under each policy.
# brrun <policy folder> <command and flag> <name> [--force]: exit code, record written or not, message without command and flag
mkdir -p "$T/br"; cp "$STK_LOCAL/naming-map.yaml" "$T/br/"; BRMD="$T/br/shard/$(mkw "${AB}br" /x/foo-repo)/${AB}br.md"
brrun(){ local p="$1" how="$2" n="$3" sid="${AB}br" rc=0 e; shift 3; rm -rf "$T/br/shard"
  case "$how" in close) set -- close --session "$sid" --name "$n" "$@";; trunk) set -- branch --session "$sid" --name "$n" "$@";; child) set -- branch --session "$sid" --child "$n" "$@";; esac
  e=$(ABENV STK_LOCAL="$T/br" XDG_CONFIG_HOME="$T/$p" bash "${BRSTK:-$STK}" "$@" 2>&1 >"$T/br/out") || rc=$?
  printf '%s %s %s\n' "$rc" "$(if [ -e "$BRMD" ]; then echo written; else echo nothing; fi)" "$(printf '%s' "$e" | sed -E 's/(close|branch): /X: /; s/--(name|child) /F /')"; }
brsame(){ local c t; c=$(brrun "$1" close "${@:2}"); t=$(brrun "$1" trunk "${@:2}"); if [ "$c" = "$t" ]; then ok "branch BR1: --name '$2' has the verdict of close (${*:1:1}${3:+ $3}: ${c:0:9})"; else ko "branch BR1: --name '$2' ($1 ${3:-}): close [$c] branch [$t]"; fi
  [[ "$2" != wip-* ]] || return 0; t=$(brrun "$1" child "${@:2}"); if [ "$c" = "$t" ]; then ok "branch BR1: and so has --child '$2'"; else ko "branch BR1: --child '$2' ($1 ${3:-}): close [$c] branch [$t]"; fi; }
for BRP in xdg-none xdg-error; do for BRX in foo-thing-fix bar-thing-fix foo-thing-thing wip-foo-thing-fix 'Foo Thing'; do brsame "$BRP" "$BRX"; done; done
for BRX in bar-thing-fix wip-foo-thing-fix 'Foo Thing'; do brsame xdg-error "$BRX" --force; done
brsame xdg-off bar-thing-fix
# the verdicts themselves, so that two equal and wrong ones do not pass
case "$(brrun xdg-error trunk bar-thing-fix)" in "1 nothing "*"refused"*) ok "branch BR2: error refuses a trunk with the wrong subject and writes nothing";; *) ko "branch BR2: error, wrong subject accepted";; esac
case "$(brrun xdg-none trunk wip-foo-thing-fix)" in "1 nothing "*"starts with 'wip-'"*) ok "branch BR2: warn refuses a trunk with wip- and writes nothing";; *) ko "branch BR2: warn, wip- accepted";; esac
case "$(brrun xdg-none trunk bar-thing-fix)" in "0 written "*"NOT compliant"*) ok "branch BR2: warn reports the wrong subject and writes";; *) ko "branch BR2: warn, wrong subject";; esac
# the child: checked without its wip-, proposed with it, a distill recognized from the name
brline(){ grep '^  /branch ' "$T/br/out"; }
case "$(brrun xdg-error child wip-foo-thing-fix)" in "0 written "*"name 'foo-thing-fix' compliant"*) eq "branch BR3: --child with its wip- passes, and is proposed with one" "$(brline)" "  /branch wip-foo-thing-fix";; *) ko "branch BR3: --child wip- refused";; esac
case "$(brrun xdg-error child foo-thing-fix)" in "0 "*) eq "branch BR3: --child without wip- is proposed with it" "$(brline)" "  /branch wip-foo-thing-fix";; *) ko "branch BR3: --child refused";; esac
case "$(brrun xdg-error child wip-wip-foo-thing-fix)" in "1 nothing "*) ok "branch BR3: one wip- only";; *) ko "branch BR3: --child with two wip- accepted";; esac
case "$(brrun xdg-error child foo-thing-fix-bot-distill-2026-12-28)" in "0 "*) ok "branch BR3: the name of a distill passes, branch has no --class";; *) ko "branch BR3: distill refused";; esac
case "$(brrun xdg-error child foo-thing-fix-distill)-$(brrun xdg-error child foo-thing-2026-12-28)" in "0 "*"-1 "*) ok "branch BR3: control, only the suffix of a distill gives its class";; *) ko "branch BR3: distill control";; esac
brrun xdg-off child wip-Any >/dev/null; eq "branch BR3: off, the child is proposed as given" "$(brline)" "  /branch wip-Any"
# mutations: a branch without each of the two calls accepts the name, one that does not strip refuses wip-
brmut(){ mkdir -p "$T/br/mut/bin"; ln -sfn "$(cd "$H" && pwd)" "$T/br/mut/helpers"; sed "$1" "$STK" > "$T/br/mut/bin/stk"; if cmp -s "$STK" "$T/br/mut/bin/stk"; then ko "mutation BR: sed changed nothing"; fi; BRSTK="$T/br/mut/bin/stk"; }
brmut '/_name_guard branch --name/d'; case "$(brrun xdg-error trunk bar-thing-fix)$(brrun xdg-error child bar-thing-fix)" in "0 "*"1 nothing"*) ok "mutation BR: without the call on --name the trunk passes, the child does not";; *) ko "mutation BR: call on --name";; esac
brmut '/_name_guard branch --child/d'; case "$(brrun xdg-error child bar-thing-fix)$(brrun xdg-error trunk bar-thing-fix)" in "0 "*"1 nothing"*) ok "mutation BR: without the call on --child the child passes, the trunk does not";; *) ko "mutation BR: call on --child";; esac
unset BRSTK
# AB6-inv, map declared but missing: the guard "cannot run" (exit 2) and warn writes the name
# unchecked, but the invariants need no map: wip- is still refused, a compliant name still passes
# as "not checked". Mutant: a naming.py whose main() skips the early invariant check lets wip-
# through with warn (the test measures that call, not the one inside check_name).
mkdir -p "$T/xdg-missing/session-tracker"; printf 'naming_policy = warn\nnaming_map = %s/no-such-map.yaml\n' "$T" > "$T/xdg-missing/session-tracker/config"
EPB8=$(mkw "${AB}60" /x/foo-repo)
if abclose "$T/xdg-missing" "${AB}60" --name wip-foo-thing-fix; then ko "close AB6-inv: warn with a missing declared map ACCEPTED wip-"; else ok "close AB6-inv: warn with a missing declared map still refuses wip-"; fi
if has "$ABERR" "starts with 'wip-'" && [ ! -e "$T/ab/shard/$EPB8/${AB}60.md" ]; then ok "close AB6-inv: the refusal names the wip- rule and nothing is written"; else ko "close AB6-inv: missing map + wip-: $ABERR"; fi
mkw "${AB}61" /x/foo-repo >/dev/null
if abclose "$T/xdg-missing" "${AB}61" --name foo-thing-fix && has "$ABERR" "naming guard not runnable (exit 2)" && has "$ABERR" "name not checked"; then ok "close AB6-inv: control, with the map missing a lexicon-clean name is accepted as not checked"; else ko "close AB6-inv: missing map control: $ABERR"; fi
mkdir -p "$T/mut-nm/bin" "$T/mut-nm/helpers"; cp "$STK" "$T/mut-nm/bin/stk"; chmod +x "$T/mut-nm/bin/stk"
ln -sfn "$(cd "$H/../references" && pwd)" "$T/mut-nm/references"   # naming.md is read relative to helpers/
for hf in "$H"/*.py; do ln -sfn "$hf" "$T/mut-nm/helpers/$(basename "$hf")"; done
sed 's/^    inv = check_invariants(a.name, \[\])$/    inv = None/' "$H/naming.py" > "$T/mut-nm/helpers/naming.py.tmp" && rm -f "$T/mut-nm/helpers/naming.py" && mv "$T/mut-nm/helpers/naming.py.tmp" "$T/mut-nm/helpers/naming.py"
if ! grep -q 'inv = check_invariants(a.name, \[\])' "$T/mut-nm/helpers/naming.py" && grep -q '^    inv = None$' "$T/mut-nm/helpers/naming.py"; then ok "mutation AB6-inv: the naming.py copy skips the early invariant check"; else ko "mutation AB6-inv: sed did not change main()"; fi
abclose_nm(){ ABERR=$(ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$1" bash "$T/mut-nm/bin/stk" close --session "$2" --status done "${@:3}" 2>&1 >/dev/null); }
mkw "${AB}62" /x/foo-repo >/dev/null
if abclose_nm "$T/xdg-missing" "${AB}62" --name wip-foo-thing-fix && has "$ABERR" "name not checked"; then ok "mutation AB6-inv: without the early check a missing map lets wip- through (the test measures it)"; else ko "mutation AB6-inv: the mutant still refuses wip- with the map missing: $ABERR"; fi
mkw "${AB}63" /x/foo-repo >/dev/null
if abclose_nm "$T/xdg-none" "${AB}63" --name wip-foo-thing-fix; then ko "mutation AB6-inv: control, the mutant with the map present ACCEPTED wip-"; else ok "mutation AB6-inv: control, with the map present the mutant still refuses wip- (check_name)"; fi

mkw "${AB}24" /x/foo-repo >/dev/null
if abclose "$T/xdg-on" "${AB}24" --name bar-thing-fix; then ko "close AB6: error from the file ACCEPTS the wrong subject"; else ok "close AB6: error from the file rejects (control: the same call that warn accepts)"; fi
if [ -e "$T/ab/shard/$EPB/${AB}24.md" ]; then ko "close AB6: error wrote the record"; else ok "close AB6: error does not write"; fi
mkw "${AB}25" /x/foo-repo >/dev/null
if abclose "$T/xdg-ptypo" "${AB}25" --name foo-thing-fix; then ko "close AB6: naming_policy with a typo passes in close"; else ok "close AB6: naming_policy with a typo stops the close"; fi
if has "$ABERR" "invalid naming_policy 'strict'"; then ok "close AB6: the rejection names the value and the choices"; else ko "close AB6: message for the typo: $ABERR"; fi
if [ -e "$T/ab/shard/$EPB/${AB}25.md" ]; then ko "close AB6: record written with a broken config"; else ok "close AB6: broken config, no write"; fi
mkw "${AB}26" /x/foo-repo >/dev/null
if abclose "$T/xdg-ptypo" "${AB}26" --name foo-thing-fix --force && [ -e "$T/ab/shard/$EPB/${AB}26.md" ]; then ok "close AB6: --force passes even with a broken naming_policy"; else ko "close AB6: --force with a broken config: $ABERR"; fi
# warn with a guard that is not runnable (malformed map): reports and accepts; with error it stops
mkdir -p "$T/xdg-badmap/session-tracker"; printf 'contexts: [a, b\n' > "$T/ab-bad.yaml"
printf 'naming_map = %s\n' "$T/ab-bad.yaml" > "$T/xdg-badmap/session-tracker/config"
mkw "${AB}27" /x/foo-repo >/dev/null
if abclose "$T/xdg-badmap" "${AB}27" --name foo-thing-fix && has "$ABERR" "not runnable" && has "$ABERR" "name not checked"; then ok "close AB6: warn with a malformed map reports and accepts"; else ko "close AB6: warn with a malformed map: $ABERR"; fi
mkw "${AB}28" /x/foo-repo >/dev/null
if ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-badmap" STK_NAMING_POLICY=error bash "$STK" close --session "${AB}28" --status done --name foo-thing-fix >/dev/null 2>&1; then ko "close AB6: error with a malformed map PASSES"; else ok "close AB6: error with a malformed map stops (control of warn)"; fi
# AB7: naming_map from the file and from the env: hook and close read it; sync pull copies the canon's map there
mkdir -p "$T/xdg-map/session-tracker" "$T/abmaps"; printf 'contexts:\n  qq-repo: qq\n' > "$T/abmaps/custom.yaml"
printf 'naming_map = %s/abmaps/custom.yaml\nnaming_policy = error\n' "$T" > "$T/xdg-map/session-tracker/config"
OUTB=$(abhook "$T/xdg-map" "${AB}31" startup /x/qq-repo)
if has "$OUTB" 'row `qq-repo: qq`' && has "$OUTB" "$T/abmaps/custom.yaml"; then ok "hook AB7: the naming_map map is the one resolved and cited"; else ko "hook AB7: custom map not used: $OUTB"; fi
mkw "${AB}32" /x/qq-repo >/dev/null
if abclose "$T/xdg-map" "${AB}32" --name zz-thing-fix; then ko "close AB7: the guard does not read naming_map (zz accepted)"; else ok "close AB7: the guard reads naming_map (zz rejected on qq-repo)"; fi
if abclose "$T/xdg-map" "${AB}32" --name qq-thing-fix; then ok "close AB7: subject of the custom map accepted"; else ko "close AB7: qq rejected: $ABERR"; fi
# where without --naming-map reads the naming_map map (the subject comes from the custom map)
eq "where AB7: default --naming-map = naming_map of the config" "$(ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-map" bash "$STK" where --node testnode --cwd /x/qq-repo --index "$T/kn/empty.jsonl" | jq -r .current.subject)" "qq"
printf 'contexts:\n  qq-repo: ee\n' > "$T/abmaps/env.yaml"
mkw "${AB}33" /x/qq-repo >/dev/null
if ABENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-map" STK_NAMING_MAP="$T/abmaps/env.yaml" bash "$STK" close --session "${AB}33" --status done --name ee-thing-fix >/dev/null 2>&1; then ok "close AB7: STK_NAMING_MAP wins over the file"; else ko "close AB7: env does not win over the file"; fi
mkdir -p "$T/abstore"; printf 'contexts:\n  pulled: yes\n' > "$T/abstore/naming-map.yaml"
printf 'naming_map = ~/maps/pulled.yaml\ncanon_path = %s/abstore\n' "$T" > "$T/xdg-map/session-tracker/config"
ABENV HOME="$T/abhome" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-map" bash "$STK" sync pull >/dev/null 2>&1
if cmp -s "$T/abstore/naming-map.yaml" "$T/abhome/maps/pulled.yaml"; then ok "sync AB7: pull copies the canon's map into naming_map (~/ expanded, folder created)"; else ko "sync AB7: map not copied into naming_map"; fi
if cmp -s "$STK_LOCAL/naming-map.yaml" "$T/ab/naming-map.yaml"; then ok "sync AB7: the default path was not touched"; else ko "sync AB7: pull also wrote into the default"; fi
# ssh: the host's map goes into the naming_map path (fake rsync, measured on the log)
printf 'canon_mode = ssh\ncanon_host = hubx\ncanon_path = /srv/s\nnaming_map = %s/abmaps/ssh.yaml\n' "$T" > "$T/xdg-map/session-tracker/config"
: > "$SSHLOG"; AAENV STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-map" bash "$STK" sync pull >/dev/null 2>&1
if grep -q "^rsync -a hubx:/srv/s/naming-map.yaml $T/abmaps/ssh.yaml$" "$SSHLOG"; then ok "sync AB7: in ssh the host's map goes into naming_map"; else ko "sync AB7: destination of the map in ssh: $(grep naming-map "$SSHLOG")"; fi
PARB=$(ABENV HOME="$T/abhome" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-none" bash -c 'source "$1"; printf "%s|%s|%s|%s" "$STK_NAMING_MAP" "$STK_NAMING_POLICY" "$STK_HOOK_ASK_INTENT" "$STK_HOOK_EXTRA_CONTEXT_FILE"' _ "$CFGBLOCK")
PARP=$(ABENV HOME="$T/abhome" STK_LOCAL="$T/ab" XDG_CONFIG_HOME="$T/xdg-none" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; c=config.load(); print('|'.join([c['naming_map'], c['naming_policy'], c['hook_ask_intent'], c['hook_extra_context_file']]), end='')" "$H" 2>&1)
eq "config AB7: default bash = <data_dir>/naming-map.yaml|warn|off|(empty)" "$PARB" "$T/ab/naming-map.yaml|warn|off|"
eq "config AB7: bash/python parity on the new defaults" "$PARP" "$PARB"
PARP=$(ABENV HOME="$T/abhome" XDG_CONFIG_HOME="$T/xdg-extra" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; c=config.load(); print(c['hook_extra_context_file'], c['naming_policy'], end='')" "$H" 2>&1)
eq "config AB7: python expands ~/ in hook_extra_context_file and reads naming_policy from the file" "$PARP" "$T/abhome/extra-home.txt off"
mkdir -p "$T/xdg-tm/session-tracker"; printf 'naming_map = ~/maps/m.yaml\n' > "$T/xdg-tm/session-tracker/config"
PARP=$(ABENV HOME="$T/abhome" XDG_CONFIG_HOME="$T/xdg-tm" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; print(config.load()['naming_map'], end='')" "$H" 2>&1)
PARB=$(ABENV HOME="$T/abhome" XDG_CONFIG_HOME="$T/xdg-tm" bash -c 'source "$1"; printf "%s" "$STK_NAMING_MAP"' _ "$CFGBLOCK")
eq "config AB7: ~/ in naming_map expanded the same way in python and bash" "$PARP|$PARB" "$T/abhome/maps/m.yaml|$T/abhome/maps/m.yaml"
# AB8: kb_tiers from the map: without the section the kb-tier branch does not fire; malformed -> guard not runnable
printf 'contexts: {}\n' > "$T/notiers.yaml"
eq "naming AB8: map without kb_tiers -> wiki/alpha/x is not kb-tier" "$($PY "$H/naming.py" context --cwd /h/wiki/alpha/x --naming-map "$T/notiers.yaml" | jq -r .kind)" "unknown"
eq "naming AB8: kb_tiers declared -> kb-tier (suite fixture)" "$($PY "$H/naming.py" context --cwd /h/wiki/alpha/x --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r '"\(.kind) \(.subject)"')" "kb-tier wk-al-x"
eq "naming AB8: folder not declared in the same map -> unknown" "$($PY "$H/naming.py" context --cwd /h/wiki/beta/x --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .kind)" "unknown"
OUTB=$($PY "$H/naming.py" context --text --cwd /h/wiki/alpha/x --naming-map "$STK_LOCAL/naming-map.yaml")
if has "$OUTB" 'kb_tiers: alpha: al'; then ok "naming AB8: the text cites the applied kb_tiers row"; else ko "naming AB8: kb_tiers row not cited: $OUTB"; fi
# three-level path under the tier: the area is the folder under the tier, not the deepest one, and the text says the same as the subject
eq "naming AB8: area = folder under the tier (not the deepest level)" "$($PY "$H/naming.py" context --cwd /h/wiki/alpha/area1/deep2 --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r '"\(.subject) \(.theme_hint)"')" "wk-al-area1 deep2"
OUTB=$($PY "$H/naming.py" context --text --cwd /h/wiki/alpha/area1/deep2 --naming-map "$STK_LOCAL/naming-map.yaml")
if has "$OUTB" '(here `area1`;' && ! has "$OUTB" 'here `deep2`'; then ok "naming AB8: the hook's text cites the subject's area, not the deep level"; else ko "naming AB8: text on the area: $OUTB"; fi
# exit 2 alone is not enough: a crash also exits 2. The reason must name kb_tiers (it measures the validation)
printf 'kb_tiers: [alpha]\n' > "$T/badtiers.yaml"
OUTB=$($PY "$H/naming.py" check --cwd /h/wiki/alpha/x --name wk-al-x-fix --naming-map "$T/badtiers.yaml" 2>/dev/null); RC=$?
eq "naming AB8: kb_tiers non-mapping -> exit 2" "$RC" "2"
if has "$OUTB" '`kb_tiers` is not a mapping'; then ok "naming AB8: the reason names kb_tiers (not a crash)"; else ko "naming AB8: exit 2 by another route: $OUTB"; fi
printf 'kb_tiers:\n  alpha: "A-1"\n' > "$T/badtiers2.yaml"
OUTB=$($PY "$H/naming.py" check --cwd /h/wiki/alpha/x --name wk-al-x-fix --naming-map "$T/badtiers2.yaml" 2>/dev/null); RC=$?
eq "naming AB8: kb_tiers token outside the lexicon -> exit 2" "$RC" "2"
if has "$OUTB" '`kb_tiers` is not a mapping'; then ok "naming AB8: here too the reason names kb_tiers"; else ko "naming AB8: exit 2 by another route: $OUTB"; fi

echo "== AC: pilot_commands in scan, relative paths, naming_map declared but missing, stk doctor, stk init =="
AC=cccc0000-0000-0000-0000-0000000000
# AC1: scan reads the pilot candidates from the commands listed in pilot_commands; empty list (default) = [] even with -u in the transcript
mkdir -p "$T/ac-claude/projects/-ac" "$T/ac-scan" "$T/xdg-ac-pilot/session-tracker"
printf '{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/ac","uuid":"u1","message":"pilotctl -u pilot-a send; pilotctl --user pilot-b read; other -u nope"}\n' > "$T/ac-claude/projects/-ac/${AC}01.jsonl"
acscan(){ ABENV STK_LOCAL="$T/ac-scan" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$1" "${@:2}" bash "$STK" scan --all 2>/dev/null | jq -c '.pilot_candidates'; }
eq "scan AC1: empty pilot_commands (default) -> no candidate even with -u in the transcript" "$(acscan "$T/xdg-none")" "[]"
printf 'pilot_commands = pilotctl\n' > "$T/xdg-ac-pilot/session-tracker/config"
eq "scan AC1: pilot_commands from the file -> alias after -u and --user, of that command only" "$(acscan "$T/xdg-ac-pilot")" '["pilot-a","pilot-b"]'
eq "scan AC1: STK_PILOT_COMMANDS wins over the file (comma list)" "$(acscan "$T/xdg-ac-pilot" STK_PILOT_COMMANDS="other, pilotctl")" '["nope","pilot-a","pilot-b"]'
ERRC=$(ABENV STK_LOCAL="$T/ac-scan" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_PILOT_COMMANDS="pilot ctl!" bash "$STK" scan --all 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$ERRC" "invalid name 'ctl!'"; then ok "scan AC1: invalid name in pilot_commands stops scan and names it"; else ko "scan AC1: invalid name: rc=$RC $ERRC"; fi
PARP=$(ABENV XDG_CONFIG_HOME="$T/xdg-ac-pilot" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; print(','.join(config.load()['pilot_commands']), end='')" "$H" 2>&1)
eq "config AC1: python reads pilot_commands as a list" "$PARP" "pilotctl"
# a `*` in the list must not become the files of the current folder; a name is a whole word, not the tail of another
mkdir -p "$T/ac-cwd"; touch "$T/ac-cwd/leak"
OUTC=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="$T/ac-scan" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_PILOT_COMMANDS='*' bash "$STK" scan --all 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$OUTC" "invalid name '*'"; then ok "scan AC1: pilot_commands='*' is an invalid name, not the files of the folder"; else ko "scan AC1: glob in pilot_commands: rc=$RC $OUTC"; fi
printf '{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/ac","uuid":"u1","message":"xpilotctl -u zz; /opt/bin/pilotctl -u yy; a\\npilotctl -u nl; b\\tother -u tab"}\n' > "$T/ac-claude/projects/-ac/${AC}02.jsonl"
eq "scan AC1: the command name is a whole word (xpilotctl no, /opt/bin/pilotctl yes), and it holds after an encoded newline" "$(acscan "$T/xdg-ac-pilot" | tail -1)" '["nl","yy"]'
# separators like split_list in python: tab, double commas, spaces; the lexicon also holds in a UTF-8 locale (where bash's [A-Za-z] accepts accented letters)
printf 'pilot_commands = pilotctl\tother,,  \n' > "$T/xdg-ac-pilot/session-tracker/config"
eq "scan AC1: tabs and double commas in the list separate as in python" "$(acscan "$T/xdg-ac-pilot" | tail -1)" '["nl","tab","yy"]'
PARP=$(ABENV XDG_CONFIG_HOME="$T/xdg-ac-pilot" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; print(','.join(config.load()['pilot_commands']), end='')" "$H" 2>&1)
eq "config AC1: python reads the same list (tabs, double commas)" "$PARP" "pilotctl,other"
printf 'pilot_commands = pilotctl\n' > "$T/xdg-ac-pilot/session-tracker/config"
ERRC=$(ABENV LC_ALL=en_US.UTF-8 STK_LOCAL="$T/ac-scan" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_PILOT_COMMANDS="$(printf 'pilot\xc3\xa8')" bash "$STK" scan --all 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$ERRC" "invalid name"; then ok "scan AC1: a name with an accented letter is rejected even in a UTF-8 locale"; else ko "scan AC1: accented letter in UTF-8 accepted: rc=$RC $ERRC"; fi
ACOUT=$(ABENV LC_ALL=en_US.UTF-8 XDG_CONFIG_HOME="$T/xdg-ac-init5" bash "$STK" init --node "$(printf 'pilot\xc3\xa8')" 2>&1); RC=$?
if [ "$RC" -ne 0 ] && has "$ACOUT" "is not a slug" && [ ! -e "$T/xdg-ac-init5/session-tracker/config" ]; then ok "init AC5: slug with an accented letter rejected even in a UTF-8 locale"; else ko "init AC5: accented letter in UTF-8: rc=$RC $ACOUT"; fi

# AC2: relative paths in the config: sync pull and close stop, no copy of the map in the current folder
mkdir -p "$T/xdg-ac-rel/session-tracker" "$T/ac-store" "$T/ac-cwd" "$T/ac-rel"
cp "$STK_LOCAL/naming-map.yaml" "$T/ac-store/naming-map.yaml"
printf 'canon_path = %s/ac-store\nnaming_map = rel-map.yaml\n' "$T" > "$T/xdg-ac-rel/session-tracker/config"
ERRC=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$STK" sync pull 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$ERRC" "naming_map=rel-map.yaml relative"; then ok "sync AC2: relative naming_map stops sync pull and names the key"; else ko "sync AC2: pull with a relative naming_map: rc=$RC $ERRC"; fi
if [ -e "$T/ac-cwd/rel-map.yaml" ]; then ko "sync AC2: the map ended up in the current folder"; else ok "sync AC2: no copy of the map in the current folder"; fi
# control: with the absolute path the same pull copies the map
printf 'canon_path = %s/ac-store\nnaming_map = %s/ac-rel/maps/abs.yaml\n' "$T" "$T" > "$T/xdg-ac-rel/session-tracker/config"
(cd "$T/ac-cwd" && ABENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$STK" sync pull >/dev/null 2>&1)
if cmp -s "$T/ac-store/naming-map.yaml" "$T/ac-rel/maps/abs.yaml"; then ok "sync AC2: control, with an absolute naming_map the same pull copies the map"; else ko "sync AC2: control fell, absolute map not copied"; fi
# close: every relative path stops before writing (also the ones close does not use: it is the config that is broken)
acclose(){ ACERR=$(ABENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$1" bash "$STK" close --session "$2" --status done "${@:3}" 2>&1 >/dev/null); }
EPC=$(mkw "${AC}11" /x/foo-repo)
for kv in "naming_map = rel-map.yaml" "hook_extra_context_file = rel.txt" "canon_path = rel-store"; do
    printf '%s\n' "$kv" > "$T/xdg-ac-rel/session-tracker/config"
    if acclose "$T/xdg-ac-rel" "${AC}11" --name foo-thing-fix; then ko "close AC2: '$kv' accepted"; else ok "close AC2: '$kv' stops the close"; fi
    if has "$ACERR" "${kv%% *}=${kv##* } relative"; then ok "close AC2: the message names ${kv%% *}"; else ko "close AC2: message for '$kv': $ACERR"; fi
done
if [ -e "$T/ac-rel/shard/$EPC/${AC}11.md" ]; then ko "close AC2: with a relative path the record was written"; else ok "close AC2: no write with a relative path"; fi
ACERR=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="rel-data" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" close --session "${AC}11" --status done 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$ACERR" "data_dir=rel-data relative"; then ok "close AC2: relative data_dir (STK_LOCAL) stops the close"; else ko "close AC2: relative data_dir: rc=$RC $ACERR"; fi
if [ -e "$T/ac-cwd/rel-data" ]; then ko "close AC2: close created rel-data in the current folder"; else ok "close AC2: no rel-data folder created"; fi
# note (and the other writers) stop like close; the hook creates nothing in the current folder and its warn goes to stderr
ACERR=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="rel-data" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" note --session "${AC}11" --kind present "x" 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$ACERR" "data_dir=rel-data relative" && [ ! -e "$T/ac-cwd/rel-data" ]; then ok "note AC2: relative data_dir stops note without creating anything"; else ko "note AC2: relative data_dir: rc=$RC $ACERR"; fi
ACERR=$(cd "$T/ac-cwd" && printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AC}13" | ABENV STK_LOCAL="rel-data" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" hook 2>&1 >/dev/null)
if [ ! -e "$T/ac-cwd/rel-data" ] && has "$ACERR" "warn:data_dir=rel-data relative"; then ok "hook AC2: relative data_dir, the hook does not create the folder and the warn goes to stderr"; else ko "hook AC2: relative data_dir: $(ls "$T/ac-cwd") / $ACERR"; fi
# relative overlay: the file in the current folder does NOT enter the context
printf 'TEXT-FROM-THE-CURRENT-REPO\n' > "$T/ac-cwd/overlay.txt"; printf 'hook_extra_context_file = overlay.txt\n' > "$T/xdg-ac-rel/session-tracker/config"
OUTC=$(cd "$T/ac-cwd" && printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AC}14" | ABENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if has "$OUTC" "/rename wip-" && ! has "$OUTC" "TEXT-FROM-THE-CURRENT-REPO"; then ok "hook AC2: relative hook_extra_context_file is not read from the current folder"; else ko "hook AC2: relative overlay injected: $OUTC"; fi
# every other writer and primary-check: with a relative data_dir they stop without creating the folder
printf '## Node ownership\n- Primary: elsewhere (`/p`)\n- Secondaries: none\n' > "$T/ac-cwd/CLAUDE.local.md"; git -C "$T/ac-cwd" init -q 2>/dev/null
for sub in "sync pull" "sync publish" "publish" "index" "link --pilot ${AC}11 --piloted n:s" "branch --session ${AC}11 --name a-b-fix --child c" "hygiene" "primary-check --cwd $T/ac-cwd --node testnode"; do
    ACERR=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="rel-data" XDG_CONFIG_HOME="$T/xdg-none" STK_PRIMARY_CHECK_TTL=0 bash "$STK" $sub 2>&1 >/dev/null); RC=$?
    if [ "$RC" -ne 0 ] && has "$ACERR" "data_dir=rel-data relative" && [ ! -e "$T/ac-cwd/rel-data" ]; then ok "AC2: '${sub%% *}' with a relative data_dir stops and creates nothing"; else ko "AC2: '${sub%% *}' with a relative data_dir: rc=$RC $(ls "$T/ac-cwd" | tr '\n' ' ') $ACERR"; fi
done
# the hook does not read relative paths: a map with the same name in the cwd does not become the map, an events.jsonl in the cwd does not turn the hook off, and the context states the config error
printf 'contexts:\n  foo-repo: LEAKSUBJ\n' > "$T/ac-cwd/rel-map.yaml"; mkdir -p "$T/ac-cwd/rel-data/shard"
printf '{"session_id":"%s","event":"note","kind":"intent","text":"x"}\n' "${AC}15" > "$T/ac-cwd/rel-data/shard/events.jsonl"
printf 'naming_map = rel-map.yaml\n' > "$T/xdg-ac-rel/session-tracker/config"
OUTC=$(cd "$T/ac-cwd" && printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AC}15" | ABENV STK_LOCAL="rel-data" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if ! has "$OUTC" "LEAKSUBJ" && has "$OUTC" "/rename wip-"; then ok "hook AC2: the relative map with the same name in the cwd is not read, the name is proposed with the generic rules"; else ko "hook AC2: relative map read from the cwd or hook silent: $OUTC"; fi
case "$OUTC" in "Invalid session-tracker config"*"data_dir=rel-data relative"*"naming_map=rel-map.yaml relative"*) ok "hook AC2: the context opens with the config error and names both paths";; *) ko "hook AC2: context without the config error: ${OUTC:0:120}";; esac
if has "$OUTC" "/rename wip-"; then ok "hook AC2: the cwd's events.jsonl did not turn the hook off (a relative data_dir is not read)"; else ko "hook AC2: cwd's events.jsonl read"; fi
/bin/rm -rf "$T/ac-cwd/rel-data"
# mutation: the copy of stk without _paths_check in close must ACCEPT, otherwise AC2 measures something else
mkdir -p "$T/mut6/bin"; ln -s "$H" "$T/mut6/helpers"; ln -s "$H/../references" "$T/mut6/references"
sed 's/^    _paths_check   # a relative path in config stops the close.*$/    :/' "$STK" > "$T/mut6/bin/stk"
if grep -q 'stops the close before any write' "$T/mut6/bin/stk"; then ko "mutation AC2: sed did not remove the close check"; else ok "mutation AC2: the copy is without _paths_check in close (the other writers keep it)"; fi
printf 'naming_map = rel-map.yaml\n' > "$T/xdg-ac-rel/session-tracker/config"
ACERR=$(ABENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$T/mut6/bin/stk" close --session "${AC}11" --status done --name foo-thing-fix 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 0 ] && [ -e "$T/ac-rel/shard/$EPC/${AC}11.md" ]; then ok "mutation AC2: without the check close writes (AC2 measures _paths_check)"; else ko "mutation AC2: the copy without the check rejects anyway: rc=$RC $ACERR"; fi
# index and dashboard go through the same _canon_check: with a relative canon_path they stop and name the key
printf 'canon_path = rel-store\n' > "$T/xdg-ac-rel/session-tracker/config"
for sub in index dashboard; do
    ACERR=$(ABENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$STK" $sub 2>&1 >/dev/null); RC=$?
    if [ "$RC" -ne 0 ] && has "$ACERR" "canon_path=rel-store relative"; then ok "$sub AC2: relative canon_path stops $sub and names the key"; else ko "$sub AC2: relative canon_path: rc=$RC $ACERR"; fi
done
# canon_mode=ssh: canon_path belongs to the host, a relative one is not a config error (fake ssh and rsync)
printf 'canon_mode = ssh\ncanon_host = hubx\ncanon_path = rel/on/host\n' > "$T/xdg-ac-rel/session-tracker/config"
: > "$SSHLOG"; AAENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$STK" sync pull >/dev/null 2>&1; RC=$?
if [ "$RC" -eq 0 ] && grep -q "hubx:rel/on/host/" "$SSHLOG"; then ok "sync AC2: with canon_mode=ssh a relative canon_path belongs to the host and passes"; else ko "sync AC2: relative canon_path in ssh: rc=$RC $(head -1 "$SSHLOG")"; fi
# hook: does not stop, but the log says so
printf 'naming_map = rel-map.yaml\n' > "$T/xdg-ac-rel/session-tracker/config"
OUTC=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AC}12" | ABENV STK_LOCAL="$T/ac-rel" XDG_CONFIG_HOME="$T/xdg-ac-rel" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if grep -q "$(printf '\t%s\tstartup\twarn:naming_map=rel-map.yaml relative' "${AC:0:8}")" "$T/ac-rel/hook.log"; then ok "hook AC2: the relative path ends up in the hook's log"; else ko "hook AC2: log without the warn: $(tail -1 "$T/ac-rel/hook.log")"; fi
if has "$OUTC" "/rename wip-"; then ok "hook AC2: the hook does not stop for the relative path"; else ko "hook AC2: hook silent: $OUTC"; fi
PARP=$(ABENV XDG_CONFIG_HOME="$T/xdg-ac-rel" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; print(';'.join(config.path_errors(config.load())), end='')" "$H" 2>&1)
case "$PARP" in "naming_map=rel-map.yaml relative:"*) ok "config AC2: path_errors in python says the same thing";; *) ko "config AC2: path_errors python: $PARP";; esac

# AC3: naming_map declared but missing: with error close stops, with warn it says so; the missing default stays "no map"
mkdir -p "$T/xdg-ac-nm/session-tracker" "$T/ac-nm" "$T/ac-nodef"
printf 'naming_policy = error\nnaming_map = %s/ac-does-not-exist.yaml\n' "$T" > "$T/xdg-ac-nm/session-tracker/config"
nmclose(){ ACERR=$(ABENV STK_LOCAL="$T/ac-nm" XDG_CONFIG_HOME="$1" "${@:3}" bash "$STK" close --session "$2" --status done --name foo-thing-fix 2>&1 >/dev/null); }
EPN=$(mkw "${AC}21" /x/foo-repo)
if nmclose "$T/xdg-ac-nm" "${AC}21"; then ko "close AC3: naming_map declared but missing, error PASSES"; else ok "close AC3: naming_map declared but missing stops the close in error"; fi
if has "$ACERR" "naming_map declared but missing"; then ok "close AC3: the reason says the declared map is missing"; else ko "close AC3: reason: $ACERR"; fi
if [ -e "$T/ac-nm/shard/$EPN/${AC}21.md" ]; then ko "close AC3: record written"; else ok "close AC3: no write"; fi
# control: with the file in its place the same close passes (the defect was the missing file, not the name)
cp "$STK_LOCAL/naming-map.yaml" "$T/ac-does-not-exist.yaml"
if nmclose "$T/xdg-ac-nm" "${AC}21"; then ok "close AC3: control, with the file present the same name passes"; else ko "close AC3: control fell: $ACERR"; fi
mv "$T/ac-does-not-exist.yaml" "$T/ac-moved-away.yaml"
# declared from the env, without a config file: same thing
mkw "${AC}22" /x/foo-repo >/dev/null
if nmclose "$T/xdg-none" "${AC}22" STK_NAMING_POLICY=error STK_NAMING_MAP="$T/ac-nope.yaml"; then ko "close AC3: missing STK_NAMING_MAP passes"; else ok "close AC3: naming_map declared from the env and missing stops the close"; fi
# warn: reports the missing map and accepts the unchecked name
mkw "${AC}23" /x/foo-repo >/dev/null
if nmclose "$T/xdg-none" "${AC}23" STK_NAMING_MAP="$T/ac-nope.yaml" && has "$ACERR" "declared but missing" && has "$ACERR" "name not checked"; then ok "close AC3: in warn the declared and missing map is reported and the name passes unchecked"; else ko "close AC3: warn with a missing map: $ACERR"; fi
# missing default: no map, the generic rules apply (control that the declared-map error does not fire on the default)
mkw "${AC}24" /x/foo-repo >/dev/null
ACERR=$(ABENV STK_LOCAL="$T/ac-nodef" XDG_CONFIG_HOME="$T/xdg-none" STK_NAMING_POLICY=error bash "$STK" close --session "${AC}24" --status done --name bar-thing-fix 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 0 ] && has "$ACERR" "is not an entry of contexts"; then ok "close AC3: missing default map -> subject not verifiable, the name passes (as before)"; else ko "close AC3: missing default: rc=$RC $ACERR"; fi
# hook: declared and missing -> context NOT resolvable with the reason; missing default -> generic rules
OUTC=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AC}25" | ABENV STK_LOCAL="$T/ac-nm" XDG_CONFIG_HOME="$T/xdg-ac-nm" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if has "$OUTC" "NOT resolvable" && has "$OUTC" "naming_map declared but missing ($T/ac-does-not-exist.yaml)"; then ok "hook AC3: the hook says the declared map is missing"; else ko "hook AC3: context: $OUTC"; fi
OUTC=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AC}26" | ABENV STK_LOCAL="$T/ac-nodef" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if has "$OUTC" "ONLY the generic rules" && ! has "$OUTC" "NOT resolvable" && ! has "$OUTC" "the map row applied" && [ "$(grep -o naming-map.yaml <<<"$OUTC" | wc -l)" -eq 1 ]; then ok "hook AC3: missing default map -> generic rules, no error, no invitation to read the map"; else ko "hook AC3: missing default: $OUTC"; fi
OUTC=$($PY "$H/naming.py" check --cwd /x/foo-repo --name foo-thing-fix --naming-map "$T/ac-nope.yaml" --require-map 2>/dev/null); RC=$?
eq "naming AC3: --require-map on a missing file -> exit 2" "$RC" "2"
if has "$OUTC" "naming_map declared but missing"; then ok "naming AC3: the reason is that one (not a crash)"; else ko "naming AC3: reason: $OUTC"; fi
$PY "$H/naming.py" check --cwd /x/foo-repo --name foo-thing-fix --naming-map "$T/ac-nope.yaml" >/dev/null 2>&1; RC=$?
eq "naming AC3: without --require-map the same missing file is 'no map' (exit 0)" "$RC" "0"

# AC4: stk doctor says what is configured, warns about unknown keys, exits 1 on errors (out-of-domain values)
acdoc(){ ACOUT=$(ABENV STK_LOCAL="$T/ac-doc" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$1" "${@:2}" bash "$STK" doctor 2>&1); ACRC=$?; }
mkdir -p "$T/ac-doc"
acdoc "$T/xdg-none"
eq "doctor AC4: zero-config -> exit 0" "$ACRC" "0"
if has "$ACOUT" "missing: defaults apply"; then ok "doctor AC4: says the file is missing and the defaults apply"; else ko "doctor AC4: zero-config: $ACOUT"; fi
if has "$ACOUT" "ok     naming_map: default $T/ac-doc/naming-map.yaml missing"; then ok "doctor AC4: the missing default map is not an error"; else ko "doctor AC4: naming_map line: $(printf '%s' "$ACOUT" | grep naming_map)"; fi
if has "$ACOUT" "override the file: STK_LOCAL, STK_NODE" && ! has "$ACOUT" "STK_NAMING_MAP"; then ok "doctor AC4: lists only the STK_* that were in the environment, not the ones resolved by stk"; else ko "doctor AC4: env line: $(printf '%s' "$ACOUT" | grep override)"; fi
if has "$ACOUT" "warn   hook: $T/ac-claude/settings.json missing"; then ok "doctor AC4: without settings.json says the hook is not registered"; else ko "doctor AC4: hook line: $(printf '%s' "$ACOUT" | grep 'hook:')"; fi
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"%s/.local/bin/stk hook 2>/dev/null || true"}]}]}}\n' "$T" > "$T/ac-claude/settings.json"
acdoc "$T/xdg-none"
if has "$ACOUT" "ok     hook: stk hook registered"; then ok "doctor AC4: hook registered in settings.json recognized"; else ko "doctor AC4: present hook not seen: $(printf '%s' "$ACOUT" | grep 'hook:')"; fi
# unknown or misspelled key: warn that names it and suggests the nearest key; exit stays 0
mkdir -p "$T/xdg-ac-typo/session-tracker"; printf 'naming_polcy = error\nfrobnicate = 1\n' > "$T/xdg-ac-typo/session-tracker/config"
acdoc "$T/xdg-ac-typo"
eq "doctor AC4: unknown keys -> exit 0 (warn)" "$ACRC" "0"
if has "$ACOUT" 'unknown key `naming_polcy` ignored (maybe `naming_policy`?'; then ok "doctor AC4: the typo is named with the nearest key"; else ko "doctor AC4: typo: $(printf '%s' "$ACOUT" | grep 'unknown key')"; fi
if has "$ACOUT" 'unknown key `frobnicate` ignored (no similar key)'; then ok "doctor AC4: the key without similar ones is named anyway"; else ko "doctor AC4: frobnicate: $(printf '%s' "$ACOUT" | grep frobnicate)"; fi
if has "$ACOUT" "ok     naming_policy: warn"; then ok "doctor AC4: with the typo the default warn applies, and doctor shows it"; else ko "doctor AC4: naming_policy with the typo: $(printf '%s' "$ACOUT" | grep 'naming_policy:')"; fi
mkdir -p "$T/xdg-ac-ok/session-tracker"; printf 'hook_ask_intent = on\nnaming_policy = error\n' > "$T/xdg-ac-ok/session-tracker/config"
acdoc "$T/xdg-ac-ok"
if [ "$ACRC" -eq 0 ] && has "$ACOUT" "(2 keys)" && ! has "$ACOUT" "unknown key"; then ok "doctor AC4: control, correct config with 2 keys: exit 0 and no key warning"; else ko "doctor AC4: control on a correct config: rc=$ACRC $(printf '%s' "$ACOUT" | grep -E 'keys|unknown key|error')"; fi
# error: relative path, declared map missing, out-of-domain values, ssh without host, malformed map
doc_err(){ # <config content> <fragment expected after "error  "> <label>
    mkdir -p "$T/xdg-ac-err/session-tracker"; printf '%b' "$1" > "$T/xdg-ac-err/session-tracker/config"
    acdoc "$T/xdg-ac-err"
    if [ "$ACRC" -eq 1 ] && has "$ACOUT" "error  $2"; then ok "doctor AC4: $3 -> exit 1 and the line says so"; else ko "doctor AC4: $3: rc=$ACRC $(printf '%s' "$ACOUT" | grep -E 'error|doctor:')"; fi
}
doc_err 'naming_map = rel-map.yaml\n' 'path: naming_map=rel-map.yaml relative:' 'relative naming_map'
doc_err "naming_policy = error\nnaming_map = $T/ac-nope.yaml\n" "naming_map: declared but missing ($T/ac-nope.yaml)" 'naming_map declared but missing'
doc_err 'canon_mode = ssh\ncanon_path = /srv/s\n' 'canon: canon_mode=ssh requires canon_host' 'ssh without canon_host'
doc_err 'naming_policy = strict\n' 'naming_policy: invalid value `strict`' 'out-of-domain naming_policy'
doc_err 'hook_ask_intent = yes\n' 'hook_ask_intent: invalid value `yes`' 'out-of-domain hook_*'
doc_err 'canon_git = maybe\n' 'canon_git: invalid value `maybe`' 'out-of-domain canon_git'
printf 'contexts: [a, b\n' > "$T/ac-bad.yaml"
doc_err "naming_map = $T/ac-bad.yaml\n" 'naming_map: naming-map.yaml unreadable' 'malformed map'
doc_err 'pilot_commands = ok, no!way\n' 'pilot_commands: invalid name `no!way`' 'pilot_commands with an invalid name'
printf 'naming_policy = off\nnaming_map = %s/ac-nope.yaml\n' "$T" > "$T/xdg-ac-err/session-tracker/config"; acdoc "$T/xdg-ac-err"
if [ "$ACRC" -eq 0 ] && has "$ACOUT" "warn   naming_map: declared but missing"; then ok "doctor AC4: declared map missing with naming_policy=off is only a warn"; else ko "doctor AC4: off + missing map: rc=$ACRC"; fi
printf 'hook_tmux_tab = on\nnaming_policy = off\n' > "$T/xdg-ac-err/session-tracker/config"; acdoc "$T/xdg-ac-err"
if [ "$ACRC" -eq 0 ] && has "$ACOUT" "warn   hook_tmux_tab: on with naming_policy=off"; then ok "doctor AC4: tmux window on without naming -> warn"; else ko "doctor AC4: tmux+off: rc=$ACRC"; fi
# a whole canon left in canon/ with canon_mode=local (issue 8): said, never deleted; not when that folder is the canon itself, or with ssh
mkdir -p "$T/ac-doc/canon/testnode"; acdoc "$T/xdg-none"; ACL="warn   mirror: $T/ac-doc/canon has a copy of a whole canon"
if has "$ACOUT" "mirror:"; then ko "doctor AC4: the slice of the node alone is reported"; else ok "doctor AC4: canon/ with the node's slice alone is not reported"; fi
echo '{}' > "$T/ac-doc/canon/index.jsonl"; acdoc "$T/xdg-none"
if [ "$ACRC" -eq 0 ] && has "$ACOUT" "$ACL"; then ok "doctor AC4: a mirror that nothing reads with canon_mode=local -> warn"; else ko "doctor AC4: mirror: rc=$ACRC $(printf '%s' "$ACOUT" | grep mirror:)"; fi
for i in "$T/ac-doc/canon" "$T/ac-doc/canon/store"; do acdoc "$T/xdg-none" STK_CANON_PATH="$i"; if has "$ACOUT" "mirror:"; then ko "doctor AC4: advises to delete the canon ${i#"$T"}"; else ok "doctor AC4: a canon at ${i#"$T"} is not taken for a mirror"; fi; done
acdoc "$T/xdg-none" STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/s; if has "$ACOUT" "mirror:"; then ko "doctor AC4: the mirror of ssh is reported"; else ok "doctor AC4: the mirror of ssh is not reported"; fi
rm -r "$T/ac-doc/canon"
if ABENV XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" doctor extra >/dev/null 2>&1; then ko "doctor AC4: accepts arguments"; else ok "doctor AC4: rejects arguments"; fi

# AC5: stk init writes the config (keys passed active, the others commented out with the default), does not overwrite without --force, rejects out-of-domain values and relative paths
acinit(){ ACOUT=$(ABENV XDG_CONFIG_HOME="$1" bash "$STK" init "${@:2}" 2>&1); ACRC=$?; }
INI="$T/xdg-ac-init/session-tracker/config"
acinit "$T/xdg-ac-init" --node alpha --canon-mode ssh --canon-host hub --canon-path /srv/s --canon-git auto --naming-policy error
eq "init AC5: init with all the flags -> exit 0" "$ACRC" "0"
if [ -f "$INI" ]; then ok "init AC5: the file is written in XDG_CONFIG_HOME/session-tracker/config"; else ko "init AC5: file missing"; fi
PARP=$(ABENV -u STK_NODE XDG_CONFIG_HOME="$T/xdg-ac-init" $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import config; c=config.load(); print('|'.join([c['node'], c['canon_mode'], c['canon_host'], c['canon_path'], c['canon_git'], c['naming_policy'], c['hook_ask_intent'], c['naming_map']]), end='')" "$H" 2>&1)
eq "init AC5: python rereads the values passed and the defaults for the rest" "$PARP" "alpha|ssh|hub|/srv/s|auto|error|off|$STK_LOCAL/naming-map.yaml"
PARB=$(ABENV -u STK_NODE XDG_CONFIG_HOME="$T/xdg-ac-init" bash -c 'source "$1"; printf "%s|%s|%s|%s|%s|%s|%s|%s" "$STK_NODE" "$STK_CANON_MODE" "$STK_CANON_HOST" "$STK_CANON_PATH" "$STK_CANON_GIT" "$STK_NAMING_POLICY" "$STK_HOOK_ASK_INTENT" "$STK_NAMING_MAP"' _ "$CFGBLOCK")
eq "init AC5: bash reads the same file the same way" "$PARB" "$PARP"
eq "init AC5: the keys not passed are commented out (only the 6 passed are active)" "$(grep -c '^[a-z_]* = ' "$INI")" "6"
if grep -q '^# naming_map = <data_dir>/naming-map.yaml$' "$INI" && grep -q 'off: no name proposal' "$INI"; then ok "init AC5: the commented-out keys carry default and explanation (how to turn naming off included)"; else ko "init AC5: template: $(grep -c . "$INI") lines"; fi
cp "$INI" "$T/ac-init-copy"
acinit "$T/xdg-ac-init" --node beta
if [ "$ACRC" -ne 0 ] && has "$ACOUT" "already exists" && cmp -s "$INI" "$T/ac-init-copy"; then ok "init AC5: without --force it does not overwrite and says so"; else ko "init AC5: rerun: rc=$ACRC $ACOUT"; fi
acinit "$T/xdg-ac-init" --node beta --force
if [ "$ACRC" -eq 0 ] && grep -q '^node = beta$' "$INI" && grep -q '^# canon_mode = local$' "$INI"; then ok "init AC5: --force rewrites from scratch (previous ssh gone, new node)"; else ko "init AC5: --force: rc=$ACRC"; fi
acinit "$T/xdg-ac-init2"
if [ "$ACRC" -eq 0 ] && [ "$(grep -c '^[a-z_]* = ' "$T/xdg-ac-init2/session-tracker/config")" = "0" ]; then ok "init AC5: without flags it writes the commented-out template only"; else ko "init AC5: bare init: rc=$ACRC"; fi
ACOUT=$(ABENV STK_LOCAL="$T/ac-doc" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$T/xdg-ac-init2" bash "$STK" doctor 2>&1); ACRC=$?
if [ "$ACRC" -eq 0 ] && has "$ACOUT" "(0 keys)"; then ok "init AC5: doctor reads the template as a file without active keys, exit 0"; else ko "init AC5: doctor on the template: rc=$ACRC"; fi
for bad in "--canon-mode remote" "--canon-mode ssh --canon-host h" "--canon-path rel/x" "--node Alpha" "--canon-git yes" "--naming-policy strict" "--bogus 1"; do
    acinit "$T/xdg-ac-init3" $bad
    if [ "$ACRC" -ne 0 ] && [ ! -e "$T/xdg-ac-init3/session-tracker/config" ]; then ok "init AC5: '$bad' rejected, no file"; else ko "init AC5: '$bad' accepted: rc=$ACRC $ACOUT"; fi
done
acinit "$T/xdg-ac-init3" --canon-host "$(printf 'h\nnaming_policy = off')" --canon-mode ssh --canon-path /srv/s
if [ "$ACRC" -ne 0 ] && has "$ACOUT" "newline" && [ ! -e "$T/xdg-ac-init3/session-tracker/config" ]; then ok "init AC5: a newline in a value is rejected (it would write an extra key)"; else ko "init AC5: newline in the value: rc=$ACRC $ACOUT"; fi
acinit "$T/xdg-ac-init4" --canon-path "~/store"
if [ "$ACRC" -eq 0 ] && grep -q '^canon_path = ~/store$' "$T/xdg-ac-init4/session-tracker/config"; then ok "init AC5: ~/ accepted in canon_path"; else ko "init AC5: ~/store: rc=$ACRC $ACOUT"; fi

echo "== AD: plugin files (manifest, marketplace, hooks), shim (resolve, install) and doctor (plugin, hook, shim, --remote) =="
ADROOT=$(cd "$HERE/.." && pwd -P)
# AD1: the three plugin files and what the skill at the root requires (no skills/, no skills key)
if jq -e '.name=="session-tracker" and (has("skills")|not) and (.version|type=="string")' "$ADROOT/.claude-plugin/plugin.json" >/dev/null 2>&1; then ok "plugin AD1: plugin.json: name session-tracker, version, no skills key (the SKILL.md at the root loads by itself)"; else ko "plugin AD1: plugin.json"; fi
if jq -e '.name=="session-tracker-skill" and (.plugins|length)==1 and .plugins[0].name=="session-tracker" and .plugins[0].source=="./"' "$ADROOT/.claude-plugin/marketplace.json" >/dev/null 2>&1; then ok "plugin AD1: marketplace.json: session-tracker-skill with the session-tracker entry alone, source ./"; else ko "plugin AD1: marketplace.json"; fi
HCMD=$(jq -r '.hooks.SessionStart[0].hooks[0].command // empty' "$ADROOT/hooks/hooks.json" 2>/dev/null)
if has "$HCMD" '"${CLAUDE_PLUGIN_ROOT}"/bin/stk hook' && [ "$(jq '.hooks.SessionStart|length' "$ADROOT/hooks/hooks.json")" = "1" ] && [ -z "$(jq -r '.hooks.SessionStart[0].matcher // empty' "$ADROOT/hooks/hooks.json")" ]; then ok "plugin AD1: hooks.json: a single SessionStart without matcher that calls \"\${CLAUDE_PLUGIN_ROOT}\"/bin/stk hook (stk decides by source)"; else ko "plugin AD1: hooks.json: [$HCMD]"; fi
eq "plugin AD1: the SKILL.md at the root names the skill stk (without a name the install would name it like the cache folder)" "$(fmget "$ADROOT/SKILL.md" name)" "stk"
# AD1: the SessionStart text uses the qualified name of the skill (a personal skill called stk wins the bare one); one place writes it, $of in cmd_hook
ADOLD=$(cat "$ADROOT/bin/stk" "$ADROOT/helpers/naming.py" | grep -c -e 'the session-tracker skill' -e 'of the stk skill' -e 'md of the stk' || true)
ADNEW=$(cat "$ADROOT/bin/stk" "$ADROOT/helpers/naming.py" | grep -c 'the session-tracker:stk skill' || true)
eq "plugin AD1: the hook text names the skill session-tracker:stk, no old or bare form" "$ADOLD/$ADNEW" "0/1"
if [ ! -e "$ADROOT/skills" ]; then ok "plugin AD1: no skills/ folder at the root (with one, the SKILL.md at the root would not load)"; else ko "plugin AD1: skills/ exists"; fi
if [ -x "$ADROOT/bin/stk" ] && [ -x "$ADROOT/shim/stk" ] && [ "$(sed -n 2p "$ADROOT/shim/stk")" = "# session-tracker shim v1" ]; then ok "plugin AD1: bin/stk and shim/stk executable, shim marker on line 2"; else ko "plugin AD1: executables or marker"; fi
if command -v claude >/dev/null 2>&1; then
    mkdir -p "$T/ad-claude-cfg"
    if CLAUDE_CONFIG_DIR="$T/ad-claude-cfg" claude plugin validate "$ADROOT" >"$T/ad-validate.out" 2>&1; then ok "plugin AD1: claude plugin validate <root> exits 0 ($(claude --version 2>/dev/null | head -1))"; else ko "plugin AD1: claude plugin validate: $(tail -3 "$T/ad-validate.out")"; fi
    if CLAUDE_CONFIG_DIR="$T/ad-claude-cfg" claude plugin validate "$ADROOT/.claude-plugin/marketplace.json" >"$T/ad-validate2.out" 2>&1 && grep -q "Validation passed" "$T/ad-validate2.out"; then ok "plugin AD1: claude plugin validate marketplace.json passes"; else ko "plugin AD1: validate marketplace: $(tail -3 "$T/ad-validate2.out")"; fi
    # the predicate can say no: a broken manifest (skills key towards a missing path) must fail
    mkdir -p "$T/ad-bad/.claude-plugin"; printf '{"name":"session-tracker","skills":["./nope/"]}' > "$T/ad-bad/.claude-plugin/plugin.json"
    if CLAUDE_CONFIG_DIR="$T/ad-claude-cfg" claude plugin validate "$T/ad-bad" >/dev/null 2>&1; then ko "plugin AD1: validate accepts a manifest with a missing path"; else ok "plugin AD1: validate rejects a manifest with a missing path (the check can say no)"; fi
else
    skip "plugin AD1: claude is not in PATH: claude plugin validate not run (on the development node it must run)"
fi

# AD2: shim/stk resolves the current installation: pin, Claude's records (in-place folder > cache copy), next stk in PATH, nothing
ADP="$T/ad-claude/plugins"; mkdir -p "$ADP" "$T/ad-cache/bin" "$T/ad-mkt/.claude-plugin" "$T/ad-mkt/plug/bin" "$T/ad-other" "$T/ad-nostk"
# the fake bin/stk carry stk's header on line 2 (it is what shim install and doctor read to say "it is session-tracker")
printf '#!/usr/bin/env bash\n# stk — fake\nprintf "cache|%%s" "$*"\n' > "$T/ad-cache/bin/stk"; chmod +x "$T/ad-cache/bin/stk"
printf '#!/usr/bin/env bash\n# stk — fake\nprintf "inplace|%%s" "$*"\n' > "$T/ad-mkt/plug/bin/stk"; chmod +x "$T/ad-mkt/plug/bin/stk"
printf '#!/usr/bin/env bash\nprintf "other|%%s" "$*"\n' > "$T/ad-other/stk"; chmod +x "$T/ad-other/stk"
printf '{"name":"session-tracker-skill","owner":{"name":"t"},"plugins":[{"name":"session-tracker","source":"./plug"}]}' > "$T/ad-mkt/.claude-plugin/marketplace.json"
adrec(){ # <source type>: writes the two records; installPath is always the cache copy
  printf '{"version":2,"plugins":{"session-tracker@session-tracker-skill":[{"scope":"user","installPath":"%s","version":"0.9.0"}]}}' "$T/ad-cache" > "$ADP/installed_plugins.json"
  printf '{"session-tracker-skill":{"source":{"source":"%s","path":"%s"},"installLocation":"%s"}}' "$1" "$T/ad-mkt" "$T/ad-mkt" > "$ADP/known_marketplaces.json"; }
# minimal PATH without any stk but with python3 and bash: fallback 3 must find nothing
ADPATH="$(dirname "$(command -v python3)"):/usr/bin:/bin"
if PATH="$ADPATH" command -v stk >/dev/null 2>&1; then ko "shim AD2: precondition: there is an stk in $ADPATH ($(PATH="$ADPATH" command -v stk)), the PATH measures do not hold"; else ok "shim AD2: precondition: no stk in the test PATH"; fi
adres(){ env -i HOME="$HOME" PATH="${1:-$ADPATH}" CLAUDE_DIR="$T/ad-claude" "${@:2}" bash "$ADROOT/shim/stk" --stk-shim-resolve 2>/dev/null; }
adrec github
eq "shim AD2: github marketplace: resolves the cache copy (installPath)" "$(adres)" "$T/ad-cache/bin/stk"
adrec directory
eq "shim AD2: marketplace added from a path (directory): the folder read in place wins, not the cache copy" "$(adres)" "$T/ad-mkt/plug/bin/stk"
chmod -x "$T/ad-mkt/plug/bin/stk"
eq "shim AD2: in-place folder without an executable bin/stk: falls back to the cache (mutation on the predicate)" "$(adres)" "$T/ad-cache/bin/stk"
chmod +x "$T/ad-mkt/plug/bin/stk"
eq "shim AD2: STK_PLUGIN_ROOT wins over everything" "$(adres "$ADPATH" STK_PLUGIN_ROOT="$T/ad-mkt/plug")" "$T/ad-mkt/plug/bin/stk"
eq "shim AD2: without CLAUDE_DIR, CLAUDE_CONFIG_DIR moves the records folder (same resolution as stk)" "$(env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_CONFIG_DIR="$T/ad-claude" bash "$ADROOT/shim/stk" --stk-shim-resolve 2>/dev/null)" "$T/ad-mkt/plug/bin/stk"
rm -f "$ADP/installed_plugins.json" "$ADP/known_marketplaces.json"
eq "shim AD2: no record: the next stk in PATH that is not the shim" "$(adres "$T/ad-other:$ADPATH")" "$T/ad-other/stk"
# two copies of the shim in PATH and no record: neither must run the other (endless loop)
mkdir -p "$T/ad-two/a" "$T/ad-two/b"; install -m 755 "$ADROOT/shim/stk" "$T/ad-two/a/stk"; install -m 755 "$ADROOT/shim/stk" "$T/ad-two/b/stk"
env -i HOME="$HOME" PATH="$T/ad-two/a:$T/ad-two/b:$ADPATH" CLAUDE_DIR="$T/ad-claude" tmo 10 "$T/ad-two/a/stk" -h >/dev/null 2>&1; RC=$?
if [ "$RC" -eq 127 ]; then ok "shim AD2: two shims in PATH without a record: exit 127, not a loop (timeout 10 s would give 124)"; else ko "shim AD2: two shims: rc=$RC"; fi
eq "shim AD2: two shims in PATH and another stk after: skips both copies and finds that one" "$(adres "$T/ad-two/a:$T/ad-two/b:$T/ad-other:$ADPATH")" "$T/ad-other/stk"
OUTAD=$(adres); RC=$?
if [ "$RC" -ne 0 ] && [ -z "$OUTAD" ]; then ok "shim AD2: no record, no stk in PATH: exit 1 and no output"; else ko "shim AD2: empty: rc=$RC out=[$OUTAD]"; fi
ERRAD=$(env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_DIR="$T/ad-claude" bash "$ADROOT/shim/stk" scan 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 127 ] && has "$ERRAD" "plugin not found" && has "$ERRAD" "claude plugin install"; then ok "shim AD2: without a target it exits 127 and says how to install"; else ko "shim AD2: without a target: rc=$RC $ERRAD"; fi
# stk shim resolve performs the same resolution as the template
adrec github
eq "shim AD2: stk shim resolve = the template's resolution" "$(env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" shim resolve 2>/dev/null)" "$T/ad-cache/bin/stk"
# install: writes the file with the marker, the installed shim runs the target with the arguments intact
ADBIN="$T/ad-bin"; mkdir -p "$ADBIN"
adinst(){ ADOUT=$(env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" shim install "$@" 2>&1); ADRC=$?; }
adinst --dest "$ADBIN/stk"
if [ "$ADRC" -eq 0 ] && [ -x "$ADBIN/stk" ] && [ "$(sed -n 2p "$ADBIN/stk")" = "# session-tracker shim v1" ] && has "$ADOUT" "here it resolves $T/ad-cache/bin/stk" && has "$ADOUT" "is not in the PATH"; then ok "shim AD2: install writes the shim, says what it resolves and that the folder is not in the PATH"; else ko "shim AD2: install: rc=$ADRC $ADOUT"; fi
eq "shim AD2: the installed shim runs the target with the arguments intact (spaces included)" "$(env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_DIR="$T/ad-claude" "$ADBIN/stk" note --kind 'a b' 'c d')" "cache|note --kind a b c d"
eq "shim AD2: the installed shim resolves like the template" "$(env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_DIR="$T/ad-claude" "$ADBIN/stk" --stk-shim-resolve)" "$T/ad-cache/bin/stk"
adinst --dest "$ADBIN/stk"
if [ "$ADRC" -eq 0 ] && has "$ADOUT" "replaced shim"; then ok "shim AD2: rerun on its own shim replaces it without --force"; else ko "shim AD2: rerun: rc=$ADRC $ADOUT"; fi
echo "mine" > "$ADBIN/foreign"; adinst --dest "$ADBIN/foreign"
if [ "$ADRC" -ne 0 ] && [ "$(cat "$ADBIN/foreign")" = "mine" ] && has "$ADOUT" -- "--force"; then ok "shim AD2: another file is not touched without --force"; else ko "shim AD2: foreign: rc=$ADRC $(cat "$ADBIN/foreign")"; fi
adinst --dest "$ADBIN/foreign" --force
if [ "$ADRC" -eq 0 ] && [ "$(sed -n 2p "$ADBIN/foreign")" = "# session-tracker shim v1" ]; then ok "shim AD2: --force replaces it"; else ko "shim AD2: --force: rc=$ADRC"; fi
ln -sfn "$T/ad-cache/bin/stk" "$ADBIN/link"; adinst --dest "$ADBIN/link"
if [ "$ADRC" -eq 0 ] && [ ! -L "$ADBIN/link" ] && [ "$(sed -n 2p "$ADBIN/link")" = "# session-tracker shim v1" ] && [ "$(sed -n 3p "$T/ad-cache/bin/stk")" = 'printf "cache|%s" "$*"' ]; then ok "shim AD2: a symlink to a session-tracker bin/stk is replaced by a file, and the link's target stays intact"; else ko "shim AD2: symlink: rc=$ADRC link=$(ls -l "$ADBIN/link")"; fi
# a symlink to ANOTHER program that sits in a bin/ and is called stk (a name collision) is not ours
mkdir -p "$T/ad-foreign/bin"; printf '#!/usr/bin/env bash\necho foreign\n' > "$T/ad-foreign/bin/stk"; chmod +x "$T/ad-foreign/bin/stk"; ln -sfn "$T/ad-foreign/bin/stk" "$ADBIN/flink"; adinst --dest "$ADBIN/flink"
if [ "$ADRC" -ne 0 ] && [ -L "$ADBIN/flink" ] && has "$ADOUT" -- "--force"; then ok "shim AD2: a symlink to another program called stk in a bin/ is not touched without --force"; else ko "shim AD2: foreign symlink: rc=$ADRC $(ls -l "$ADBIN/flink")"; fi
# a working link is not replaced by a shim that here would resolve nothing (exit 127 in place of an stk that worked)
rm -f "$ADP/installed_plugins.json" "$ADP/known_marketplaces.json"; ln -sfn "$T/ad-cache/bin/stk" "$ADBIN/wlink"; adinst --dest "$ADBIN/wlink"
if [ "$ADRC" -ne 0 ] && [ -L "$ADBIN/wlink" ] && has "$ADOUT" "works, but here the shim would resolve"; then ok "shim AD2: without a record a working symlink stays: the shim must not replace an stk that works with an exit 127"; else ko "shim AD2: working link: rc=$ADRC $ADOUT"; fi
adinst --dest "$ADBIN/wlink" --force
if [ "$ADRC" -eq 0 ] && [ ! -L "$ADBIN/wlink" ]; then ok "shim AD2: --force replaces it anyway"; else ko "shim AD2: working link --force: rc=$ADRC"; fi
# the working link is called stk and its folder is in the PATH: the measure "what would the shim resolve" must not count it,
# not even when the folder appears in the PATH with a trailing slash (the comparison is by real path, not by string)
mkdir -p "$T/ad-wl"; ln -sfn "$T/ad-cache/bin/stk" "$T/ad-wl/stk"
ADOUT=$(env -i HOME="$HOME" PATH="$T/ad-wl:$ADPATH" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" shim install --dest "$T/ad-wl/stk" 2>&1); ADRC=$?
if [ "$ADRC" -ne 0 ] && [ -L "$T/ad-wl/stk" ]; then ok "shim AD2: working link called stk, its folder in the PATH: without a record it stays (it does not count itself)"; else ko "shim AD2: link in PATH: rc=$ADRC $ADOUT"; fi
ADOUT=$(env -i HOME="$HOME" PATH="$T/ad-wl/:$ADPATH" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" shim install --dest "$T/ad-wl/stk" 2>&1); ADRC=$?
if [ "$ADRC" -ne 0 ] && [ -L "$T/ad-wl/stk" ]; then ok "shim AD2: same with the folder in the PATH with a trailing slash"; else ko "shim AD2: trailing slash: rc=$ADRC $ADOUT"; fi
# its own shim is replaced even without a record: if it resolved nothing it did not work before either
install -m 755 "$ADROOT/shim/stk" "$ADBIN/own"; adinst --dest "$ADBIN/own"
if [ "$ADRC" -eq 0 ] && has "$ADOUT" "replaced shim"; then ok "shim AD2: its own shim without a record is replaced anyway"; else ko "shim AD2: own shim without a record: rc=$ADRC $ADOUT"; fi
# precedence CLAUDE_DIR > CLAUDE_CONFIG_DIR, the same for shim, stk shim resolve and doctor (records only under CLAUDE_DIR)
adrec github; mkdir -p "$T/ad-ccd-empty/plugins"
eq "shim AD2: with both CLAUDE_DIR and CLAUDE_CONFIG_DIR, the shim reads CLAUDE_DIR's records" "$(adres "$ADPATH" CLAUDE_CONFIG_DIR="$T/ad-ccd-empty")" "$T/ad-cache/bin/stk"
eq "shim AD2: stk shim resolve does the same" "$(env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_DIR="$T/ad-claude" CLAUDE_CONFIG_DIR="$T/ad-ccd-empty" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" shim resolve 2>/dev/null)" "$T/ad-cache/bin/stk"
# without python3 the shim says so (not "plugin not found"), and the STK_PLUGIN_ROOT pin works anyway
mkdir -p "$T/ad-nopy"; for t in bash sed dirname; do ln -sfn "$(command -v "$t")" "$T/ad-nopy/$t"; done
ERRAD=$(env -i HOME="$HOME" PATH="$T/ad-nopy" CLAUDE_DIR="$T/ad-claude" "$T/ad-nopy/bash" "$ADROOT/shim/stk" scan 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 127 ] && has "$ERRAD" "python3 is required" && ! has "$ERRAD" "plugin not found"; then ok "shim AD2: without python3 it says python3 is needed, not that the plugin is missing"; else ko "shim AD2: without python3: rc=$RC $ERRAD"; fi
eq "shim AD2: without python3 the STK_PLUGIN_ROOT pin works" "$(env -i HOME="$HOME" PATH="$T/ad-nopy" STK_PLUGIN_ROOT="$T/ad-mkt/plug" "$T/ad-nopy/bash" "$ADROOT/shim/stk" --stk-shim-resolve 2>/dev/null)" "$T/ad-mkt/plug/bin/stk"
adinst --dest rel/stk; if [ "$ADRC" -ne 0 ]; then ok "shim AD2: relative --dest rejected"; else ko "shim AD2: relative dest accepted"; fi
adinst --dest "$ADBIN"; if [ "$ADRC" -ne 0 ] && has "$ADOUT" "directory"; then ok "shim AD2: --dest that is a directory rejected"; else ko "shim AD2: dest directory: rc=$ADRC"; fi
adinst --bogus; if [ "$ADRC" -ne 0 ]; then ok "shim AD2: unknown flag rejected"; else ko "shim AD2: --bogus accepted"; fi
if env -i HOME="$HOME" PATH="$ADPATH" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" shim >/dev/null 2>&1; then ko "shim AD2: 'stk shim' without a subcommand accepted"; else ok "shim AD2: 'stk shim' without a subcommand rejected with the usage"; fi

# AD3: doctor: installed plugin, origin of the hook (double injection), what `stk` finds in PATH, --remote
addoc(){ # <PATH> [VAR=val...]: doctor with CLAUDE_DIR=$T/ad-claude (records in $ADP, settings in $T/ad-claude/settings.json)
  ADOUT=$(ABENV -u STK_LOCAL PATH="$1" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" "${@:2}" bash "$ADROOT/bin/stk" doctor 2>&1); ADRC=$?
  case "$ADOUT" in *"ok     "*) ;; *) printf '        doctor did not run, rc=%s: %s\n' "$ADRC" "$ADOUT";; esac; }   # the checks print only the line they look for
# PATH for doctor: only the tools it needs, as symlinks in a test folder. The
# folder of uv or jq on the host (~/.local/bin) may contain a real stk, and the measure
# "stk is not in PATH" would find it. /usr/bin and /bin stay for sed, grep and the rest.
ADTOOLS="$T/ad-tools"; mkdir -p "$ADTOOLS"
for t in uv jq python3 rsync git; do ln -sfn "$(command -v "$t")" "$ADTOOLS/$t"; done
# ... and the Python of the helpers: where uv finds it only in the full PATH it would have to download one, and it is offline
ln -sfn "$(uv python find --no-project 3.12)" "$ADTOOLS/python3.12"
adpy(){ env PATH="$1" UV_PYTHON_INSTALL_DIR="$T/ad-nopythons" "$ADTOOLS/uv" run --no-project --with pyyaml --python 3.12 -q python -c 'import yaml' 2>&1; }
if ADOUT=$(adpy "$ADTOOLS"); then ok "doctor AD3: precondition: the helpers run with the tools of the test PATH alone"; else ko "doctor AD3: precondition: $ADOUT"; fi
mkdir -p "$T/ad-nopy312"; ln -sfn "$ADTOOLS/uv" "$T/ad-nopy312/uv"
if adpy "$T/ad-nopy312" >/dev/null; then ko "mutation AD3: a Python 3.12 comes from elsewhere, the precondition measures nothing"; else ok "mutation AD3: without the link to Python 3.12 uv finds none"; fi
ADPATH2="$ADTOOLS:/usr/bin:/bin"
if PATH="$ADPATH2" command -v stk >/dev/null 2>&1; then ko "doctor AD3: precondition: there is an stk in $ADPATH2 ($(PATH="$ADPATH2" command -v stk)), the PATH measures do not hold"; else ok "doctor AD3: precondition: no stk in the test PATH"; fi
rm -f "$T/ad-claude/settings.json"; adrec github
addoc "$ADPATH2"
if [ "$ADRC" -eq 0 ] && has "$ADOUT" "ok     plugin: session-tracker@session-tracker-skill ($T/ad-cache)" && has "$ADOUT" "ok     hook: stk hook comes from the plugin"; then ok "doctor AD3: plugin installed (record) and hook from the plugin, settings.json missing"; else ko "doctor AD3: plugin+hook: rc=$ADRC $(echo "$ADOUT" | grep -E 'plugin|hook:')"; fi
if has "$ADOUT" "warn   shim: stk is not in PATH"; then ok "doctor AD3: without stk in PATH it warns that ssh and the terminal do not find it"; else ko "doctor AD3: shim missing: $(echo "$ADOUT" | grep shim)"; fi
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/x/.local/bin/stk hook 2>/dev/null || true"}]}]}}' > "$T/ad-claude/settings.json"
addoc "$ADPATH2"
if has "$ADOUT" "warn   hook: stk hook comes from the plugin (hooks/hooks.json) AND from settings.json (1 in SessionStart"; then ok "doctor AD3: installed plugin + hook in settings.json = double injection (warn)"; else ko "doctor AD3: double injection: $(echo "$ADOUT" | grep 'hook:')"; fi
# plugin disabled: the record stays but its hook does not run, so the settings.json hook is the only one and must not be removed
printf '{"enabledPlugins":{"session-tracker@session-tracker-skill":false},"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/x/.local/bin/stk hook 2>/dev/null || true"}]}]}}' > "$T/ad-claude/settings.json"
addoc "$ADPATH2"
if has "$ADOUT" "warn   plugin: session-tracker@session-tracker-skill disabled in enabledPlugins" && has "$ADOUT" "ok     hook: stk hook registered in SessionStart"; then ok "doctor AD3: plugin disabled in enabledPlugins: not a double injection, the settings.json hook is the only one"; else ko "doctor AD3: disabled: $(echo "$ADOUT" | grep -E 'plugin|hook:')"; fi
printf '{"enabledPlugins":{"session-tracker@session-tracker-skill":false}}' > "$T/ad-claude/settings.json"; addoc "$ADPATH2"
if has "$ADOUT" "warn   hook: no hook: the plugin is not active here"; then ok "doctor AD3: plugin disabled and nothing in settings.json: no hook, and it says so"; else ko "doctor AD3: disabled without hook: $(echo "$ADOUT" | grep 'hook:')"; fi
# project scope of another folder: not active here
printf '{"version":2,"plugins":{"session-tracker@session-tracker-skill":[{"scope":"project","projectPath":"/elsewhere/proj","installPath":"%s","version":"0.9.0"}]}}' "$T/ad-cache" > "$ADP/installed_plugins.json"; rm -f "$T/ad-claude/settings.json"; addoc "$ADPATH2"
if has "$ADOUT" "warn   plugin: session-tracker@session-tracker-skill scope project of /elsewhere/proj, not of this folder"; then ok "doctor AD3: project-scope record of another folder: not active here"; else ko "doctor AD3: project scope: $(echo "$ADOUT" | grep 'plugin')"; fi
adrec github
# CLAUDE_CONFIG_DIR alone moves settings.json AND the records: doctor reads them from the same home
mkdir -p "$T/ad-cfg2/plugins"; cp "$ADP/installed_plugins.json" "$T/ad-cfg2/plugins/"; printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/x/stk hook"}]}]}}' > "$T/ad-cfg2/settings.json"
ADOUT=$(ABENV -u STK_LOCAL -u CLAUDE_DIR PATH="$ADPATH2" CLAUDE_CONFIG_DIR="$T/ad-cfg2" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" doctor 2>&1)
if has "$ADOUT" "warn   hook: stk hook comes from the plugin (hooks/hooks.json) AND from settings.json (1 in SessionStart of $T/ad-cfg2/settings.json)"; then ok "doctor AD3: with CLAUDE_CONFIG_DIR alone settings.json and records come from the same folder"; else ko "doctor AD3: CLAUDE_CONFIG_DIR: $(echo "$ADOUT" | grep -E 'plugin|hook:')"; fi
# with `claude` in PATH and Claude's home equal to the records' one, the state comes from `claude plugin list --json` (all scopes)
mkdir -p "$T/ad-fakeclaude"; printf '#!/usr/bin/env bash\n[ "$1 $2 $3" = "plugin list --json" ] || exit 1\ncat "$FAKE_CLAUDE_LIST"\n' > "$T/ad-fakeclaude/claude"; chmod +x "$T/ad-fakeclaude/claude"
printf '[{"id":"session-tracker@session-tracker-skill","version":"0.9.0","scope":"local","enabled":false,"installPath":"%s"}]' "$T/ad-cache" > "$T/ad-list-off.json"
printf '[{"id":"session-tracker@session-tracker-skill","version":"0.9.0","scope":"user","enabled":true,"installPath":"%s"}]' "$T/ad-cache" > "$T/ad-list-on.json"
rm -f "$T/ad-claude/settings.json"; printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/x/stk hook"}]}]}}' > "$T/ad-claude/settings.json"
ADOUT=$(ABENV -u STK_LOCAL PATH="$T/ad-fakeclaude:$ADPATH2" CLAUDE_DIR="$T/ad-claude" CLAUDE_CONFIG_DIR="$T/ad-claude" FAKE_CLAUDE_LIST="$T/ad-list-off.json" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" doctor 2>&1)
if has "$ADOUT" "warn   plugin: session-tracker@session-tracker-skill disabled (enabled=false in claude plugin list)" && has "$ADOUT" "ok     hook: stk hook registered in SessionStart"; then ok "doctor AD3: claude plugin list says enabled=false (scope local): not active, the settings.json hook is the only one"; else ko "doctor AD3: list off: $(echo "$ADOUT" | grep -E 'plugin|hook:')"; fi
ADOUT=$(ABENV -u STK_LOCAL PATH="$T/ad-fakeclaude:$ADPATH2" CLAUDE_DIR="$T/ad-claude" CLAUDE_CONFIG_DIR="$T/ad-claude" FAKE_CLAUDE_LIST="$T/ad-list-on.json" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" doctor 2>&1)
if has "$ADOUT" "ok     plugin: session-tracker@session-tracker-skill ($T/ad-cache) (source: claude plugin list" && has "$ADOUT" "warn   hook: stk hook comes from the plugin (hooks/hooks.json) AND from settings.json"; then ok "doctor AD3: claude plugin list says enabled=true: active, and with the hook in settings.json it is a double injection"; else ko "doctor AD3: list on: $(echo "$ADOUT" | grep -E 'plugin|hook:')"; fi
# with CLAUDE_DIR different from the home that `claude` reads, the list does not count: it falls back to the records (and the line says so)
ADOUT=$(ABENV -u STK_LOCAL PATH="$T/ad-fakeclaude:$ADPATH2" CLAUDE_DIR="$T/ad-claude" CLAUDE_CONFIG_DIR="$T/ad-ccd-empty" FAKE_CLAUDE_LIST="$T/ad-list-off.json" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" doctor 2>&1)
if has "$ADOUT" "ok     plugin: session-tracker@session-tracker-skill ($T/ad-cache) (source: records in $ADP"; then ok "doctor AD3: CLAUDE_DIR different from claude's home: source is CLAUDE_DIR's records, not the list"; else ko "doctor AD3: doctor precedence: $(echo "$ADOUT" | grep 'plugin')"; fi
rm -f "$ADP/installed_plugins.json" "$ADP/known_marketplaces.json" "$T/ad-claude/settings.json"
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/x/.local/bin/stk hook 2>/dev/null || true"}]}]}}' > "$T/ad-claude/settings.json"
addoc "$ADPATH2"
if has "$ADOUT" "ok     plugin: no installation record" && has "$ADOUT" "ok     hook: stk hook registered in SessionStart"; then ok "doctor AD3: without a record the settings.json hook alone is the good case (symlink or clone)"; else ko "doctor AD3: no record: $(echo "$ADOUT" | grep -E 'plugin|hook:')"; fi
# an installed_plugins.json that is present but broken is not "no record": doctor says so (the missing file, instead, is)
echo '{not json' > "$ADP/installed_plugins.json"; addoc "$ADPATH2"
if has "$ADOUT" "warn   plugin: $ADP/installed_plugins.json present but unreadable"; then ok "doctor AD3: unreadable plugin record: warn, not a false 'no record'"; else ko "doctor AD3: broken record: $(echo "$ADOUT" | grep plugin)"; fi
rm -f "$ADP/installed_plugins.json"
# what `stk` finds in PATH: the plugin's bin/ (only inside Claude), a symlink to this bin/stk, another installation, another program, the shim
addoc "$ADROOT/bin:$ADPATH2"
if has "$ADOUT" "warn   shim: stk in PATH is the plugin's bin/"; then ok "doctor AD3: stk found in the plugin's bin/: it is there only inside Claude"; else ko "doctor AD3: plugin bin: $(echo "$ADOUT" | grep shim)"; fi
mkdir -p "$T/ad-sym"; ln -sfn "$ADROOT/bin/stk" "$T/ad-sym/stk"; addoc "$T/ad-sym:$ADPATH2"
if has "$ADOUT" "warn   shim: $T/ad-sym/stk is a symlink or a copy of this installation"; then ok "doctor AD3: symlink to this bin/stk: does not follow updates"; else ko "doctor AD3: symlink: $(echo "$ADOUT" | grep shim)"; fi
mkdir -p "$T/ad-old/bin"; printf '#!/usr/bin/env bash\n# stk — session-tracker (old installation)\n' > "$T/ad-old/bin/stk"; chmod +x "$T/ad-old/bin/stk"; ln -sfn "$T/ad-old/bin/stk" "$T/ad-sym/stk"; addoc "$T/ad-sym:$ADPATH2"
if has "$ADOUT" "warn   shim: $T/ad-sym/stk is a symlink or a copy of another session-tracker installation ($(cd "$T/ad-old/bin" && pwd -P)/stk)"; then ok "doctor AD3: symlink to another session-tracker stk: names it as another installation"; else ko "doctor AD3: other installation: $(echo "$ADOUT" | grep shim)"; fi
addoc "$T/ad-other:$ADPATH2"
if has "$ADOUT" "warn   shim: \`stk\` in PATH is another program ($T/ad-other/stk)"; then ok "doctor AD3: another program called stk (a name collision)"; else ko "doctor AD3: other program: $(echo "$ADOUT" | grep shim)"; fi
addoc "$ADBIN:$ADPATH2" STK_PLUGIN_ROOT="$ADROOT"
if has "$ADOUT" "ok     shim: $ADBIN/stk -> $ADROOT/bin/stk (this installation)"; then ok "doctor AD3: the shim that resolves this installation is the only ok"; else ko "doctor AD3: shim ok: $(echo "$ADOUT" | grep shim)"; fi
addoc "$ADBIN:$ADPATH2" STK_PLUGIN_ROOT="$T/ad-mkt/plug"
if has "$ADOUT" "warn   shim: shim $ADBIN/stk resolves $T/ad-mkt/plug/bin/stk, but this stk runs from $ADROOT/bin/stk"; then ok "doctor AD3: shim that resolves another installation: two installations"; else ko "doctor AD3: shim elsewhere: $(echo "$ADOUT" | grep shim)"; fi
addoc "$ADBIN:$ADPATH2"
if has "$ADOUT" "warn   shim: shim $ADBIN/stk resolves no installation"; then ok "doctor AD3: shim without a target (no record, PATH without other stk)"; else ko "doctor AD3: empty shim: $(echo "$ADOUT" | grep shim)"; fi
# --remote: a fake ssh that RUNS the remote probe with sh, with a PATH per host ($T/ad-remote/<host>/bin): hubx has a session-tracker
# bin/stk (exit 0), broken a shim without a record (126), foreign another program called stk (125), nope nothing (127),
# down is unreachable (255). The hosts are remote_aliases + known_nodes minus this node, canon_host is NOT there (rsync, flock, uv and git run there, not stk)
mkdir -p "$T/ad-fakebin" "$T/ad-remote/hubx/bin" "$T/ad-remote/broken/bin" "$T/ad-remote/foreign/bin" "$T/ad-remote/nope/bin" "$T/ad-remote/down/bin"
printf '#!/usr/bin/env bash\n# stk — fake remote\n' > "$T/ad-remote/hubx/bin/stk"; chmod +x "$T/ad-remote/hubx/bin/stk"
install -m 755 "$ADROOT/shim/stk" "$T/ad-remote/broken/bin/stk"
printf '#!/usr/bin/env bash\necho other; exit 2\n' > "$T/ad-remote/foreign/bin/stk"; chmod +x "$T/ad-remote/foreign/bin/stk"
printf '#!/usr/bin/env bash\n# fake ssh: $5 is the host, $6 the command; the command really runs, in sh, with the PATH of that host\n[ "$5" = down ] && exit 255\nPATH="%s/ad-remote/$5/bin:%s" CLAUDE_DIR="%s/ad-nothing" sh -c "$6"\n' "$T" "$ADPATH" "$T" > "$T/ad-fakebin/ssh"; chmod +x "$T/ad-fakebin/ssh"
ADOUT=$(ABENV -u STK_LOCAL PATH="$T/ad-fakebin:$ADPATH2" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" STK_NODE=testnode STK_REMOTE_ALIASES="hubx, nope" STK_KNOWN_NODES="testnode, down, broken, foreign" STK_CANON_MODE=ssh STK_CANON_HOST=canonhost STK_CANON_PATH=/srv/s bash "$ADROOT/bin/stk" doctor --remote 2>&1); ADRC=$?
if has "$ADOUT" "ok     remotes: hubx: stk in $T/ad-remote/hubx/bin/stk" && has "$ADOUT" "warn   remotes: nope: stk is not in the ssh shell PATH (exit 127)" && has "$ADOUT" "warn   remotes: down: ssh cannot reach the host (exit 255)" && has "$ADOUT" "warn   remotes: broken: stk is there ($T/ad-remote/broken/bin/stk) but it is a shim that resolves no installation (exit 126)" && has "$ADOUT" "warn   remotes: foreign: \`stk\` in the ssh shell PATH is another program ($T/ad-remote/foreign/bin/stk)"; then ok "doctor AD3: --remote runs the probe on remote_aliases and known_nodes: bin/stk, missing, host down, shim without a record, other program"; else ko "doctor AD3: --remote: rc=$ADRC $(echo "$ADOUT" | grep remotes)"; fi
ADREM=$(echo "$ADOUT" | grep '^[a-z]*  *remotes:')
if ! has "$ADREM" "canonhost" && ! has "$ADREM" "testnode" && [ "$(echo "$ADREM" | wc -l | tr -d ' ')" = "5" ]; then ok "doctor AD3: --remote does not probe canon_host nor this node (5 remotes lines)"; else ko "doctor AD3: too many hosts: $ADREM"; fi
if grep -q "BatchMode=yes" "$ADROOT/helpers/doctor.py" && grep -q "ConnectTimeout=5" "$ADROOT/helpers/doctor.py"; then ok "doctor AD3: the --remote ssh is BatchMode with a connection timeout"; else ko "doctor AD3: ssh options"; fi
addoc "$ADPATH2" STK_REMOTE_ALIASES="hubx" STK_KNOWN_NODES="testnode, k2" STK_NODE=testnode
if has "$ADOUT" "ok     remotes: 2 hosts (hubx, k2): stk doctor --remote" && ! has "$ADOUT" "hubx: stk"; then ok "doctor AD3: without --remote no ssh, only the list of the hosts (aliases and known nodes minus this one)"; else ko "doctor AD3: without --remote: $(echo "$ADOUT" | grep remotes)"; fi
ADOUT=$(ABENV -u STK_LOCAL PATH="$T/ad-fakebin:$ADPATH2" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" doctor --remote 2>&1)
if has "$ADOUT" "ok     remotes: no alias"; then ok "doctor AD3: --remote without hosts says so"; else ko "doctor AD3: empty --remote: $(echo "$ADOUT" | grep remotes)"; fi
# doctor_remotes (issue 36): the hosts to probe; an alias that is only a pilot target gives no warning, and the output names it.
# adrem [--remote] [VAR=val...]: the lines about the remotes; nope and down would each give a warning
adrem(){ local r=""; if [ "${1:-}" = --remote ]; then r=--remote; shift; fi
    ABENV -u STK_LOCAL PATH="$T/ad-fakebin:$ADPATH2" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" STK_NODE=testnode STK_REMOTE_ALIASES="nope, down, hubx" STK_KNOWN_NODES="testnode, hubx" "$@" bash "${ADSTK:-$ADROOT/bin/stk}" doctor $r 2>&1 | grep '^[a-z]*  *remotes:'; }
eq "doctor AD6: without doctor_remotes every alias is probed, as before" "$(adrem --remote | cut -c1-20 | paste -sd'|' -)" "warn   remotes: nope|warn   remotes: down|ok     remotes: hubx"
ADREM=$(adrem --remote STK_DOCTOR_REMOTES="hubx, testnode")
eq "doctor AD6: with it only its hosts, minus this node, and the others are named" "$ADREM" "ok     remotes: not checked, because doctor_remotes does not name them: nope, down
ok     remotes: hubx: stk in $T/ad-remote/hubx/bin/stk"
eq "doctor AD6: ... a host of that list which lost stk still gives a warning" "$(adrem --remote STK_DOCTOR_REMOTES="hubx foreign" | grep -c '^warn   remotes: foreign:')" "1"
eq "doctor AD6: ... also without --remote" "$(adrem STK_DOCTOR_REMOTES=hubx | cut -c1-41 | paste -sd'|' -)" "ok     remotes: not checked, because doct|ok     remotes: 1 hosts (hubx): stk docto"
eq "doctor AD6: ... and when it names this node alone" "$(adrem --remote STK_DOCTOR_REMOTES=testnode | tail -1)" "ok     remotes: no host in doctor_remotes besides this node: nothing to check"
mkdir -p "$T/ad-xdg/session-tracker"; printf 'doctor_remotes = hubx\n' > "$T/ad-xdg/session-tracker/config"; ADREM=$(ABENV -u STK_LOCAL PATH="$ADPATH2" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/ad-xdg" STK_LOCAL="$T/ad-local" STK_REMOTE_ALIASES=nope bash "$ADROOT/bin/stk" doctor 2>&1)
if has "$ADREM" "ok     remotes: 1 hosts (hubx)" && ! has "$ADREM" "unknown key"; then ok "doctor AD6: the key is read from the config file"; else ko "doctor AD6: file: $(echo "$ADREM" | grep -E 'remotes|unknown')"; fi
mkdir -p "$T/ad-mut/bin"; cp "$STK" "$T/ad-mut/bin/"; cp -R "$H" "$T/ad-mut/helpers"; sedi 's/ if cfg\["doctor_remotes"\] else named$/ if False else named/' "$T/ad-mut/helpers/doctor.py"; ADSTK="$T/ad-mut/bin/stk"
eq "mutation AD6: without the key the two aliases warn again" "$(adrem --remote STK_DOCTOR_REMOTES=hubx | grep -c '^warn')" "2"; unset ADSTK
if ABENV PATH="$ADPATH2" CLAUDE_DIR="$T/ad-claude" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$T/ad-local" bash "$ADROOT/bin/stk" doctor --bogus >/dev/null 2>&1; then ko "doctor AD3: --bogus accepted"; else ok "doctor AD3: unknown argument rejected"; fi

# AD5: CLAUDE_CONFIG_DIR applies to the whole of stk: scan reads the transcripts of that home, the open-tab guard its sessions/, and
# triage.py (via dashboard --triage) the same folders, because stk exports CLAUDE_DIR
AD5=dddd0000-0000-0000-0000-00000000dd01; mkdir -p "$T/ad5-cfg/projects/-ad5" "$T/ad5-cfg/sessions" "$T/ad5-empty/projects" "$T/ad5-empty/sessions" "$STK_CANON_PATH/testnode/-ad5"
printf '{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/ad5","uuid":"u1","sessionId":"%s"}\n' "$AD5" > "$T/ad5-cfg/projects/-ad5/$AD5.jsonl"
sleep 300 & AD5P=$!
printf '{"sessionId":"%s","pid":%s}' "$AD5" "$AD5P" > "$T/ad5-cfg/sessions/$AD5.json"
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nproject: ad5\nproject_path: /ad5\nencoded_project: "-ad5"\nstatus: active\nstatus_source: auto\nlast_activity_at: 2026-06-07T08:00:00Z\n---\n## extracted\n\n## user_notes\n' "$AD5" > "$STK_CANON_PATH/testnode/-ad5/$AD5.md"
bash "$STK" index >/dev/null 2>&1
ad5(){ env -u CLAUDE_DIR CLAUDE_CONFIG_DIR="$1" bash "$STK" "${@:2}"; }
if ad5 "$T/ad5-cfg" scan --all 2>/dev/null | jq -r .session_id | grep -q "^$AD5\$"; then ok "AD5: scan with CLAUDE_CONFIG_DIR alone reads the transcripts of that home"; else ko "AD5: scan with CLAUDE_CONFIG_DIR does not see the session"; fi
if ad5 "$T/ad5-empty" scan --all 2>/dev/null | jq -r .session_id | grep -q "^$AD5\$"; then ko "AD5: scan with an empty CLAUDE_CONFIG_DIR still sees the session (reads elsewhere)"; else ok "AD5: scan with an empty CLAUDE_CONFIG_DIR sees nothing (the check can say no)"; fi
if ad5 "$T/ad5-cfg" close --session "$AD5" --status done >/dev/null 2>&1; then ko "AD5: the open-tab guard does not read sessions/ of CLAUDE_CONFIG_DIR"; else ok "AD5: the open-tab guard reads sessions/ of CLAUDE_CONFIG_DIR and refuses"; fi
TRI=$(ad5 "$T/ad5-cfg" dashboard --triage 2>/dev/null | grep -o 'open now [0-9]*' | head -1)
eq "AD5: dashboard --triage sees the live tab in the same home (CLAUDE_DIR exported to the helpers)" "$TRI" "open now 1"
TRI=$(ad5 "$T/ad5-empty" dashboard --triage 2>/dev/null | grep -o 'open now [0-9]*' | head -1)
eq "AD5: with an empty home the triage sees no live tabs (the check can say no)" "$TRI" "open now 0"
kill "$AD5P" 2>/dev/null

echo "== AE: where reads the store index in local mode and requires a declared map; scan, merge.py and the lock refuse relative paths; doctor validates the slug and reports a relative data_dir once; the hook says when the naming context is degraded =="
AE=eeee0000-0000-0000-0000-0000000000
# AE1: canon_mode=local, no --index: the cluster comes from <store>/index.jsonl, not from the
# mirror canon/ (what an earlier canon_mode=ssh or version left). The mirror holds a canary row on another node:
# if where read it, the candidate would be that node.
mkdir -p "$T/ae-local/store" "$T/ae-local/canon"; cp "$WNM" "$T/ae-local/naming-map.yaml"
printf '{"session_id":"ae-store-1","node":"alpha","project_path":"/home/u/code/acme-site","name":"acme-deploy-setup","name_source":"user","class":"task","status":"active","tags":["acme"],"last_activity_at":"2026-06-20T10:00:00Z","dormancy_risk":"low"}\n' > "$T/ae-local/store/index.jsonl"
printf '{"session_id":"ae-mirror-1","node":"mirrornode","project_path":"/home/u/code/acme-site","name":"acme-deploy-setup","name_source":"user","class":"task","status":"active","tags":["acme"],"last_activity_at":"2026-06-21T10:00:00Z","dormancy_risk":"low"}\n' > "$T/ae-local/canon/index.jsonl"
aew(){ ABENV STK_LOCAL="$T/ae-local" XDG_CONFIG_HOME="$T/xdg-none" "$@" bash "$STK" where --node bravo --cwd /Users/x/acme-site; }
J=$(aew); RC=$?
eq "where AE1: canon_mode=local without --index reads the store index (candidate on alpha, not the mirror's node)" "$(echo "$J"|jq -r '.candidates[0].node')" "alpha"
eq "where AE1: verdict elsewhere from the store" "$(echo "$J"|jq -r .verdict)" "elsewhere"
J=$(aew STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/s)
eq "where AE1: with canon_mode=ssh the mirror is the local copy and is read (the control can say no)" "$(echo "$J"|jq -r '.candidates[0].node')" "mirrornode"
J=$(ABENV STK_LOCAL="$T/ae-local" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" where --node bravo --cwd /Users/x/acme-site --index "$T/ae-local/canon/index.jsonl")
eq "where AE1: an explicit --index is taken as is, whatever the mode (the mirror's row)" "$(echo "$J"|jq -r '.candidates[0].node')" "mirrornode"
# AE2: a map declared in config (file or env) but missing stops where with exit 2 and names it;
# the default path missing is still "no map"; a relative map is a config error.
mkdir -p "$T/xdg-ae-nm/session-tracker" "$T/ae-nomap"; printf 'naming_map = %s/ae-nope.yaml\n' "$T" > "$T/xdg-ae-nm/session-tracker/config"
OUTW=$(ABENV STK_LOCAL="$T/ae-nomap" XDG_CONFIG_HOME="$T/xdg-ae-nm" bash "$STK" where --node bravo --cwd /x/foo-repo --index /dev/null 2>/dev/null); RC=$?
eq "where AE2: naming_map declared but missing -> exit 2" "$RC" "2"
if has "$OUTW" '"naming_map_error"' && has "$OUTW" "declared but missing ($T/ae-nope.yaml)"; then ok "where AE2: the JSON carries naming_map_error with the path"; else ko "where AE2: output: $OUTW"; fi
OUTW=$(ABENV STK_LOCAL="$T/ae-nomap" STK_NAMING_MAP="$T/ae-nope.yaml" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" where --node bravo --cwd /x/foo-repo --index /dev/null --human 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 2 ] && has "$OUTW" "where: naming_map declared but missing"; then ok "where AE2: declared by env, --human says it on stderr and exits 2"; else ko "where AE2: env + --human: rc=$RC $OUTW"; fi
J=$(ABENV STK_LOCAL="$T/ae-nomap" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" where --node bravo --cwd /x/foo-repo --index /dev/null); RC=$?
eq "where AE2: the default map path missing is 'no map' (exit 0)" "$RC" "0"
eq "where AE2: ... and the subject falls back to the folder name" "$(echo "$J"|jq -r .current.subject)" "foo-repo"
printf 'contexts: [a, b]\n' > "$T/ae-bad.yaml"
OUTW=$(ABENV STK_LOCAL="$T/ae-nomap" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" where --node bravo --cwd /x/foo-repo --index /dev/null --naming-map "$T/ae-bad.yaml" 2>/dev/null); RC=$?
if [ "$RC" -eq 2 ] && has "$OUTW" '"naming_map_error"'; then ok "where AE2: a malformed map is an error too (exit 2), not a map with no entries"; else ko "where AE2: malformed map: rc=$RC $OUTW"; fi
ERRW=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="$T/ae-nomap" STK_NAMING_MAP=rel-map.yaml XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" where --node bravo --cwd /x/foo-repo --index /dev/null 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$ERRW" "naming_map=rel-map.yaml relative"; then ok "where AE2: a relative naming_map stops where before reading the map in the current folder"; else ko "where AE2: relative map: rc=$RC $ERRW"; fi
# AE3: scan, merge.py and the lock of index/publish refuse a relative path and create nothing in the cwd
ERRS=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="rel-data" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" scan --all 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 0 ] && has "$ERRS" "data_dir=rel-data relative" && [ ! -e "$T/ac-cwd/rel-data" ]; then ok "scan AE3: a relative data_dir stops scan and nothing is created in the cwd"; else ko "scan AE3: rc=$RC $ERRS $(ls "$T/ac-cwd" | tr '\n' ' ')"; fi
ERRM=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="rel-data" XDG_CONFIG_HOME="$T/xdg-none" $PY "$H/merge.py" 2>&1 >/dev/null); RC=$?
if [ "$RC" -eq 2 ] && has "$ERRM" "merge.py: data_dir=rel-data relative:" && [ ! -e "$T/ac-cwd/rel-data" ]; then ok "merge AE3: merge.py exits 2 on a relative data_dir before reading or writing"; else ko "merge AE3: rc=$RC $ERRM"; fi
ERRM=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="$T/ae-merge-abs" XDG_CONFIG_HOME="$T/xdg-none" $PY "$H/merge.py" 2>&1 >/dev/null); RC=$?
if [ "$RC" -ne 2 ] && has "$ERRM" "manifest.jsonl"; then ok "merge AE3: control, with an absolute data_dir merge.py gets past the check (and misses the manifest)"; else ko "merge AE3: control: rc=$RC $ERRM"; fi
mkdir -p "$T/ae-lock"
for sub in index publish; do
    ERRL=$(cd "$T/ac-cwd" && ABENV STK_LOCAL="$T/ae-lock" STK_CANON_LOCK=rel.lock XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" $sub 2>&1 >/dev/null); RC=$?
    if [ "$RC" -ne 0 ] && has "$ERRL" "STK_CANON_LOCK=rel.lock relative" && [ ! -e "$T/ac-cwd/rel.lock" ]; then ok "lock AE3: $sub refuses a relative STK_CANON_LOCK and creates no lockfile in the cwd"; else ko "lock AE3: $sub: rc=$RC $ERRL $(ls "$T/ac-cwd" | tr '\n' ' ')"; fi
done
if (cd "$T/ac-cwd" && ABENV STK_LOCAL="$T/ae-lock" STK_CANON_LOCK="$T/ae-abs.lock" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" index >/dev/null 2>&1) && [ -e "$T/ae-abs.lock" ]; then ok "lock AE3: control, an absolute STK_CANON_LOCK is used as is"; else ko "lock AE3: absolute lock refused or not created"; fi
# AE4: doctor validates the node slug with the lexicon of `stk init --node`, and a relative
# data_dir is one error, not three (canon_path and naming_map derived from it are not repeated)
aedoc(){ ACOUT=$(cd "$T/ac-cwd" && ABENV env -u STK_LOCAL -u STK_NODE CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$1" "${@:2}" bash "$STK" doctor 2>&1); ACRC=$?; }
mkdir -p "$T/xdg-ae-doc/session-tracker"
printf 'node = My Node\ndata_dir = %s/ae-doc\n' "$T" > "$T/xdg-ae-doc/session-tracker/config"
aedoc "$T/xdg-ae-doc"
if [ "$ACRC" -eq 1 ] && has "$ACOUT" 'error  node: `My Node` is not a slug'; then ok "doctor AE4: node that is not a slug -> error, exit 1"; else ko "doctor AE4: node 'My Node': rc=$ACRC $(printf '%s' "$ACOUT" | grep -E 'node|doctor:')"; fi
printf 'data_dir = %s/ae-doc\n' "$T" > "$T/xdg-ae-doc/session-tracker/config"; mkdir -p "$T/ae-doc"; printf 'Bad Slug\n' > "$T/ae-doc/node"
aedoc "$T/xdg-ae-doc"
if [ "$ACRC" -eq 1 ] && has "$ACOUT" 'error  node: `Bad Slug` is not a slug'; then ok "doctor AE4: the slug from the node file is checked too"; else ko "doctor AE4: node file: rc=$ACRC $(printf '%s' "$ACOUT" | grep -E 'node|doctor:')"; fi
printf 'node = my-node.1\ndata_dir = %s/ae-doc\n' "$T" > "$T/xdg-ae-doc/session-tracker/config"
aedoc "$T/xdg-ae-doc"
if [ "$ACRC" -eq 0 ] && has "$ACOUT" 'ok     node: my-node.1'; then ok "doctor AE4: control, a valid slug is ok"; else ko "doctor AE4: valid slug: rc=$ACRC $(printf '%s' "$ACOUT" | grep -E 'node|doctor:')"; fi
printf 'data_dir = rel-data\n' > "$T/xdg-ae-doc/session-tracker/config"
aedoc "$T/xdg-ae-doc"
NPE=$(printf '%s\n' "$ACOUT" | grep -c '^error  path:')
if [ "$ACRC" -eq 1 ] && [ "$NPE" = "1" ] && has "$ACOUT" 'error  path: data_dir=rel-data relative:' && [ ! -e "$T/ac-cwd/rel-data" ]; then ok "doctor AE4: a relative data_dir is reported once (derived canon_path and naming_map not repeated)"; else ko "doctor AE4: relative data_dir: rc=$ACRC path errors=$NPE"; fi
printf 'data_dir = rel-data\nnaming_map = rel-map.yaml\n' > "$T/xdg-ae-doc/session-tracker/config"
aedoc "$T/xdg-ae-doc"
NPE=$(printf '%s\n' "$ACOUT" | grep -c '^error  path:')
if [ "$NPE" = "2" ] && has "$ACOUT" 'error  path: naming_map=rel-map.yaml relative:'; then ok "doctor AE4: a naming_map the user wrote is still reported next to data_dir (the control can say no)"; else ko "doctor AE4: explicit relative map: path errors=$NPE"; fi
# AE5: without uv in the hook's PATH the hook injects the rest, the text says the naming context
# was not resolved, and the log says degraded; with a helper that fails the reason is its exit code
mkdir -p "$T/ae-hook" "$T/ae-fakeuv"; printf '#!/bin/sh\nexit 3\n' > "$T/ae-fakeuv/uv"; chmod +x "$T/ae-fakeuv/uv"
OUTH=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AE}51" | ABENV env PATH=/usr/bin:/bin STK_LOCAL="$T/ae-hook" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if has "$OUTH" "Naming context NOT resolved" && has "$OUTH" "no-uv" && has "$OUTH" "/rename wip-"; then ok "hook AE5: without uv the hook still injects and says the naming context was not resolved"; else ko "hook AE5: no uv: ${OUTH:0:200}"; fi
if grep -q "	inject:startup degraded:naming-context:no-uv$" "$T/ae-hook/hook.log"; then ok "hook AE5: the log says inject ... degraded:naming-context:no-uv"; else ko "hook AE5: log: $(tail -1 "$T/ae-hook/hook.log")"; fi
OUTH=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AE}52" | ABENV env PATH="$T/ae-fakeuv:$PATH" STK_LOCAL="$T/ae-hook" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if has "$OUTH" "Naming context NOT resolved" && has "$OUTH" "helper-rc=3" && grep -q "	inject:startup degraded:naming-context:helper-rc=3$" "$T/ae-hook/hook.log"; then ok "hook AE5: a helper that fails is degraded with its exit code, in the text and in the log"; else ko "hook AE5: failing helper: ${OUTH:0:200} / $(tail -1 "$T/ae-hook/hook.log")"; fi
OUTH=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AE}53" | ABENV STK_LOCAL="$T/ae-hook" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if ! has "$OUTH" "NOT resolved" && has "$OUTH" "/rename wip-" && grep -q "	inject:startup$" "$T/ae-hook/hook.log"; then ok "hook AE5: control, with uv the context is resolved and the log line has no degraded mark"; else ko "hook AE5: control: ${OUTH:0:200} / $(tail -1 "$T/ae-hook/hook.log")"; fi

# AE6 (kb_layout): the folder names of a knowledge base are data of the map, not literals of the
# resolver. The suite's map declares root wiki / orgs_dir teams / token wk: a folder tree under another
# root is NOT a kb, whatever its folders are called.
eq "naming AE6: a kb root with another name is not a kb (recognition comes from the map, not from a literal)" "$($PY "$H/naming.py" context --cwd /h/base/depts/acme/product --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .kind)" "unknown"
eq "naming AE6: ... nor a tier under it" "$($PY "$H/naming.py" context --cwd /h/base/alpha/x --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .kind)" "unknown"
# a root or an orgs folder with a name the map does not declare, next to the declared ones, must not be
# recognized either (only the map's names count)
eq "naming AE6: a root the map does not declare is not recognized next to the declared orgs folder" "$($PY "$H/naming.py" context --cwd /h/kb/teams/acme/product --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .kind)" "unknown"
eq "naming AE6: an orgs folder the map does not declare is not recognized under the declared root" "$($PY "$H/naming.py" context --cwd /h/wiki/orgs/acme/product --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r .kind)" "unknown"
eq "naming AE6: control, the declared root resolves the org" "$($PY "$H/naming.py" context --cwd /h/wiki/teams/acme/product --naming-map "$STK_LOCAL/naming-map.yaml" | jq -r '"\(.kind) \(.subject)"')" "kb-org acme-kb-product"
printf 'contexts: {}\nkb_layout: {root: notes, orgs_dir: clients, token: nt}\nkb_tiers:\n  team: t\nkb_orgs:\n  acme:\n    umbrella: acme-notes\n    repos: {}\n' > "$T/ae-layout2.yaml"
eq "naming AE6: another layout resolves its own tier folder with its own token" "$($PY "$H/naming.py" context --cwd /h/notes/team/net --naming-map "$T/ae-layout2.yaml" | jq -r '"\(.kind) \(.subject)"')" "kb-tier nt-t-net"
eq "naming AE6: another layout resolves its own orgs folder" "$($PY "$H/naming.py" context --cwd /h/notes/clients/acme/docs --naming-map "$T/ae-layout2.yaml" | jq -r '"\(.kind) \(.subject)"')" "kb-org acme-notes"
eq "naming AE6: the guard accepts the name with that token" "$($PY "$H/naming.py" check --cwd /h/notes/team/net --name nt-t-net-router-check --naming-map "$T/ae-layout2.yaml" --naming-md "$H/../references/naming.md" >/dev/null 2>&1; echo $?)" "0"
eq "naming AE6: ... and rejects the token of the suite's map" "$($PY "$H/naming.py" check --cwd /h/notes/team/net --name wk-t-net-router-check --naming-map "$T/ae-layout2.yaml" --naming-md "$H/../references/naming.md" >/dev/null 2>&1; echo $?)" "1"
printf 'contexts: {}\nkb_tiers:\n  alpha: al\n' > "$T/ae-nolayout.yaml"
OUTK=$($PY "$H/naming.py" check --cwd /h/wiki/alpha/x --name wk-al-x-fix --naming-map "$T/ae-nolayout.yaml" 2>/dev/null); RC=$?
if [ "$RC" -eq 2 ] && has "$OUTK" '`kb_layout` (root, orgs_dir, token) is missing'; then ok "naming AE6: kb_tiers without kb_layout -> exit 2 and the reason names kb_layout (not a silent off)"; else ko "naming AE6: no layout: rc=$RC $OUTK"; fi
printf 'contexts: {}\nkb_layout: {root: wiki, orgs_dir: teams}\n' > "$T/ae-badlayout.yaml"
OUTK=$($PY "$H/naming.py" check --cwd /h/wiki/alpha/x --name wk-al-x-fix --naming-map "$T/ae-badlayout.yaml" 2>/dev/null); RC=$?
if [ "$RC" -eq 2 ] && has "$OUTK" '`kb_layout` is not a mapping'; then ok "naming AE6: kb_layout without token -> exit 2 and the reason names kb_layout"; else ko "naming AE6: bad layout: rc=$RC $OUTK"; fi
printf 'contexts: {}\nkb_layout: {root: wiki, orgs_dir: teams, token: WK}\n' > "$T/ae-badlayout2.yaml"
printf 'contexts: {}\nkb_layout: {root: wiki, orgs_dir: teams, token: wk, extra: x}\n' > "$T/ae-badlayout3.yaml"
eq "naming AE6: kb_layout with an unknown key (and a valid value) -> exit 2: the key set is checked, not only the values" "$($PY "$H/naming.py" check --cwd /h/wiki/alpha/x --name wk-al-x-fix --naming-map "$T/ae-badlayout3.yaml" >/dev/null 2>&1; echo $?)" "2"
# without kb_layout no folder name is a kb, whatever it is called: several candidate names, built from
# variables, so that a resolver falling back to a built-in layout when the section is absent is caught (the
# suite's own map always has the section, so the other AE6 checks cannot see that fallback)
printf 'contexts: {other: oth}\n' > "$T/ae-ctxonly.yaml"
for r in kb wiki; do for o in orgs teams; do
    mkdir -p "$T/h/$r/$o/other/fnx/.git"
    eq "naming AE6: no kb_layout -> <root>/<orgs>/<org>/<repo> is not a kb org (contexts-only map, candidate ${r:0:1}/${o:0:1})" "$($PY "$H/naming.py" context --cwd "$T/h/$r/$o/other/fnx" --naming-map "$T/ae-ctxonly.yaml" | jq -r '"\(.kind) \(.subject)"')" "unknown fnx"
done; done
eq "naming AE6: kb_layout token outside [a-z0-9] -> exit 2" "$($PY "$H/naming.py" check --cwd /h/wiki/alpha/x --name wk-al-x-fix --naming-map "$T/ae-badlayout2.yaml" >/dev/null 2>&1; echo $?)" "2"
printf 'contexts: {}\n' > "$T/ae-nokb.yaml"
eq "naming AE6: no kb sections at all: a folder under any root is unknown and a generic name passes" "$($PY "$H/naming.py" check --cwd /h/wiki/alpha/x --name wiki-thing-fix --naming-map "$T/ae-nokb.yaml" --naming-md "$H/../references/naming.md" >/dev/null 2>&1; echo $?)" "0"
if ABENV STK_LOCAL="$STK_LOCAL" CLAUDE_DIR="$T/ac-claude" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" doctor 2>&1 | grep -q 'kb_layout wiki/teams, token wk'; then ok "doctor AE6: the naming_map line shows the kb layout"; else ko "doctor AE6: layout not shown"; fi

# AE7: a bad hook_ask_intent value is logged once even when the placement clause (which reuses the answer) is on
mkdir -p "$T/ae-hook2"
printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "${AE}71" | ABENV STK_HOOK_ASK_INTENT=maybe STK_HOOK_PLACEMENT=on STK_LOCAL="$T/ae-hook2" XDG_CONFIG_HOME="$T/xdg-none" bash "$STK" hook >/dev/null 2>&1
eq "hook AE7: hook_ask_intent=maybe with placement on is logged once" "$(grep -c 'warn:hook_ask_intent=maybe' "$T/ae-hook2/hook.log")" "1"

echo "== AF: remote command quoting, -u alias lexicon, pull failures, frontmatter delimiter lines, YAML-safe note stub, children kept, link events, branch clause with an intent, push retry, exclusive temp files =="
AF=ffff0000-0000-0000-0000-0000000000
AFENV(){ env -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_PATH -u STK_CANON_GIT -u STK_NAMING_POLICY -u STK_NAMING_MAP -u STK_HOOK_ASK_INTENT -u STK_HOOK_PLACEMENT -u STK_HOOK_PRIMARY_CHECK -u STK_HOOK_TMUX_TAB -u TMUX_PANE "$@"; }
mkdir -p "$T/af-bin" "$T/af-host/srv" "$T/af-local" "$T/xdg-af"; AFLOG="$T/af-ssh.log"; : > "$AFLOG"
# fake ssh: records "ssh <host> <command>"; host `down` is unreachable (255); `test -e <path>` is evaluated under $T/af-host, the host's filesystem
cat > "$T/af-bin/ssh" <<EOF
#!/usr/bin/env bash
host=""; cmd=""; skip=0
for a in "\$@"; do if [ "\$skip" = 1 ]; then skip=0; continue; fi; case "\$a" in -o) skip=1;; *) if [ -z "\$host" ]; then host="\$a"; else cmd="\$a"; fi;; esac; done
printf 'ssh %s %s\n' "\$host" "\$cmd" >> "$AFLOG"
[ "\$host" = down ] && exit 255
case "\$cmd" in "p="*|"test -e "*) cmd=\${cmd//\/srv\//$T\/af-host\/srv\/}; sh -c "\$cmd"; exit \$?;; *" stk - "*) cat > /dev/null;; esac   # the script of index comes on stdin: a real host reads it
exit 0
EOF
# fake rsync: a host:path operand is read by a shell, as on the host, and mapped to $T/af-host<path> (host `down`: 255), then the real rsync runs, so partial transfers keep their exit code
cat > "$T/af-bin/rsync" <<EOF
#!/usr/bin/env bash
args=(); for a in "\$@"; do case "\$a" in down:*) printf 'rsync %s\n' "\$*" >> "$AFLOG"; exit 255;; *:/*) eval "a=\${a#*:}"; args+=("$T/af-host\$a");; *) args+=("\$a");; esac; done
printf 'rsync %s\n' "\$*" >> "$AFLOG"
exec "$REAL_RSYNC" "\${args[@]}"
EOF
chmod +x "$T/af-bin/ssh" "$T/af-bin/rsync"
af(){ AFENV PATH="$T/af-bin:$PATH" STK_LOCAL="$T/af-local" XDG_CONFIG_HOME="$T/xdg-af" STK_NODE=testnode "$@"; }
afget(){ $PY -c "import yaml,sys,re;d=yaml.safe_load(re.split(r'(?m)^---[ \t]*\$\n?',open(sys.argv[1]).read(),2)[1]);print(d.get(sys.argv[2],''))" "$1" "$2" 2>&1; }
afdg(){ printf '{"session_id":"%s","lang":"en","goal":"g","summary":"s","done":[],"open":[],"decisions":[],"internal_branches":[],"pilot_candidates":[],"proposed_status":"active","tags":[]}\n' "$1"; }
# mkmut <name> <python-file-or-empty> <python replace old> <python replace new>: a copy of stk whose helpers/ links the real ones except one rewritten file
mkmut(){ mkdir -p "$T/mut-$1/bin" "$T/mut-$1/helpers"; cp "$STK" "$T/mut-$1/bin/stk"; chmod +x "$T/mut-$1/bin/stk"; ln -sfn "$(cd "$H/../references" && pwd)" "$T/mut-$1/references"
  for hf in "$H"/*.py; do cp "$hf" "$T/mut-$1/helpers/$(basename "$hf")"; done   # copies, not links: realpath(__file__) must stay in the mutant folder
  if [ -n "$2" ]; then rm -f "$T/mut-$1/helpers/$2"; $PY - "$H/$2" "$T/mut-$1/helpers/$2" "$3" "$4" <<'EOF'
import sys; src, dst, old, new = sys.argv[1:5]; s = open(src).read()
assert s.count(old) == 1, f"{src}: {s.count(old)} occurrences of the mutation target"
open(dst, "w").write(s.replace(old, new))
EOF
  fi; }
PATH="$T/af-bin:$PATH" ssh canary true; if grep -q '^ssh canary true$' "$AFLOG"; then ok "AF0: the fake ssh records"; else ko "AF0: fake ssh does not record"; fi
# AF1: canon_path, the lock and the commit message reach the host as single words (a `;` or a space is data, not a second command)
EPAF1=$(mkw "${AF}01" /x/foo-repo); af bash "$STK" note --session "${AF}01" --kind intent "af" >/dev/null 2>&1
: > "$AFLOG"; af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH='/srv/a b; id' bash "$STK" sync publish >/dev/null 2>&1
if grep -qF 'ssh hubx mkdir -p /srv/a\ b\;\ id/testnode' "$AFLOG" && ! grep -qF 'mkdir -p /srv/a b; id' "$AFLOG"; then ok "quote AF1: canon_path reaches the host as one word in the publish mkdir"; else ko "quote AF1: mkdir line: $(grep mkdir "$AFLOG")"; fi
: > "$AFLOG"; af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH='/srv/a b; id' bash "$STK" index >/dev/null 2>&1
if grep -qF 'flock /srv/a\ b\;\ id/.stk.lock sh -c' "$AFLOG" && grep -qF ' stk - /srv/a\ b\;\ id' "$AFLOG"; then ok "quote AF1: the lock and the path are quoted in the index command"; else ko "quote AF1: index line: $(grep flock "$AFLOG")"; fi
mkdir -p "$T/af-host/srv/a b; id/testnode"   # the fake rsync maps the slice here: it must exist for the git script to be reached
: > "$AFLOG"; af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH='/srv/a b; id' STK_CANON_GIT=auto bash "$STK" publish >/dev/null 2>&1
if grep -qF 'bash -s -- /srv/a\ b\;\ id data' "$AFLOG"; then ok "quote AF1: the git script receives the quoted path"; else ko "quote AF1: publish line: $(grep 'bash -s' "$AFLOG")"; fi
: > "$AFLOG"; af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH='~/x y' bash "$STK" index >/dev/null 2>&1
if grep -qF 'flock ~/x\ y/.stk.lock' "$AFLOG"; then ok "quote AF1: a leading ~/ stays bare for the host's shell, the rest is quoted"; else ko "quote AF1: tilde: $(grep flock "$AFLOG")"; fi
mkmut rq "" "" ""; sedi 's/^_rq() { .*$/_rq() { printf "%s" "$1"; }/' "$T/mut-rq/bin/stk"
if grep -q '^_rq() { printf "%s" "$1"; }$' "$T/mut-rq/bin/stk"; then ok "mutation AF1: the copy does not quote"; else ko "mutation AF1: sed did not change _rq"; fi
: > "$AFLOG"; af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH='/srv/a b; id' bash "$T/mut-rq/bin/stk" sync publish >/dev/null 2>&1
if grep -qF 'mkdir -p /srv/a b; id/testnode' "$AFLOG"; then ok "mutation AF1: without quoting the host would receive a second command (AF1 measures the quoting)"; else ko "mutation AF1: the mutant still quotes: $(grep mkdir "$AFLOG")"; fi
# the same with the real rsync (issue 82). Who quotes the path for the host's shell, rsync or its caller, depends on the version and on
# two variables of rsync: with RSYNC_OLD_ARGS=1 a recent one leaves it to the shell, as openrsync (macOS) and the ones before 3.2.4 do.
# af82 <variable> <stk> [<name>]: a publish, then the pull of another staging, on a canon whose name has a space and a `$`; next to it, a folder that has
# the name before the space. -> exit codes|the record on the canon|the record and the map in the other staging|files of the folder in the mirrors
af82(){ local r="$T/af82"; local q="$r/${3:-x can\$on}" a b
  rm -rf "$r"; mkdir -p "$q/othernode" "$r/x/testnode"; printf 'contexts: {foo-repo: foo}\n' > "$q/naming-map.yaml"; touch "$r/x/other.txt" "$r/x/testnode/other.txt"
  af82s(){ local d="$1"; shift; af "${ONHOST[@]}" "$AF82V" STK_LOCAL="$r/$d" STK_CANON_PATH="$q" bash "$AF82S" "$@" >/dev/null 2>&1; }
  AF82V="$1"; AF82S="$2"; af82s one note --session "${AF}01" --allow-unknown --kind past "af82"; af82s one sync publish; a=$?; af82s two sync pull; b=$?
  printf '%s,%s|%s|%s,%s|%s' "$a" "$b" "$(ls "$q"/testnode/*/ 2>/dev/null | grep -c md)" "$(ls "$r"/two/shard/*/ 2>/dev/null | grep -c md)" "$(ls "$r/two" | grep -c map)" "$(find "$r/one" "$r/two" -name other.txt | grep -q . && echo some || echo none)"; }
for i in RSYNC_OLD_ARGS=1 RSYNC_OLD_ARGS=0 RSYNC_PROTECT_ARGS=1; do eq "quote AF1: publish and pull with a space in canon_path, $i in the environment" "$(af82 "$i" "$STK")" "0,0|1|1,1|none"; done
eq "quote AF1: ... with a quote and an accent, LC_ALL=C and the sh of this host" "$(af82 LC_ALL=C "$STK" "it's caffè")" "0,0|1|1,1|none"
mkmut rq1 "" "" ""; sedi 's/^_rq1() { .*$/_rq1() { printf %q "$1"; }/' "$T/mut-rq1/bin/stk"
if [ "$(sh -c "printf %s \$'a'")" = a ]; then skip "mutation AF1: %q alone (sh reads \$'...' here)"; else ko1=$(af82 LC_ALL=C "$T/mut-rq1/bin/stk" "it's caffè"); if [ "$ko1" != "0,0|1|1,1|none" ]; then ok "mutation AF1: with %q alone the path does not reach such a shell"; else ko "mutation AF1: %q alone passes"; fi; fi
mkmut rq82 "" "" ""; sedi 's/^_canon_remote() { .*$/_canon_remote() { printf "%s:%s" "$STK_CANON_HOST" "$1"; }/' "$T/mut-rq82/bin/stk"
eq "mutation AF1: with the path as it is, an rsync that leaves it to the shell fails" "$(af82 RSYNC_OLD_ARGS=1 "$T/mut-rq82/bin/stk")" "1,1|0|0,0|some"
mkmut env82 "" "" ""; sedi 's/ RSYNC_OLD_ARGS=1 RSYNC_PROTECT_ARGS=0 "$@"/ "$@"/' "$T/mut-env82/bin/stk"
if grep -q -e --old-args <<<"$(rsync --help 2>&1)"; then   # not a pipe: with pipefail an rsync that is still writing makes it a no
    eq "mutation AF1: without the two variables an rsync that quotes by itself quotes twice" "$(af82 RSYNC_OLD_ARGS=0 "$T/mut-env82/bin/stk")" "1,1|0|0,0|none"
else skip "mutation AF1: quoted twice (this rsync does not quote)"; fi
# AF2: the -u alias is also the remote STK_NODE inside the command string: the slug lexicon keeps it one word
: > "$AFLOG"; AFERR=$(af bash "$STK" -u 'alias; id' scan 2>&1 >/dev/null); AFRC=$?
if [ "$AFRC" -ne 0 ] && has "$AFERR" "is not a node slug" && [ ! -s "$AFLOG" ]; then ok "alias AF2: -u with an alias outside the slug lexicon stops before any ssh"; else ko "alias AF2: rc=$AFRC $AFERR log=$(cat "$AFLOG")"; fi
: > "$AFLOG"; af bash "$STK" -u hubx scan >/dev/null 2>&1
if grep -q '^ssh hubx STK_NODE=hubx stk scan' "$AFLOG"; then ok "alias AF2: control, a slug alias reaches ssh with STK_NODE"; else ko "alias AF2: control: $(cat "$AFLOG")"; fi
mkmut alias "" "" ""; sedi '/is not a node slug/d' "$T/mut-alias/bin/stk"
: > "$AFLOG"; af bash "$T/mut-alias/bin/stk" -u 'alias; id' scan >/dev/null 2>&1
if grep -qF '; id' "$AFLOG"; then ok "mutation AF2: without the lexicon check the alias reaches the command string (AF2 measures the check)"; else ko "mutation AF2: the mutant still stops: $(cat "$AFLOG")"; fi
# AF3: a pull that fails is an error; only the first round (no canon, no slice yet) is not
mkdir -p "$T/af-canon/testnode/-x-foo-repo"; for n in a b c; do printf -- '---\nschema: v0\nsession_id: %s\n---\n' "$n" > "$T/af-canon/testnode/-x-foo-repo/$n.md"; done; chmod 000 "$T/af-canon/testnode/-x-foo-repo/b.md"
AFERR=$(af env STK_CANON_MODE=local STK_CANON_PATH="$T/af-canon" STK_LOCAL="$T/af-local2" bash "$STK" sync pull 2>&1 >/dev/null); AFRC=$?
if [ "$AFRC" -ne 0 ] && has "$AFERR" "pull: the node's slice failed (rsync exit 23)"; then ok "pull AF3: a partial local pull exits non-zero and says which transfer failed"; else ko "pull AF3: partial local: rc=$AFRC $AFERR"; fi
chmod 644 "$T/af-canon/testnode/-x-foo-repo/b.md"
if af env STK_CANON_MODE=local STK_CANON_PATH="$T/af-canon" STK_LOCAL="$T/af-local2" bash "$STK" sync pull >/dev/null 2>&1 && [ -f "$T/af-local2/shard/-x-foo-repo/b.md" ]; then ok "pull AF3: control, the same pull passes once the record is readable"; else ko "pull AF3: control failed"; fi
: > "$AFLOG"; AFERR=$(af env STK_CANON_MODE=ssh STK_CANON_HOST=down STK_CANON_PATH=/srv/sessions STK_LOCAL="$T/af-local3" bash "$STK" sync pull 2>&1 >/dev/null); AFRC=$?
if [ "$AFRC" -ne 0 ] && has "$AFERR" "unreachable (ssh exit 255)" && ! grep -q '^rsync' "$AFLOG"; then ok "pull AF3: an unreachable canon host is an error, no rsync attempted"; else ko "pull AF3: down host: rc=$AFRC $AFERR $(cat "$AFLOG")"; fi
: > "$AFLOG"; AFOUT=$(af env STK_CANON_MODE=ssh STK_CANON_HOST=down STK_CANON_PATH=/srv/sessions STK_LOCAL="$T/af-local3" bash "$STK" sync both 2>&1); AFRC=$?
if [ "$AFRC" -ne 0 ] && ! has "$AFOUT" "publish ->" && ! grep -q 'mkdir' "$AFLOG"; then ok "pull AF3: sync both stops at the failed pull and does not publish"; else ko "pull AF3: both: rc=$AFRC $AFOUT"; fi
: > "$AFLOG"; AFOUT=$(af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/nothing STK_LOCAL="$T/af-local3" bash "$STK" sync pull 2>&1); AFRC=$?
if [ "$AFRC" -eq 0 ] && has "$AFOUT" "first round, nothing to pull"; then ok "pull AF3: no canon on the host yet is the first round, exit 0"; else ko "pull AF3: first round: rc=$AFRC $AFOUT"; fi
mkdir -p "$T/af-host/srv/sessions/othernode"; printf 'contexts: {foo-repo: foo}\n' > "$T/af-host/srv/sessions/naming-map.yaml"
: > "$AFLOG"; AFOUT=$(af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/sessions STK_LOCAL="$T/af-local3" bash "$STK" sync pull 2>&1); AFRC=$?
if [ "$AFRC" -eq 0 ] && has "$AFOUT" "first round for this node" && [ -d "$T/af-local3/canon/othernode" ] && [ -f "$T/af-local3/naming-map.yaml" ]; then ok "pull AF3: no slice for this node yet: exit 0, the mirror and the map still arrive"; else ko "pull AF3: node first round: rc=$AFRC $AFOUT $(ls "$T/af-local3" 2>&1 | tr '\n' ' ')"; fi
mkdir -p "$T/af-host/srv/sessions/testnode/-x-foo-repo"; printf -- '---\nschema: v0\n---\n' > "$T/af-host/srv/sessions/testnode/-x-foo-repo/z.md"; chmod 000 "$T/af-host/srv/sessions/testnode/-x-foo-repo/z.md"
AFERR=$(af env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/sessions STK_LOCAL="$T/af-local3" bash "$STK" sync pull 2>&1 >/dev/null); AFRC=$?
if [ "$AFRC" -ne 0 ] && has "$AFERR" "the node's slice failed (rsync exit 23)"; then ok "pull AF3: a partial remote pull is an error too"; else ko "pull AF3: remote partial: rc=$AFRC $AFERR"; fi
chmod 644 "$T/af-host/srv/sessions/testnode/-x-foo-repo/z.md"
mkmut rsync "" "" ""; sedi 's/^_rsync_or_die() { .*$/_rsync_or_die() { shift; "$@" || true; }/' "$T/mut-rsync/bin/stk"
chmod 000 "$T/af-canon/testnode/-x-foo-repo/b.md"
if grep -q '"$@" || true; }$' "$T/mut-rsync/bin/stk" && af env STK_CANON_MODE=local STK_CANON_PATH="$T/af-canon" STK_LOCAL="$T/af-local4" bash "$T/mut-rsync/bin/stk" sync pull >/dev/null 2>&1; then ok "mutation AF3: with the old || true the partial pull passes (AF3 measures the exit status)"; else ko "mutation AF3: the mutant still fails the partial pull"; fi
chmod 644 "$T/af-canon/testnode/-x-foo-repo/b.md"
# AF4: a --- inside a value is data: the frontmatter ends at a delimiter LINE (close, note, merge)
EPAF4=$(mkw "${AF}04" /x/foo-repo)
af env STK_NAMING_POLICY=off bash "$STK" close --session "${AF}04" --status done --name 'foo---bar' >/dev/null 2>"$T/af4.err"
af bash "$STK" note --session "${AF}04" --kind future "n4" >/dev/null 2>>"$T/af4.err"
af bash "$STK" scan --all > "$T/af-local/manifest.jsonl" 2>>"$T/af4.err"; afdg "${AF}04" > "$T/af-d4.jsonl"; af $PY "$H/merge.py" "$T/af-d4.jsonl" >/dev/null 2>>"$T/af4.err"; AFMRC=$?
if [ "$AFMRC" -eq 0 ] && [ "$(afget "$T/af-local/shard/$EPAF4/${AF}04.md" name)" = "foo---bar" ] && [ "$(afget "$T/af-local/shard/$EPAF4/${AF}04.md" status_source)" = "user" ] && grep -q 'n4' "$T/af-local/shard/$EPAF4/${AF}04.md"; then ok "fm AF4: a --- inside a value survives note and merge (delimiter lines only)"; else ko "fm AF4: merge rc=$AFMRC $(grep -E '^name|^status' "$T/af-local/shard/$EPAF4/${AF}04.md" | tr '\n' ' ')$(cat "$T/af4.err")"; fi
mkmut fm config.py 'parts = re.split(FRONTMATTER_RE, raw, maxsplit=2)' 'parts = raw.split("---", 2)'
EPAF4b=$(mkw "${AF}05" /x/foo-repo); af env STK_NAMING_POLICY=off bash "$STK" close --session "${AF}05" --status done --name 'foo---bar' >/dev/null 2>&1
af bash "$STK" scan --all > "$T/af-local/manifest.jsonl" 2>/dev/null; afdg "${AF}05" > "$T/af-d5.jsonl"; af $PY "$T/mut-fm/helpers/merge.py" "$T/af-d5.jsonl" >/dev/null 2>&1
if [ "$(afget "$T/af-local/shard/$EPAF4b/${AF}05.md" status_source)" != "user" ]; then ok "mutation AF4: with the old split the merge loses the user override (AF4 measures the delimiter rule)"; else ko "mutation AF4: the mutant keeps the override"; fi
# AF5: the note stub writes the cwd as a quoted YAML scalar
EPAF5=$(mkw "${AF}06" '/x/a: b'); af bash "$STK" note --session "${AF}06" --kind intent "i6" >/dev/null 2>&1
if [ "$(afget "$T/af-local/shard/$EPAF5/${AF}06.md" project_path)" = "/x/a: b" ] && [ "$(afget "$T/af-local/shard/$EPAF5/${AF}06.md" project)" = "a: b" ]; then ok "stub AF5: a cwd with ': ' is a quoted scalar in the note stub, the YAML stays valid"; else ko "stub AF5: $(sed -n 5,6p "$T/af-local/shard/$EPAF5/${AF}06.md" | tr '\n' ' ')"; fi
mkmut stub "" "" ""; $PY - "$T/mut-stub/bin/stk" <<'EOF'
import sys; p = sys.argv[1]; s = open(p).read()
old = 'echo "project_path: $(jq -nr --arg v "${cwd}" \'$v|@json\')"'
assert s.count(old) == 1, s.count(old)
open(p, "w").write(s.replace(old, 'echo "project_path: ${cwd}"'))
EOF
EPAF5b=$(mkw "${AF}07" '/x/a: b'); af bash "$T/mut-stub/bin/stk" note --session "${AF}07" --kind intent "i7" >/dev/null 2>&1
if grep -qF 'echo "project_path: ${cwd}"' "$T/mut-stub/bin/stk" && [ "$(afget "$T/af-local/shard/$EPAF5b/${AF}07.md" project_path)" != "/x/a: b" ]; then ok "mutation AF5: the raw echo breaks the YAML (AF5 measures the quoting)"; else ko "mutation AF5: the mutant still parses: $(afget "$T/af-local/shard/$EPAF5b/${AF}07.md" project_path)"; fi
# AF6: children come from the whole manifest and are kept across passes
AFP="${AF}08"; AFC="${AF}09"; EPAF6=$(mkw "$AFP" /x/foo-repo); printf '{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/x/foo-repo","uuid":"u1","sessionId":"%s","forkedFrom":{"sessionId":"%s"}}\n' "$AFC" "$AFP" > "$CLAUDE_DIR/projects/$EPAF6/$AFC.jsonl"
af bash "$STK" scan --all > "$T/af-local/manifest.jsonl" 2>/dev/null; afdg "$AFP" > "$T/af-d8.jsonl"; af $PY "$H/merge.py" "$T/af-d8.jsonl" >/dev/null 2>&1
if grep -q "session_id: $AFC" "$T/af-local/shard/$EPAF6/$AFP.md"; then ok "children AF6: the parent gets the child from the manifest even when only the parent has a digest"; else ko "children AF6: $(grep -A1 '^children' "$T/af-local/shard/$EPAF6/$AFP.md" | tr '\n' ' ')"; fi
jq -c "select(.session_id==\"$AFP\")" "$T/af-local/manifest.jsonl" > "$T/af-manifest-p.jsonl"; cp "$T/af-manifest-p.jsonl" "$T/af-local/manifest.jsonl"; af $PY "$H/merge.py" "$T/af-d8.jsonl" >/dev/null 2>&1; AFMRC=$?
if [ "$AFMRC" -eq 0 ] && grep -q "session_id: $AFC" "$T/af-local/shard/$EPAF6/$AFP.md"; then ok "children AF6: a later pass whose manifest lacks the child keeps the children"; else ko "children AF6: children dropped by an incremental pass"; fi
mkmut children merge.py 'chld = list(existing_fm.get("children") or [])' 'chld = []'
af $PY "$T/mut-children/helpers/merge.py" "$T/af-d8.jsonl" >/dev/null 2>&1
if ! grep -q "session_id: $AFC" "$T/af-local/shard/$EPAF6/$AFP.md"; then ok "mutation AF6: without the union the incremental pass drops the child (AF6 measures the union)"; else ko "mutation AF6: the mutant keeps the child"; fi
# AF7: stk link events materialize pilots on the pilot and piloted_by on a piloted session of this node
AFA="${AF}10"; AFB="${AF}11"; EPAF7=$(mkw "$AFA" /x/foo-repo); mkw "$AFB" /x/foo-repo >/dev/null
af bash "$STK" link --pilot "$AFA" --piloted "other:bbbb0000-0000-0000-0000-0000000000b1" >/dev/null 2>&1
af bash "$STK" link --pilot "$AFA" --piloted "testnode:$AFB" --confidence high >/dev/null 2>&1
af bash "$STK" scan --all > "$T/af-local/manifest.jsonl" 2>/dev/null; { afdg "$AFA"; afdg "$AFB"; } > "$T/af-d10.jsonl"; af $PY "$H/merge.py" "$T/af-d10.jsonl" >/dev/null 2>&1
if grep -q "node: other, session_id: bbbb0000-0000-0000-0000-0000000000b1" "$T/af-local/shard/$EPAF7/$AFA.md" && grep -q "session_id: $AFB" "$T/af-local/shard/$EPAF7/$AFA.md"; then ok "link AF7: the pilot's record lists both piloted sessions"; else ko "link AF7: pilots: $(grep -A2 '^pilots' "$T/af-local/shard/$EPAF7/$AFA.md" | tr '\n' ' ')"; fi
if grep -A1 '^piloted_by' "$T/af-local/shard/$EPAF7/$AFB.md" | grep -q "session_id: $AFA"; then ok "link AF7: the piloted session of this node gets piloted_by"; else ko "link AF7: piloted_by: $(grep -A1 '^piloted_by' "$T/af-local/shard/$EPAF7/$AFB.md" | tr '\n' ' ')"; fi
af $PY "$H/merge.py" "$T/af-d10.jsonl" >/dev/null 2>&1
eq "link AF7: a second pass does not duplicate the pilots" "$(grep -c "bbbb0000-0000-0000-0000-0000000000b1" "$T/af-local/shard/$EPAF7/$AFA.md")" "1"
mkmut link merge.py 'link_events_in = load_link_events(f"{SHARD}/events.jsonl")' 'link_events_in = []'
AFA2="${AF}12"; EPAF7b=$(mkw "$AFA2" /x/foo-repo); af bash "$STK" link --pilot "$AFA2" --piloted "other:bbbb0000-0000-0000-0000-0000000000b2" >/dev/null 2>&1
af bash "$STK" scan --all > "$T/af-local/manifest.jsonl" 2>/dev/null; afdg "$AFA2" > "$T/af-d12.jsonl"; af $PY "$T/mut-link/helpers/merge.py" "$T/af-d12.jsonl" >/dev/null 2>&1
if ! grep -q "bbbb0000-0000-0000-0000-0000000000b2" "$T/af-local/shard/$EPAF7b/$AFA2.md"; then ok "mutation AF7: without reading the events the link is not materialized (AF7 measures the read)"; else ko "mutation AF7: the mutant materializes the link"; fi
# AF8: an intent already recorded skips the clauses, but at resume/clear the branch registration still goes out
AFH="${AF}13"; mkw "$AFH" /x/foo-repo >/dev/null; af bash "$STK" note --session "$AFH" --kind intent "already" >/dev/null 2>&1
AFOUT=$(printf '{"session_id":"%s","source":"resume","cwd":"/x/foo-repo"}' "$AFH" | af bash "$STK" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty')
if has "$AFOUT" "stk branch --register --current" && ! has "$AFOUT" "/rename" && grep -q "	resume	inject:resume:branch-only$" "$T/af-local/hook.log"; then ok "hook AF8: with an intent, resume injects the branch clause alone and logs it"; else ko "hook AF8: resume with intent: [$AFOUT] $(tail -1 "$T/af-local/hook.log")"; fi
AFOUT=$(printf '{"session_id":"%s","source":"startup","cwd":"/x/foo-repo"}' "$AFH" | af bash "$STK" hook 2>/dev/null)
if [ -z "$AFOUT" ] && grep -q "	startup	skip:intent-exists$" "$T/af-local/hook.log"; then ok "hook AF8: control, with an intent at startup nothing is injected"; else ko "hook AF8: startup with intent: [$AFOUT]"; fi
mkmut hook "" "" ""; sedi '/the intent is there, but a session born/,/^        fi$/d' "$T/mut-hook/bin/stk"
AFOUT=$(printf '{"session_id":"%s","source":"resume","cwd":"/x/foo-repo"}' "$AFH" | af bash "$T/mut-hook/bin/stk" hook 2>/dev/null)
if ! grep -q 'branch-only' "$T/mut-hook/bin/stk" && [ -z "$AFOUT" ]; then ok "mutation AF8: without the clause resume with an intent injects nothing (AF8 measures the clause)"; else ko "mutation AF8: $AFOUT"; fi
# AF9: a push that failed is retried by the next publish even without new changes
AF9="${AF}14"; mkw "$AF9" /x/foo-repo >/dev/null
git init -q -b main "$T/af-src" && git -C "$T/af-src" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init && git clone -q --bare "$T/af-src" "$T/af-remote.git"
git clone -q "$T/af-remote.git" "$T/af-repo"; git -C "$T/af-repo" config user.email t@t; git -C "$T/af-repo" config user.name t; mkdir -p "$T/af-repo/store"
af bash "$STK" note --session "$AF9" --kind intent "p" >/dev/null 2>&1
mv "$T/af-remote.git" "$T/af-remote.away"; af env STK_CANON_PATH="$T/af-repo/store" STK_CANON_GIT=auto bash "$STK" publish >/dev/null 2>&1; AFRC=$?
mv "$T/af-remote.away" "$T/af-remote.git"
if [ "$AFRC" -ne 0 ] && [ "$(git -C "$T/af-repo" rev-list --count origin/main..main)" = "1" ]; then ok "push AF9: setup, the first publish committed and its push failed"; else ko "push AF9: setup: rc=$AFRC ahead=$(git -C "$T/af-repo" rev-list --count origin/main..main)"; fi
AFOUT=$(af env STK_CANON_PATH="$T/af-repo/store" STK_CANON_GIT=auto bash "$STK" publish 2>&1); AFRC=$?
git -C "$T/af-repo" fetch -q origin
if [ "$AFRC" -eq 0 ] && has "$AFOUT" "no changes to commit" && has "$AFOUT" "push ok (commits an earlier push had left behind)" && [ "$(git -C "$T/af-repo" rev-list --count origin/main..main)" = "0" ]; then ok "push AF9: the next publish without changes pushes the commits left behind"; else ko "push AF9: rc=$AFRC ahead=$(git -C "$T/af-repo" rev-list --count origin/main..main) $AFOUT"; fi
mkmut push "" "" ""; sedi '/a push that failed on an earlier publish left commits behind/,/^    fi$/d' "$T/mut-push/bin/stk"
af bash "$STK" note --session "$AF9" --kind future "p2" >/dev/null 2>&1
mv "$T/af-remote.git" "$T/af-remote.away"; af env STK_CANON_PATH="$T/af-repo/store" STK_CANON_GIT=auto bash "$STK" publish >/dev/null 2>&1; mv "$T/af-remote.away" "$T/af-remote.git"
af env STK_CANON_PATH="$T/af-repo/store" STK_CANON_GIT=auto bash "$T/mut-push/bin/stk" publish >/dev/null 2>&1; git -C "$T/af-repo" fetch -q origin
if ! grep -q 'left behind' "$T/mut-push/bin/stk" && [ "$(git -C "$T/af-repo" rev-list --count origin/main..main)" = "1" ]; then ok "mutation AF9: without the retry the remote stays behind (AF9 measures the retry)"; else ko "mutation AF9: ahead=$(git -C "$T/af-repo" rev-list --count origin/main..main)"; fi
# AF10: the helpers write through an exclusive temporary file: a planted symlink of the old predictable name is not followed
AF10="${AF}15"; EPAF10=$(mkw "$AF10" /x/foo-repo); mkdir -p "$T/af-local/shard/$EPAF10"; echo "CANARY-UNTOUCHED" > "$T/af-canary.txt"; ln -sfn "$T/af-canary.txt" "$T/af-local/shard/$EPAF10/$AF10.md.tmp"
af bash "$STK" close --session "$AF10" --status done >/dev/null 2>&1
if [ "$(cat "$T/af-canary.txt")" = "CANARY-UNTOUCHED" ] && [ -f "$T/af-local/shard/$EPAF10/$AF10.md" ]; then ok "tmp AF10: close writes the record and leaves the planted symlink's target alone"; else ko "tmp AF10: canary=$(head -c 30 "$T/af-canary.txt")"; fi
mkmut tmp config.py 'fd, tmp = tempfile.mkstemp(prefix=f".{os.path.basename(md_path)}.", suffix=".tmp", dir=os.path.dirname(md_path))
    with os.fdopen(fd, "w", encoding="utf-8") as fh:' 'tmp = md_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:'
AF10b="${AF}16"; EPAF10b=$(mkw "$AF10b" /x/foo-repo); mkdir -p "$T/af-local/shard/$EPAF10b"; echo "CANARY-UNTOUCHED" > "$T/af-canary2.txt"; ln -sfn "$T/af-canary2.txt" "$T/af-local/shard/$EPAF10b/$AF10b.md.tmp"
af bash "$T/mut-tmp/bin/stk" close --session "$AF10b" --status done >/dev/null 2>&1
if [ "$(cat "$T/af-canary2.txt")" != "CANARY-UNTOUCHED" ]; then ok "mutation AF10: the predictable name follows the symlink and overwrites the target (AF10 measures the exclusive file)"; else ko "mutation AF10: the mutant did not follow the symlink"; fi

# AF11: the probe tells a missing canon (first round) from an ancestor the account cannot traverse (a permission problem)
af2(){ AFENV PATH="$T/af-bin:$PATH" STK_LOCAL="$T/af-local5" XDG_CONFIG_HOME="$T/xdg-af" STK_NODE=testnode "$@"; }
mkdir -p "$T/af-host/srv/private/sessions/testnode"; chmod 000 "$T/af-host/srv/private"
AFERR=$(af2 env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/private/sessions bash "$STK" sync pull 2>&1 >/dev/null); AFRC=$?
if [ "$AFRC" -ne 0 ] && has "$AFERR" "cannot traverse"; then ok "probe AF11: an ancestor the account cannot traverse is an error, not a first round"; else ko "probe AF11: rc=$AFRC $AFERR"; fi
chmod 755 "$T/af-host/srv/private"
AFOUT=$(af2 env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/private/nothing bash "$STK" sync pull 2>&1); AFRC=$?
if [ "$AFRC" -eq 0 ] && has "$AFOUT" "first round, nothing to pull"; then ok "probe AF11: control, a missing canon under a traversable parent is still the first round"; else ko "probe AF11: control: rc=$AFRC $AFOUT"; fi
mkmut probe "" "" ""; sedi 's/^_canon_probe() { .*$/_canon_probe() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$STK_CANON_HOST" "test -e $(_rq "$1")"; }/' "$T/mut-probe/bin/stk"
chmod 000 "$T/af-host/srv/private"
AFOUT=$(af2 env STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_CANON_PATH=/srv/private/sessions bash "$T/mut-probe/bin/stk" sync pull 2>&1); AFRC=$?
if grep -q '"test -e $(_rq "$1")"' "$T/mut-probe/bin/stk" && [ "$AFRC" -eq 0 ] && has "$AFOUT" "first round"; then ok "mutation AF11: with a bare test -e the permission problem reads as a first round (AF11 measures the walk up)"; else ko "mutation AF11: rc=$AFRC $AFOUT"; fi
chmod 755 "$T/af-host/srv/private"
# AF12: the indexer and hygiene parse the frontmatter on delimiter lines too
mkdir -p "$T/af-canon12/testnode/-x-foo-repo"; AF12=ffff0000-0000-0000-0000-0000000000c1
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nproject: foo-repo\nproject_path: /x/foo-repo\nname: foo---bar\nname_source: user\nstatus: done\nstatus_source: user\nlast_activity_at: 2026-06-07T09:00:00Z\n---\n## extracted\n\n## user_notes\n' "$AF12" > "$T/af-canon12/testnode/-x-foo-repo/$AF12.md"
af env STK_CANON_MODE=local STK_CANON_PATH="$T/af-canon12" STK_LOCAL="$T/af-local12" bash "$STK" index >/dev/null 2>&1
eq "index AF12: a name with --- is indexed whole" "$(jq -r --arg s "$AF12" 'select(.session_id==$s) | "\(.name) \(.status)"' "$T/af-canon12/index.jsonl")" "foo---bar done"
mkmut index "" "" ""; sedi 's|parts = re.split(r"(?m)^---\[ \\t\]\*$\\n?", txt, maxsplit=2)|parts = txt.split("---", 2)|' "$T/mut-index/bin/stk"
af env STK_CANON_MODE=local STK_CANON_PATH="$T/af-canon12" STK_LOCAL="$T/af-local12" bash "$T/mut-index/bin/stk" index >/dev/null 2>&1
if grep -q 'parts = txt.split("---", 2)' "$T/mut-index/bin/stk" && [ "$(jq -r --arg s "$AF12" 'select(.session_id==$s) | .name' "$T/af-canon12/index.jsonl")" != "foo---bar" ]; then ok "mutation AF12: the old split truncates the name in the index (AF12 measures the delimiter rule)"; else ko "mutation AF12: index mutant: $(jq -r --arg s "$AF12" 'select(.session_id==$s) | .name' "$T/af-canon12/index.jsonl")"; fi
# hygiene: an empty stub whose project_path carries --- is still recognized as empty
mkdir -p "$T/af-local13/shard/-x-a---b"; AF13=ffff0000-0000-0000-0000-0000000000c2
printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nproject: a---b\nproject_path: /x/a---b\nstatus: unknown\nstatus_source: auto\nname: ""\nname_source: auto\nforked_from: null\n---\n## extracted\n\n## user_notes\n' "$AF13" > "$T/af-local13/shard/-x-a---b/$AF13.md"
AFOUT=$(AFENV STK_LOCAL="$T/af-local13" XDG_CONFIG_HOME="$T/xdg-af" STK_NODE=testnode $PY "$H/hygiene.py" 2>&1)
if has "$AFOUT" "$AF13"; then ok "hygiene AF12: an empty stub with --- in its path is listed"; else ko "hygiene AF12: $AFOUT"; fi
mkmut hygiene config.py 'parts = re.split(FRONTMATTER_RE, raw, maxsplit=2)' 'parts = raw.split("---", 2)'
AFOUT=$(AFENV STK_LOCAL="$T/af-local13" XDG_CONFIG_HOME="$T/xdg-af" STK_NODE=testnode $PY "$T/mut-hygiene/helpers/hygiene.py" 2>&1)
if ! has "$AFOUT" "$AF13"; then ok "mutation AF12: with the old split hygiene misses the stub (AF12 measures the shared parser)"; else ko "mutation AF12: hygiene mutant still lists it"; fi
# AF13: a rewritten record keeps its mode, a new one takes the umask's (mkstemp alone would leave 0600)
AF14=ffff0000-0000-0000-0000-0000000000c3; EPAF14=$(mkw "$AF14" /x/foo-repo)
af bash "$STK" close --session "$AF14" --status done >/dev/null 2>&1
AFMODE=$(fmode "$T/af-local/shard/$EPAF14/$AF14.md"); AFWANT=$(printf '%o' $(( 0666 & ~0$(umask) )))
eq "mode AF13: a new record takes the umask's mode" "$AFMODE" "$AFWANT"
chmod 640 "$T/af-local/shard/$EPAF14/$AF14.md"; af bash "$STK" close --session "$AF14" --status dropped >/dev/null 2>&1
eq "mode AF13: a rewritten record keeps its mode" "$(fmode "$T/af-local/shard/$EPAF14/$AF14.md")" "640"
mkmut mode config.py 'os.chmod(tmp, mode)
    os.replace(tmp, md_path)' 'os.replace(tmp, md_path)'
chmod 640 "$T/af-local/shard/$EPAF14/$AF14.md"; af bash "$T/mut-mode/bin/stk" close --session "$AF14" --status done >/dev/null 2>&1
eq "mutation AF13: without the chmod the rewrite leaves mkstemp's 0600 (AF13 measures the chmod)" "$(fmode "$T/af-local/shard/$EPAF14/$AF14.md")" "600"

echo "== AG: what publish commits: events split per session, index and event logs on disk but out of git, migration of a store that tracked them =="
# ag <case> <args>: stk with its own staging and store; the store sits in a subfolder of a repo, as in real use
AGENV(){ env -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_LOCK STK_CANON_GIT=auto XDG_CONFIG_HOME="$T/xdg-none" "$@"; }
ag(){ local c="$1"; shift; AGENV STK_LOCAL="$T/ag-$c/local" STK_CANON_PATH="$T/ag-$c/repo/store" bash "${AGSTK:-$STK}" "$@"; }
agrepo(){ mkdir -p "$T/ag-$1/repo/store" "$T/ag-$1/local"; git -C "$T/ag-$1/repo" init -q; git -C "$T/ag-$1/repo" config user.email t@t; git -C "$T/ag-$1/repo" config user.name t; }
aghead(){ git -C "$T/ag-$1/repo" ls-tree -r --name-only HEAD; }
agcount(){ git -C "$T/ag-$1/repo" rev-list --count HEAD; }
AG1=ab000000-0000-0000-0000-000000000001; AG2=cd000000-0000-0000-0000-000000000002
# AG1: a new store
agrepo new; AGN="$T/ag-new/repo/store/testnode"
ag new note --allow-unknown --session "$AG1" --kind intent "one" >/dev/null; ag new note --allow-unknown --session "$AG2" --kind intent "two" >/dev/null
ag new link --pilot "$AG1" --piloted "other:x" >/dev/null
ag new publish --no-push >/dev/null 2>&1; rc=$?
eq "events AG1: publish exits 0" "$rc" "0"
eq "events AG1: one file per session, under the first two characters of the id" "$(aghead new | grep '/events/' | paste -sd, -)" "store/testnode/events/ab/$AG1.jsonl,store/testnode/events/cd/$AG2.jsonl"
eq "events AG1: a link event goes to the pilot's file" "$(jq -r .event "$AGN/events/ab/$AG1.jsonl" | paste -sd, -)" "note,link"
eq "events AG1: the shards hold exactly the lines of the log" "$(cat "$AGN"/events/*/*.jsonl | sort)" "$(sort "$AGN/events.jsonl")"
if [ -f "$T/ag-new/repo/store/index.jsonl" ] && [ -f "$AGN/events.jsonl" ]; then ok "events AG1: the index and the log are on disk in the canon"; else ko "events AG1: index or log missing on disk"; fi
if aghead new | grep -qE '(index|events)\.jsonl$'; then ko "events AG1: index or log committed"; else ok "events AG1: the index and the log are not committed"; fi
eq "events AG1: nothing left to commit" "$(git -C "$T/ag-new/repo" status --porcelain)" ""
# AG2: a second event rewrites only its own session's file; no event, no commit
N1=$(agcount new); ag new publish --no-push >/dev/null 2>&1; eq "events AG2: no commit without changes" "$(agcount new)" "$N1"
ag new note --allow-unknown --session "$AG2" --kind past "three" >/dev/null; ag new publish --no-push >/dev/null 2>&1
eq "events AG2: the commit touches one shard and one record" "$(git -C "$T/ag-new/repo" diff-tree --no-commit-id --name-only -r HEAD | paste -sd, -)" "store/testnode/_unindexed/$AG2.md,store/testnode/events/cd/$AG2.jsonl"
eq "events AG2: the shard gains the line, in order" "$(jq -r .text "$AGN/events/cd/$AG2.jsonl" | paste -sd, -)" "two,three"
# AG3: a log that goes backwards does not remove lines from the shards; a missing log is rebuilt; a line being written waits
AGL="$T/ag-new/local/shard/events.jsonl"; cp "$AGL" "$T/ag-full.jsonl"
head -1 "$T/ag-full.jsonl" > "$AGL"; ag new publish --no-push >/dev/null 2>&1
eq "events AG3: a shorter log does not shrink the shards" "$(cat "$AGN"/events/*/*.jsonl | wc -l | tr -d ' ')" "4"
rm "$AGL" "$AGN/events.jsonl"; ag new publish --no-push >/dev/null 2>&1
eq "events AG3: a missing log is rebuilt from the shards" "$(sort "$AGN/events.jsonl")" "$(sort "$T/ag-full.jsonl")"
cp "$T/ag-full.jsonl" "$AGL"; printf '{"ts":"2026-01-01T00:00:00Z","event":"note","session_id":"%s","text":"to' "$AG2" >> "$AGL"; ag new publish --no-push >/dev/null 2>&1
eq "events AG3: a line without newline is not split yet" "$(wc -l < "$AGN/events/cd/$AG2.jsonl" | tr -d ' ')" "2"
printf 'rn"}\n' >> "$AGL"; ag new publish --no-push >/dev/null 2>&1
eq "events AG3: it is taken when it is complete" "$(jq -r .text "$AGN/events/cd/$AG2.jsonl" | paste -sd, -)" "two,three,torn"
# the canon alone loses its log while the staging holds an event not published yet: pull must not replace it
ag new note --allow-unknown --session "$AG1" --kind future "unpublished" >/dev/null; rm "$AGN/events.jsonl"; mv "$AGL" "$T/ag-hold.jsonl"
AGENV STK_NODE=bravo STK_LOCAL="$T/ag-bravo" STK_CANON_PATH="$T/ag-new/repo/store" bash "$STK" publish --no-push >/dev/null 2>&1; mv "$T/ag-hold.jsonl" "$AGL"
if [ -s "$AGN/events.jsonl" ]; then ok "events AG3: another node's publish rebuilds the missing log"; else ko "events AG3: log not rebuilt by another node"; fi
ag new sync pull >/dev/null 2>&1
if grep -q unpublished "$AGL"; then ok "events AG3: a rebuilt log does not replace a staging with unpublished events"; else ko "events AG3: unpublished event lost at pull"; fi
ag new publish --no-push >/dev/null 2>&1
# a new staging on an existing store: the log goes back to the whole history
cp "$AGL" "$T/ag-full.jsonl"; tail -1 "$T/ag-full.jsonl" > "$AGL"; ag new publish --no-push >/dev/null 2>&1
eq "events AG3: a short log is completed from the shards" "$(sort "$AGN/events.jsonl")" "$(sort "$T/ag-full.jsonl")"
cp "$T/ag-full.jsonl" "$AGL"
# AG4: an id that is a path, and a line that is not JSON, stay inside the node's events folder
printf '{"ts":"2026-01-01T00:00:00Z","event":"note","session_id":"../../../evil","text":"p"}\nnot json\n[1]\n' >> "$AGL"; ag new publish --no-push >/dev/null 2>&1; rc=$?
eq "events AG4: publish exits 0" "$rc" "0"
if [ -f "$AGN/events/__/_________evil.jsonl" ] && [ -z "$(find "$T/ag-new" -name 'evil*')" ]; then ok "events AG4: an id with a path stays inside the folder"; else ko "events AG4: $(find "$T/ag-new" -name '*evil*' | tr '\n' ' ')"; fi
eq "events AG4: lines without a session are kept" "$(paste -sd, - < "$AGN/events/_n/_no_session.jsonl")" "not json,[1]"
# the markers of a git conflict in a shard do not reach the log; a line without a date keeps its place
cp "$AGN/events/ab/$AG1.jsonl" "$T/ag-shard.jsonl"; { echo '<<<<<<< HEAD'; cat "$T/ag-shard.jsonl"; printf '=======\n{"ts":"2026-01-03T00:00:00Z","event":"note","session_id":"%s","text":"theirs"}\n>>>>>>> side\n' "$AG1"; } > "$AGN/events/ab/$AG1.jsonl"
ag new publish --no-push >/dev/null 2>&1
if grep -q theirs "$AGN/events.jsonl" && ! grep -qE '^(<<<<<<<|=======|>>>>>>>)' "$AGN/events.jsonl"; then ok "events AG4: events of a conflicted shard reach the log, the markers do not"; else ko "events AG4: $(grep -nE '^(<<<|===|>>>)|theirs' "$AGN/events.jsonl" | cut -c1-60 | tr '\n' ' ')"; fi
if head -1 "$AGN/events.jsonl" | jq -e .event >/dev/null 2>&1; then ok "events AG4: a line that is not an event does not move to the top of the log"; else ko "events AG4: first line: $(head -1 "$AGN/events.jsonl" | cut -c1-60)"; fi
cp "$T/ag-shard.jsonl" "$AGN/events/ab/$AG1.jsonl"; ag new publish --no-push >/dev/null 2>&1
# AG5: pull and publish do not carry the shards through the staging
ag new sync pull >/dev/null 2>&1
if [ ! -e "$T/ag-new/local/shard/events" ]; then ok "events AG5: pull does not bring the shards into the staging"; else ko "events AG5: shards in the staging"; fi
AGENV "${ONHOST[@]}" STK_LOCAL="$T/ag-new/local" STK_CANON_PATH="$T/ag-new/repo/store" bash "$STK" sync pull >/dev/null 2>&1
if [ -f "$T/ag-new/local/canon/testnode/events/ab/$AG1.jsonl" ]; then ok "events AG5: the read-only mirror has them"; else ko "events AG5: shards missing in the mirror"; fi
mkdir -p "$T/ag-new/local/shard/events/ab"; printf 'stale\n' > "$T/ag-new/local/shard/events/ab/$AG1.jsonl"; ag new sync publish >/dev/null 2>&1
if grep -q stale "$AGN/events/ab/$AG1.jsonl"; then ko "events AG5: a stale shard in the staging overwrote the canon"; else ok "events AG5: a stale shard in the staging does not reach the canon"; fi
rm -r "$T/ag-new/local/shard/events"
# AG6: a store of an earlier version tracks both files, of two nodes; work staged elsewhere in the repo is not touched
agold(){ agrepo "$1"; local r="$T/ag-$1/repo"
  ag "$1" note --allow-unknown --session "$AG1" --kind intent "old" >/dev/null; mkdir -p "$r/store/testnode" "$r/store/alpha"
  printf '.stk.lock\n' > "$r/store/.gitignore"; cp "$T/ag-$1/local/shard/events.jsonl" "$r/store/testnode/events.jsonl"
  printf '{"ts":"2026-01-02T00:00:00Z","node":"alpha","event":"note","session_id":"%s","text":"a"}\n' "$AG2" > "$r/store/alpha/events.jsonl"
  printf '{"session_id":"x"}\n' > "$r/store/index.jsonl"; echo 1 > "$r/other.txt"; git -C "$r" add -A; git -C "$r" commit -qm old; echo 2 > "$r/other.txt"; git -C "$r" add other.txt; }
agold old; ag old publish --no-push >/dev/null 2>&1; rc=$?; AGR="$T/ag-old/repo"
eq "migration AG6: publish exits 0" "$rc" "0"
eq "migration AG6: HEAD has the shards of both nodes and neither the index nor the logs" "$(aghead old | grep jsonl | paste -sd, -)" "store/alpha/events/cd/$AG2.jsonl,store/testnode/events/ab/$AG1.jsonl"
if [ -f "$AGR/store/index.jsonl" ] && [ -f "$AGR/store/alpha/events.jsonl" ] && [ -f "$AGR/store/testnode/events.jsonl" ]; then ok "migration AG6: the files stay on disk"; else ko "migration AG6: a file was removed from the disk"; fi
eq "migration AG6: work staged elsewhere stays staged and uncommitted" "$(git -C "$AGR" status --porcelain)" "M  other.txt"
N1=$(agcount old); ag old publish --no-push >/dev/null 2>&1; eq "migration AG6: it happens once" "$(agcount old)" "$N1"
if ls "$AGR/.git/" | grep -q stk-index; then ko "migration AG6: private index left behind"; else ok "migration AG6: no private index left behind"; fi
# a merge in progress is not concluded, and nothing is lost: the publish stops and the next one migrates
agold merge; AGR="$T/ag-merge/repo"; git -C "$AGR" commit -qm two; git -C "$AGR" checkout -q -b side HEAD~1; echo s > "$AGR/side.txt"; git -C "$AGR" add side.txt; git -C "$AGR" commit -qm side; git -C "$AGR" checkout -q -; git -C "$AGR" merge -q --no-commit --no-ff side >/dev/null 2>&1
N1=$(agcount merge); ag merge publish --no-push >/dev/null 2>&1; rc=$?
if [ "$rc" != 0 ] && [ -f "$AGR/.git/MERGE_HEAD" ] && [ "$(agcount merge)" = "$N1" ]; then ok "migration AG6: with a merge in progress publish stops and the merge survives"; else ko "migration AG6: merge in progress: rc=$rc commits=$(agcount merge) want=$N1"; fi
git -C "$AGR" commit -qm merged; ag merge publish --no-push >/dev/null 2>&1; rc=$?
if [ "$rc" = 0 ] && aghead merge | grep -qx side.txt && ! aghead merge | grep -qE '(index|events)\.jsonl$'; then ok "migration AG6: after the merge it migrates"; else ko "migration AG6: after the merge: rc=$rc"; fi
# the files already removed from the index by hand, still in HEAD
agold hand; git -C "$T/ag-hand/repo" rm -q --cached store/index.jsonl store/testnode/events.jsonl store/alpha/events.jsonl; ag hand publish --no-push >/dev/null 2>&1
if aghead hand | grep -qE '(index|events)\.jsonl$'; then ko "migration AG6: files untracked by hand are committed again"; else ok "migration AG6: files untracked by hand stay out"; fi
# a .gitignore without a final newline; a leftover temporary file
agrepo nl; printf 'mine' > "$T/ag-nl/repo/store/.gitignore"; mkdir -p "$T/ag-nl/repo/store/testnode"; : > "$T/ag-nl/repo/store/testnode/events.jsonl.1.tmp"; : > "$T/ag-nl/repo/store/testnode/.events.jsonl.Ab12Cd"; ag nl note --allow-unknown --session "$AG1" --kind intent x >/dev/null; ag nl publish --no-push >/dev/null 2>&1
eq "events AG6: a .gitignore without final newline keeps its last pattern" "$(head -2 "$T/ag-nl/repo/store/.gitignore" | paste -sd, -)" "mine,.stk.lock"
if aghead nl | grep -qE 'stk.lock|tmp$|Ab12Cd$|index.jsonl'; then ko "events AG6: lock, index or temporary file committed"; else ok "events AG6: lock, index and temporary files are not committed"; fi
# an encryption rule on the name of the log does not cover the shards: refuse
agrepo enc; git -C "$T/ag-enc/repo" config filter.enc.clean cat; printf 'store/*/events.jsonl filter=enc\n' > "$T/ag-enc/repo/.gitattributes"; ag enc note --allow-unknown --session "$AG1" --kind intent x >/dev/null
AGO=$(ag enc publish --no-push 2>&1); rc=$?
if [ "$rc" != 0 ] && has "$AGO" "extend the rule" && [ ! -e "$T/ag-enc/repo/store/testnode/events" ]; then ok "events AG6: shards outside the log's encryption rule are refused"; else ko "events AG6: rc=$rc $AGO"; fi
printf 'store/** filter=enc\n' > "$T/ag-enc/repo/.gitattributes"; ag enc publish --no-push >/dev/null 2>&1; eq "events AG6: a rule on the folder is accepted" "$?" "0"
printf 'store/** filter=enc\nstore/*/events.jsonl -filter\n' > "$T/ag-enc/repo/.gitattributes"; ag enc publish --no-push >/dev/null 2>&1; eq "events AG6: a log without filter and encrypted shards are accepted" "$?" "0"
# the untrack commit is signed when the repo signs its commits
if command -v ssh-keygen >/dev/null 2>&1; then
    agold sign; ssh-keygen -q -t ed25519 -N '' -f "$T/ag-key" </dev/null; for kv in gpg.format=ssh "user.signingkey=$T/ag-key.pub" commit.gpgsign=true; do git -C "$T/ag-sign/repo" config "${kv%%=*}" "${kv#*=}"; done; ag sign publish --no-push >/dev/null 2>&1
    eq "migration AG6: with commit.gpgsign both commits are signed" "$(git -C "$T/ag-sign/repo" log -2 --format=%H | while read -r h; do git -C "$T/ag-sign/repo" cat-file commit "$h" | grep -c '^gpgsig'; done | paste -sd, -)" "1,1"
else skip "migration AG6: ssh-keygen not available"; fi
# AG7: canon_git=off leaves the store without shards (they exist for git only)
agrepo off; ag off note --allow-unknown --session "$AG1" --kind intent "one" >/dev/null; AGENV STK_CANON_GIT=off STK_LOCAL="$T/ag-off/local" STK_CANON_PATH="$T/ag-off/repo/store" bash "$STK" publish >/dev/null 2>&1
if [ -f "$T/ag-off/repo/store/testnode/events.jsonl" ] && [ ! -e "$T/ag-off/repo/store/testnode/events" ]; then ok "events AG7: canon_git=off, no shards"; else ko "events AG7: canon_git=off wrote shards"; fi
# AG8: canon_mode=ssh: the step runs on the host from the script on stdin (fake ssh that runs the command here)
mkdir -p "$T/ag-bin"; printf '#!/usr/bin/env bash\nwhile [ "${1#-}" != "$1" ]; do [ "$1" = -o ] && shift; shift; done\nshift; exec bash -c "$*"\n' > "$T/ag-bin/ssh"; chmod +x "$T/ag-bin/ssh"
if command -v flock >/dev/null 2>&1; then
    agold ssh; AGENV PATH="$T/ag-bin:$PATH" STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_LOCAL="$T/ag-ssh/local" STK_CANON_PATH="$T/ag-ssh/repo/store" bash "$STK" publish --no-push > "$T/ag-ssh.out" 2>&1; rc=$?
    eq "events AG8: publish over ssh exits 0" "$rc" "0"
    eq "events AG8: same commit as in local mode" "$(aghead ssh | grep jsonl | paste -sd, -)" "$(aghead old | grep jsonl | paste -sd, -)"
else skip "events AG8: flock not available"; fi
# mutations: without each guard the matching check fails
agmut(){ mkdir -p "$T/ag-mut-$1/bin"; ln -sfn "$(cd "$H" && pwd)" "$T/ag-mut-$1/helpers"; $PY - "$STK" "$T/ag-mut-$1/bin/stk" "$2" "$3" <<'EOF'
import sys; src, dst, old, new = sys.argv[1:5]; s = open(src).read()
assert s.count(old) >= 1, f"{old}: not found"
open(dst, "w").write(s.replace(old, new))
EOF
}
agmut index 'export GIT_INDEX_FILE="$gitdir/stk-index.$$"' ':'; agold m1; AGSTK="$T/ag-mut-index/bin/stk" ag m1 publish --no-push >/dev/null 2>&1; rc=$?
if [ "$rc" = 0 ] && [ "$(git -C "$T/ag-m1/repo" status --porcelain)" != "M  other.txt" ]; then ok "mutation AG6: without the private index the staged work is touched (AG6 measures it)"; else ko "mutation AG6: the mutant passes"; fi
agrebuilt(){ agrepo "$1"; ag "$1" note --allow-unknown --session "$AG1" --kind intent x >/dev/null; ag "$1" publish --no-push >/dev/null 2>&1; rm "$T/ag-$1/repo/store/testnode/events.jsonl"
    AGENV STK_NODE=bravo STK_LOCAL="$T/ag-bravo-$1" STK_CANON_PATH="$T/ag-$1/repo/store" bash "${AGSTK:-$STK}" publish --no-push >/dev/null 2>&1
    python3 -c 'import datetime,json,os,sys; log=sys.argv[1]; at=json.loads(open(log).readlines()[-1])["ts"]; print(round(datetime.datetime.fromisoformat(at.replace("Z","+00:00")).timestamp()-os.stat(log).st_mtime))' "$T/ag-$1/repo/store/testnode/events.jsonl"; }
eq "events AG3: a rebuilt log is dated before its last event, for a node whose pull still goes by the date (up to 2.3.0)" "$(agrebuilt m4)" "1"
agmut date 'os.utime(log, ns=(date, date))' 'pass'; if [ "$(AGSTK="$T/ag-mut-date/bin/stk" agrebuilt m5)" -lt 1 ]; then ok "mutation AG3: without that line it is dated now"; else ko "mutation AG3: the mutant keeps the date"; fi
agmut path "re.sub(r\"[^A-Za-z0-9_-]\", \"_\", str(sid or \"\"))" 'str(sid or "")'; agrepo m2; ag m2 note --allow-unknown --session "$AG1" --kind intent x >/dev/null
printf '{"event":"note","session_id":"../../../evil"}\n' >> "$T/ag-m2/local/shard/events.jsonl"; AGSTK="$T/ag-mut-path/bin/stk" ag m2 publish --no-push >/dev/null 2>&1
if [ -n "$(find "$T/ag-m2" -name 'evil*')" ]; then ok "mutation AG4: without the cleanup the id escapes the folder (AG4 measures it)"; else ko "mutation AG4: the mutant stays inside"; fi

echo "== AH: usage (tokens from the transcript, cost from cost-state, written by publish, kept by merge and close, projected by index) =="
AHP="$T/ah/claude/projects/-ah"; AHS="$T/ah/local/shard/-ah"; mkdir -p "$AHP" "$AHS"
ah(){ env -u STK_CANON_GIT STK_LOCAL="$T/ah/local" STK_CANON_PATH="$T/ah/canon" CLAUDE_DIR="$T/ah/claude" bash "${AHSTK:-$STK}" "$@"; }
# frontmatter key as JSON; the delimiter is a line, the fixtures carry a `---` inside a value
ahf(){ $PY -c "import yaml,sys,json,re;print(json.dumps(yaml.safe_load(re.split(r'(?m)^---$',open(sys.argv[1]).read())[1]).get(sys.argv[2]),default=str))" "$1" "$2" | jq -c "${3:-.}"; }
ahu(){ ahf "${2:-$AHS}/$1.md" usage "${3:-.}"; }
# ahl <requestId> <output> [extra json] [timestamp]: one assistant line; input 1, cache read 100, cache write 10
ahl(){ local x='{}'; [ -z "${3:-}" ] || x="$3"; jq -nc --arg r "$1" --argjson o "$2" --argjson x "$x" --arg t "${4:-2026-12-01T10:00:00.000Z}" '{type:"assistant",requestId:$r,timestamp:$t,message:{model:"model-a",id:("m"+$r),usage:{input_tokens:1,output_tokens:$o,cache_read_input_tokens:100,cache_creation_input_tokens:10}}} * $x'; }
# ahc <output> [startTime ms] [extra json]: a cost-state line (2026-12-01T09:00:00Z by default)
ahc(){ local x='{}'; [ -z "${3:-}" ] || x="$3"; jq -nc --argjson o "$1" --argjson s "${2:-1796115600000}" --argjson x "$x" '{type:"cost-state",totalCostUSD:1.25,startTime:$s,hasUnknownModelCost:false,modelUsage:{"model-a":{inputTokens:900,outputTokens:$o,cacheReadInputTokens:9000,cacheCreationInputTokens:900}}} * $x'; }
ahr(){ printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nname: "a --- b"\nstatus: done\nstatus_source: user\nlast_activity_at: 2026-12-01T10:00:00Z\n---\n## extracted\ngoal: g\n\n## user_notes\n- keep --- me  <!-- nid:ah -->\n' "$1" > "$AHS/$1.md"; touch -t 202612010000 "$AHP/$1.jsonl" 2>/dev/null; }
# full: duplicate lines with DIFFERENT counts, a synthetic line, a subagent, a nested subagent
{ ahl r1 5; ahl r1 50; ahl r2 7; ahl r9 999 '{"message":{"model":"<synthetic>"}}'; ahc 1000; } > "$AHP/full.jsonl"
mkdir -p "$AHP/full/subagents/workflows/wf_1"; { ahl s1 2; ahl s1 30; } > "$AHP/full/subagents/agent-1.jsonl"; ahl s2 4 '{"message":{"model":"model-b"}}' > "$AHP/full/subagents/workflows/wf_1/agent-2.jsonl"
{ ahl p1 500 '{"forkedFrom":{"sessionId":"full"}}'; ahl c1 8; } > "$AHP/fork.jsonl"
{ ahl r1 5; printf '{"type":"assistant","requestId":"r2","message":{"model":"model-a","usage":{"tokens_out":9}}}\n'; ahc 1000; } > "$AHP/odd.jsonl"
printf '{"type":"user","uuid":"u1"}\n' > "$AHP/none.jsonl"
{ ahl r1 5; ahc 1000; ahl r2 7; } > "$AHP/after.jsonl"
{ ahl r1 5 '{}' 2026-12-01T08:00:00.000Z; ahl r2 7; ahc 1000; } > "$AHP/early.jsonl"
{ ahl r1 5000; ahc 1000; } > "$AHP/more.jsonl"
{ ahl r1 5; ahc 1000 1796115600000 '{"hasUnknownModelCost":true}'; } > "$AHP/noprice.jsonl"
{ ahl r1 5; printf '{"type":"cost-state","total":3}\n'; } > "$AHP/oddcost.jsonl"
{ ahl r1 5; ahc 1000; printf '{"type":"assistant","requestId":"r2","mess'; } > "$AHP/halfline.jsonl"
for s in full fork odd none after early more noprice oddcost halfline; do ahr $s; done
printf -- '---\nsession_id: gone\nstatus: done\nusage:\n  source: transcript\n  by_model:\n    model-a: {input: 1, output: 2, cache_read: 3, cache_write: 4}\n---\n## extracted\n' > "$AHS/gone.md"
AHB=$(sed -n '/^## extracted/,$p' "$AHS/full.md")
ah publish > "$T/ah.out" 2>&1; eq "usage AH1: publish exits 0" "$?" "0"
eq "usage AH1: last line per request, subagents included, synthetic lines out" "$(ahu full "" .by_model)" '{"model-a":{"input":3,"output":87,"cache_read":300,"cache_write":30},"model-b":{"input":1,"output":4,"cache_read":100,"cache_write":10}}'
eq "usage AH1: the subagents' share" "$(ahu full "" .subagents)" '{"input":2,"output":34,"cache_read":200,"cache_write":20}'
eq "usage AH1: complete cost" "$(ahu full "" .cost_state)" '{"coverage":"complete","cost_usd":1.25}'
eq "usage AH1: the rest of the record is untouched" "$(ahf "$AHS/full.md" name)|$(sed -n '/^## extracted/,$p' "$AHS/full.md")" "\"a --- b\"|$AHB"
eq "usage AH2: a fork does not count the parent's calls" "$(ahu fork "" .by_model)" '{"model-a":{"input":1,"output":8,"cache_read":100,"cache_write":10}}'
eq "usage AH2: no cost-state, coverage absent and no cost" "$(ahu fork "" .cost_state)" '{"coverage":"absent"}'
eq "usage AH3: missing keys: unknown-format, no counts" "$(ahu odd "" '[.source,has("by_model"),.cost_state.coverage]')" '["unknown-format",false,"partial"]'
eq "usage AH3: a session without calls says so" "$(ahu none "" '[.source,has("by_model")]')" '["no-requests",false]'
for s in after early more noprice; do eq "usage AH4: cost-state is partial ($s)" "$(ahu $s "" .cost_state.coverage)" '"partial"'; done
eq "usage AH4: a cost-state without the expected keys" "$(ahu oddcost "" .cost_state)" '{"coverage":"unknown-format"}'
eq "usage AH4: a half written last line is skipped" "$(ahu halfline "" '[.source,.by_model["model-a"].output,.cost_state.coverage]')" '["transcript",5,"complete"]'
eq "usage AH5: a record without a transcript keeps its numbers" "$(ahu gone "" '.by_model["model-a"].output')" "2"
eq "usage AH5: the index carries the field" "$(jq -c 'select(.session_id=="full").usage.by_model["model-b"].output' "$T/ah/canon/index.jsonl")" "4"
if grep -q '10 records updated' "$T/ah.out"; then ok "usage AH5: publish says how many it measured"; else ko "usage AH5: $(cat "$T/ah.out")"; fi
AHC=$(cat "$AHS/full.md"); ah publish > "$T/ah.out" 2>&1
if grep -q ' 0 records updated' "$T/ah.out" && [ "$AHC" = "$(cat "$AHS/full.md")" ]; then ok "usage AH6: an unchanged transcript is not measured again"; else ko "usage AH6: $(grep usage "$T/ah.out")"; fi
# the cost-state written at exit, after the closure: no uuid, so scan does not see it; publish does
ahc 1000 >> "$AHP/fork.jsonl"; ah publish > "$T/ah.out" 2>&1
eq "usage AH6: the cost that arrives at exit completes the record" "$(ahu fork "" .cost_state.coverage)" '"complete"'
ah close --session full --status dropped >/dev/null 2>&1
eq "usage AH7: close keeps the field" "$(ahf "$AHS/full.md" status)|$(ahu full "" '.by_model["model-b"].output')" "\"dropped\"|4"
printf '{"session_id":"full","encoded_project":"-ah","project":"ah","project_path":"/ah","last_activity_at":"2026-12-01T10:00:00Z","last_uuid":"u1","n_events":5,"forked_from":null}\n' > "$T/ah/local/manifest.jsonl"
printf '{"session_id":"full","goal":"g","summary":"s","proposed_status":"done"}\n' > "$T/ah.dg"
STK_LOCAL="$T/ah/local" $PY "$H/merge.py" "$T/ah.dg" >/dev/null 2>&1
eq "usage AH7: the merge keeps the field" "$(ahf "$AHS/full.md" n_events)|$(ahu full "" '.by_model["model-b"].output')" "5|4"
# one transcript that cannot be read: reported, the others measured, the publish goes on
if [ "$(id -u)" != 0 ]; then
    touch "$AHP/after.jsonl" "$AHP/more.jsonl"; chmod 000 "$AHP/more.jsonl"; ah publish > "$T/ah.out" 2>&1; rc=$?; chmod 644 "$AHP/more.jsonl"
    if [ "$rc" = 0 ] && grep -q 'more not measured' "$T/ah.out" && grep -qE '[0-9]+ records updated, 1 failed' "$T/ah.out" && grep -q 'index.jsonl: 11 sessions' "$T/ah.out"; then ok "usage AH8: an unreadable transcript is reported and does not stop the publish"; else ko "usage AH8: rc=$rc $(cat "$T/ah.out")"; fi
else skip "usage AH8: running as root, no file is unreadable"; fi
# AH9: a second round, on its own shard: what must not be rewritten, lost or stopped
AHQ="$T/ah9/claude/projects/-q"; AHW="$T/ah9/local/shard/-q"; mkdir -p "$AHQ" "$AHW"
ah9(){ $PY "${1:-$H/usage.py}" --shard "$T/ah9/local/shard" --projects "$T/ah9/claude/projects" 2>&1; }
ahq(){ printf -- '---\nsession_id: %s\nstatus: active\n---\n## extracted\n\n## user_notes\n' "$1" > "$AHW/$1.md"; }
for s in idle sub both turn; do ahl r1 50 > "$AHQ/$s.jsonl"; ahq $s; mkdir -p "$AHQ/$s/subagents"; done; ahc 1000 >> "$AHQ/turn.jsonl"
ahl s1 7 > "$AHQ/sub/subagents/agent-1.jsonl"; ahl r1 6 > "$AHQ/both/subagents/agent-1.jsonl"
chmod 640 "$AHW/idle.md"; ah9 >/dev/null
eq "usage AH9: the mode of the record is kept" "$(ls -l "$AHW/idle.md" | cut -c1-10)" "-rw-r-----"
eq "usage AH9: a call repeated in a subagent file counts once, as in the main transcript" "$(ahu both "$AHW" '[.by_model["model-a"].output,has("subagents")]')" "[50,false]"
AHC=$(cat "$AHW/idle.md"); touch -t 203001010000 "$AHQ/idle.jsonl"; printf '{"type":"user"}\n' >> "$AHQ/idle.jsonl"; touch -t 203001010000 "$AHQ/idle.jsonl"; sleep 1; ah9 >/dev/null
eq "usage AH9: with the same numbers the record is not rewritten" "$(cat "$AHW/idle.md")" "$AHC"
touch -t 202612010000 "$AHQ/sub.jsonl"; ahl s2 5000 >> "$AHQ/sub/subagents/agent-1.jsonl"; touch -t 203001010000 "$AHQ/sub/subagents/agent-1.jsonl"; ah9 >/dev/null
eq "usage AH9: a change in a subagent file alone is measured" "$(ahu sub "$AHW" .subagents.output)" "5007"
printf '{"type":"assistant","requestId":"r3","message":{"model":"model-a","usage":{"tokens_out":9}}}\n' >> "$AHQ/turn.jsonl"; touch -t 203001010000 "$AHQ/turn.jsonl"; AHO=$(ah9)
if [ "$(ahu turn "$AHW" '.by_model["model-a"].output')" = 50 ] && has "$AHO" "turn: transcript now unknown-format, earlier token counts kept" && [ "$(ahu turn "$AHW" .cost_state.coverage)" = '"partial"' ]; then ok "usage AH9: an unknown format does not erase the counts already there, and the cost is no longer complete"; else ko "usage AH9: $AHO $(ahu turn "$AHW")"; fi
ahl r1 5 > "$AHQ/aaa.jsonl"; ahl r1 5 > "$AHQ/zzz.jsonl"; ahq zzz; printf -- '---\nstarted_at: 2026-13-45\n---\n' > "$AHW/aaa.md"; AHO=$(ah9)
if [ "$(ahu zzz "$AHW" '.by_model["model-a"].output')" = 5 ] && has "$AHO" "aaa not measured: ValueError"; then ok "usage AH9: a broken record is reported and the others are measured"; else ko "usage AH9: $AHO"; fi
# a note that lands between the read of the record and its rewrite is not lost
cat > "$T/ah9/race.py" <<'EOF'
import sys; sys.path.insert(0, sys.argv[1]); import usage
real = usage.yaml.safe_dump
def dump(*a, **k):
    with open(sys.argv[2], "a") as fh: fh.write("- a note\n")
    return real(*a, **k)
usage.yaml.safe_dump = dump
print(usage.update(sys.argv[2], {"source": "no-requests", "measured_at": "2026-12-01T00:00:00Z"}))
EOF
ahq race; eq "usage AH9: a record written meanwhile is left alone" "$($PY "$T/ah9/race.py" "$H" "$AHW/race.md")|$(grep -c 'a note' "$AHW/race.md")|$(ls -A "$AHW" | grep -c tmp)" "busy|1|0"
rm -rf "$T/ah9/h"; mkdir "$T/ah9/h"; cp "$H"/*.py "$T/ah9/h/"; sedi 's/if stamp(md) != st:/if False:/' "$T/ah9/h/usage.py"
ahq race; eq "mutation AH9: without the check the note is lost" "$($PY "$T/ah9/race.py" "$T/ah9/h" "$AHW/race.md")|$(grep -c 'a note' "$AHW/race.md")" "updated|0"
cp "$H/usage.py" "$T/ah9/h/"; sedi 's/old if same(old) == same(usage) else usage/usage/' "$T/ah9/h/usage.py"; ah9 "$T/ah9/h/usage.py" >/dev/null
if [ "$(cat "$AHW/idle.md")" != "$AHC" ]; then ok "mutation AH9: without the comparison the record changes at every publish"; else ko "mutation AH9: the mutant leaves the record alone"; fi
# mutations: without each rule the matching number changes, and the control (`none`) does not
ahmut(){ rm -rf "$T/ah-mut"; mkdir -p "$T/ah-mut/s/-ah"; cp "$H"/*.py "$T/ah-mut/"; cp "$AHS"/*.md "$T/ah-mut/s/-ah/"; $PY - "$T/ah-mut" "$1" "$2" <<'EOF'
import sys, glob, re; d, old, new = sys.argv[1:4]; p = d + "/usage.py"; s = open(p).read()
assert s.count(old) == 1, f"{old}: {s.count(old)}"
open(p, "w").write(s.replace(old, new))
for md in glob.glob(d + "/s/-ah/*.md"):
    t = open(md).read(); open(md, "w").write(re.sub(r"(?m)^usage:\n(  .*\n)+", "", t))
EOF
$PY "$T/ah-mut/usage.py" --shard "$T/ah-mut/s" --projects "$T/ah/claude/projects" >/dev/null 2>&1; }
ahm(){ local got; got=$(ahu "$2" "$T/ah-mut/s/-ah" "$3"); if [ -n "$got" ] && [ "$got" != "$4" ] && [ "$(ahu none "$T/ah-mut/s/-ah" .source)" = '"no-requests"' ]; then ok "mutation $1"; else ko "mutation $1: the mutant passes (got='$got')"; fi; }
ahmut 'req[rid] = (' 'req[rid] = req.get(rid) or ('; ahm "AH1: keeping the first line changes the total" full '.by_model["model-a"].output' 87
ahmut 'if d.get("forkedFrom"):' 'if False:'; ahm "AH2: without the forkedFrom rule the parent's calls are counted" fork '.by_model["model-a"].output' 8
ahmut 'known = False' 'pass'; ahm "AH3: without the format check the counts are silently short" odd .source '"unknown-format"'
ahmut 'after or early' 'early'; ahm "AH4: without the position check cost-state looks complete" after .cost_state.coverage '"partial"'
ahmut 'after or early' 'after'; ahm "AH4: without the start check cost-state looks complete" early .cost_state.coverage '"partial"'
ahmut 'any(ours[f] > theirs[f] for f in FIELDS)' 'False'; ahm "AH4: without the comparison cost-state looks complete" more .cost_state.coverage '"partial"'

echo "== AI: results that read as nothing wrong (check without a map, dashboard without an index, goal and summary in the index) =="
AI="$T/ai"; mkdir -p "$AI/claude/projects/-x-foo-repo" "$AI/mut/bin" "$AI/empty"; cp -R "$H" "$AI/mut/helpers"; ln -s "$H/../references" "$AI/mut/references"
printf 'contexts:\n  foo-repo: foo\n' > "$AI/map.yaml"
# AI1: check without --naming-map is "not checked" (2), not a pass
ain(){ AIO=$($PY "${AIH:-$H}/naming.py" check --cwd /x/foo-repo --naming-md "$H/../references/naming.md" "$@" 2>/dev/null); AIRC=$?; }
ain --name bar-x-fix
if [ "$AIRC" = 2 ] && has "$AIO" "subject not checked" && has "$AIO" "--naming-map"; then ok "naming AI1: without --naming-map exit 2, says what to pass"; else ko "naming AI1: rc=$AIRC $AIO"; fi
ain --name foo-x-fix --naming-map ""; eq "naming AI1: an empty --naming-map is the same" "$AIRC" "2"
ain --name wip-x-fix; eq "naming AI1: a record invariant is still a rejection without a map" "$AIRC" "1"
ain --name foo-x-fix --naming-map "$AI/map.yaml"; eq "naming AI1: control, with the map the right subject passes" "$AIRC" "0"
ain --name bar-x-fix --naming-map "$AI/map.yaml"; eq "naming AI1: control, with the map the wrong subject is rejected" "$AIRC" "1"
ain --name bar-x-fix --naming-map "$AI/no-such-map.yaml"; eq "naming AI1: control, a default map that does not exist keeps the generic rules" "$AIRC" "0"
sedi 's/^    if not a.naming_map:$/    if False:/' "$AI/mut/helpers/naming.py"
AIH="$AI/mut/helpers"; ain --name bar-x-fix; unset AIH
eq "mutation AI1: without the guard the unchecked subject exits 0" "$AIRC" "0"
# AI2: close always passes the map path: same behaviour as before, with and without a map file
printf '{"type":"user","timestamp":"2026-06-07T08:00:00Z","cwd":"/x/foo-repo","uuid":"u1"}\n' > "$AI/claude/projects/-x-foo-repo/ai000000-0000-0000-0000-000000000001.jsonl"
aic(){ AIO=$(STK_LOCAL="$AI/$1" CLAUDE_DIR="$AI/claude" STK_CANON_PATH="$AI/canon" bash "$STK" close --session ai000000-0000-0000-0000-000000000001 --status done --name "$2" 2>&1); AIRC=$?; }
mkdir -p "$AI/nomap" "$AI/withmap"; cp "$AI/map.yaml" "$AI/withmap/naming-map.yaml"
aic nomap bar-x-fix; if [ "$AIRC" = 0 ] && ! has "$AIO" "not runnable"; then ok "close AI2: without a map on the node the guard runs and accepts"; else ko "close AI2: rc=$AIRC $AIO"; fi
aic withmap bar-x-fix; if [ "$AIRC" != 0 ] && has "$AIO" "not the subject 'foo'"; then ok "close AI2: with a map the wrong subject is refused"; else ko "close AI2: rc=$AIRC $AIO"; fi
aic withmap foo-x-fix; eq "close AI2: with a map the right subject is accepted" "$AIRC" "0"
# AI3: dashboard on a store without index.jsonl
aid(){ STK_LOCAL="$AI/d" STK_CANON_PATH="$AI/empty" bash "$STK" dashboard >"$AI/d.out" 2>"$AI/d.err"; AIRC=$?; }
aid; eq "dashboard AI3: no index -> exit 1" "$AIRC" "1"
eq "dashboard AI3: one line on stderr, what to run" "$(cat "$AI/d.err")" "dashboard: no index.jsonl in $AI/empty (run: stk index)"
eq "dashboard AI3: nothing on stdout" "$(cat "$AI/d.out")" ""
# the form used over ssh: the source on stdin, no file next to it
$PY - "$AI/empty" < "$H/dashboard.py" >/dev/null 2>"$AI/d.err"; eq "dashboard AI3: same from stdin" "$?|$(cat "$AI/d.err")" "1|dashboard: no index.jsonl in $AI/empty (run: stk index)"
: > "$AI/empty/index.jsonl"; aid
if [ "$AIRC" = 0 ] && grep -q 'OPEN: 0 non-closed' "$AI/d.out"; then ok "dashboard AI3: control, an empty index is a dashboard with nothing open"; else ko "dashboard AI3: rc=$AIRC $(cat "$AI/d.err")"; fi
rm "$AI/empty/index.jsonl"; sedi 's/^if not os.path.isfile(index):$/if False:/' "$AI/mut/helpers/dashboard.py"
$PY "$AI/mut/helpers/dashboard.py" "$AI/empty" >/dev/null 2>"$AI/d.err"
if grep -q Traceback "$AI/d.err"; then ok "mutation AI3: without the check it is a traceback"; else ko "mutation AI3: $(cat "$AI/d.err")"; fi
# AI4: goal and summary of `## extracted` reach the index
AIS="$AI/canon4/testnode/-p"; mkdir -p "$AIS"
air(){ printf -- '---\nsession_id: %s\nstatus: done\n---\n%b' "$1" "$2" > "$AIS/$1.md"; }
air both '## extracted\ngoal: tune the Zebraword cache\nsummary: x: quokkaword done\nopen: []\n\n## user_notes\n'
air notes '## extracted\ngoal: \nopen: []\n\n## user_notes\ngoal: notesword\nsummary: notesword\n'
air bare '## extracted\n\n## user_notes\n'
air dup '## extracted\ngoal: firstword\nsummary: firstsum\ngoal: lastword\nsummary: lastsum\n\n## user_notes\n'
# the record that close --summary itself writes
STK_LOCAL="$AI/nomap" bash "$STK" close --session ai000000-0000-0000-0000-000000000001 --status done --summary "y: closedword" >/dev/null 2>&1
sed 's/^session_id: .*/session_id: closed/' "$AI"/nomap/shard/-x-foo-repo/ai000000-*.md > "$AIS/closed.md"
aix(){ STK_LOCAL="$AI/d" STK_CANON_PATH="$AI/canon4" bash "${AISTK:-$STK}" index >/dev/null 2>"$AI/x.err" || ko "index AI4: $(cat "$AI/x.err")"; }
AIQ='inputs | select((.goal // "") + " " + (.summary // "") | test($q; "i")) | ["", .session_id] | @tsv'
aiq(){ jq -rn --arg q "$1" "$AIQ" "$AI/canon4/index.jsonl" | cut -f2 | sort | tr '\n' ' '; }
aix
eq "index AI4: the query finds a goal, ignoring case" "$(aiq zebraword)" "both "
eq "index AI4: ... and a summary with a colon in it" "$(aiq quokkaword)" "both "
eq "index AI4: ... and the summary written by close" "$(aiq closedword)" "closed "
eq "index AI4: an absent term finds nothing" "$(aiq absentword)" ""
eq "index AI4: the same words in user_notes are not goal or summary" "$(aiq notesword)" ""
eq "index AI4: empty or missing text, no key" "$(jq -c 'select(.session_id=="notes" or .session_id=="bare") | [has("goal"),has("summary")]' "$AI/canon4/index.jsonl" | sort -u)" "[false,false]"
eq "index AI4: control, every record is indexed" "$(wc -l < "$AI/canon4/index.jsonl" | tr -d ' ')" "5"
aif(){ jq -r 'select(.session_id=="dup") | "\(.goal) \(.summary)"' "$AI/canon4/index.jsonl"; }
eq "index AI4: the first goal and summary line of the section wins" "$(aif)" "firstword firstsum"
sed 's/^                text.setdefault(k, v.strip())$/                text[k] = v.strip()/' "$STK" > "$AI/mut/bin/stk"
AISTK="$AI/mut/bin/stk"; aix; unset AISTK; eq "mutation AI4: with the last line winning the check sees it" "$(aif)" "lastword lastsum"
sed 's/^                text.setdefault(k, v.strip())$/                pass/' "$STK" > "$AI/mut/bin/stk"
AISTK="$AI/mut/bin/stk"; aix; eq "mutation AI4: without the projection the query finds nothing" "$(aiq zebraword)$(aiq closedword)|$(wc -l < "$AI/canon4/index.jsonl" | tr -d ' ')" "|5"
sed -e 's/^        elif section == "extracted":$/        else:/' -e 's/^                break$/                pass/' "$STK" > "$AI/mut/bin/stk"
aix; unset AISTK; eq "mutation AI4: reading the whole body picks up user_notes" "$(aiq notesword)" "notes "

echo "== AK: --session takes a whole id or a unique prefix; an unknown or ambiguous one is refused and writes nothing (issue 9) =="
AK="$T/ak"; AKP="$AK/claude/projects/-x-foo-repo"; AKS="$AK/local/shard"; AKM="$AK/canon"   # with canon_mode=local, the default, the canon is searched itself; the mirror of ssh at the end
mkdir -p "$AKP" "$AK/claude/sessions" "$AKS/_unindexed" "$AKS/-rec" "$AKM/testnode/-m" "$AKM/testnode/_unindexed" "$AKM/other/-m" "$AK/map"
printf 'contexts:\n  foo-repo: foo\n' > "$AK/map/naming-map.yaml"
akenv(){ env -u CLAUDE_CODE_SESSION_ID STK_LOCAL="$AK/local" CLAUDE_DIR="$AK/claude" STK_CANON_PATH="$AK/canon" XDG_CONFIG_HOME="$T/ak-xdg" STK_NAMING_MAP="$AK/map/naming-map.yaml" STK_NAMING_POLICY=error "$@"; }
akrun(){ AKO=$(akenv bash "${AKSTK:-$STK}" "$@" 2>&1); AKRC=$?; }
aktr(){ printf '{"type":"user","cwd":"/x/foo-repo","uuid":"u1"}\n' > "$AKP/$1.jsonl"; }
akrec(){ mkdir -p "$(dirname "$1")"; printf -- '---\nsession_id: %s\nstatus: unknown\n---\n## extracted\n\n## user_notes\n' "$(basename "$1" .md)" > "$1"; }
# everything a refusal must leave alone: the files of the staging and their content
aksnap(){ (cd "$AKS" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do echo "$f"; cat "$f"; done); }
akev(){ jq -r --arg s "$1" --arg e "$2" 'select(.session_id==$s and .event==$e)|.session_id' "$AKS/events.jsonl" 2>/dev/null | wc -l | tr -d ' '; }
A1=aa110000-0000-0000-0000-000000000001; aktr "$A1"                               # transcript
B1=bb110000-0000-0000-0000-000000000001; akrec "$AKS/_unindexed/$B1.md"           # staging, _unindexed only
C1=cc110000-0000-0000-0000-000000000001; akrec "$AKM/testnode/-m/$C1.md"          # canon only
D1=dd110000-0000-0000-0000-000000000001; aktr "$D1"; akrec "$AKS/-rec/$D1.md"; akrec "$AKM/other/-m/$D1.md"   # one id, three places
for i in 1 2 3 4 5 6 7; do aktr "ee110000-0000-0000-0000-00000000000$i"; done       # ambiguous
mkdir -p "$AKP/$A1/subagents"; : > "$AKP/$A1/subagents/agent-fe01.jsonl"; : > "$AKP/agent-fd01.jsonl"

AK0=$(aksnap)
akrefused(){ # <label> <message> <args...>
    local label="$1" msg="$2"; shift 2; akrun "$@"
    if [ "$AKRC" = 1 ] && has "$AKO" "$msg" && [ "$(aksnap)" = "$AK0" ]; then ok "AK refused: $label"; else ko "AK refused: $label (rc=$AKRC: $AKO)"; fi; }
akrefused "close, unknown id"  "no session '2222'" close --session 2222 --status done
akrefused "unknown id, the hint names the flag" "(--allow-unknown creates" close --session 2222 --status done
akrefused "note, unknown id"   "no session 'zzz'"  note --session zzz --kind intent x
akrefused "branch, unknown id" "no session '2222'" branch --session 2222 --name t
akrefused "link, unknown pilot" "no session '2222'" link --pilot 2222 --piloted other:x
akrefused "ambiguous prefix, five candidates listed" "7 sessions start with it" close --session ee11 --status done
if has "$AKO" "ee110000-0000-0000-0000-000000000005 (and 2 more)" && ! has "$AKO" "000000000006"; then ok "AK: the list of candidates is bounded"; else ko "AK: candidates: $AKO"; fi
akrefused "ambiguous prefix with --allow-unknown" "is ambiguous" note --session ee11 --allow-unknown --kind intent x
akrefused "a subagent file under a session is not one" "no session 'agent-fe'" close --session agent-fe --status done
akrefused "a subagent file beside the transcripts is not one" "no session 'agent-f'" close --session agent-f --status done
for bad in '*' 'aa11*' 'aa11000?' '[a]a11' '..' '.' 'a/b' "../-x-foo-repo/$A1" '-x'; do
    akrefused "'$bad' is data" "session" close --session "$bad" --status done
    akrefused "'$bad' is data, --allow-unknown too" "is not a session id" note --session "$bad" --allow-unknown --kind intent x
done
akrun close --session "" --status done; if [ "$AKRC" = 1 ] && [ "$(aksnap)" = "$AK0" ]; then ok "AK refused: empty id"; else ko "AK: empty id: $AKO"; fi

for pair in "$A1:aa11" "$B1:bb11" "$C1:cc11" "$D1:dd11"; do
    akrun note --session "${pair#*:}" --kind intent "by prefix"
    if [ "$AKRC" = 0 ] && has "$AKO" "testnode:${pair%%:*}"; then ok "AK: unique prefix ${pair#*:} resolves and shows the full id"; else ko "AK: prefix ${pair#*:}: $AKO"; fi
    akrun note --session "${pair%%:*}" --kind past "by id"
    if [ "$AKRC" = 0 ] && has "$AKO" "testnode:${pair%%:*}"; then ok "AK: whole id ${pair#*:} as before"; else ko "AK: whole id ${pair#*:}: $AKO"; fi
done
if [ -f "$AKS/-x-foo-repo/$A1.md" ] && [ ! -e "$AKS/_unindexed/aa11.md" ] && [ ! -e "$AKS/-x-foo-repo/aa11.md" ]; then ok "AK: a prefix writes the record of the full id"; else ko "AK: $(find "$AKS" -name '*.md')"; fi
akrun branch --session bb11 --name t-x-fix; if [ "$AKRC" = 0 ] && has "$AKO" "trunk $B1 "; then ok "AK: branch resolves a prefix"; else ko "AK: branch prefix: $AKO"; fi
akrun link --pilot aa11 --piloted 'other:zz'
if [ "$AKRC" = 0 ] && [ "$(jq -r 'select(.event=="link")|.pilot.session_id+" "+.piloted.session_id' "$AKS/events.jsonl")" = "$A1 zz" ]; then ok "AK: link resolves the pilot, the piloted one is taken as typed"; else ko "AK: link: $AKO"; fi

akrun note --session 2222 --allow-unknown --kind intent x
if [ "$AKRC" = 0 ] && [ -f "$AKS/_unindexed/2222.md" ]; then ok "AK: --allow-unknown creates the orphan stub (note)"; else ko "AK: allow-unknown note: $AKO"; fi
akrun close --allow-unknown --session 3333 --status done
eq "AK: --allow-unknown creates the orphan stub (close)" "$AKRC|$(fmget "$AKS/_unindexed/3333.md" status)" "0|done"
akrun close --session aa11 --allow-unknown --status done
if [ "$AKRC" = 0 ] && has "$AKO" "close: $A1 " && [ ! -e "$AKS/_unindexed/aa11.md" ]; then ok "AK: with --allow-unknown a unique prefix still resolves"; else ko "AK: allow-unknown prefix: $AKO"; fi

AKN=99990000-0000-0000-0000-000000000001   # just born: no transcript, no record
AKO=$(akenv env CLAUDE_CODE_SESSION_ID="$AKN" bash "$STK" note --current --kind intent born 2>&1); AKRC=$?
if [ "$AKRC" = 0 ] && [ -f "$AKS/_unindexed/$AKN.md" ]; then ok "AK: note --current is never refused"; else ko "AK: note --current: $AKO"; fi
AKO=$(akenv env CLAUDE_CODE_SESSION_ID="${AKN%1}2" bash "$STK" close --current --status done 2>&1); AKRC=$?
eq "AK: close --current is never refused" "$AKRC|$(fmget "$AKS/_unindexed/${AKN%1}2.md" status)" "0|done"

# batch: an unresolved argument is skipped with a warning and the exit is 1
akrun close --session bb11 --session 4444 --session ee11 --status dropped
if [ "$AKRC" = 1 ] && has "$AKO" "SKIP no session '4444'" && has "$AKO" "SKIP 'ee11' is ambiguous" && [ "$(fmget "$AKS/_unindexed/$B1.md" status)" = dropped ] && [ ! -e "$AKS/_unindexed/4444.md" ] && [ ! -e "$AKS/_unindexed/ee11.md" ]; then ok "AK batch: unresolved skipped, the rest closed, exit 1"; else ko "AK batch: rc=$AKRC $AKO"; fi
AK0=$(aksnap); akrefused "batch with nothing resolved" "SKIP no session '4444'" close --session 4444 --session 5555 --status done
akn=$(akev "$D1" status_change); akrun close --session dd11 --session "$D1" --status done
eq "AK batch: two arguments for one session act once" "$AKRC|$(($(akev "$D1" status_change) - akn))" "0|1"

# the guards see the full id. A live tab of another process on A1, closed through a prefix
sleep 300 & AKG=$!
printf '{"sessionId":"%s","pid":%s}' "$A1" "$AKG" > "$AK/claude/sessions/1.json"
AK0=$(aksnap)
akrefused "open tab, typed as a prefix" "$A1 is OPEN" close --session aa11 --status dropped
AKF=ff110000-0000-0000-0000-000000000001; aktr "$AKF"; AK0=$(aksnap)
akrefused "name guard: the subject comes from the cwd of the resolved session" "refused" close --session ff11 --status done --name bar-thing-fix
akrun close --session ff11 --status done --name foo-thing-fix
eq "AK: control, a conforming name through a prefix" "$AKRC|$(fmget "$AKS/-x-foo-repo/$AKF.md" name)" "0|foo-thing-fix"

# mutations, each on a copy of stk
akmut(){ mkdir -p "$T/ak-mut-$1/bin"; ln -sfn "$(cd "$H" && pwd)" "$T/ak-mut-$1/helpers"; $PY - "$STK" "$T/ak-mut-$1/bin/stk" "$2" "$3" <<'PY'
import sys; src, dst, old, new = sys.argv[1:5]; s = open(src).read()
assert s.count(old) >= 1, old
open(dst, "w").write(s.replace(old, new, 1))
PY
AKSTK="$T/ak-mut-$1/bin/stk"; }
akmut guard '        _close_one "$sid" || rc=1' '        for i in "${!sids[@]}"; do sid="${sids[$i]}"; done; _close_one "$sid" || rc=1'
akrun close --session aa11 --status superseded
if [ "$AKRC" = 0 ] && ! has "$AKO" "is OPEN"; then ok "mutation AK: a guard fed the typed prefix lets a live tab be closed"; else ko "mutation AK: guard mutant: $AKO"; fi
rm -f "$AKS"/*/aa11.md   # the mutant's junk record would now win as an exact id
akmut refuse '[[ -n "$allow" ]] || {' 'true || {'
akrun close --session 6666 --status done
if [ "$AKRC" = 0 ] && [ -f "$AKS/_unindexed/6666.md" ]; then ok "mutation AK: without the refusal an unknown id makes a stub"; else ko "mutation AK: refusal mutant: $AKO"; fi
akmut prefix 'RESOLVED_SID="$m"; _sid_here' '_sid_here'
akrun note --session cc11 --kind intent x
if has "$AKO" "testnode:cc11"; then ok "mutation AK: without the resolution the prefix is recorded as typed"; else ko "mutation AK: prefix mutant: $AKO"; fi
akmut once 'continue 2; done' ':; done'
akn=$(akev "$D1" status_change); akrun close --session dd11 --session "$D1" --status done
eq "mutation AK: without the dedupe one session is closed twice" "$(($(akev "$D1" status_change) - akn))" "2"
AKSTK=""
akrun close --session aa11 --status superseded
if [ "$AKRC" = 1 ] && has "$AKO" "is OPEN"; then ok "AK: control, the real stk still refuses the live tab"; else ko "AK: control: $AKO"; fi
kill "$AKG" 2>/dev/null || true
sleep 300 & AKG2=$!
# a leftover stub (only under _unindexed, no transcript, its id the beginning of another) neither wins nor counts
J1=12ab0000-0000-0000-0000-000000000001; aktr "$J1"
akrec "$AKS/_unindexed/12ab0000.md"; akrec "$AKM/testnode/_unindexed/12ab0.md"
printf '{"sessionId":"%s","pid":%s}' "$J1" "$AKG2" > "$AK/claude/sessions/2.json"
AK0=$(aksnap)
akrefused "a leftover stub does not take the real session's place past the open-tab guard" "$J1 is OPEN" close --session 12ab0000 --status done
akmut junk 'a[k-1] != "_unindexed"' '1'
akrun close --session 12ab0000 --status done
if [ "$AKRC" = 0 ] && ! has "$AKO" "is OPEN" && [ "$(fmget "$AKS/_unindexed/12ab0000.md" status)" = done ]; then ok "mutation AK: without the stub rule the leftover is closed and the guard is passed over"; else ko "mutation AK: stub mutant: $AKO"; fi
AKSTK=""; rm "$AK/claude/sessions/2.json"
akrun note --session 12a --kind intent x
if [ "$AKRC" = 0 ] && has "$AKO" "testnode:$J1"; then ok "AK: leftover stubs do not make a shorter prefix ambiguous"; else ko "AK: stubs and short prefix: $AKO"; fi
aktr "12ab0000-0000-0000-0000-000000000002"; AK0=$(aksnap)
akrefused "a stub that begins two sessions is the ambiguous case" "2 sessions start with it" close --session 12ab0000 --status done

# the canon: this node's part counts, a session that only another node has is refused
O1=34cd0000-0000-0000-0000-000000000001; akrec "$AKM/other/-m/$O1.md"; AK0=$(aksnap)
akrefused "another node's session, whole id" "a session of node other" close --session "$O1" --status done
akrefused "another node's session, prefix and --allow-unknown" "stk -u other" note --session 34cd --allow-unknown --kind intent x
akrun close --session bb11 --session "$O1" --status dropped
if [ "$AKRC" = 1 ] && has "$AKO" "SKIP '$O1' is a session of node other" && [ -z "$(find "$AKS" -name "$O1.md")" ]; then ok "AK batch: another node's session counts as unresolved"; else ko "AK batch: other node: rc=$AKRC $AKO"; fi
akmut node '_sid_here "$m" "$node" || return 1; ' ''
akrun close --session "$O1" --status done
if [ "$AKRC" = 0 ] && [ -f "$AKS/_unindexed/$O1.md" ]; then ok "mutation AK: without the node check a second record appears here"; else ko "mutation AK: node mutant: $AKO"; fi
AKSTK=""; rm -f "$AKS/_unindexed/$O1.md"

# branch writes on the record there is, also when the transcript is gone
R1=56ef0000-0000-0000-0000-000000000001; akrec "$AKS/-rec/$R1.md"
akrun branch --session "$R1" --name t-x-fix
eq "AK: branch updates the existing record, no second one" "$AKRC|$(fmget "$AKS/-rec/$R1.md" status)|$(ls "$AKS"/*/"$R1".md | wc -l | tr -d ' ')" "0|branched|1"
akmut branch '_resolve_encoded "$sid"; encoded="$RESOLVED_ENCODED"; cwd="$RESOLVED_CWD"
    local md="$SHARD/$encoded/$sid.md"
    local helpers' 'encoded=_unindexed; cwd=""; RESOLVED_STARTED=""; RESOLVED_LAST=""
    local md="$SHARD/$encoded/$sid.md"
    local helpers'
akrun branch --session "$R1" --name t-x-fix
eq "mutation AK: without the lookup branch writes a second record" "$(ls "$AKS"/*/"$R1".md | wc -l | tr -d ' ')" "2"
AKSTK=""; rm -f "$AKS/_unindexed/$R1.md"

# a record with more project_path lines than a pipe holds
V1=78aa0000-0000-0000-0000-000000000001
{ printf -- '---\nsession_id: %s\nproject_path: /first\n---\n## user_notes\n' "$V1"; awk 'BEGIN { for (i = 0; i < 20000; i++) print "project_path: /later/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }'; } > "$AKS/-rec/$V1.md"
akrun note --session "$V1" --kind past x
eq "AK: a long record does not end note in SIGPIPE" "$AKRC" "0"
akmut pipe "sed -n '/^project_path:/{s/^project_path:[[:space:]]*//p;q;}' \"\$RECORD\")" "sed -n 's/^project_path:[[:space:]]*//p' \"\$RECORD\" | head -1)"
akrun note --session "$V1" --kind past x
# 141, or the write error of sed where the caller ignores SIGPIPE (a CI runner)
if [ "$AKRC" != 0 ]; then ok "mutation AK: with head the long record ends note with an error"; else ko "mutation AK: with head the long record passes"; fi
AKSTK=""; rm "$AKS/-rec/$V1.md"

# an agent file directly in a project folder is not a session, typed whole either
AK0=$(aksnap)
akrefused "whole id of a subagent file" "no session 'agent-fd01'" close --session agent-fd01 --status done
akmut agent '[[ "$1" != agent-* ]] || return 1' ':'
akrun close --session agent-fd01 --status done
eq "mutation AK: without the filter the subagent file is closed as a session" "$AKRC" "0"
AKSTK=""; rm -f "$AKS"/*/agent-fd01.md

# the whole id of a transcript or of a record in a project folder does not list the tree
mkdir -p "$T/ak-find"; printf '#!/bin/sh\necho x >> "%s"\nexec %s "$@"\n' "$T/ak-find.log" "$(command -v find)" > "$T/ak-find/find"; chmod +x "$T/ak-find/find"
akrec "$AKM/testnode/-m/9a000000-0000-0000-0000-000000000003.md"; akrec "$AKS/-rec/9a000000-0000-0000-0000-000000000002.md"; aktr 9a000000-0000-0000-0000-000000000001
aklisted(){ : > "$T/ak-find.log"; AKO=$(akenv env PATH="$T/ak-find:$PATH" bash "${AKSTK:-$STK}" note --session "$1" --kind past x 2>&1); wc -l < "$T/ak-find.log" | tr -d ' '; }
for pair in "1:transcript" "2:staging record" "3:canon record"; do
    eq "AK: whole id of a ${pair#*:}, no listing" "$(aklisted "9a000000-0000-0000-0000-00000000000${pair%%:*}")" "0"
done
if [ "$(aklisted 9a000000-0000-0000-0000-000000000001)" = 0 ] && [ "$(aklisted ff11)" != 0 ]; then ok "AK: control, a prefix does list the tree"; else ko "AK: the fake find does not see the listing"; fi
akfast(){ rm -f "$AKS"/*/"9a000000-0000-0000-0000-00000000000$3.md"; [ "$3" != 2 ] || akrec "$AKS/-rec/9a000000-0000-0000-0000-000000000002.md"; akmut "$1" "$2" 'true'; if [ "$(aklisted "9a000000-0000-0000-0000-00000000000$3")" != 0 ]; then ok "mutation AK: without the $1 lookup the whole id lists the tree"; else ko "mutation AK: $1 lookup mutant does not list"; fi; AKSTK=""; }
akfast transcript '_sid_transcript "$typed" && return 0' 1
akfast staging 'for f in "$SHARD"/*/"$typed".md; do [[ -f "$f" && "${f%/*}" != */_unindexed ]] && return 0; done' 2
akfast canon 'for f in "$CANON/$node"/*/"$typed".md; do [[ -f "$f" && "${f%/*}" != */_unindexed ]] && return 0; done' 3

# an id with a newline is not a session id, even with a record by that name (the old code could write one)
NL=$'nl1\nnl2'; akrec "$AKS/-rec/$NL.md"; AK0=$(aksnap)
akrefused "an id with a newline" "is not a session id" link --pilot "$NL" --piloted other:x
akmut newline "|*\$'\\n'*) return 1" ') return 1'
akrun link --pilot "$NL" --piloted other:x
eq "mutation AK: without the newline refusal the id goes into the log" "$AKRC" "0"
AKSTK=""; rm "$AKS/-rec/$NL.md"

# symlinked folders are listed too: projects, staging, canon
akln(){ mkdir -p "$T/ak-ln/$1"; ln -s "$T/ak-ln/$1" "$2"; }
akln p "$AK/claude/projects/-ln"; akln s "$AKS/-ln"; akln m "$AKM/testnode/-ln"
printf '{"type":"user","cwd":"/ln","uuid":"u1"}\n' > "$T/ak-ln/p/c1000000-0000-0000-0000-000000000001.jsonl"
akrec "$AKS/-ln/c2000000-0000-0000-0000-000000000001.md"; akrec "$AKM/testnode/-ln/c3000000-0000-0000-0000-000000000001.md"
for pair in 'c1:projects:find -L "$CLAUDE_DIR/projects/"' 'c2:staging:find -L "$SHARD/"' 'c3:canon:find -L "$CANON/"'; do
    pre=${pair%%:*}; rest=${pair#*:}; find_l=${rest#*:}; where=${rest%%:*}
    AKSTK=""; AK0=$(aksnap); akmut "ln-$pre" "$find_l" "find ${find_l#find -L }"
    akrefused "mutation, without -L a symlinked $where folder is not listed" "no session '$pre'" note --session "$pre" --kind past x
    AKSTK=""; akrun note --session "$pre" --kind past x
    if [ "$AKRC" = 0 ] && has "$AKO" "testnode:${pre}000000-"; then ok "AK: a prefix reaches a symlinked $where folder"; else ko "AK: symlinked $where: $AKO"; fi
done

# canon_mode=ssh: the same places in the mirror, and the pull as the hint
mv "$AK/canon" "$AK/local/canon"; AK0=$(aksnap)
akssh(){ akrefused "$@"; }; akenv0=$(declare -f akenv); eval "$(declare -f akenv | sed '1s/akenv/akenvl/')"; akenv(){ akenvl env STK_CANON_MODE=ssh STK_CANON_HOST=h.invalid "$@"; }
akssh "ssh: another node's session, from the mirror" "a session of node other" note --session 34cd --allow-unknown --kind intent x
akssh "ssh: unknown id, the hint names the pull" "run stk sync pull and retry" close --session 2222x --status done
akrun note --session c3 --kind past x; if [ "$AKRC" = 0 ] && has "$AKO" "testnode:c3000000-"; then ok "AK ssh: a prefix of a record of this node, from the mirror"; else ko "AK ssh: prefix: $AKO"; fi
# issue 8: with canon_mode=local a mirror is not read: what it alone has is unknown
eval "$akenv0"; akrun close --session 34cd --status done; if [ "$AKRC" = 1 ] && has "$AKO" "no session '34cd'"; then ok "AK: with canon_mode=local a leftover mirror is not searched"; else ko "AK: leftover mirror: $AKO"; fi
mv "$AK/local/canon" "$AK/canon"

# the hook's note command: the id comes from the harness, the shell may not find its transcript
AKH=bc000000-0000-0000-0000-000000000001
akhook(){ printf '{"session_id":"%s","source":"startup","cwd":"/x"}' "$AKH" | akenv env STK_HOOK_ASK_INTENT=on bash "${AKSTK:-$STK}" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext' | grep -o "stk note --session $AKH[^\"]*--kind intent"; }
akcmd(){ local c; c=$(akhook); c=${c#stk }; AKO=$(akenv env CLAUDE_DIR="$AK/elsewhere" bash "$STK" $c goal 2>&1); AKRC=$?; }
akmut hook '--session ${sid} --allow-unknown --kind' '--session ${sid} --kind'
akcmd; eq "mutation AK: without the flag the hook's command is refused" "$AKRC" "1"
AKSTK=""; akcmd
eq "AK: the hook's command records the intent without the transcript" "$AKRC|$(akev "$AKH" note)" "0|1"
# the stub rule sets a stub aside only for a real session, never for another stub
akrun note --session import --allow-unknown --kind past a; akrun note --session import-2 --allow-unknown --kind past b
akrun close --session import --status done
eq "AK: of two stubs made on purpose the typed one is closed" "$AKRC|$(fmget "$AKS/_unindexed/import.md" status)|$(fmget "$AKS/_unindexed/import-2.md" status)" "0|done|unknown"
akmut stubs 'if (s[j] && j != i' 'if (j != i'
akrun close --session import --status dropped
eq "mutation AK: if a stub sets a stub aside the other one is closed" "$(fmget "$AKS/_unindexed/import-2.md" status)" "dropped"
AKSTK=""; rm "$AKS/_unindexed/import.md"
akrun note --session import --kind past a
if [ "$AKRC" = 0 ] && has "$AKO" "testnode:import-2"; then ok "AK: a plain prefix of the only stub resolves to it, like any unique prefix"; else ko "AK: plain prefix of a stub: $AKO"; fi
akmut newid 'ENVIRON["NEW"] != "" && !real' '0 && !real'
akrun note --session import --allow-unknown --kind past a
if has "$AKO" "testnode:import-2" && [ ! -e "$AKS/_unindexed/import.md" ]; then ok "mutation AK: without the rule --allow-unknown writes on the other stub"; else ko "mutation AK: new id mutant: $AKO"; fi
AKSTK=""; akrun note --session import --allow-unknown --kind past a
if [ "$AKRC" = 0 ] && has "$AKO" "testnode:import" && ! has "$AKO" "testnode:import-2" && [ -f "$AKS/_unindexed/import.md" ]; then ok "AK: --allow-unknown creates the typed id when only a longer stub has it"; else ko "AK: allow-unknown new id: $AKO"; fi

# the other-node message: -u is offered for close, edit and note only
AK0=$(aksnap)
akrefused "link on another node's session" "run the command on that node" link --pilot "$O1" --piloted other:x
if ! has "$AKO" "stk -u"; then ok "AK: link is not told to use -u"; else ko "AK: link message: $AKO"; fi
akrefused "branch on another node's session" "run the command on that node" branch --session "$O1" --name t
if ! has "$AKO" "stk -u"; then ok "AK: branch is not told to use -u"; else ko "AK: branch message: $AKO"; fi
akrefused "close on another node's session names the ssh alias" "stk -u other close|edit|note, where other is your ssh alias" close --session "$O1" --status done
akrefused "edit on another node's session names it too" "stk -u other close|edit|note, where other is your ssh alias" edit --session "$O1" --add-tag t

# the node check, one place at a time: a transcript here, then a staging record, each with a mirror record elsewhere
N1=ac000000-0000-0000-0000-000000000001; aktr "$N1"; akrec "$AKM/other/-m/$N1.md"
N2=ad000000-0000-0000-0000-000000000001; akrec "$AKS/-rec/$N2.md"; akrec "$AKM/other/-m/$N2.md"
akmut heretr '    _sid_transcript "$sid" && return 0
' ''
AK0=$(aksnap); akrefused "mutation, a node check that ignores the transcript" "a session of node other" note --session ac00 --kind past x
AKSTK=""; akmut herest 'for f in "$SHARD"/*/"$sid".md "$CANON' 'for f in "$CANON'
akrefused "mutation, a node check that ignores the staging record" "a session of node other" note --session ad00 --kind past x
AKSTK=""
for pair in "ac00:$N1:transcript" "ad00:$N2:staging record"; do
    IFS=: read -r pre full what <<<"$pair"
    akrun note --session "$pre" --kind past x
    if [ "$AKRC" = 0 ] && has "$AKO" "testnode:$full"; then ok "AK: a $what here makes the session this node's"; else ko "AK: $what here: $AKO"; fi
done

# a transcript alone makes the longer session real for the stub rule
T1=ae000000-0000-0000-0000-000000000001; aktr "$T1"; akrec "$AKS/_unindexed/ae000000.md"
akmut trreal '{ k = split($0, a, "/"); id = a[k]; sub(' '{ k = split($0, a, "/"); id = a[k]; if (id ~ /\.jsonl$/) a[k-1] = "_unindexed"; sub('
akrun note --session ae000000 --kind past x
if has "$AKO" "testnode:ae000000" && ! has "$AKO" "testnode:$T1"; then ok "mutation AK: if a transcript does not count the leftover stub wins"; else ko "mutation AK: transcript mutant: $AKO"; fi
AKSTK=""; akrun note --session ae000000 --kind past x
if [ "$AKRC" = 0 ] && has "$AKO" "testnode:$T1"; then ok "AK: a session with only a transcript sets the stub aside"; else ko "AK: transcript-only session: $AKO"; fi
kill "$AKG2" 2>/dev/null || true

echo "== AJ: publish and the push: no upstream is a notice (exit 0), a failed push is exit 3 and git's text is seen as it comes =="
AJ="$T/aj"; mkdir -p "$AJ/bin" "$AJ/bin3"
# the global git config of the host stays out: push.default or push.autoSetupRemote would change what is measured
AJENV(){ env -u STK_CANON_MODE -u STK_CANON_HOST GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$AJ/xdg" CLAUDE_DIR="$AJ/claude" STK_NODE=testnode "$@"; }
ajg(){ local n="$1"; shift; GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$AJ/$n/repo" "$@"; }
# aj <store> <publish args...>: publish of a store; AJSTK picks the dispatcher. Sets AJOUT and AJRC
aj(){ local n="$1"; shift; AJRC=0; AJOUT=$(AJENV STK_LOCAL="$AJ/$n/local" STK_CANON_PATH="$AJ/$n/repo/store" bash "${AJSTK:-$STK}" publish "$@" 2>&1) || AJRC=$?; }
ajnote(){ AJENV STK_LOCAL="$AJ/$1/local" STK_CANON_PATH="$AJ/$1/repo/store" bash "$STK" note --session aaaa0000-0000-0000-0000-00000000a100 --allow-unknown --kind future "$2" >/dev/null 2>&1 || ko "push AJ: setup: note in store $1"; }
ajnew(){ mkdir -p "$AJ/$1"; git init -q "$AJ/$1/repo"; ajg "$1" symbolic-ref HEAD refs/heads/main; ajg "$1" config user.email t@t; ajg "$1" config user.name t; mkdir "$AJ/$1/repo/store"; ajnote "$1" one; }
# ajbare <store>: an empty bare remote, configured as the upstream of main; its tracking ref does not exist yet
ajbare(){ git init -q --bare "$AJ/$1/remote.git"; ajg "$1" remote add origin "$AJ/$1/remote.git"; ajg "$1" config branch.main.remote origin; ajg "$1" config branch.main.merge refs/heads/main; }
ajahead(){ ajg "$1" rev-list --count HEAD --not --remotes; }
# no remote
ajnew a; aj a
if [ "$AJRC" = 0 ] && has "$AJOUT" "publish: commit '" && has "$AJOUT" "the commit is local, not pushed: no remote and no upstream for branch main" && ! has "$AJOUT" "FAILED"; then ok "push AJ1: without a remote publish commits, says so and exits 0"; else ko "push AJ1: rc=$AJRC $AJOUT"; fi
aj a
if [ "$AJRC" = 0 ] && has "$AJOUT" "no changes to commit" && has "$AJOUT" "the commit is local, not pushed: no remote"; then ok "push AJ1: the next publish without changes repeats the notice"; else ko "push AJ1: unchanged: rc=$AJRC $AJOUT"; fi
aj a --no-push
if [ "$AJRC" = 0 ] && ! has "$AJOUT" "not pushed"; then ok "push AJ1: control, --no-push silences the notice"; else ko "push AJ1: --no-push: rc=$AJRC $AJOUT"; fi
# remote without upstream, then pushed by hand
ajnew b; git init -q --bare "$AJ/b/remote.git"; ajg b remote add origin "$AJ/b/remote.git"; aj b
if [ "$AJRC" = 0 ] && has "$AJOUT" "branch main has no upstream: git push -u"; then ok "push AJ2: a remote without upstream is a notice, exit 0"; else ko "push AJ2: rc=$AJRC $AJOUT"; fi
ajg b push -q origin main >/dev/null 2>&1; aj b
if [ "$AJRC" = 0 ] && has "$AJOUT" "no changes to commit" && ! has "$AJOUT" "not pushed"; then ok "push AJ2: control, once the commits are on a remote there is no notice"; else ko "push AJ2: after a manual push: rc=$AJRC $AJOUT"; fi
# detached HEAD
ajg b checkout -q --detach; ajnote b two; aj b
if [ "$AJRC" = 0 ] && has "$AJOUT" "not pushed: HEAD is detached"; then ok "push AJ3: a detached HEAD is a notice, exit 0"; else ko "push AJ3: rc=$AJRC $AJOUT"; fi
# upstream configured, no tracking ref yet, remote unreachable: exit 3, then the retry
ajnew c; ajbare c; mv "$AJ/c/remote.git" "$AJ/c/away"; aj c
AJABOVE=$(printf '%s\n' "$AJOUT" | sed '/publish: push FAILED: the commit is done; fix the cause above, then rerun publish/,$d')
if [ "$AJRC" = 3 ] && has "$AJOUT" "fix the cause above" && has "$AJABOVE" "fatal:"; then ok "push AJ4: a failed push exits 3, with git's text above the failure line"; else ko "push AJ4: rc=$AJRC $AJOUT"; fi
aj c
if [ "$AJRC" = 3 ] && has "$AJOUT" "no changes to commit" && has "$AJOUT" "push FAILED"; then ok "push AJ4: the retry by an unchanged publish exits 3 too"; else ko "push AJ4: retry: rc=$AJRC $AJOUT"; fi
mv "$AJ/c/away" "$AJ/c/remote.git"; aj c
if [ "$AJRC" = 0 ] && has "$AJOUT" "push ok (commits an earlier push had left behind)" && [ "$(ajahead c)" = 0 ]; then ok "push AJ4: the retry pushes although the tracking ref did not exist"; else ko "push AJ4: recovery: rc=$AJRC ahead=$(ajahead c) $AJOUT"; fi
aj c
if [ "$AJRC" = 0 ] && ! has "$AJOUT" "push ok"; then ok "push AJ4: control, nothing pending, no push"; else ko "push AJ4: idle: rc=$AJRC $AJOUT"; fi
# what the transport or a hook says is visible while the push is still waiting for an answer
# ajwait <marker>: a script body that says <marker>, flags that it waits, and waits for <store>/go (30s at most)
ajwait(){ printf 'echo "%s"%s\n: > "%s/waiting"\ni=0; while [ ! -e "%s/go" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i+1)); done\nexit 1\n' "$1" "$2" "$3" "$3"; }
# ajlive <store> <marker>: publish in the background; AJSEEN=1 if <marker> is in its output while it waits
ajlive(){ local n="$1" i=0 pid; AJSEEN=0; rm -f "$AJ/$n/go" "$AJ/$n/waiting"
  AJENV STK_LOCAL="$AJ/$n/local" STK_CANON_PATH="$AJ/$n/repo/store" bash "${AJSTK:-$STK}" publish > "$AJ/$n/out" 2>&1 & pid=$!
  while [ ! -e "$AJ/$n/waiting" ] && [ $i -lt 600 ]; do sleep 0.1; i=$((i+1)); done
  i=0; while [ $i -lt 20 ]; do if grep -q "$2" "$AJ/$n/out"; then AJSEEN=1; break; fi; sleep 0.1; i=$((i+1)); done
  : > "$AJ/$n/go"; wait "$pid" || true; }
ajnew t; ajg t remote add origin host.invalid:x; ajg t config branch.main.remote origin; ajg t config branch.main.merge refs/heads/main
{ echo '#!/bin/sh'; ajwait "touch your key" ' >&2' "$AJ/t"; } > "$AJ/t/ssh"; chmod +x "$AJ/t/ssh"; ajg t config core.sshCommand "$AJ/t/ssh"
ajlive t "touch your key"; eq "push AJ5: a message of the transport is visible before the push ends" "$AJSEEN" 1
ajnew k; ajbare k; mkdir "$AJ/k/hooks"; { echo '#!/bin/sh'; ajwait "open this page" '' "$AJ/k"; } > "$AJ/k/hooks/pre-push"; chmod +x "$AJ/k/hooks/pre-push"; ajg k config core.hooksPath "$AJ/k/hooks"
ajlive k "open this page"; eq "push AJ5: a message a hook prints on stdout is visible before the push ends" "$AJSEEN" 1
# 3 means committed, not pushed and nothing else: rsync has an exit 3 of its own
printf '#!/bin/sh\nexit 3\n' > "$AJ/bin3/rsync"; chmod +x "$AJ/bin3/rsync"
AJP="$PATH"; PATH="$AJ/bin3:$PATH"; aj a; PATH="$AJP"
if [ "$AJRC" = 1 ] && has "$AJOUT" "rsync exit 3"; then ok "push AJ6: an rsync that exits 3 makes publish exit 1"; else ko "push AJ6: rc=$AJRC $AJOUT"; fi
# exit 3 through canon_mode=ssh and through -u: the fake host runs the command here
printf '#!/usr/bin/env bash\nwhile [ "$1" = -o ]; do shift 2; done; shift; exec bash -c "$1"\n' > "$AJ/bin/ssh"
printf '#!/usr/bin/env bash\nargs=(); for a in "$@"; do args+=("${a#hubx:}"); done; exec "%s" "${args[@]}"\n' "$(command -v rsync)" > "$AJ/bin/rsync"
printf '#!/usr/bin/env bash\nexec bash "%s" "$@"\n' "$STK" > "$AJ/bin/stk"; chmod +x "$AJ/bin/ssh" "$AJ/bin/rsync" "$AJ/bin/stk"
ajnew d; ajbare d; rm -rf "$AJ/d/remote.git"
AJRC=0; AJOUT=$(AJENV PATH="$AJ/bin:$PATH" STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_LOCAL="$AJ/d/local" STK_CANON_PATH="$AJ/d/repo/store" bash "$STK" publish 2>&1) || AJRC=$?
if [ "$AJRC" = 3 ] && has "$AJOUT" "push FAILED"; then ok "push AJ7: canon_mode=ssh keeps exit 3"; else ko "push AJ7: ssh: rc=$AJRC $AJOUT"; fi
AJRC=0; AJOUT=$(AJENV PATH="$AJ/bin:$PATH" STK_LOCAL="$AJ/d/local" STK_CANON_PATH="$AJ/d/repo/store" bash "$STK" -u testnode publish 2>&1) || AJRC=$?
if [ "$AJRC" = 3 ] && has "$AJOUT" "push FAILED"; then ok "push AJ7: stk -u <alias> publish keeps exit 3"; else ko "push AJ7: -u: rc=$AJRC $AJOUT"; fi
# ajssh: publish of store a in canon_mode=ssh, with the rsync that exits 3
ajssh(){ AJRC=0; AJOUT=$(AJENV PATH="$AJ/bin3:$AJ/bin:$PATH" STK_CANON_MODE=ssh STK_CANON_HOST=hubx STK_LOCAL="$AJ/a/local" STK_CANON_PATH="$AJ/a/repo/store" bash "${AJSTK:-$STK}" publish 2>&1) || AJRC=$?; }
ajssh; if [ "$AJRC" = 1 ] && has "$AJOUT" "rsync exit 3"; then ok "push AJ7: canon_mode=ssh, an rsync that exits 3 makes publish exit 1"; else ko "push AJ7: ssh rsync: rc=$AJRC $AJOUT"; fi
# git settings that push a branch without upstream keep pushing, and their retry follows the same rule
# ajremote <store> <name>...: empty bare remotes, no upstream
ajremote(){ local n="$1" r; shift; for r in "$@"; do git init -q --bare "$AJ/$n/$r.git"; ajg "$n" remote add "$r" "$AJ/$n/$r.git"; done; }
ajtip(){ git -C "$AJ/$1/$2.git" rev-parse -q --verify refs/heads/main 2>/dev/null; }
# ajsent <label> <store> <remote>: the last publish pushed, and the remote holds HEAD
ajsent(){ if [ "$AJRC" = 0 ] && has "$AJOUT" "push ok" && [ "$(ajtip "$2" "$3")" = "$(ajg "$2" rev-parse HEAD)" ]; then ok "push AJ9: $1 pushes"; else ko "push AJ9: $1: rc=$AJRC $AJOUT"; fi; }
ajnew s1; ajremote s1 origin; ajg s1 config push.autoSetupRemote true; aj s1; ajsent "push.autoSetupRemote" s1 origin
ajnew s2; ajremote s2 fork; ajg s2 config push.default current; aj s2; ajsent "push.default=current" s2 fork
ajnew s3; ajremote s3 origin; ajg s3 config push.default matching; ajg s3 commit -q --allow-empty -m base; ajg s3 push -q origin main >/dev/null 2>&1; aj s3; ajsent "push.default=matching" s3 origin
ajnew s4; ajremote s4 origin fork; ajg s4 config remote.pushDefault fork; aj s4; ajsent "remote.pushDefault" s4 fork
ajnew s5; ajremote s5 origin fork; ajg s5 config branch.main.pushRemote fork; aj s5; ajsent "branch.<name>.pushRemote" s5 fork
ajnew s6; ajremote s6 origin; ajg s6 config push.default nothing; aj s6
if [ "$AJRC" = 0 ] && has "$AJOUT" "not pushed: push.default is nothing" && ! has "$AJOUT" "push -u" && [ -z "$(ajtip s6 origin)" ]; then ok "push AJ9: control, push.default=nothing without upstream is the notice"; else ko "push AJ9: nothing: rc=$AJRC $AJOUT"; fi
# retry without upstream: git has a destination, so an unchanged publish pushes
ajnew s7; ajremote s7 origin; ajg s7 config push.default current; mv "$AJ/s7/origin.git" "$AJ/s7/away"; aj s7; AJ7=$AJRC; mv "$AJ/s7/away" "$AJ/s7/origin.git"; aj s7
if [ "$AJ7" = 3 ] && has "$AJOUT" "no changes to commit"; then ajsent "the retry under push.default=current" s7 origin; else ko "push AJ9: retry setup: rc=$AJ7 $AJOUT"; fi
# a push remote apart from the upstream: the upstream stays behind, which is not a pending push
ajnew s8; ajremote s8 origin fork; ajg s8 commit -q --allow-empty -m base; ajg s8 push -q -u origin main >/dev/null 2>&1; ajg s8 config remote.pushDefault fork; aj s8; ajsent "a push remote apart from the upstream" s8 fork
ajcount(){ : > "$AJ/$1/pushes"; printf '#!/bin/sh\necho x >> "%s"\n' "$AJ/$1/pushes" > "$AJ/$1/pre-push"; chmod +x "$AJ/$1/pre-push"; ajg "$1" config core.hooksPath "$AJ/$1"; }
ajcount s8; aj s8
if [ "$AJRC" = 0 ] && [ ! -s "$AJ/s8/pushes" ]; then ok "push AJ9: control, delivered to the push remote is not pending although the upstream is behind"; else ko "push AJ9: triangular idle: rc=$AJRC $AJOUT"; fi
# a detached HEAD with a refspec that names a destination is pushed
ajnew h; ajremote h origin; ajg h commit -q --allow-empty -m base; ajg h checkout -q --detach; ajg h config remote.origin.push HEAD:refs/heads/main
aj h; ajsent "a detached HEAD with a refspec" h origin
# git exits 0 and leaves HEAD out: matching without the branch on the remote, a refspec for another branch
ajnotsent(){ if [ "$AJRC" = 0 ] && has "$AJOUT" "git push sent nothing for HEAD" && ! has "$AJOUT" "push ok" && [ -z "$(ajtip "$2" origin)" ]; then ok "push AJ10: $1"; else ko "push AJ10: $1: rc=$AJRC $AJOUT"; fi; }
ajnew n1; ajremote n1 origin; ajg n1 commit -q --allow-empty -m base; ajg n1 push -q origin HEAD:refs/heads/other >/dev/null 2>&1; ajg n1 config push.default matching
aj n1; ajnotsent "matching without the branch on the remote is not push ok" n1
aj n1; ajnotsent "and neither is the next publish without changes" n1
ajnew n2; ajremote n2 origin; ajg n2 commit -q --allow-empty -m base; ajg n2 branch side; ajg n2 config remote.origin.push refs/heads/side:refs/heads/side
aj n2; ajnotsent "a refspec for another branch is not push ok" n2
# controls: a mirror and an upstream given as a URL have no remote-tracking ref, and the push did arrive
ajnew r1; git init -q --bare "$AJ/r1/origin.git"; ajg r1 remote add --mirror=push origin "$AJ/r1/origin.git"; ajg r1 config branch.main.remote origin; ajg r1 config branch.main.merge refs/heads/main
ajnew r2; git init -q --bare "$AJ/r2/origin.git"; ajg r2 config branch.main.remote "$AJ/r2/origin.git"; ajg r2 config branch.main.merge refs/heads/main
for r in r1 r2; do aj $r; ajsent "$r (mirror, URL upstream)" $r origin; aj $r
  if [ "$AJRC" = 0 ] && ! has "$AJOUT" "push ok" && ! has "$AJOUT" "not pushed"; then ok "push AJ10: control, $r idle: nothing was left behind and nothing says so"; else ko "push AJ10: $r idle: rc=$AJRC $AJOUT"; fi
done
# a renamed upstream: git refuses under simple, and that is a failed push, not a missing upstream
ajnew u1; ajremote u1 origin; ajg u1 commit -q --allow-empty -m base; ajg u1 push -q origin main:trunk >/dev/null 2>&1; ajg u1 config branch.main.remote origin; ajg u1 config branch.main.merge refs/heads/trunk
aj u1; if [ "$AJRC" = 3 ] && has "$AJOUT" "push FAILED" && ! has "$AJOUT" "has no upstream"; then ok "push AJ11: a renamed upstream is a failed push with git's reason"; else ko "push AJ11: renamed: rc=$AJRC $AJOUT"; fi
# what is pending is measured against what git pushes to: %(push), then the branch on the push remote
ajnew u2; ajremote u2 origin; ajg u2 commit -q --allow-empty -m base; ajg u2 push -q origin main:trunk >/dev/null 2>&1; ajg u2 config branch.main.remote origin; ajg u2 config branch.main.merge refs/heads/trunk; ajg u2 config push.default current
ajnew u3; ajremote u3 origin fork; ajg u3 commit -q --allow-empty -m base; ajg u3 push -q -u origin main >/dev/null 2>&1; ajg u3 config branch.main.pushRemote fork
# ajidle <store> <label>: after a delivering publish, the unchanged one does not push
ajidle(){ aj "$1"; ajcount "$1"; aj "$1"; if [ "$AJRC" = 0 ] && [ ! -s "$AJ/$1/pushes" ]; then ok "push AJ11: $2"; else ko "push AJ11: $2: rc=$AJRC $AJOUT"; fi; }
ajidle u2 "push.default=current with another upstream name: nothing pending"
ajidle u3 "branch.<name>.pushRemote apart from the upstream: nothing pending"
# a hook that rejects: all it prints on stdout comes out, also what looks like porcelain
ajnew q; ajremote q origin; ajg q commit -q --allow-empty -m base; ajg q push -q -u origin main >/dev/null 2>&1; mkdir "$AJ/q/hooks"; ajg q config core.hooksPath "$AJ/q/hooks"
# ajreject: the hook of store q; its last line has no newline
ajreject(){ printf '%s\n' '#!/bin/sh' 'echo "secret found"' 'echo "To bypass this check run git push --no-verify"' 'printf "2\trules broken\n"' 'printf "see policy.md"' 'exit 1' > "$AJ/q/hooks/pre-push"; chmod +x "$AJ/q/hooks/pre-push"; }
ajlines(){ has "$AJOUT" "secret found" && has "$AJOUT" "To bypass this check run git push --no-verify" && has "$AJOUT" "rules broken" && has "$AJOUT" "see policy.md"; }
ajreject; aj q; if [ "$AJRC" = 3 ] && ajlines; then ok "push AJ12: the four lines of a rejecting hook all come out"; else ko "push AJ12: rc=$AJRC $AJOUT"; fi
rm "$AJ/q/hooks/pre-push"; aj q
if [ "$AJRC" = 0 ] && [ "$(printf '%s\n' "$AJOUT" | sed -n '/no changes to commit/,$p' | sed 1d)" = "[stk] publish: push ok (commits an earlier push had left behind)" ]; then ok "push AJ12: control, a normal push prints push ok and nothing of git's porcelain"; else ko "push AJ12: normal: rc=$AJRC $AJOUT"; fi
# HEAD is sent and another ref of the refspecs is rejected: exit 3, with git's line and its reason
ajnew v; ajremote v origin; ajg v commit -q --allow-empty -m base; ajg v checkout -q -b side; ajg v commit -q --allow-empty -m theirs; ajg v push -q origin side >/dev/null 2>&1; ajg v reset -q --hard HEAD~1; ajg v checkout -q main
ajg v config --add remote.origin.push refs/heads/main:refs/heads/main; ajg v config --add remote.origin.push refs/heads/side:refs/heads/side
ajrej="refs/heads/side:refs/heads/side	[rejected] (non-fast-forward)"
aj v; if [ "$AJRC" = 3 ] && has "$AJOUT" "$ajrej" && [ "$(ajtip v origin)" = "$(ajg v rev-parse HEAD)" ]; then ok "push AJ12: HEAD sent and another ref rejected is exit 3, with the reason"; else ko "push AJ12: partial: rc=$AJRC $AJOUT"; fi
# mutations
ajmut(){ mkmut "aj$1" "" "" ""; sedi "$2" "$T/mut-aj$1/bin/stk"; AJSTK="$T/mut-aj$1/bin/stk"; if cmp -s "$STK" "$AJSTK"; then ko "mutation AJ: sed $1 changed nothing"; fi; }
ajmut up 's/if \[ -n "$missing" \]; then$/if false; then/'; ajnew m1; aj m1
if [ "$AJRC" = 3 ]; then ok "mutation AJ1: without the upstream check a store with no remote fails at every publish"; else ko "mutation AJ1: rc=$AJRC $AJOUT"; fi
ajmut ref 's/^    \[ -n "$(git -C "$root" rev-list -n 1 HEAD --not --remotes 2>\/dev\/null)" \]$/    false/'; aj a
if [ "$AJRC" = 0 ] && ! has "$AJOUT" "not pushed"; then ok "mutation AJ1: without the count of commits on no remote the unchanged publish says nothing"; else ko "mutation AJ1: unchanged: rc=$AJRC $AJOUT"; fi
ajmut code 's/; exit 3$/; exit 1/'; ajnew m2; ajbare m2; rm -rf "$AJ/m2/remote.git"; aj m2
if [ "$AJRC" = 1 ]; then ok "mutation AJ4: without the dedicated code a failed push reads like any failure"; else ko "mutation AJ4: rc=$AJRC"; fi
ajmut rsync 's/_rsync_or_die "[$1a-z]*: the node.s slice" //g'
AJP="$PATH"; PATH="$AJ/bin3:$PATH"; aj a; PATH="$AJP"
if [ "$AJRC" = 3 ]; then ok "mutation AJ6: with a bare rsync its exit 3 reads as committed, not pushed"; else ko "mutation AJ6: rc=$AJRC $AJOUT"; fi
ajssh; if [ "$AJRC" = 3 ]; then ok "mutation AJ7: the same on the ssh branch"; else ko "mutation AJ7: rc=$AJRC $AJOUT"; fi
ajmut live 's/--no-progress | {$/--no-progress 2>\&1 | sort | {/'; ajlive t "touch your key"; eq "mutation AJ5: through a buffer the message is not seen while the push waits" "$AJSEEN" 0
ajmut det 's/^    b=$(git -C "$root" symbolic-ref -q --short HEAD)$/&; [ -n "$b" ] || { echo "HEAD is detached"; return 0; }/'; ajg h commit -q --allow-empty -m more; aj h
if has "$AJOUT" "HEAD is detached"; then ok "mutation AJ10: without asking git first a detached HEAD with a refspec is not pushed"; else ko "mutation AJ10: detached: rc=$AJRC $AJOUT"; fi
ajmut sent 's/\[ -n "$flag" \] || exit 5$/:/'; aj n1
if has "$AJOUT" "push ok"; then ok "mutation AJ10: without the line of HEAD an unsent commit is push ok"; else ko "mutation AJ10: sent: rc=$AJRC $AJOUT"; fi
ajmut same '/\[ "$flag" != = \] || exit 4$/d'; aj r2
if has "$AJOUT" "left behind"; then ok "mutation AJ10: without the up-to-date flag an idle publish claims commits left behind"; else ko "mutation AJ10: same: rc=$AJRC $AJOUT"; fi
ajmut short '/^    \[ -n "$b" \] && \[ -n "$(git -C "$root" config "branch.$b.remote")" \]/d'; aj u1
if [ "$AJRC" = 0 ] && has "$AJOUT" "has no upstream"; then ok "mutation AJ11: without the upstream shortcut a renamed upstream reads as none"; else ko "mutation AJ11: shortcut: rc=$AJRC $AJOUT"; fi
ajmut atpush 's/"$(git -C "$root" for-each-ref --format=.%(push). "refs\/heads\/$b")" //'; : > "$AJ/u2/pushes"; aj u2
if [ -s "$AJ/u2/pushes" ]; then ok "mutation AJ11: without %(push) a delivered commit is pushed again"; else ko "mutation AJ11: %(push): rc=$AJRC $AJOUT"; fi
ajmut prem 's/config "branch.$b.pushRemote" || git -C "$root" //'; : > "$AJ/u3/pushes"; aj u3
if [ -s "$AJ/u3/pushes" ]; then ok "mutation AJ11: without branch.<name>.pushRemote a delivered commit is pushed again"; else ko "mutation AJ11: pushRemote: rc=$AJRC $AJOUT"; fi
ajmut ask '/^    probe=$(GIT_ALLOW_PROTOCOL=none/d'; ajnew s9; ajremote s9 origin; ajg s9 config push.autoSetupRemote true; aj s9
if [ "$AJRC" = 0 ] && has "$AJOUT" "not pushed" && [ -z "$(ajtip s9 origin)" ]; then ok "mutation AJ9: without asking git a store that can push stops pushing"; else ko "mutation AJ9: rc=$AJRC $AJOUT"; fi
ajmut apart 's/"${r:+refs\/remotes\/$r\/$b}" //'; : > "$AJ/s8/pushes"; aj s8
if [ -s "$AJ/s8/pushes" ]; then ok "mutation AJ9: without the push remote's branch a delivered commit is pushed again"; else ko "mutation AJ9: apart: rc=$AJRC $AJOUT"; fi
ajq(){ ajreject; ajg q commit -q --allow-empty -m "$1"; aj q; }
ajmut last 's/ || \[ -n "$line" \]; do$/; do/'; ajq last
if [ "$AJRC" = 3 ] && has "$AJOUT" "rules broken" && ! has "$AJOUT" "see policy.md"; then ok "mutation AJ12: without the second test of the loop the line without newline is lost"; else ko "mutation AJ12: last: rc=$AJRC $AJOUT"; fi
ajmut tab 's/\*:\*$.\\t.\* && (/* \&\& (/'; ajq tab
if has "$AJOUT" "secret found" && ! has "$AJOUT" "rules broken"; then ok "mutation AJ12: a shorter ref-line pattern swallows a hook line with a tab"; else ko "mutation AJ12: tab: rc=$AJRC $AJOUT"; fi
ajmut to 's/ || $line == "To "\*. .\* )/ )/'; ajq to
if has "$AJOUT" "secret found" && ! has "$AJOUT" "To bypass"; then ok "mutation AJ12: without the space test a hook line that starts with To is lost"; else ko "mutation AJ12: to: rc=$AJRC $AJOUT"; fi
ajmut bang 's/$line == .!.\* || (/(/'; ajg v commit -q --allow-empty -m bang; aj v
if [ "$AJRC" = 3 ] && ! has "$AJOUT" "$ajrej"; then ok "mutation AJ12: without the rejection clause git's line with the reason is lost"; else ko "mutation AJ12: bang: rc=$AJRC $AJOUT"; fi
ajmut part 's/if \[ "${st\[0\]}" != 0 \]; then$/if [ "${st[0]}" != 0 ] \&\& [ "${st[1]}" != 0 ]; then/'; ajg v commit -q --allow-empty -m part; aj v
if [ "$AJRC" = 0 ] && has "$AJOUT" "push ok"; then ok "mutation AJ12: judged by HEAD alone a partly failed push reads as push ok"; else ko "mutation AJ12: part: rc=$AJRC $AJOUT"; fi
unset AJSTK
# two relative paths, with a pause between the two messages: the reader of the first cannot win the race
ajpaths(){ sed 's/        printf .%s=%s relative.*$/&\
        sleep 0.2/' "$1" > "$AJ/slow/bin/stk"; AJRC=0; AJOUT=$(cd "$AJ/slow" && AJENV STK_LOCAL=rel STK_CANON_PATH=rel2 bash bin/stk index 2>&1) || AJRC=$?; }
mkdir -p "$AJ/slow/bin"; ajpaths "$STK"
if [ "$AJRC" = 1 ] && has "$AJOUT" "data_dir=rel relative" && ! has "$AJOUT" "canon_path=" && ! has "$AJOUT" "Broken pipe" && grep -q 'sleep 0.2' "$AJ/slow/bin/stk"; then ok "paths AJ8: two relative paths stop with exit 1 and the first message"; else ko "paths AJ8: rc=$AJRC $AJOUT"; fi
sed 's/^_paths_check() { .*$/_paths_check() { local e; e=$(_paths_errors | head -1); [[ -z "$e" ]] || die "$e"; }/' "$STK" > "$AJ/old-stk"; ajpaths "$AJ/old-stk"
# CI runners ignore SIGPIPE: there the old form keeps its message and exit 1, and only adds the write error
if { [ "$AJRC" = 141 ] && [ -z "$AJOUT" ]; } || has "$AJOUT" "Broken pipe"; then ok "mutation AJ8: with head -1 the same run ends with 141 and no message, or with a broken pipe where SIGPIPE is ignored"; else ko "mutation AJ8: rc=$AJRC $AJOUT"; fi

echo "== AL: dates of the records that close, note and branch create, one-line summaries, a git step of publish that fails (issues 46, 48, 52) =="
AL="$T/al"; ALP="$AL/claude/projects/-al"; ALS="$AL/local/shard"; mkdir -p "$ALP" "$AL/claude/sessions"
ALENV(){ env -u CLAUDE_CODE_SESSION_ID -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_LOCK STK_CANON_GIT=off STK_NAMING_POLICY=off STK_LOCAL="$AL/local" STK_CANON_PATH="$AL/canon" CLAUDE_DIR="$AL/claude" XDG_CONFIG_HOME="$T/xdg-none" STK_NODE=testnode "$@"; }
al(){ ALENV bash "${ALSTK:-$STK}" "$@" 2>&1; }
altr(){ local id="$1" t; shift; printf '{"type":"summary"}\n' > "$ALP/$id.jsonl"; for t in "$@"; do printf '{"type":"user","cwd":"/al","timestamp":"%s","uuid":"u-%s"}\n' "$t" "$t" >> "$ALP/$id.jsonl"; done; }
alrow(){ jq -r --arg s "$1" 'select(.session_id==$s)|"\(.last_activity_at) \(.last_activity_source)"' "$AL/canon/index.jsonl"; }
aldates(){ echo "$(fmget "$ALS/-al/$1.md" started_at) $(fmget "$ALS/-al/$1.md" last_activity_at)"; }
# almut <name> <file under the copy> <sed script>: a copy of stk and helpers, changed; the sed must change something
almut(){ mkdir -p "$AL/m-$1/bin"; cp -R "$(cd "$H" && pwd)" "$AL/m-$1/helpers"; cp "$STK" "$AL/m-$1/bin/stk"; cp "$AL/m-$1/$2" "$AL/before"; sedi "$3" "$AL/m-$1/$2"
    if cmp -s "$AL/before" "$AL/m-$1/$2"; then ko "mutation AL: sed $1 changed nothing"; fi; ALSTK="$AL/m-$1/bin/stk"; }
# AL1: close writes the dates of the transcript, in a record it creates and in one a note created
altr al1 2026-12-10T08:00:00.000Z 2026-12-10T09:30:00.500Z
al close --session al1 --status done >/dev/null
eq "dates AL1: close creates the record with the first and last timestamp of the transcript" "$(aldates al1)" "2026-12-10T08:00:00.000Z 2026-12-10T09:30:00.500Z"
eq "dates AL1: close does not claim that the pass read the transcript" "$(grep -c '^last_indexed' "$ALS/-al/al1.md")" "0"
altr al2 2026-12-11T08:00:00.000Z; al note --session al2 --kind intent "x" >/dev/null
altr al2 2026-12-11T08:00:00.000Z 2026-12-11T12:00:00.000Z; al close --session al2 --status done >/dev/null
eq "dates AL1: ... and dates the record a note created" "$(aldates al2)" "2026-12-11T08:00:00.000Z 2026-12-11T12:00:00.000Z"
altr al2 2026-12-11T08:00:00.000Z 2026-12-12T12:00:00.000Z; al close --session al2 --status done >/dev/null
eq "dates AL1: a second close moves an old date forward" "$(aldates al2)" "2026-12-11T08:00:00.000Z 2026-12-12T12:00:00.000Z"
rm "$ALP/al2.jsonl"; al close --session al2 --status done >/dev/null
eq "dates AL1: without the transcript the dates stay" "$(aldates al2)" "2026-12-11T08:00:00.000Z 2026-12-12T12:00:00.000Z"
altr al3 2026-12-13T08:00:00.000Z; printf '{"type":"assist' >> "$ALP/al3.jsonl"
ALO=$(al note --session al3 --kind past "x"); ALRC=$?
eq "dates AL1: a half-written last line does not stop note" "$ALRC|$(grep -c '^project_path: "/al"' "$ALS/-al/al3.md")" "0|1"
al close --session al3 --status done >/dev/null; eq "dates AL1: ... and close reads the lines before it" "$(aldates al3)" "2026-12-13T08:00:00.000Z 2026-12-13T08:00:00.000Z"
# in a batch a session without a transcript does not take the dates of the one before it
al close --session al1 --session al-none --allow-unknown --status done >/dev/null
eq "dates AL1: a batch gives each session its own dates" "$(grep -c '_at:' "$ALS/_unindexed/al-none.md")|$(aldates al1)" "0|2026-12-10T08:00:00.000Z 2026-12-10T09:30:00.500Z"
# a branch: both sides
altr al4 2026-12-14T08:00:00.000Z; al branch --session al4 --name t --child c >/dev/null
printf '{"type":"user","cwd":"/al","timestamp":"2026-12-14T10:00:00.000Z","uuid":"u","forkedFrom":{"sessionId":"al4"}}\n' > "$ALP/al5.jsonl"; al branch --register --session al5 >/dev/null
eq "dates AL1: branch dates the trunk and the child" "$(aldates al4)|$(aldates al5)" "2026-12-14T08:00:00.000Z 2026-12-14T08:00:00.000Z|2026-12-14T10:00:00.000Z 2026-12-14T10:00:00.000Z"
eq "dates AL1: ... and neither claims that the pass read it" "$(cat "$ALS/-al/al4.md" "$ALS/-al/al5.md" | grep -c '^last_indexed')" "0"
# AL2: the pass still sees those records as unread, and writes its own dates over them
altr al6 2026-12-15T08:00:00.000Z; al close --session al6 --status done >/dev/null; altr al6 2026-12-15T08:00:00.000Z 2026-12-15T18:00:00.000Z
al scan | jq -c 'select(.session_id=="al6")' > "$AL/local/manifest.jsonl"
eq "dates AL2: scan reports the closed record as changed" "$(jq -r .scan_status "$AL/local/manifest.jsonl")" "changed"
almerge(){ printf '%s\n' "$1" > "$AL/dig.jsonl"; ALENV $PY "$H/merge.py" "$AL/dig.jsonl" >/dev/null 2>&1; }
almerge '{"session_id":"al6","goal":"g","summary":"s","done":[],"open":[]}'
eq "dates AL2: merge writes the date of the scan over the one of close" "$(aldates al6)" "2026-12-15T08:00:00.000Z 2026-12-15T18:00:00.000Z"
al scan --all | jq -c 'select(.session_id=="al6")' > "$AL/local/manifest.jsonl"; eq "dates AL2: control, after the pass it is unchanged" "$(jq -r .scan_status "$AL/local/manifest.jsonl")" "unchanged"
# AL3: the index dates the records that have no date from the event log of their node, on the canon alone
rm -rf "$AL/canon"; mkdir -p "$AL/canon/testnode/-p" "$AL/canon/other/-p"
alrec(){ printf -- '---\nsession_id: %s\nnode: %s\n%s\n---\n## extracted\n\n## user_notes\n' "$2" "$1" "$3" > "$AL/canon/$1/-p/$2.md"; }
alev(){ printf '{"ts":"%s","node":"%s","event":"%s","session_id":"%s"}\n' "$4" "$1" "$3" "$2" >> "$AL/canon/$1/events.jsonl"; }
alrec other noted 'status: done'; alev other noted note 2026-11-02T10:00:00Z; alev other noted note 2026-11-01T10:00:00Z; alev other noted status_change 2026-11-20T10:00:00Z
alrec other closed 'status: done'; alev other closed status_change 2026-11-20T10:00:00Z; alev other closed link 2026-11-25T10:00:00Z
alrec other nothing 'status: done'; alev testnode nothing note 2026-11-05T10:00:00Z
alrec other resumed $'status: active\nlast_activity_at: "2026-11-10T10:00:00.000Z"'; alev other resumed note 2026-11-12T10:00:00Z
for i in done dropped superseded; do alrec other "$i" "status: $i"$'\nlast_activity_at: "2026-11-10T10:00:00.000Z"'; alev other "$i" note 2026-11-12T10:00:00Z; done
alrec other measured 'last_activity_at: "2026-11-15T10:00:00.000Z"'; alev other measured note 2026-11-14T10:00:00Z; alev other measured status_change 2026-11-30T10:00:00Z
printf 'not json\n[1]\n{"ts":"soon","event":"note","session_id":"nothing"}\n{"ts":5,"event":"note","session_id":["x"]}\n\377\n' >> "$AL/canon/other/events.jsonl"
ALO=$(al index); ALRC=$?
eq "index AL3: broken lines in the event log do not stop it" "$ALRC|$(wc -l < "$AL/canon/index.jsonl" | tr -d ' ')" "0|8"
eq "index AL3: no date: the last note, not the closure that came later, and the row says so" "$(alrow noted)" "2026-11-02T10:00:00Z note"
eq "index AL3: no date and no note: the status change, and the row says so" "$(alrow closed)" "2026-11-20T10:00:00Z status_change"
eq "index AL3: no event on its own node: no date" "$(alrow nothing)" "null null"
eq "index AL3: a note later than the date of an open session replaces it" "$(alrow resumed)" "2026-11-12T10:00:00Z note"
eq "index AL3: ... not that of a closed one, whose date was read at the close" "$(for i in done dropped superseded; do alrow $i; done | sort | uniq -c | tr -s ' ')" " 3 2026-11-10T10:00:00Z null"
eq "index AL3: control, a date later than the notes stays, a closure does not move it" "$(alrow measured)" "2026-11-15T10:00:00Z null"
# AL4: dates are compared as dates, in every form a record can have; what is not one goes last
rm -rf "$AL/canon"; mkdir -p "$AL/canon/testnode/-p"
alrec testnode d1 'last_activity_at: 2026-12-01T23:00:00Z'; alrec testnode d2 'last_activity_at: "2026-12-01T10:00:00Z"'; alrec testnode d3 'last_activity_at: "2026-12-01T23:30:00+14:00"'
alrec testnode d4 'last_activity_at: 2026-12-01'; alrec testnode d5 'last_activity_at: 2026-12-01 12:00:00'; alrec testnode d6 'last_activity_at: "2026-12-01T10:00:00.250Z"'
alrec testnode x1 'last_activity_at: soon'; alrec testnode x2 'last_activity_at: 99999999'; alrec testnode x3 'last_activity_at: "0001-01-01T00:00:00+14:00"'; alrec testnode x4 'last_activity_at: [a]'
alorder(){ jq -r .session_id "$AL/canon/index.jsonl" | paste -sd' ' - ; }
ALO=$(TZ=America/New_York al index); ALRC=$?   # a date without an offset is UTC wherever the index runs
eq "index AL4: newest first across the forms, the unreadable ones last" "$ALRC|$(alorder | cut -d' ' -f1-6)|$(alorder | cut -d' ' -f7- | tr ' ' '\n' | sort | paste -sd' ' -)" "0|d1 d5 d6 d2 d3 d4|x1 x2 x3 x4"
eq "index AL4: one form in the index, so that a comparison as text gives the same order" "$(jq -r 'select(.session_id|startswith("d")).last_activity_at' "$AL/canon/index.jsonl" | paste -sd' ' -)" "2026-12-01T23:00:00Z 2026-12-01T12:00:00Z 2026-12-01T10:00:00Z 2026-12-01T10:00:00Z 2026-12-01T09:30:00Z 2026-12-01T00:00:00Z"
# mutations of AL1-AL4
almut close helpers/close.py '/^    if a.last_activity_at:$/{N;d;}'; altr al7 2026-12-16T08:00:00.000Z; al close --session al7 --status done >/dev/null
eq "mutation AL1: without the write in close the record has no last date" "$(aldates al7)" "2026-12-16T08:00:00.000Z "
almut stub helpers/stub.py '/^if a.last_activity_at:$/{N;d;}'; rm "$ALS/-al/al5.md"; al branch --register --session al5 >/dev/null
eq "mutation AL1: ... nor in the stub of a branch" "$(aldates al5)" "2026-12-14T10:00:00.000Z "
almut tol bin/stk 's/span=$(jq -Rrn \(.*\)reduce (inputs | fromjson? | objects)/span=$(jq -rn \1reduce inputs/'; printf '{"type":"assist' >> "$ALP/al7.jsonl"; rm "$ALS/-al/al7.md"; al note --session al7 --kind past x >/dev/null
eq "mutation AL1: read as one JSON stream the half-written line loses the folder" "$(grep -c '^project_path: "/al"' "$ALS/-al/al7.md")" "0"
rm -rf "$AL/canon"; mkdir -p "$AL/canon/other/-p"; alrec other noted 'status: done'; alev other noted note 2026-11-02T10:00:00Z; alev other noted status_change 2026-11-20T10:00:00Z
alrec other resumed $'status: active\nlast_activity_at: "2026-11-10T10:00:00.000Z"'; alev other resumed note 2026-11-12T10:00:00Z
alrec other shut $'status: done\nlast_activity_at: "2026-11-10T10:00:00.000Z"'; alev other shut note 2026-11-12T10:00:00Z
almut note bin/stk 's/^    if note and (own is None or .*$/    if False:/'; al index >/dev/null
eq "mutation AL3: without the note the date is the closure's, and an outlived one stays" "$(alrow noted)|$(alrow resumed)" "2026-11-20T10:00:00Z status_change|2026-11-10T10:00:00Z null"
almut shut bin/stk 's/^    if note and (own is None or .*$/    if note and (own is None or note > own):/'; al index >/dev/null
eq "mutation AL3: without the status a later note moves the date of a closed session" "$(alrow shut)" "2026-11-12T10:00:00Z note"
almut own bin/stk 's/^    if note and (own is None or .*$/    if note and own is None:/'; al index >/dev/null
eq "mutation AL3: with the note for missing dates only, the outlived one stays" "$(alrow noted)|$(alrow resumed)" "2026-11-02T10:00:00Z note|2026-11-10T10:00:00Z null"
rm -rf "$AL/canon"; mkdir -p "$AL/canon/testnode/-p"; alrec testnode d3 'last_activity_at: "2026-12-01T23:30:00+14:00"'; alrec testnode d5 'last_activity_at: 2026-12-01 12:00:00'
almut text bin/stk 's/^rows.sort(key=lambda r: r\[0\], reverse=True).*$/rows.sort(key=lambda r: str(data_of(r)), reverse=True)/; s/^rows = \[\]$/&; data_of = lambda r: r[1].get("last_activity_at")/; s/^        row\["last_activity_at"\] = at.isoformat.*$/        pass/'; al index >/dev/null
eq "mutation AL4: compared as text the order is wrong" "$(alorder)" "d3 d5"
unset ALSTK; al index >/dev/null; eq "index AL4: control, the same two as dates" "$(alorder)" "d5 d3"
# AL5: a summary of several lines is one line, whatever its lines look like, and a second close leaves nothing of the first
rm -rf "$AL/canon"; ALM="$ALS/-al/al8.md"; altr al8 2026-12-17T08:00:00.000Z
albody(){ sed -n '/^## extracted$/,/^## user_notes$/p' "$1" | sed '1d;$d' | sed '/^$/d'; }
al note --session al8 --kind intent "keep me" >/dev/null
al close --session al8 --status done --summary $'first line\n\n## heading\n  open: the door\r\nlast\xe2\x80\xa8line' >/dev/null
eq "summary AL5: one line in the record" "$(albody "$ALM")" "summary: first line ## heading open: the door last line"
al publish >/dev/null; eq "summary AL5: ... and whole in the index" "$(jq -r 'select(.session_id=="al8").summary' "$AL/canon/index.jsonl")" "first line ## heading open: the door last line"
al close --session al8 --status done --summary $'new\nsecond' >/dev/null
eq "summary AL5: a second close replaces it, the notes stay" "$(albody "$ALM")|$(grep -c 'keep me' "$ALM")" "summary: new second|1"
al close --session al8 --status done --summary 'two  spaces: "kept"' >/dev/null; eq "summary AL5: control, a one-line summary is written as it is" "$(albody "$ALM")" 'summary: two  spaces: "kept"'
# a record of 2.3.0: the rest of its summary goes, the fields after it stay
alold(){ printf -- '---\nsession_id: al8\nstatus: done\n---\n## extracted\ngoal: the goal\nsummary: old one\nold two\n\nsummary: old three\ndone:\n  - a step\nopen: []\n\n## user_notes\n- keep me\n' > "$ALM"; al close --session al8 --status done --summary "new" >/dev/null; }
ALWANT=$'goal: the goal\nsummary: new\ndone:\n  - a step\nopen: []'
alold; eq "summary AL5: the lines an older version left are dropped, up to the next field" "$(albody "$ALM")" "$ALWANT"
for i in goal done open decisions internal_branches; do printf -- '---\nsession_id: al8\nstatus: done\n---\n## extracted\nsummary: old\nrest\n%s: kept\n\n## user_notes\n' "$i" > "$ALM"; al close --session al8 --status done --summary new >/dev/null; albody "$ALM" | sed 1d; done > "$AL/fields"
eq "summary AL5: every field stops the drop" "$(paste -sd, - < "$AL/fields")" "goal: kept,done: kept,open: kept,decisions: kept,internal_branches: kept"
printf -- '---\nsession_id: al8\nstatus: done\n---\n## extracted\ngoal: the goal\n\n## user_notes\n- keep me\n' > "$ALM"; al close --session al8 --status done --summary "new" >/dev/null
eq "summary AL5: control, without a summary line it is added after the fields" "$(albody "$ALM")" $'goal: the goal\nsummary: new'
almut left helpers/close.py 's/^                replaced = leftover = True$/                replaced = True/'; alold; unset ALSTK
eq "mutation AL5: without the drop the old lines stay" "$(albody "$ALM" | grep -c '^old two$')" "1"
almut line helpers/config.py 's/^    return " ".join(p.strip().*$/    return str(text)/'; al close --session al8 --status done --summary $'a\n## b' >/dev/null; unset ALSTK
eq "mutation AL5: without the join the text spills over the line" "$(grep -c '^## b$' "$ALM")" "1"
# AL6: the same for what merge writes from the digest
almerge '{"session_id":"al6","goal":"g1\n## user_notes\ng2","summary":"s1\nopen:\n  - fake","done":["d1\n## x"],"open":["o1\n  - o2"],"decisions":[],"internal_branches":[null]}'
eq "digest AL6: goal, summary and list entries take one line each" "$(albody "$ALS/-al/al6.md")" $'goal: g1 ## user_notes g2\nsummary: s1 open: - fake\ndone:\n  - d1 ## x\nopen:\n  - o1 - o2\ndecisions: []\ninternal_branches:\n  - '
almerge '{"session_id":"al6","goal":null}'; eq "digest AL6: a missing or null text is empty" "$(albody "$ALS/-al/al6.md" | head -2)" $'goal: \nsummary: '
# AL7: a git that fails in publish is an error, exit 1, never "no changes to commit"
mkdir -p "$AL/bin" "$AL/sshbin"; ALGIT=$(command -v git)
# fake git: the subcommand named in ALFAIL fails; everything else is the real one
printf '#!/usr/bin/env bash\nfor a in "$@"; do [ "$a" != "${ALFAIL:-none}" ] || { echo "fatal: ${ALWHY:-planted failure}" >&2; exit 128; }; done\nexec "%s" "$@"\n' "$ALGIT" > "$AL/bin/git"
printf '#!/usr/bin/env bash\nwhile [ "$1" = -o ]; do shift 2; done; shift; exec bash -c "$1"\n' > "$AL/sshbin/ssh"
printf '#!/usr/bin/env bash\nargs=(); for a in "$@"; do args+=("${a#hubx:}"); done; exec "%s" "${args[@]}"\n' "$(command -v rsync)" > "$AL/sshbin/rsync"; chmod +x "$AL/bin/git" "$AL/sshbin/ssh" "$AL/sshbin/rsync"
ALR="$AL/repo"; mkdir -p "$ALR/store"; git -C "$ALR" init -q; git -C "$ALR" config user.email t@t; git -C "$ALR" config user.name t
alpub(){ ALRC=0; ALO=$(ALENV STK_CANON_GIT=auto STK_CANON_PATH="$ALR/store" "$@" bash "${ALSTK:-$STK}" publish --no-push 2>&1) || ALRC=$?; }
aldirty(){ git -C "$ALR" status --short | grep -c .; }
alpub env; eq "publish AL7: control, it commits" "$ALRC|$(aldirty)" "0|0"
al note --session al8 --kind past "more" >/dev/null; : > "$ALR/.git/index.lock"
alfailed(){ if [ "$ALRC" = 1 ] && has "$ALO" "git add FAILED" && ! has "$ALO" "no changes to commit" && [ "$(aldirty)" -gt 0 ]; then ok "$1"; else ko "$1: rc=$ALRC $ALO"; fi; }
alpub env; alfailed "publish AL7: a stale index.lock is exit 1 and says that nothing is committed"
if has "$ALO" "index.lock"; then ok "publish AL7: ... with git's own reason"; else ko "publish AL7: reason: $ALO"; fi
ALSSH=(env STK_CANON_MODE=ssh STK_CANON_HOST=hubx PATH="$AL/sshbin:$PATH")
if command -v flock >/dev/null 2>&1; then alpub "${ALSSH[@]}"; alfailed "publish AL7: the same with canon_mode=ssh"; else skip "publish AL7: canon_mode=ssh (no flock here)"; fi
almut add bin/stk 's/^git -C "$root" add -- "$canon" || {$/git -C "$root" add -- "$canon"; : || {/'; alpub env; unset ALSTK
if [ "$ALRC" = 0 ] && has "$ALO" "no changes to commit"; then ok "mutation AL7: unchecked, the failed add reads as no changes, exit 0"; else ko "mutation AL7: add: rc=$ALRC $ALO"; fi
rm "$ALR/.git/index.lock"; alpub env; eq "publish AL7: with the lock gone the next publish commits it" "$ALRC|$(aldirty)" "0|0"
al note --session al8 --kind past "again" >/dev/null
alpub env PATH="$AL/bin:$PATH" ALFAIL=rev-parse ALWHY="detected dubious ownership in repository"
if [ "$ALRC" = 1 ] && has "$ALO" "dubious ownership" && has "$ALO" "nothing committed" && ! has "$ALO" "not in a git repo"; then ok "publish AL7: a repository git refuses to open is exit 1, not a canon without git"; else ko "publish AL7: rev-parse: rc=$ALRC $ALO"; fi
alpub env PATH="$AL/bin:$PATH" ALFAIL=check-attr
if [ "$ALRC" = 1 ] && has "$ALO" "nothing committed" && [ "$(aldirty)" -gt 0 ]; then ok "publish AL7: the encryption check that cannot run stops the commit"; else ko "publish AL7: check-attr: rc=$ALRC $ALO"; fi
almut why bin/stk 's/^    \[\[ $why != .*(or any "\* \]\] || { echo/    { echo/'; alpub env PATH="$AL/bin:$PATH" ALFAIL=rev-parse
if [ "$ALRC" = 0 ] && has "$ALO" "not in a git repo"; then ok "mutation AL7: without the reason every failure reads as a canon without git"; else ko "mutation AL7: why: rc=$ALRC $ALO"; fi
almut attr bin/stk 's/{ \[ -n "$was" \] && \[ "$was" = "$now" \]; }/[ "$was" = "$now" ]/'; alpub env PATH="$AL/bin:$PATH" ALFAIL=check-attr; unset ALSTK
if [ "$ALRC" = 0 ]; then ok "mutation AL7: two empty answers of git compare equal and the commit goes on"; else ko "mutation AL7: attr: rc=$ALRC $ALO"; fi
echo /store/ > "$ALR/.gitignore"; al note --session al-new --allow-unknown --kind past x >/dev/null; alpub env
alfailed "publish AL7: a canon its repository ignores is exit 1, not a commit without the new records"
ALR="$AL/plain"; mkdir -p "$ALR/store"; alpub env GIT_CEILING_DIRECTORIES="$AL"
if [ "$ALRC" = 0 ] && has "$ALO" "not in a git repo, commit skipped"; then ok "publish AL7: control, a canon outside git is still a notice, exit 0"; else ko "publish AL7: plain: rc=$ALRC $ALO"; fi

echo "== AN: writes that lose data (issues 57, 54, 16, 17): headings inside a note, a record only the canon has, two writers at once, a reindex under a reader =="
AN="$T/an"; ANS="$AN/local/shard"; ANP="$AN/claude/projects/-an"; mkdir -p "$ANP" "$AN/claude/sessions"
ANENV(){ env -u CLAUDE_CODE_SESSION_ID -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_LOCK STK_CANON_GIT=off STK_NAMING_POLICY=off STK_LOCAL="$AN/local" STK_CANON_PATH="$AN/canon" CLAUDE_DIR="$AN/claude" XDG_CONFIG_HOME="$T/xdg-none" STK_NODE=testnode "$@"; }
an(){ ANENV bash "${ANSTK:-$STK}" "$@" 2>&1; }
annotes(){ sed -n '/^## user_notes$/,$p' "$1" | sed 1d; }
# anmut <name> <file under the copy> <sed script>: as almut above, the copy is used until `unset ANSTK`
anmut(){ mkdir -p "$AN/m-$1/bin"; cp -R "$(cd "$H" && pwd)" "$AN/m-$1/helpers"; cp "$STK" "$AN/m-$1/bin/stk"; cp "$AN/m-$1/$2" "$AN/before"; sedi "$3" "$AN/m-$1/$2"
    if cmp -s "$AN/before" "$AN/m-$1/$2"; then ko "mutation AN: sed $1 changed nothing"; fi; ANSTK="$AN/m-$1/bin/stk"; }
antr(){ printf '{"type":"user","cwd":"/an","timestamp":"2026-12-01T08:00:00Z","uuid":"u1"%s}\n' "${2:-}" > "$ANP/$1.jsonl"; }
# anmerge <sid>: a merge of a digest of that session, as the pass runs it
anmerge(){ andigest "$1"; ANENV $PY "${ANH:-$H}/merge.py" "$AN/dg-$1.jsonl" 2>&1; }
andigest(){ printf '{"session_id":"%s","encoded_project":"-an","project":"an","project_path":"/an","last_activity_at":"2026-12-01T08:00:00Z","last_uuid":"u1","n_events":1}\n' "$1" > "$AN/local/manifest.jsonl"
    printf '{"session_id":"%s","goal":"the goal","summary":"s","open":[],"proposed_status":"active"}\n' "$1" > "$AN/dg-$1.jsonl"; }
# AN1: a note of several lines takes one line of the record; the event keeps it as typed
antr an1; ANTEXT=$'before\n## Plan\r\n  open: the door\xe2\x80\xa8last'
an note --session an1 --kind past "$ANTEXT" >/dev/null; an note --session an1 --kind past "a later note" >/dev/null
eq "note AN1: one line in the record" "$(annotes "$ANS/-an/an1.md" | sed 's/^- [0-9-]* //;s/  <!-- nid:.*//')" $'(past): before ## Plan open: the door last\n(past): a later note'
eq "note AN1: the event keeps the text as typed" "$(jq -rs 'map(select(.session_id=="an1"))[0].text' "$AN/local/shard/events.jsonl")" "$ANTEXT"
an note --session an1 --kind past 'two  spaces: "kept" \n $x' >/dev/null
if grep -qF '(past): two  spaces: "kept" \n $x  <!-- nid:' "$ANS/-an/an1.md"; then ok "note AN1: control, a one-line text is written as it is"; else ko "note AN1: $(tail -1 "$ANS/-an/an1.md")"; fi
# AN2: a record an older version wrote: all that follows the heading of the notes stays, whoever rewrites it
ANOLD=$'- 2026-12-27 (past): before\n## Plan\nafter\x0cthe \xe2\x80\xa8## heading\n\n## user_notes\n## extracted\ngoal: not the goal\n- 2026-12-27 (past): a later note  <!-- nid:2 -->'
anold(){ mkdir -p "$ANS/-an"; printf -- '---\nsession_id: %s\nstatus: unknown\nstatus_source: auto\n---\n## extracted\ngoal: the goal\n\n## user_notes\n%s\n' "$1" "$ANOLD" > "$ANS/-an/$1.md"; }
antr an2
anold an2; an close --session an2 --status done >/dev/null; eq "notes AN2: close keeps them" "$(annotes "$ANS/-an/an2.md")" "$ANOLD"
eq "notes AN2: ... and the digest above them" "$(grep -c '^goal: the goal$' "$ANS/-an/an2.md")" "1"
anold an2; an branch --session an2 --name x --child y >/dev/null; eq "notes AN2: branch keeps them" "$(annotes "$ANS/-an/an2.md")" "$ANOLD"
antr an3 ',"forkedFrom":{"sessionId":"an2"}'
anold an3; an branch --register --session an3 >/dev/null; eq "notes AN2: branch --register keeps them" "$(annotes "$ANS/-an/an3.md")|$(fmget_forked "$ANS/-an/an3.md")" "$ANOLD|an2"
anold an2; anmerge an2 >/dev/null; eq "notes AN2: merge keeps them" "$(annotes "$ANS/-an/an2.md")|$(grep -c '^last_indexed_uuid: u1$' "$ANS/-an/an2.md")" "$ANOLD|1"
printf -- '---\nsession_id: an2\n---\n## extracted\xc2\xa0\nsummary: s\n\n##  user_notes\xc2\xa0\n%s\n' "$ANOLD" > "$ANS/-an/an2.md"; an close --session an2 --status done >/dev/null
eq "notes AN2: a heading with stray blanks is still the heading" "$(annotes "$ANS/-an/an2.md")|$(grep -c '^summary: s$' "$ANS/-an/an2.md")" "$ANOLD|1"
an publish >/dev/null; eq "index AN2: a heading and a goal inside the notes are not the digest's" "$(jq -c 'select(.session_id=="an2")|[.summary,.goal]' "$AN/canon/index.jsonl")" '["s",null]'
anmut body helpers/config.py 's/^    return tuple(p\[1\]\.rstrip.*$/    return tuple(re.split(r"(?m)^## ", p[1])[0].rstrip("\\n") if len(p) > 1 else "" for p in (head, parts))/'
anold an2; an close --session an2 --status done >/dev/null; unset ANSTK
eq "mutation AN2: a heading that ends the notes loses the rest" "$(annotes "$ANS/-an/an2.md")" "- 2026-12-27 (past): before"
# AN3: a record that only the canon has is restored before the write, for every writer
# anlost <sid>: publishes a full record of that session, then takes it from the staging
anlost(){ rm -rf "$AN/local/shard" "$AN/local/canon" "$AN/canon"; antr "$1" "${2:-}"; an note --session "$1" --kind past "old note" >/dev/null; an close --session "$1" --status done --summary "old summary" >/dev/null
    an publish >/dev/null; an sync pull >/dev/null; rm "$ANS/-an/$1.md"; }
# ankept <test> <sid>: after a publish the canon still has the note and the summary
ankept(){ an publish >/dev/null; eq "$1" "$(grep -c 'old note' "$AN/canon/testnode/-an/$2.md")|$(grep -c '^summary: old summary$' "$AN/canon/testnode/-an/$2.md")" "1|1"; }
anlost an4; chmod 640 "$AN/canon/testnode/-an/an4.md"; ANO=$(an close --session an4 --status dropped)
eq "restore AN3: close finds the record, its status and its mode" "$(printf '%s\n' "$ANO" | grep '^{' | jq -c '[.created,.prev_status]')|$(fmode "$ANS/-an/an4.md")" '[false,"done"]|640'
if has "$ANO" "an4: not in the staging, record restored from $AN/canon/testnode/-an/an4.md"; then ok "restore AN3: ... and says where it took it from"; else ko "restore AN3: message: $ANO"; fi
ankept "restore AN3: close loses nothing" an4
anlost an4; an note --session an4 --kind past "new note" >/dev/null; ankept "restore AN3: note loses nothing" an4; eq "restore AN3: ... and adds its own" "$(grep -c 'new note' "$AN/canon/testnode/-an/an4.md")|$(ls -A "$ANS/-an" | grep -c tmp)" "1|0"
anlost an4; an branch --session an4 --name x --child y >/dev/null; ankept "restore AN3: branch loses nothing" an4
anlost an5 ',"forkedFrom":{"sessionId":"an4"}'; an branch --register --session an5 >/dev/null; ankept "restore AN3: branch --register loses nothing" an5
anlost an4; anmerge an4 >/dev/null; eq "restore AN3: merge keeps the notes and the user's status" "$(grep -c 'old note' "$ANS/-an/an4.md")|$(fmget "$ANS/-an/an4.md" status)" "1|done"
# without a transcript the id is known from the mirror alone, and its folder may be _unindexed (the case of the issue)
rm -rf "$AN/local/shard" "$AN/local/canon" "$AN/canon"; an note --session an6 --allow-unknown --kind past "old note" >/dev/null; an publish >/dev/null; an sync pull >/dev/null; rm "$ANS/_unindexed/an6.md"
an close --session an6 --status dropped >/dev/null; an publish >/dev/null; eq "restore AN3: the same under _unindexed" "$(grep -c 'old note' "$AN/canon/testnode/_unindexed/an6.md")" "1"
# a mirror older than the canon: with the canon on this host the canon is read
anstale(){ anlost an4; echo "- newer note" >> "$AN/canon/testnode/-an/an4.md"; }
for i in "close --status dropped" "note --kind past x"; do anstale; an ${i%% *} --session an4 ${i#* } >/dev/null; eq "restore AN3: ${i%% *} takes the canon's record, not an older mirror's" "$(grep -c 'newer note' "$ANS/-an/an4.md")" "1"; done
for i in "close --status dropped" "note --kind past x"; do anlost an4; rm "$AN/canon/testnode/-an/an4.md"; an ${i%% *} --session an4 ${i#* } >/dev/null; eq "restore AN3: ${i%% *} does not bring back from the mirror a record removed from the canon on this host" "$(grep -c 'old note' "$ANS/-an/an4.md")" "0"; done
# with ssh canon_path is a path of the host: a local folder of that name is not read, the mirror is
for i in "close --status dropped" "note --kind past x"; do anstale; ANENV STK_CANON_MODE=ssh STK_CANON_HOST=hubx bash "$STK" ${i%% *} --session an4 ${i#* } >/dev/null 2>&1
    eq "restore AN3: ${i%% *} with canon_mode=ssh takes the mirror's" "$(grep -c 'old note' "$ANS/-an/an4.md")|$(grep -c 'newer note' "$ANS/-an/an4.md")" "1|0"; done
antr an7; ANO=$(an note --session an7 --kind past x; an close --session an7 --status done)
if ! has "$ANO" restored && [ -f "$ANS/-an/an7.md" ]; then ok "restore AN3: control, a new session starts its own record and nothing is said"; else ko "restore AN3: control: $ANO"; fi
anmut py helpers/config.py 's/^    if os.path.exists(md_path):$/    if True:/'; anlost an4; an close --session an4 --status dropped >/dev/null; unset ANSTK; an publish >/dev/null
eq "mutation AN3: without the restore close puts an empty record over the full one" "$(grep -c 'old note' "$AN/canon/testnode/-an/an4.md")" "0"
anmut sh bin/stk 's/^    _restore_record "$md" "$node"$/    :/'; anlost an4; an note --session an4 --kind past x >/dev/null; unset ANSTK; an publish >/dev/null
eq "mutation AN3: without the restore note does too" "$(grep -c 'old note' "$AN/canon/testnode/-an/an4.md")" "0"
# AN4: two writers on one record. slow.py runs a helper with a pause between its read and its write (for
# hygiene, between the listing and the removal), so that the second writer always lands inside it
cat > "$AN/slow.py" <<'EOF'
import os, runpy, sys, time, yaml
ready, helper = sys.argv[1:3]
def paused(real):
    def f(*a, **k):
        open(ready, "w").close(); time.sleep(3); return real(*a, **k)
    return f
yaml.safe_dump = paused(yaml.safe_dump)
if helper.endswith("hygiene.py"): os.path.relpath = paused(os.path.relpath)
sys.path.insert(0, os.path.dirname(helper)); sys.argv = sys.argv[2:]; runpy.run_path(helper, run_name="__main__")
EOF
# anrace <name> <helper and its arguments, @ is the record> -- <stk command>: its own staging, with the record of
# session race; the stk command starts when the helper has read the record
anrace(){ local d="$AN/r-$1" h="$2" a=() i; shift 2; mkdir -p "$d/shard/-an"
    printf -- '---\nsession_id: race\nnode: testnode\nstatus: unknown\nstatus_source: auto\nname: ""\n---\n## extracted\n\n## user_notes\n%s' "${ANFIRST-- 2026-12-01 (past): first$'\n'}" > "$d/shard/-an/race.md"
    cp "$AN/local/manifest.jsonl" "$d/"; while [ "$1" != -- ]; do a+=("${1/@/$d/shard/-an/race.md}"); shift; done; shift
    ANENV STK_LOCAL="$d" $PY "$AN/slow.py" "$d/ready" "${ANH:-$H}/$h" "${a[@]}" > "$d/out1" 2>&1 & i=$!
    while [ ! -e "$d/ready" ] && kill -0 "$i" 2>/dev/null; do sleep 0.02; done
    ANENV STK_LOCAL="$d" bash "${ANSTK:-$STK}" "$@" > "$d/out2" 2>&1; wait "$i"; }
antr race ',"forkedFrom":{"sessionId":"an4"}'; andigest race; ANID=(--session race --node testnode)
anraces(){ rm -rf "$AN"/r-*
    anrace close close.py @ --status done "${ANID[@]}" -- note --session race --kind past second &
    anrace stub stub.py @ --forked-from an4 "${ANID[@]}" -- note --session race --kind past second &
    anrace merge merge.py "$AN/dg-race.jsonl" -- note --session race --kind past second &
    anrace merge-close merge.py "$AN/dg-race.jsonl" -- close --session race --status done &
    anrace close-close close.py @ --status done --add-tag one "${ANID[@]}" -- close --session race --status done --add-tag two &
    ANFIRST="" anrace hygiene hygiene.py --apply -- note --session race --kind past second &
    wait; }
anr(){ cat "$AN/r-$1/shard/-an/race.md" 2>/dev/null; }
anraces
for i in close stub merge; do eq "lock AN4: a note written while $i.py rewrites the record is kept" "$(anr $i | grep -cE '\): first$|\): second  <')|$(anr $i | grep -cE '^status: done$|^forked_from: \{node|^goal: the goal$')" "2|1"; done
eq "lock AN4: a close while merge.py rewrites the record is kept" "$(anr merge-close | grep -cE '^status: done$|^status_source: user$|^goal: the goal$')" "3"
eq "lock AN4: two closes at once keep both tags" "$(anr close-close | grep '^tags:')" "tags: [one, two]"
eq "lock AN4: hygiene does not remove a stub that a note has just filled" "$(anr hygiene | grep -c '): second  <')" "1"
# without the lock, on either side, the first writer wins over the second
cp -R "$(cd "$H" && pwd)" "$AN/m-h"; sedi 's/^            fcntl.flock(fh, .*$/            pass/' "$AN/m-h/config.py"
ANH="$AN/m-h"; anmut nolock bin/stk 's/^    _staging_lock || exit 1 .*$/    :/'; sedi 's/^            fcntl.flock(fh, .*$/            pass/' "$AN/m-nolock/helpers/config.py"; anraces; unset ANH ANSTK
for i in close stub merge; do eq "mutation AN4: without the lock $i.py loses the note" "$(anr $i | grep -c '): second  <')" "0"; done
eq "mutation AN4: ... merge.py the close, and close.py the tag of the other one" "$(anr merge-close | grep -c '^status: done$')|$(anr close-close | grep '^tags:')" "0|tags: [one]"
# many at once, no pause
antr an8; an note --session an8 --kind past n0 >/dev/null
for i in 1 2 3 4 5 6 7 8; do an note --session an8 --kind past "n$i" >/dev/null & an close --session an8 --status done --add-tag "t$i" >/dev/null & done; wait
eq "lock AN4: eight notes and eight closes at once, all there" "$(grep -c '^- .*): n[0-8]  <' "$ANS/-an/an8.md")|$(grep '^tags:' "$ANS/-an/an8.md" | tr -cd t | wc -c | tr -d ' ')" "9|9"
# AN5: a lock that does not come free: exit 1, said, nothing written; a holder that is killed leaves nothing behind
antr an9; an note --session an9 --kind past n0 >/dev/null   # a second record for the usage step to measure
cp "$ANS/-an/an8.md" "$AN/an8.before"; cp "$ANS/events.jsonl" "$AN/ev.before"; andigest an8; rm -f "$AN/held"
python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.flock(f,2); open(sys.argv[2],"w").close(); time.sleep(60)' "$AN/local/shard.lock" "$AN/held" & ANPID=$!
while [ ! -e "$AN/held" ] && kill -0 "$ANPID" 2>/dev/null; do sleep 0.02; done
anbusy(){ local rc=0 o; o=$("${@:2}" 2>&1) || rc=$?; if [ "$rc" = 1 ] && has "$o" "another stk process holds $AN/local/shard.lock" && cmp -s "$AN/an8.before" "$ANS/-an/an8.md" && cmp -s "$AN/ev.before" "$ANS/events.jsonl"; then ok "lock AN5: $1 gives up, says why and writes nothing"; else ko "lock AN5: $1: rc=$rc $o"; fi; }
export STK_LOCK_WAIT=0.2
anbusy note an note --session an8 --kind past late; anbusy close an close --session an8 --status dropped; anbusy branch an branch --session an8 --name x --child y; anbusy merge anmerge an8
printf -- '---\nsession_id: an-empty\nstatus: unknown\n---\n## extracted\n\n## user_notes\n' > "$ANS/-an/an-empty.md"; anbusy hygiene an hygiene --apply; eq "lock AN5: ... and the stub is still there" "$(ls "$ANS/-an" | grep -c an-empty)" "1"; rm "$ANS/-an/an-empty.md"
ANRC=0; ANO=$(an publish) || ANRC=$?
if [ "$ANRC" = 0 ] && [ "$(printf '%s\n' "$ANO" | grep -c 'not measured: TimeoutError')" = 1 ] && cmp -s "$AN/an8.before" "$ANS/-an/an8.md" && has "$ANO" "index.jsonl:"; then ok "lock AN5: publish waits once, says it and goes on without the usage"; else ko "lock AN5: publish: rc=$ANRC $ANO"; fi
unset STK_LOCK_WAIT
{ kill -9 "$ANPID"; wait "$ANPID"; } 2>/dev/null
STK_LOCK_WAIT=0.2 an note --session an8 --kind past late >/dev/null; eq "lock AN5: the lock of a killed process is free" "$(grep -c '): late  <' "$ANS/-an/an8.md")" "1"
# what a writer killed before its rename leaves behind stays out of the canon
: > "$ANS/-an/.an8.md.Ab12Cd.tmp"; an publish >/dev/null; eq "publish AN5: the temporary file of a killed writer is not published, the record is" "$(ls -A "$AN/canon/testnode/-an" | grep 'an8')" "an8.md"
# AN6: who reads the index during a reindex sees it whole. The fake uv puts a pause in front of the script of
# the index: at the second row it writes, it puts its pid in $AN/ready and stops for a while (STK_TEST_PAUSE seconds)
rm -rf "$AN/local" "$AN/canon" "$AN/repo"; mkdir -p "$AN/bin" "$AN/repo/store"; for i in 1 2 3; do an note --session "an-i$i" --allow-unknown --kind past x >/dev/null; done
cat > "$AN/pause.py" <<EOF
import json, os, time
real, calls = json.dumps, []
def dumps(*a, **k):
    if getattr(globals().get("fh"), "mode", "") != "w": return real(*a, **k)   # index tries each row while it reads
    calls.append(1)
    if len(calls) == 2:
        with open("$AN/ready.tmp", "w") as fh: fh.write(str(os.getpid()))
        os.replace("$AN/ready.tmp", "$AN/ready"); time.sleep(float(os.environ["STK_TEST_PAUSE"]))
    if os.environ.get("STK_TEST_FAIL"): raise OSError("planted")
    return real(*a, **k)
json.dumps = dumps
EOF
printf '#!/usr/bin/env bash\ncat "%s" - | "%s" "$@"\n' "$AN/pause.py" "$(command -v uv)" > "$AN/bin/uv"; chmod +x "$AN/bin/uv"
anrepo(){ ANENV STK_CANON_GIT=auto STK_CANON_PATH="$AN/repo/store" "$@"; }
anidx(){ rm -f "$AN/ready"; anrepo env STK_TEST_PAUSE="$1" PATH="$AN/bin:$PATH" bash "${ANSTK:-$STK}" index >/dev/null 2>&1 & ANPID=$!; while [ ! -e "$AN/ready" ] && kill -0 "$ANPID" 2>/dev/null; do sleep 0.02; done; }
ansee(){ jq -r .session_id "$AN/repo/store/index.jsonl" 2>/dev/null | sort | tr '\n' ' '; }
antmp(){ ls -A "$AN/repo/store" | grep -c 'tmp$'; }
git -C "$AN/repo" init -q; git -C "$AN/repo" config user.email t@t; git -C "$AN/repo" config user.name t
anrepo bash "$STK" publish --no-push >/dev/null 2>&1; chmod 640 "$AN/repo/store/index.jsonl"
an note --session an-i4 --allow-unknown --kind past x >/dev/null; anrepo bash "$STK" sync publish >/dev/null
anidx 1; eq "index AN6: during a reindex the reader sees the whole previous index" "$(ansee)" "an-i1 an-i2 an-i3 "
wait "$ANPID"; eq "index AN6: ... then the whole new one, with the same mode and no temporary file" "$(ansee)|$(fmode "$AN/repo/store/index.jsonl")|$(antmp)" "an-i1 an-i2 an-i3 an-i4 |640|0"
anidx 60; { kill -9 "$(cat "$AN/ready")"; wait "$ANPID"; } 2>/dev/null
eq "index AN6: a reindex killed midway leaves the index whole" "$(ansee)|$(antmp)" "an-i1 an-i2 an-i3 an-i4 |1"
anrepo bash "$STK" publish --no-push >/dev/null 2>&1; eq "index AN6: ... and publish neither commits nor indexes the file it left" "$(git -C "$AN/repo" ls-files | grep -c tmp)|$(git -C "$AN/repo" status --short | grep -c .)|$(ansee)" "0|0|an-i1 an-i2 an-i3 an-i4 "
anrepo "${ONHOST[@]}" bash "$STK" sync pull >/dev/null; eq "index AN6: ... nor does pull copy it into the mirror" "$(ls -A "$AN/local/canon" | grep -c 'tmp$')|$(jq -s length "$AN/local/canon/index.jsonl")" "0|4"
ANG=$($PY -c 'import os; print(next((g for g in os.getgroups() if g != os.getegid()), ""))')
if [ -n "$ANG" ] && chgrp "$ANG" "$AN/repo/store/index.jsonl" 2>/dev/null; then anrepo bash "$STK" index >/dev/null 2>&1; eq "index AN6: a reindex keeps the group" "$($PY -c 'import os,sys; print(os.stat(sys.argv[1]).st_gid)' "$AN/repo/store/index.jsonl")" "$ANG"; else skip "index AN6: the group (this account has one only)"; fi
rm -f "$AN/repo/store"/index.jsonl.*.tmp; STK_TEST_FAIL=1 anidx 0; wait "$ANPID"; eq "index AN6: a reindex that fails exits non-zero, keeps the index and removes its file" "$?|$(ansee)|$(antmp)" "1|an-i1 an-i2 an-i3 an-i4 |0"
anmut place bin/stk 's/^tmp = f"{out}.{os.getpid()}.tmp"$/tmp = out/'; anidx 1; ANO=$(ansee); wait "$ANPID"; unset ANSTK
if [ "$ANO" != "an-i1 an-i2 an-i3 an-i4 " ]; then ok "mutation AN6: written in place, the reader sees part of it"; else ko "mutation AN6: $ANO"; fi

echo "== AO: a damaged record is refused (issue 62); pull and publish keep what only one side has (issues 61, 15) =="
AO="$T/ao"; AOS="$AO/local/shard"; mkdir -p "$AO/claude/projects/-ao" "$AO/claude/sessions"
AOENV(){ env -u CLAUDE_CODE_SESSION_ID -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_LOCK STK_CANON_GIT=off STK_NAMING_POLICY=off STK_LOCAL="${AOL:-$AO/local}" STK_CANON_PATH="$AO/canon" CLAUDE_DIR="$AO/claude" XDG_CONFIG_HOME="$T/xdg-none" STK_NODE=testnode "$@"; }
ao(){ AOENV bash "${AOSTK:-$STK}" "$@" 2>&1; }
# aomut <name> <file under the copy> <sed script>: the copy is used until `unset AOSTK`
aomut(){ mkdir -p "$AO/m-$1/bin"; cp -R "$(cd "$H" && pwd)" "$AO/m-$1/helpers"; cp "$STK" "$AO/m-$1/bin/stk"; cp "$AO/m-$1/$2" "$AO/before"; sedi "$3" "$AO/m-$1/$2"
    if cmp -s "$AO/before" "$AO/m-$1/$2"; then ko "mutation AO: sed $1 changed nothing"; fi; AOSTK="$AO/m-$1/bin/stk"; }
aotr(){ printf '{"type":"user","cwd":"/ao","timestamp":"2026-12-01T08:00:00Z","uuid":"u1"%s}\n' "${2:-}" > "$AO/claude/projects/-ao/$1.jsonl"; }
aomerge(){ local i; : > "$AO/local/manifest.jsonl"; : > "$AO/dg.jsonl"
    for i in "$@"; do printf '{"session_id":"%s","encoded_project":"-ao","project":"ao","project_path":"/ao","last_activity_at":"2026-12-01T08:00:00Z","last_uuid":"u1","n_events":1}\n' "$i" >> "$AO/local/manifest.jsonl"
        printf '{"session_id":"%s","goal":"the goal","summary":"s","open":[],"proposed_status":"active"}\n' "$i" >> "$AO/dg.jsonl"; done
    AOENV $PY "$(dirname "${AOSTK:-$STK}")/../helpers/merge.py" "$AO/dg.jsonl" 2>&1; }
# AO1: every writer that rewrites a record stops at one it cannot read: exit 1, its path said, not a byte changed
aotr ao1; aotr ao2 ',"forkedFrom":{"sessionId":"ao1"}'; AOR="$AOS/-ao/ao1.md"
aobad(){ mkdir -p "$AOS/-ao"; case "$2" in
    open)     printf -- '---\nsession_id: %s\nstatus: done\n## extracted\nsummary: keep me\n\n## user_notes\n- keep me too\n' "$1";;
    none)     printf -- '## extracted\nsummary: keep me\n\n## user_notes\n- keep me too\n---\na: 1\n---\n';;
    conflict) printf -- '---\nsession_id: %s\n<<<<<<< HEAD\nstatus: done\n=======\nstatus: dropped\n>>>>>>> side\n---\n## extracted\nsummary: keep me\n\n## user_notes\n- keep me too\n' "$1";;
    text)     printf -- '---\nkeep me\n---\n## user_notes\n- keep me too\n';;
    date)     printf -- '---\nsession_id: %s\nstarted_at: 2026-13-45\n---\n## user_notes\n- keep me\n' "$1";;
    bytes)    printf -- '---\nname: \xff\n---\n## user_notes\n- keep me\n';;
    esac > "$AOS/-ao/$1.md"; cp "$AOS/-ao/$1.md" "$AO/bad"; }
aorefused(){ local rc=0 o; o=$("${@:3}") || rc=$?; if [ "$rc" = 1 ] && has "$o" "$AOS/-ao/$2.md: unreadable record" && ! has "$o" Traceback && cmp -s "$AO/bad" "$AOS/-ao/$2.md"; then ok "damaged AO1: $1"; else ko "damaged AO1: $1: rc=$rc $o"; fi; }
for i in open none conflict text bytes date; do aobad ao1 $i; aorefused "close refuses it ($i)" ao1 ao close --session ao1 --status dropped; done
aobad ao1 open; aorefused "branch refuses it" ao1 ao branch --session ao1 --name x --child y
aobad ao1 conflict; aorefused "merge refuses it" ao1 aomerge ao1
aobad ao2 open; aorefused "branch --register refuses it" ao2 ao branch --register --session ao2
eq "damaged AO1: no status change is logged for a close that did not happen" "$(grep -c ao1 "$AOS/events.jsonl" 2>/dev/null)" ""
aotr ao3; AOO=$(aomerge ao2 ao3); eq "damaged AO1: merge goes on with the other records, and exits 1" "$?|$(grep -c '^goal: the goal$' "$AOS/-ao/ao3.md")|$(printf '%s\n' "$AOO" | grep -c 'merge.py: 1 records left out, unreadable')" "1|1|1"
ao note --session ao2 --kind past "added" >/dev/null; eq "damaged AO1: a note is still added, below what is there" "$(grep -c 'keep me' "$AOS/-ao/ao2.md")|$(tail -1 "$AOS/-ao/ao2.md" | grep -c '): added  <')" "2|1"
rm "$AOS/-ao/ao2.md" "$AOR"; ao close --session ao1 --status done >/dev/null; eq "damaged AO1: control, with no record close starts one" "$(fmget "$AOR" status)" "done"
aomut read helpers/config.py 's/^        raise ValueError(f"{md_path}: unreadable.*$/        return {}, "", ""/'; aobad ao1 open; ao close --session ao1 --status done >/dev/null; unset AOSTK
if cmp -s "$AO/bad" "$AOR"; then ko "mutation AO1: without the check the record is still whole"; else eq "mutation AO1: without the check close puts an empty record over the damaged one" "$(grep -c 'keep me' "$AOR")" "0"; fi

# AO2: pull merges the canon's slice into the staging. aonew: empty copies, with one published record that the
# staging, the canon and the base share; aob: the same command from a second data dir, with the same node slug
aob(){ AOL="$AO/localb" ao "$@"; }
AOC="$AO/canon/testnode/-ao/ao4.md"; AOR="$AOS/-ao/ao4.md"
aonew(){ rm -rf "$AO/local" "$AO/localb" "$AO/canon"; if [ ! -d "$AO/new" ]; then   # made once, then copied
        aotr ao4; ao note --session ao4 --kind past "note a" >/dev/null; ao sync both >/dev/null; ao sync pull >/dev/null; aob sync pull >/dev/null; mkdir "$AO/new"; cp -Rp "$AO/local" "$AO/localb" "$AO/canon" "$AO/new/"
    else cp -Rp "$AO/new/." "$AO/"; fi; }
aohas(){ local n; for n in "${@:2}"; do grep -cF "): $n  <" "$1"; done | paste -sd, -; }                              # <record> <note>...: how many times each is there
aoev(){ local n; for n in "${@:2}"; do jq -r --arg t "$n" 'select(.text==$t).id' "$1/events.jsonl" | wc -l | tr -d ' '; done | paste -sd, -; }   # the same in a log
aonew; ao note --session ao4 --kind past "note b" >/dev/null; touch -r "$AOC" "$AOR"; touch -r "$AO/canon/testnode/events.jsonl" "$AOS/events.jsonl"; AOO=$(ao sync pull)
eq "pull AO2: a note with the date of the last publish stays, in the record and in the log, and nothing is said" "$(aohas "$AOR" "note a" "note b")|$(aoev "$AOS" "note a" "note b")|$AOO" "1,1|1,1|"
aonew; ao close --session ao4 --status done --name "ao-x-fix" >/dev/null; touch -t 202001010000 "$AOR"; ao sync pull >/dev/null
eq "pull AO2: a close older by date than the canon's copy stays" "$(fmget "$AOR" status)|$(fmget "$AOR" name)" "done|ao-x-fix"
aonew; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null; touch -t 202001010000 "$AOC"; AOO=$(ao sync pull)
if cmp -s "$AOC" "$AOR" && [ -z "$AOO" ]; then ok "pull AO2: what only the canon changed is taken as it is, whatever its date"; else ko "pull AO2: canon only: $AOO $(aohas "$AOR" "note a" "note b")"; fi
eq "pull AO2: ... its event too" "$(aoev "$AOS" "note a" "note b")" "1,1"
# both sides changed the record since the last sync
aoboth(){ aonew; aob close --session ao4 --status dropped --name "ao-b-fix" --add-tag tb --summary "sum b" >/dev/null; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null
    ao note --session ao4 --kind past "note c" >/dev/null; [ $# = 0 ] || ao close --session ao4 "$@" >/dev/null; }
aoboth; AOO=$(ao sync pull)
eq "pull AO2: both changed, the notes of both stay" "$(aohas "$AOR" "note a" "note b" "note c")|$(aoev "$AOS" "note a" "note b" "note c")" "1,1,1|1,1,1"
eq "pull AO2: ... with the close that only the canon has, even if the note here is newer" "$(fmget "$AOR" status)|$(fmget "$AOR" status_source)|$(fmget "$AOR" name)|$(grep -c '^summary: sum b$' "$AOR")" "dropped|user|ao-b-fix|1"
eq "pull AO2: ... and it is said, once" "$(printf '%s\n' "$AOO" | grep -c 'sync: ao4: changed here and in the canon since the last sync, merged$')|$(ao sync pull)" "1|"
cp "$AOR" "$AO/before"; ao sync pull >/dev/null; if cmp -s "$AO/before" "$AOR"; then ok "pull AO2: a second pull changes nothing"; else ko "pull AO2: a second pull rewrote the record"; fi
aoboth --status superseded --add-tag tc; AOO=$(ao sync pull)
eq "pull AO2: two closes, the newer record's wins, the tags of both stay" "$(fmget "$AOR" status)|$(fmget "$AOR" name)|$(fmget "$AOR" tags)" "superseded|ao-b-fix|['tb', 'tc']"
if has "$AOO" "merged (left out: status 'dropped')"; then ok "pull AO2: ... and the status left out is named"; else ko "pull AO2: left out: $AOO"; fi
aonew; ao close --session ao4 --status done >/dev/null; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null; touch "$AOC"; ao sync pull >/dev/null
eq "pull AO2: a close here is not undone by a newer copy that never saw it" "$(fmget "$AOR" status)|$(aohas "$AOR" "note a" "note b")" "done|1,1"
# without a base (the first sync after an update, or a base/ removed) the same holds
aoboth; rm -rf "$AO/local/base"; ao sync pull >/dev/null; eq "pull AO2: without a base the notes of both and the close stay" "$(aohas "$AOR" "note a" "note b" "note c")|$(fmget "$AOR" status)" "1,1,1|dropped"
# a canon that went back (a checkout, a backup): what is here stays
aonew; ao close --session ao4 --status done >/dev/null; ao note --session ao4 --kind past "note b" >/dev/null; cp "$AOC" "$AO/old.md"; cp "$AO/canon/testnode/events.jsonl" "$AO/old.jsonl"; ao sync both >/dev/null; ao sync pull >/dev/null
cp "$AO/old.md" "$AOC"; cp "$AO/old.jsonl" "$AO/canon/testnode/events.jsonl"; touch -t 203001010000 "$AOC" "$AO/canon/testnode/events.jsonl"; ao sync pull >/dev/null
eq "pull AO2: a canon that went back takes neither the notes nor the close away" "$(aohas "$AOR" "note a" "note b")|$(fmget "$AOR" status)|$(aoev "$AOS" "note a" "note b")" "1,1|done|1,1"
# a line removed here on purpose is not brought back by a change of the canon elsewhere in the record
aonew; grep -v 'note a' "$AOR" > "$AO/cut"; cat "$AO/cut" > "$AOR"; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null; ao sync pull >/dev/null
eq "pull AO2: a note removed here stays removed" "$(aohas "$AOR" "note a" "note b")" "0,1"
# the log: a half-written last line on either side, and lines that are not events
aonew; printf '{"half":' >> "$AO/canon/testnode/events.jsonl"; printf '<<<<<<< HEAD\n' > "$AO/ev"; jq -nc '{ts:"2026-01-01T00:00:00Z",id:"x",event:"note",session_id:"ao4",text:"note b"}' >> "$AO/ev"; cat "$AO/canon/testnode/events.jsonl" >> "$AO/ev"; cat "$AO/ev" > "$AO/canon/testnode/events.jsonl"
printf '{"mine":1}' >> "$AOS/events.jsonl"; ao sync pull >/dev/null; eq "pull AO2: the log gains whole events only, each on its line" "$(jq -Rc 'fromjson | if .mine then "mine" else .text end' "$AOS/events.jsonl" | paste -sd, -)" '"note a","mine","note b"'
aonew; aobad ao4 open; cat "$AO/bad" > "$AOC"; printf -- '---\nsession_id: ao4\nstatus: unknown\n---\n## extracted\n\n## user_notes\n- mine\n' > "$AOR"; cp "$AOR" "$AO/before"; aotr ao5; aob note --session ao5 --kind past "note e" >/dev/null; mkdir -p "$AO/canon/testnode/-ao"; cp "$AO/localb/shard/-ao/ao5.md" "$AO/canon/testnode/-ao/"; AOO=$(ao sync pull); AORC=$?
if [ "$AORC" = 0 ] && has "$AOO" "canon/testnode/-ao/ao4.md: unreadable record" && cmp -s "$AO/before" "$AOR" && [ -f "$AOS/-ao/ao5.md" ]; then ok "pull AO2: a damaged record in the canon is said and left out, the others arrive"; else ko "pull AO2: damaged canon: rc=$AORC $AOO"; fi
# a writer that holds the staging: nothing is half done, and the pull says so
aoboth; cp "$AOR" "$AO/before"; rm -f "$AO/held"
python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.flock(f,2); open(sys.argv[2],"w").close(); time.sleep(60)' "$AO/local/shard.lock" "$AO/held" & AOPID=$!
while [ ! -e "$AO/held" ] && kill -0 "$AOPID" 2>/dev/null; do sleep 0.02; done
AOO=$(STK_LOCK_WAIT=0.2 ao sync pull); AORC=$?; { kill -9 "$AOPID"; wait "$AOPID"; } 2>/dev/null
if [ "$AORC" = 1 ] && has "$AOO" "another stk process holds" && has "$AOO" "pull: the staging and the canon are not merged" && cmp -s "$AO/before" "$AOR"; then ok "pull AO2: with the staging held by a writer the pull exits 1 and says it"; else ko "pull AO2: held: rc=$AORC $AOO"; fi
ao sync pull >/dev/null; eq "pull AO2: ... and the next one takes what was left" "$(aohas "$AOR" "note a" "note b" "note c")|$(fmget "$AOR" status)" "1,1,1|dropped"
aonew; aob note --session ao4 --kind past "note b" >/dev/null; { cat "$AO/canon/testnode/events.jsonl"; tail -1 "$AO/localb/shard/events.jsonl" | tr -d '\n'; } > "$AO/ev"; cat "$AO/ev" > "$AO/canon/testnode/events.jsonl"; ao sync both >/dev/null; ao sync both >/dev/null
eq "pull AO2: a whole last event without its newline arrives, once" "$(aoev "$AOS" "note a" "note b")|$(aoev "$AO/canon/testnode" "note a" "note b")" "1,1|1,1"
# a canon that went back again, with what a user added to a close; the older status is a second close, and it is said
aoback(){ aonew; ao close --session ao4 --status dropped >/dev/null; ao sync both >/dev/null; cp "$AOC" "$AO/old.md"; ao close --session ao4 --status done --add-tag t1 --add-link https://x.example/1 >/dev/null; ao sync both >/dev/null; cat "$AO/old.md" > "$AOC"; }
aoback; AOO=$(ao sync pull); eq "pull AO2: a canon that went back does not take tags and links away" "$(fmget "$AOR" tags)|$(fmget "$AOR" links)" "['t1']|['https://x.example/1']"
if has "$AOO" "sync: ao4: changed in the canon since the last sync, merged (left out: status 'done')"; then ok "pull AO2: ... and a status of the user that it replaces is said"; else ko "pull AO2: went back: $AOO"; fi
# the staging put back from a backup, older than the last sync
aoput(){ aonew; cp -Rp "$AOS" "$AO/bak"; ao note --session ao4 --kind past "note b" >/dev/null; ao close --session ao4 --status done --add-tag t1 >/dev/null; ao sync both >/dev/null; rm -rf "$AOS"; mv "$AO/bak" "$AOS"; ao sync "$1" >/dev/null; }
for AOM in both publish; do aoput "$AOM"; eq "pull AO2: a staging put back from a backup takes nothing away from the canon ($AOM)" "$(aohas "$AOC" "note a" "note b")|$(fmget "$AOC" status)|$(fmget "$AOR" tags)" "1,1|done|['t1']"; done
# notes of several lines, from older versions or written by hand
aonew; AOML=$'- plan:\n\n```\nmake a\n```\n- plan two:\n\n```\nmake a\nmake b\n```'; printf '%s\n' "$AOML" >> "$AOR"; ao sync both >/dev/null; aob sync pull >/dev/null; printf -- '- plan three:\n\n```\nmake b\n```\n' >> "$AOR"; ao sync publish >/dev/null; aob sync pull >/dev/null; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null
eq "pull AO2: notes of several lines stay whole" "$(sed -n '/^- plan:/,/note b/p' "$AOC" | sed '$d')" "$AOML"$'\n- plan three:\n\n```\nmake b\n```'
# the digest and the mark of what it was read up to travel together, or `scan` would take the session for read
aonew; sedi 's/^status: .*/&\nlast_indexed_uuid: u2/;s/^## extracted$/&\ngoal: new/' "$AO/localb/shard/-ao/ao4.md"; aob sync publish >/dev/null; ao close --session ao4 --status done --summary "mine" >/dev/null; ao sync both >/dev/null
eq "pull AO2: a digest older than the mark does not take the mark" "$(grep -c '^goal: new$' "$AOC")|$(grep -c '^last_indexed_uuid: u2$' "$AOC")" "0|0"
aoboth --status done; touch -t 203001010000 "$AOC"; ao sync pull >/dev/null; eq "pull AO2: two closes, the newer record is the canon's" "$(fmget "$AOR" status)" "dropped"
aonew; aobad ao4 open; cp "$AOC" "$AO/good"; cat "$AO/bad" > "$AOC"; rm "$AOR"; ao sync pull >/dev/null; cat "$AO/good" > "$AOC"; ao sync pull >/dev/null; if cmp -s "$AOC" "$AOR"; then ok "pull AO2: a damaged record that came from the canon follows its repair"; else ko "pull AO2: repair: $(head -3 "$AOR")"; fi
aoboth; ln -s nowhere "$AOS/-ao/gone.md"; ao sync pull >/dev/null; eq "pull AO2: a record written by note alone keeps a key per line, and a link to nothing stops no one" "$(aohas "$AOR" "note b" "note c")|$(grep -c '^status: ' "$AOR")" "1,1|1"
aonew; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null; ao note --session ao4 --kind past "note c" >/dev/null; ao sync pull >/dev/null; eq "pull AO2: ... the same without a list in it" "$(aohas "$AOR" "note b" "note c")|$(grep -c '^status: ' "$AOR")" "1,1|1"
aomut order helpers/sync.py 's/^    return \[x for x in t if x in m or x not in b\] + \[x for x in m if x not in t\]$/    return [x for x in m if x in t or x not in b] + [x for x in t if x not in m and x not in b]/'; aoback; ao sync pull >/dev/null; unset AOSTK; eq "mutation AO2: a list where the canon can remove loses the tag" "$(fmget "$AOR" tags)" "[]"
aomut put helpers/sync.py 's/^    return rel in staging and rel in base and .*$/    return False/'; aoput both; unset AOSTK; eq "mutation AO2: without the look at the dates a backup of the staging undoes the close" "$(fmget "$AOC" status)" "unknown"
aomut mark helpers/sync.py 's/^    grouped.update(zip(INDEXED, read_to))$/    pass/'; aonew; sedi 's/^status: .*/&\nlast_indexed_uuid: u2/;s/^## extracted$/&\ngoal: new/' "$AO/localb/shard/-ao/ao4.md"; aob sync publish >/dev/null; ao close --session ao4 --status done --summary "mine" >/dev/null; ao sync both >/dev/null; unset AOSTK; eq "mutation AO2: apart, the mark of one goes on the digest of the other" "$(grep -c '^last_indexed_uuid: u2$' "$AOC")" "1"
aomut take helpers/sync.py 's/^            if merged == theirs:$/            if True:/'; aoboth; ao sync pull >/dev/null; unset AOSTK; eq "mutation AO2: with the canon's copy taken as it is, the note is lost" "$(aohas "$AOR" "note b" "note c")" "1,0"
aomut base helpers/sync.py 's/ if rel in base and not put_back(rel, staging, base) else None$/ if False else None/'; aonew; ao close --session ao4 --status done >/dev/null; ao sync both >/dev/null; ao sync pull >/dev/null; aob sync pull >/dev/null; aob close --session ao4 --status dropped >/dev/null; aob sync publish >/dev/null; ao note --session ao4 --kind past "note c" >/dev/null; ao sync pull >/dev/null; unset AOSTK
eq "mutation AO2: without the base the newer file undoes the canon's close" "$(fmget "$AOR" status)" "done"
aomut events helpers/sync.py 's/^    take_events(staging.root, canon.root)$/    pass/'; aonew; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null; ao sync pull >/dev/null; unset AOSTK; eq "mutation AO2: without the union the canon's event does not arrive" "$(aoev "$AOS" "note b")" "0"

# AO3: publish merges before it writes. The same runs with the canon on this host and over ssh (a fake one: the
# host's paths are local, its shell is bash)
mkdir -p "$AO/bin"; printf '#!/usr/bin/env bash\nexec bash -c "${@: -1}"\n' > "$AO/bin/ssh"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nargs=(); for a in "$@"; do args+=("${a#hubx:}"); done; exec "%s" "${args[@]}"\n' "$AO/rsync.log" "$(command -v rsync)" > "$AO/bin/rsync"; chmod +x "$AO/bin/ssh" "$AO/bin/rsync"
eval "$(declare -f AOENV | sed '1s/AOENV/AOENV0/')"
AOENV(){ if [ "${AOMODE:-local}" = ssh ]; then AOENV0 PATH="$AO/bin:$PATH" STK_CANON_MODE=ssh STK_CANON_HOST=hubx "$@"; else AOENV0 "$@"; fi; }
AOB="$AO/localb/shard/-ao/ao4.md"; AOCL="$AO/canon/testnode"
for AOMODE in local ssh; do
    # the case of the issue: a second installation publishes from a copy that never saw the last note
    aonew; ao note --session ao4 --kind future "note b" >/dev/null; ao sync publish >/dev/null; aob note --session ao4 --kind future "note c" >/dev/null; AOO=$(aob sync publish)
    eq "publish AO3 ($AOMODE): a stale staging does not take a note away from the canon, nor from its log" "$(aohas "$AOC" "note a" "note b" "note c")|$(aoev "$AOCL" "note a" "note b" "note c")" "1,1,1|1,1,1"
    eq "publish AO3 ($AOMODE): ... it says so and has the note too" "$(printf '%s\n' "$AOO" | grep -c 'sync: ao4: changed here and in the canon since the last sync, merged$')|$(aohas "$AOB" "note a" "note b" "note c")" "1|1,1,1"
    aonew; ao close --session ao4 --status done --name ao-x-fix >/dev/null; ao sync publish >/dev/null; aob note --session ao4 --kind past "note c" >/dev/null; aob sync publish >/dev/null
    eq "publish AO3 ($AOMODE): ... nor a close" "$(fmget "$AOC" status)|$(fmget "$AOC" name)|$(aohas "$AOC" "note c")|$(jq -r 'select(.event=="status_change").to' "$AOCL/events.jsonl")" "done|ao-x-fix|1|done"
    ao sync pull >/dev/null; aob sync pull >/dev/null; if cmp -s "$AOC" "$AOR" && cmp -s "$AOC" "$AOB"; then ok "publish AO3 ($AOMODE): after a pull the three copies are the same"; else ko "publish AO3 ($AOMODE): the copies differ"; fi
    cp "$AOC" "$AO/before"; cp "$AOCL/events.jsonl" "$AO/ev"; ao sync both >/dev/null; aob sync both >/dev/null; if cmp -s "$AO/before" "$AOC" && cmp -s "$AO/ev" "$AOCL/events.jsonl"; then ok "publish AO3 ($AOMODE): ... and another round changes nothing"; else ko "publish AO3 ($AOMODE): not stable"; fi
    aonew; ao note --session ao4 --kind past "note b" >/dev/null; ao sync publish >/dev/null; touch "$AOB"; aob sync publish >/dev/null; eq "publish AO3 ($AOMODE): a stale staging with nothing new leaves the canon as it is" "$(aohas "$AOC" "note a" "note b")" "1,1"
    # a record the staging lost, with a mirror older than the canon (the restore of AN3 starts from it over ssh)
    aonew; aob note --session ao4 --kind past "note b" >/dev/null; aob sync publish >/dev/null; rm "$AOR"; ao note --session ao4 --kind past "note c" >/dev/null; ao sync publish >/dev/null
    eq "publish AO3 ($AOMODE): a record restored from an old mirror does not cover the canon" "$(aohas "$AOC" "note a" "note b" "note c")" "1,1,1"
    # the same for what this node published after its last pull
    aonew; ao note --session ao4 --kind past "note b" >/dev/null; ao close --session ao4 --status done >/dev/null; ao sync publish >/dev/null; rm "$AOR"; ao note --session ao4 --kind past "note c" >/dev/null; ao sync publish >/dev/null
    eq "publish AO3 ($AOMODE): ... nor what was published after that mirror" "$(aohas "$AOC" "note a" "note b" "note c")|$(fmget "$AOC" status)" "1,1,1|done"
    # two stagings that got the same notes and tags in another order agree on one
    aonew; ao note --session ao4 --kind past "note b" >/dev/null; ao close --session ao4 --status done --add-tag ta >/dev/null; ao sync publish >/dev/null; aob note --session ao4 --kind past "note c" >/dev/null; aob note --session ao4 --kind past "note d" >/dev/null; aob close --session ao4 --status done --add-tag tb >/dev/null; aob sync publish >/dev/null; ao sync both >/dev/null; aob sync both >/dev/null; cp "$AOC" "$AO/before"
    ao sync both >/dev/null; aob sync both >/dev/null; if cmp -s "$AO/before" "$AOC" && cmp -s "$AOC" "$AOR" && cmp -s "$AOC" "$AOB"; then eq "publish AO3 ($AOMODE): two stagings settle on one order, with the notes and the tags of both" "$(aohas "$AOC" "note a" "note b" "note c" "note d")|$(fmget "$AOC" tags)" "1,1,1,1|['ta', 'tb']"; else ko "publish AO3 ($AOMODE): the two stagings go on rewriting the canon"; fi
    # edits made here by hand go through: a base that did not move says that the canon has nothing new
    aonew; ao close --session ao4 --status done --add-tag t1 --add-tag t2 >/dev/null; ao sync publish >/dev/null; sedi 's/t1, t2/t2/; /note a/d' "$AOR"; AOO=$(ao sync publish)
    eq "publish AO3 ($AOMODE): a tag and a note removed here are removed in the canon, and nothing is said" "$(fmget "$AOC" tags)|$(aohas "$AOC" "note a")|$(printf '%s\n' "$AOO" | grep -vc 'publish ->')" "['t2']|0|0"
    sedi 's/t2/t3/' "$AOR"; touch -r "$AOC" "$AOR"; ao sync publish >/dev/null; eq "publish AO3 ($AOMODE): a change of the same size and with the same date is sent" "$(fmget "$AOC" tags)" "['t3']"
    # a transfer that fails, then a publish that does not
    aonew; ao note --session ao4 --kind past "note b" >/dev/null; mkdir -p "$AO/bad3"; printf '#!/usr/bin/env bash\ncase "$*" in *outgoing*testnode*) exit 23;; esac\nexec "%s" "$@"\n' "$([ "$AOMODE" = ssh ] && echo "$AO/bin/rsync" || command -v rsync)" > "$AO/bad3/rsync"; chmod +x "$AO/bad3/rsync"
    AOO=$(AOENV env PATH="$AO/bad3:$AO/bin:$PATH" bash "$STK" sync publish 2>&1); AORC=$?
    if [ "$AORC" = 1 ] && has "$AOO" "publish: the node's slice failed (rsync exit 23)" && [ "$(aohas "$AOC" "note b")" = 0 ]; then ok "publish AO3 ($AOMODE): a transfer that fails is an error"; else ko "publish AO3 ($AOMODE): failed transfer: rc=$AORC $AOO"; fi
    ao sync pull >/dev/null; ao sync publish >/dev/null; eq "publish AO3 ($AOMODE): ... and the next one sends what is left" "$(aohas "$AOC" "note a" "note b")|$(aoev "$AOCL" "note b")|$(ls -d "$AO/local/outgoing" 2>/dev/null)" "1,1|1|"
done
unset AOMODE
eq "publish AO3: over ssh only options that every rsync has" "$(grep -v -e --server "$AO/rsync.log" | grep -oE '(^| )-{1,2}[a-zA-Z-]+' | tr -d ' ' | LC_ALL=C sort -u | paste -sd' ' -)" "--delete --exclude -a -aI -ac"
# what goes to the canon keeps the modes of the staging, folders too, and is only records and log
aonew; ao note --session ao4 --kind past "note b" >/dev/null; chmod 750 "$AOS" "$AOS/-ao"; chmod 640 "$AOR"; chmod 755 "$AOCL" "$AOCL/-ao"; : > "$AOS/-ao/stray.txt"; mkdir -p "$AOS/events/ab"; : > "$AOS/events/ab/x.jsonl"; ao sync publish >/dev/null
eq "publish AO3: the canon takes the modes of the staging, and no other file" "$(fmode "$AOCL")|$(fmode "$AOCL/-ao")|$(fmode "$AOC")|$(find "$AOCL" -type f | sed 's|.*/||' | sort | paste -sd, -)" "750|750|640|ao4.md,events.jsonl"
aonew; aobad ao4 conflict; cp "$AOC" "$AO/before"; aotr ao5; ao note --session ao5 --kind past "note e" >/dev/null; AOO=$(ao sync publish); AORC=$?
if [ "$AORC" = 0 ] && has "$AOO" "$AOR: unreadable record" && cmp -s "$AO/before" "$AOC" && [ -f "$AOCL/-ao/ao5.md" ]; then ok "publish AO3: a damaged record does not replace the canon's good one, the others are sent"; else ko "publish AO3: damaged: rc=$AORC $AOO"; fi
# many sessions at once: notes, publishes and pulls of one staging, and a second installation meanwhile
aonew; for i in 1 2 3 4 5 6; do { ao note --session ao4 --kind past "m$i"; ao sync publish; } >/dev/null & ao sync pull >/dev/null & { aob note --session ao4 --kind past "n$i"; } >/dev/null & done; wait
aob sync both >/dev/null; ao sync both >/dev/null; aob sync pull >/dev/null
eq "publish AO3: notes, pulls and publishes at once, every note is in the three copies and in the log" "$(for f in "$AOR" "$AOC" "$AOB"; do aohas "$f" "note a" m1 m2 m3 m4 m5 m6 n1 n2 n3 n4 n5 n6; done | sort -u)|$(aoev "$AOCL" m1 m2 m3 m4 m5 m6 n1 n2 n3 n4 n5 n6)" "1,1,1,1,1,1,1,1,1,1,1,1,1|1,1,1,1,1,1,1,1,1,1,1,1"
# one sync at a time
rm -f "$AO/held"; python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.flock(f,2); open(sys.argv[2],"w").close(); time.sleep(60)' "$AO/local/sync.lock" "$AO/held" & AOPID=$!
while [ ! -e "$AO/held" ] && kill -0 "$AOPID" 2>/dev/null; do sleep 0.02; done
for i in pull publish; do AOO=$(STK_LOCK_WAIT=0.2 ao sync $i); AORC=$?; if [ "$AORC" = 1 ] && has "$AOO" "another stk process holds $AO/local/sync.lock" && ! has "$AOO" "publish ->"; then ok "publish AO3: a $i waits for the sync in progress, then gives up and says it"; else ko "publish AO3: sync lock, $i: rc=$AORC $AOO"; fi; done
{ kill -9 "$AOPID"; wait "$AOPID"; } 2>/dev/null
# mutations
aonew; ao note --session ao4 --kind past "note b" >/dev/null; ao sync publish >/dev/null; aomut stale helpers/sync.py 's/^                take(rel, staging, canon, base)$/                pass/'; aob note --session ao4 --kind past "note c" >/dev/null; aob sync publish >/dev/null; unset AOSTK
eq "mutation AO3: without the merge the stale staging covers the canon" "$(aohas "$AOC" "note b" "note c")" "0,1"
aomut log helpers/sync.py 's/fh.writelines(theirs + new)/fh.writelines(lines(log))/'; aonew; ao note --session ao4 --kind past "note b" >/dev/null; ao sync publish >/dev/null; aob note --session ao4 --kind past "note c" >/dev/null; aob sync publish >/dev/null; unset AOSTK
eq "mutation AO3: ... and its log" "$(aoev "$AOCL" "note b" "note c")" "0,1"
aomut again bin/stk 's/rsync -aI "$out/rsync -a "$out/'; aonew; ao close --session ao4 --status done --add-tag t2 >/dev/null; ao sync publish >/dev/null; sedi 's/t2/t3/' "$AOR"; touch -r "$AOC" "$AOR"; ao sync publish >/dev/null; unset AOSTK; eq "mutation AO3: without -I it is not sent" "$(fmget "$AOC" tags)" "['t2']"
aomut dirs helpers/sync.py 's/^        shutil.copystat(staging.root, out)$/        pass/'; aonew; ao note --session ao4 --kind past "note b" >/dev/null; chmod 750 "$AOS"; ao sync publish >/dev/null; unset AOSTK; if [ "$(fmode "$AOCL")" != 750 ]; then ok "mutation AO3: without the copy of the mode the folder of the node takes the one of outgoing/"; else ko "mutation AO3: mode kept"; fi

echo "== AP: one session, one record (issues 18 and 19): a session that changes folder, the records split before, one row in the index =="
AP="$T/ap"; APS="$AP/local/shard"; APC="$AP/canon/testnode"; APW="-x-repo--claude-worktrees-w"; mkdir -p "$AP/claude/sessions"
APENV(){ env -u CLAUDE_CODE_SESSION_ID -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_LOCK STK_CANON_GIT=off STK_NAMING_POLICY=off STK_LOCAL="$AP/local" STK_CANON_PATH="$AP/canon" CLAUDE_DIR="$AP/claude" XDG_CONFIG_HOME="$T/xdg-none" STK_NODE=testnode "$@"; }
ap(){ APENV bash "${APSTK:-$STK}" "$@" 2>&1; }
apmut(){ mkdir -p "$AP/m-$1/bin"; cp -R "$(cd "$H" && pwd)" "$AP/m-$1/helpers"; cp "$STK" "$AP/m-$1/bin/stk"; cp "$AP/m-$1/$2" "$AP/before"; sedi "$3" "$AP/m-$1/$2"
    if cmp -s "$AP/before" "$AP/m-$1/$2"; then ko "mutation AP: sed $1 changed nothing"; fi; APSTK="$AP/m-$1/bin/stk"; }
# aptr <sid> <folder> <cwd> [uuid]: its transcript, there and nowhere else, as Claude Code moves it
aptr(){ rm -f "$AP"/claude/projects/*/"$1.jsonl"; mkdir -p "$AP/claude/projects/$2"; printf '{"type":"user","cwd":"%s","timestamp":"2026-12-01T08:00:00Z","uuid":"%s"}\n' "$3" "${4:-u1}" > "$AP/claude/projects/$2/$1.jsonl"; }
# aprec <root> <folder> <sid> <status> <source> [frontmatter lines] [note]
aprec(){ mkdir -p "$1/$2"; printf -- '---\nsession_id: %s\nnode: testnode\nproject_path: /x\nstatus: %s\nstatus_source: %s\n%s---\n## extracted\n\n## user_notes\n%s\n' "$3" "$4" "$5" "${6:+$6
}" "- 2026-12-01 (past): ${7:-note in $2}" > "$1/$2/$3.md"; }
apwhere(){ find "$APS" -name "$1.md" | sed 's,/[^/]*$,,;s,.*/,,' | LC_ALL=C sort | paste -sd, -; }
apmerge(){ printf '{"session_id":"%s","encoded_project":"%s","project":"w","project_path":"/x/w","last_activity_at":"2026-12-01T08:00:00Z","last_uuid":"u2","n_events":1}\n' "$1" "$2" > "$AP/local/manifest.jsonl"
    printf '{"session_id":"%s","goal":"g","summary":"s","open":[],"proposed_status":"active"}\n' "$1" > "$AP/dg.jsonl"; APENV $PY "$(if [ -n "${APSTK:-}" ]; then echo "${APSTK%/bin/stk}/helpers"; else echo "$H"; fi)/merge.py" "$AP/dg.jsonl" 2>&1; }
# AP1: the transcript moves to the folder of a worktree; every writer stays on the record there is
apmoved(){ rm -rf "$APS" "$AP/canon" "$AP/local/canon"; aptr "$1" -x-repo /x/repo; ap note --session "$1" --kind intent "before" >/dev/null; aptr "$1" "$APW" /x/repo/.claude/worktrees/w u2; }
apmoved ap1; ap note --session ap1 --kind past "after" >/dev/null
eq "one record AP1: a note after the move goes on the same record" "$(apwhere ap1)|$(grep -c '^- .*: \(before\|after\)  <' "$APS/-x-repo/ap1.md")" "-x-repo|2"
apscan(){ ap scan --all | jq -r --arg s "$1" 'select(.session_id == $s) | .scan_status'; }
eq "one record AP1: scan compares it with the transcript, it is not new" "$(apscan ap1)" "changed"
apmerge ap1 "$APW" >/dev/null; eq "one record AP1: merge updates it" "$(apwhere ap1)|$(fmget "$APS/-x-repo/ap1.md" project_path)|$(grep -c '^- .*: \(before\|after\)  <' "$APS/-x-repo/ap1.md")" "-x-repo|/x/w|2"
eq "one record AP1: ... and scan sees it as read" "$(apscan ap1)" "unchanged"
ap close --session ap1 --status done --name n >/dev/null; eq "one record AP1: close closes it" "$(apwhere ap1)|$(fmget "$APS/-x-repo/ap1.md" status)" "-x-repo|done"
apmoved ap2; ap branch --session ap2 --name x >/dev/null; eq "one record AP1: branch writes on it" "$(apwhere ap2)|$(fmget "$APS/-x-repo/ap2.md" status)" "-x-repo|branched"
aptr ap3 -x-new /x/new; ap note --session ap3 --kind past n >/dev/null; eq "one record AP1: control, a session without a record gets it in the folder of its transcript" "$(apwhere ap3)" "-x-new"
# AP2: the record is only in the canon, or in the mirror of a remote one, in another folder than the transcript
apmoved ap4; ap publish >/dev/null; rm "$APS/-x-repo/ap4.md"; ap note --session ap4 --kind past "after" >/dev/null; eq "one record AP2: only in the canon" "$(apwhere ap4)|$(grep -c '^- ' "$APS/-x-repo/ap4.md")" "-x-repo|2"
apmoved ap5; mkdir -p "$AP/local/canon/testnode"; mv "$APS/-x-repo" "$AP/local/canon/testnode/"; APENV STK_CANON_MODE=ssh STK_CANON_HOST=h.invalid bash "$STK" close --session ap5 --status done >/dev/null 2>&1; eq "one record AP2: only in the mirror" "$(apwhere ap5)|$(grep -c '^- ' "$APS/-x-repo/ap5.md")" "-x-repo|1"
apmoved ap6; ap publish >/dev/null; rm "$APS/-x-repo/ap6.md"; apmerge ap6 "$APW" >/dev/null; eq "one record AP2: only in the canon, merge" "$(apwhere ap6)|$(grep -c '^- ' "$APS/-x-repo/ap6.md")" "-x-repo|1"
# AP3: a note written before the session had a transcript
rm -rf "$APS" "$AP/canon"; ap note --session ap7 --allow-unknown --kind intent "early" >/dev/null; aptr ap7 -x-repo /x/repo; ap note --session ap7 --kind past "late" >/dev/null; ap close --session ap7 --status done >/dev/null
eq "one record AP3: a note before the transcript, and what follows" "$(apwhere ap7)|$(grep -c '^- ' "$APS/_unindexed/ap7.md")|$(fmget "$APS/_unindexed/ap7.md" project_path)|$(fmget "$APS/_unindexed/ap7.md" project)" "_unindexed|2|/x/repo|repo"
# AP4: two records from before. close and branch write on both and keep the notes of each
aptwo(){ rm -rf "$APS" "$AP/canon"; aprec "$APS" -x-repo "$1" unknown auto; aprec "$APS" "$APW" "$1" active auto "tags: [t]"; aptr "$1" "$APW" /x/w; }
apboth(){ for d in -x-repo "$APW"; do printf '%s:%s:%s ' "$(fmget "$APS/$d/$1.md" status)" "$(fmget "$APS/$d/$1.md" name)" "$(grep -c "note in $d" "$APS/$d/$1.md")"; done; }
aptwo ap8; APO=$(ap close --session ap8 --status done --name n --summary s); eq "two records AP4: close closes both" "$(apboth ap8)" "done:n:1 done:n:1 "
if has "$APO" "ap8 has 2 records, all closed: $APS/$APW/ap8.md, $APS/-x-repo/ap8.md"; then ok "two records AP4: ... and names them"; else ko "two records AP4: $APO"; fi
eq "two records AP4: one status change" "$(grep -c status_change "$APS/events.jsonl")" "1"
aptwo ap9; ap branch --session ap9 --name n >/dev/null; eq "two records AP4: branch too" "$(apboth ap9)" "branched:n:1 branched:n:1 "
aptwo ap10; ap publish >/dev/null; rm "$APS/-x-repo/ap10.md"; ap close --session ap10 --status done --name n >/dev/null; eq "two records AP4: one of them only in the canon" "$(apboth ap10)" "done:n:1 done:n:1 "
aptwo ap11; printf 'no frontmatter\n' > "$APS/-x-repo/ap11.md"; APO=$(ap close --session ap11 --status done); if has "$APO" "-x-repo/ap11.md: unreadable record" && [ "$(fmget "$APS/$APW/ap11.md" status)" = active ]; then ok "two records AP4: one is damaged, neither is written"; else ko "two records AP4: damaged: $APO"; fi
# AP3 again, without a path to give: nothing that is not one is written as one, or it would never be filled
rm -rf "$APS"; for APC1 in close branch; do ap note --session "ap12$APC1" --allow-unknown --kind intent "early" >/dev/null; if [ $APC1 = close ]; then ap close --session ap12close --status dropped >/dev/null; else ap branch --session ap12branch --name x >/dev/null; fi; done
eq "one record AP3: without a transcript the path stays empty" "$(fmget "$APS/_unindexed/ap12close.md" project_path)|$(fmget "$APS/_unindexed/ap12branch.md" project_path)" "|"
rm -rf "$APS"; ap note --session ap13 --allow-unknown --kind intent "early" >/dev/null; aptr ap13 -x-repo /x/repo; printf '{"type":"user","cwd":"/x/repo","timestamp":"2026-12-01T09:00:00Z","uuid":"u2","forkedFrom":{"sessionId":"ap1"}}\n' >> "$AP/claude/projects/-x-repo/ap13.jsonl"; ap branch --register --session ap13 >/dev/null
eq "one record AP3: branch --register fills it too" "$(apwhere ap13)|$(fmget "$APS/_unindexed/ap13.md" project_path)|$(fmget "$APS/_unindexed/ap13.md" project)" "_unindexed|/x/repo|repo"
# a worktree of the repo is not a project of its own
apmoved ap14; apmergew(){ printf '{"session_id":"%s","encoded_project":"%s","project":"w","project_path":"%s","last_uuid":"u2","n_events":1}\n' "$1" "$APW" "$2" > "$AP/local/manifest.jsonl"; printf '{"session_id":"%s","goal":"g","open":[],"proposed_status":"active"}\n' "$1" > "$AP/dg.jsonl"; APENV $PY "$H/merge.py" "$AP/dg.jsonl" >/dev/null 2>&1; }
apmergew ap14 /x/repo/.claude/worktrees/w; apmergew ap14 /x/repo/.claude/worktrees/w; APO=$(fmget "$APS/-x-repo/ap14.md" project); apmergew ap14 /y/other/.claude/worktrees/w
eq "one record AP1: in a worktree of its repo the record keeps the project, in another one it does not" "$APO|$(fmget "$APS/-x-repo/ap14.md" project)|$(fmget "$APS/-x-repo/ap14.md" project_path)" "repo|w|/y/other/.claude/worktrees/w"
# the search in bash and the one in Python choose the same of two records, in any locale; both prefer the transcript's folder
for APL in C en_US.UTF-8; do rm -rf "$APS" "$AP/canon"; aprec "$APS" -x-shop ap15 unknown auto; aprec "$APS" -x-shop--claude-worktrees-w ap15 unknown auto; aprec "$APS" _unindexed ap15 unknown auto; aptr ap15 -z-third /z
    LC_ALL=$APL ap note --session ap15 --kind past "third" >/dev/null 2>&1; LC_ALL=$APL apmerge ap15 -z-third >/dev/null 2>&1
    eq "two records AP4: note and merge write in the same one ($APL)" "$(grep -rl '): third  <' "$APS" --include='*.md' | sed 's,.*/shard/,,')|$(grep -rl '^goal: g$' "$APS" | sed 's,.*/shard/,,')" "-x-shop--claude-worktrees-w/ap15.md|-x-shop--claude-worktrees-w/ap15.md"; done
aptwo ap16; aptr ap16 -x-repo /x/repo; ap note --session ap16 --kind past "here" >/dev/null; apmerge ap16 -x-repo >/dev/null; eq "two records AP4: ... and the one in the folder of the transcript first" "$(grep -c '): here  <' "$APS/-x-repo/ap16.md")|$(grep -c '^goal: g$' "$APS/-x-repo/ap16.md")" "1|1"
apmut find bin/stk 's/^    RECORD="$stub"; .*$/&; return 1/;s/^            \[\[ "$RECORD" == \*\/_unindexed\/\* \]\] || return 0$/            :/'
apmoved ap1; ap note --session ap1 --kind past "after" >/dev/null; unset APSTK; eq "mutation AP1: without the search the note starts a second record" "$(apwhere ap1)" "-x-repo,$APW"
apmut merge helpers/merge.py 's/^    ep = next(iter.*$/    pass/'; apmoved ap1; apmerge ap1 "$APW" >/dev/null; unset APSTK; eq "mutation AP1: the same for merge" "$(apwhere ap1)" "-x-repo,$APW"
apmut scan bin/stk 's/^        \[\[ -f "$RECORD" \]\] || _find_record "$sid" "$encoded" || true$//'; apmoved ap1; eq "mutation AP1: without the search in scan the session is new again" "$(apscan ap1)" "new"; unset APSTK
apmut all helpers/close.py 's/^for path, created, fm, extracted, user_notes in records:$/for path, created, fm, extracted, user_notes in records[:1]:/'; aptwo ap8; ap close --session ap8 --status done --name n >/dev/null; unset APSTK; eq "mutation AP4: a close of one record leaves the other open" "$(apboth ap8)" "unknown::1 done:n:1 "
apmut path helpers/close.py '/^        fm\["project_path"\] = a.project_path$/d'; rm -rf "$APS"; rm "$AP/claude/projects/-x-repo/ap7.jsonl"; ap note --session ap7 --allow-unknown --kind intent "early" >/dev/null; aptr ap7 -x-repo /x/repo; ap close --session ap7 --status done >/dev/null; unset APSTK; eq "mutation AP3: the record of an early note stays without a path" "$(fmget "$APS/_unindexed/ap7.md" project_path)" ""
# AP5: one row in the index for a session with two records, and nothing hidden
apix(){ rm -rf "$AP/canon"; mkdir -p "$APC"; }
aprow(){ jq -c "select(.session_id==\"$1\")|$2" "$AP/canon/index.jsonl"; }
apix; aprec "$APC" -a ap20 unknown auto $'last_activity_at: "2026-12-05T08:00:00Z"\ntags: [t1, t2]\nname: ""\ngit_branch: b'; sedi 's/^## user_notes$/goal: the goal/' "$APC/-a/ap20.md"
aprec "$APC" -b ap20 done user $'last_activity_at: "2026-12-04T08:00:00Z"\ntags: [t2, t3]\nname: n'; aprec "$APC" -c ap21 active auto; mkdir -p "$AP/canon/other"; aprec "$AP/canon/other" -a ap20 active auto; sedi 's/^node: .*/node: other/' "$AP/canon/other/-a/ap20.md"
APO=$(ap index)
eq "index AP5: one row, the record whose status the user set" "$(aprow ap20 'select(.node=="testnode")|[.status,.name]')" '["done","n"]'
eq "index AP5: ... with what it lacks from the other, the items of both and the latest date" "$(aprow ap20 'select(.duplicates)|[.git_branch,.goal,(.tags|sort|join(" ")),.last_activity_at]')" '["b","the goal","t1 t2 t3","2026-12-05T08:00:00Z"]'
eq "index AP5: ... and the path of the one set aside" "$(aprow ap20 'select(.duplicates)|.duplicates')" '["testnode/-a/ap20.md"]'
if has "$APO" "testnode/ap20 has 2 records: the row is testnode/-b/ap20.md (done), not testnode/-a/ap20.md (unknown)" && has "$APO" "3 sessions"; then ok "index AP5: ... named on stderr too"; else ko "index AP5: $APO"; fi
eq "index AP5: control, no such field on the others, and the same id on another node is another session" "$(jq -s -c 'map(select(.duplicates|not)|.node+"/"+.session_id)|sort' "$AP/canon/index.jsonl")" '["other/ap20","testnode/ap21"]'
apix; aprec "$APC" -a ap22 active auto 'last_activity_at: "2026-12-04T08:00:00Z"'; aprec "$APC" -b ap22 paused auto 'last_activity_at: 2026-12-05T01:00:00+02:00'; aprec "$APC" -c ap22 unknown auto; ap index >/dev/null
eq "index AP5: without a status of the user, the last to work, compared as dates" "$(aprow ap22 '[.status,.last_activity_at,(.duplicates|join(","))]')" '["paused","2026-12-04T23:00:00Z","testnode/-a/ap22.md,testnode/-c/ap22.md"]'
# a tie: `close` gives both records one status and one date. The row is the last that a pass has read
apix; for APD in "-a 03 early" "-b 04 full"; do set -- $APD; aprec "$APC" "$1" ap25 done user "last_activity_at: \"2026-12-05T08:00:00Z\"
last_indexed_at: \"2026-12-$2T08:00:00Z\"
name: $3
name_source: auto"; sedi "s/^## user_notes\$/goal: $3/" "$APC/$1/ap25.md"; done; ap index >/dev/null
eq "index AP5: two records closed together, the last that was read" "$(aprow ap25 '[.goal,.name,.duplicates[0]]')" '["full","full","testnode/-a/ap25.md"]'
sedi 's/^name_source: .*/name_source: user/' "$APC/-a/ap25.md"; ap index >/dev/null; eq "index AP5: ... with the name of the user, if the other has it" "$(aprow ap25 '[.goal,.name,.name_source]')" '["full","early","user"]'
apix; aprec "$APC" -a ap26 done user 'name: shop-done'; aprec "$APC" -b ap26 branched user $'last_activity_at: "2026-12-05T08:00:00Z"\nname: shop-trunk'; ap index >/dev/null
eq "index AP5: a session that the user closed is not open for its older checkpoint" "$(aprow ap26 '[.status,.last_activity_at]')" '["done","2026-12-05T08:00:00Z"]'
# AP6: back to one record, as references/rehome.md says
aptwo ap23; ap publish >/dev/null; ap sync pull >/dev/null; rm "$APS/-x-repo/ap23.md" "$APC/-x-repo/ap23.md"; ap publish >/dev/null; ap sync pull >/dev/null
eq "index AP6: a record deleted in the staging and in the canon stays deleted" "$(apwhere ap23)|$(aprow ap23 '[.status,.duplicates]')" "$APW|[\"active\",null]"
apmut one bin/stk 's/^    records.setdefault((md.split(os.sep)\[-3\], os.path.basename(md)\[:-3\]), \[\])/    records.setdefault(md.split(os.sep)[-3:], [])/;s/records.setdefault(md.split(os.sep)\[-3:\], \[\])/records.setdefault((md.split(os.sep)[-3], os.path.basename(md)[:-3], md), [])/;s/^for (node, sid), found in/for (node, sid, _), found in/'
apix; aprec "$APC" -a ap24 unknown auto; aprec "$APC" -b ap24 done user; ap index >/dev/null; eq "mutation AP5: a row per record shows a closed session among the open ones" "$(aprow ap24 .status | LC_ALL=C sort | paste -sd, -)" '"done","unknown"'
apmut rule bin/stk 's/^    found.sort(key=lambda r: (r\[1\].get("status_source") == "user", .*$/    found.sort(key=lambda r: (/'; aprec "$APC" -a ap24 unknown auto 'last_activity_at: "2026-12-05T08:00:00Z"'; ap index >/dev/null; eq "mutation AP5: by date alone the close is hidden" "$(aprow ap24 .status)" '"unknown"'
apmut path5 bin/stk '/^        row\["duplicates"\] = rel\[1:\]$/d'; ap index >/dev/null; unset APSTK; eq "mutation AP5: without the field the other record is not found from the index" "$(aprow ap24 .duplicates)" "null"
echo "== AQ: a record out of the ordinary does not stop index, publish or the dashboards (issue 53) =="
# aq <sid> <frontmatter> [body]: that record next to a good one -> the exit codes of index, dashboard and triage, and
# in how many of the two views each record is. What index said is in AQO, the views in AQV
aq(){ local r="" v; apix; aprec "$APC" -a aqgood-1 active auto 'name: good'; printf -- "$2" > "$APC/-a/$1.md"; AQV=""; AQG=0; AQB=0
    AQO=$(ap index); r=$?; for v in "" --triage; do AQV=$(ap dashboard $v); r="$r $?"; if has "$AQV" aqgood-1; then AQG=$((AQG+1)); fi; if has "$AQV" "${1:0:8}"; then AQB=$((AQB+1)); fi; done; AQR="$r|$AQG $AQB"; }
AQE=$'---\n## extracted\n\n## user_notes\n'
aq 12345678 "---\nsession_id: 12345678\nnode: testnode\nstatus: active\n$AQE"; eq "odd record AQ1: an id made only of digits" "$AQR|$(aprow 12345678 '.session_id|type')" '0 0 0|2 2|"string"'
aq 00000017 "---\nsession_id: 00000017\nnode: testnode\nstatus: active\n$AQE"; eq "odd record AQ1: ... that YAML reads as octal is still the one of the file" "$AQR|$(jq -r .session_id "$AP/canon/index.jsonl" | LC_ALL=C sort | paste -sd, -)" '0 0 0|2 2|00000017,aqgood-1'
aq aqname-1 "---\nsession_id: aqname-1\nnode: testnode\nname: 0042\nstatus: active\n$AQE"; eq "odd record AQ2: a name made only of digits stays as it is written" "$AQR|$(aprow aqname-1 .name)" '0 0 0|2 2|"0042"'
aq aqproj-1 "---\nsession_id: aqproj-1\nnode: testnode\nproject: 2026\nstatus: active\n$AQE"; eq "odd record AQ2: the same for the project, which triage shows without a name" "$AQR|$(aprow aqproj-1 .project)" '0 0 0|2 2|"2026"'
aq aqnode-1 "---\nsession_id: aqnode-1\nstatus: active\n$AQE"; eq "odd record AQ3: no node, it comes from the path" "$AQR|$(aprow aqnode-1 .node)" '0 0 0|2 2|"testnode"'
aq aqnoid-1 "---\nnode:\nsession_id: null\nstatus: active\n$AQE"; eq "odd record AQ3: neither node nor id" "$AQR|$(aprow aqnoid-1 '[.node,.session_id]')" '0 0 0|2 2|["testnode","aqnoid-1"]'
aqskip(){ eq "odd record AQ4: $1: left out, and the rest is there" "$AQR|$(jq -r .session_id "$AP/canon/index.jsonl")" '0 0 0|2 0|aqgood-1'
    if has "$AQO" "skip $APC/-a/$2.md: "; then ok "odd record AQ4: ... and it is named"; else ko "odd record AQ4: $1 not named: $AQO"; fi; }
aq aqtext-1 "---\nonly a text\n$AQE"; aqskip "the frontmatter is a text" aqtext-1
aq aqnumb-1 "---\n42\n$AQE"; aqskip "the frontmatter is a number" aqnumb-1
aq aqlist-1 "---\n- a\n- b\n$AQE"; aqskip "the frontmatter is a list" aqlist-1
aq aqvoid-1 "---\n$AQE"; aqskip "the frontmatter is empty" aqvoid-1
aq aqopen-1 "---\nsession_id: aqopen-1\nnode: testnode\nstatus: active\n"; aqskip "no closing line" aqopen-1
aq aqnone-1 "## extracted\ngoal: g\n"; aqskip "no frontmatter" aqnone-1
apix; aprec "$APC" -a aqgood-1 active auto 'name: good'; eq "odd record AQ4: control, nothing is said about good records" "$(ap index)" "[stk] index.jsonl: 1 sessions -> $AP/canon/index.jsonl"
aprec "$APC" -b aqgood-1 done user; printf -- '---\n42\n---\n' > "$APC/-b/aqgood-1.md"; rm "$AP/canon/index.jsonl"; ap index >/dev/null; eq "odd record AQ4: of two records of a session, the good one is the row" "$(aprow aqgood-1 '[.status,.duplicates]')" '["active",null]'
for AQF in -0 -b; do rm -rf "$APC/-0" "$APC/-b"; mkdir "$APC/$AQF"; printf 'cut' > "$APC/$AQF/aqgood-1.md"; ap index >/dev/null; AQO=$(ap dashboard); eq "odd record AQ4: ... and the dashboard passes over the other ($AQF)" "$?|$(printf '%s\n' "$AQO" | grep -c aqgood-1)" "0|1"; done
aq aqdate-1 "---\nsession_id: aqdate-1\nlinks:\n- 2026-12-20: x\n$AQE"; aqskip "a date as a key, which JSON does not have" aqdate-1
aq aqhalf-1 "---\nsession_id: aqhalf-1\nname: \"\\\\ud83d\"\n$AQE"; aqskip "half a character" aqhalf-1
# the whole way from the staging
rm -rf "$APS" "$AP/canon" "$AP/local/base" "$AP/local/canon"; ap note --session 12345678 --allow-unknown --kind intent x >/dev/null; ap note --session aqgood-1 --allow-unknown --kind intent y >/dev/null; printf -- '---\n42\n---\n' > "$APS/_unindexed/aqnumb-1.md"
eq "odd record AQ5: note writes an id made only of digits as a text" "$($PY -c "import sys,yaml;print(type(yaml.safe_load(open(sys.argv[1]).read().split('---')[1])['session_id']).__name__)" "$APS/_unindexed/12345678.md")" "str"
AQO=$(ap publish); eq "odd record AQ5: publish goes on" "$?|$(jq -r .session_id "$AP/canon/index.jsonl" | LC_ALL=C sort | paste -sd, -)" "0|12345678,aqgood-1"
if has "$AQO" "aqnumb-1.md: the frontmatter is not"; then ok "odd record AQ5: ... and names the damaged one"; else ko "odd record AQ5: $AQO"; fi
apmut aqtext bin/stk 's/^        odd = \[k for k in texts .*$/        odd = []/'; aq aqname-1 "---\nsession_id: aqname-1\nnode: testnode\nname: 0042\nstatus: active\n$AQE"; eq "mutation AQ2: a number in the index stops both views" "${AQR%%|*}" "0 1 1"
apmut aqpath bin/stk 's/^            row\[k\] = row.get(k) or v$/            pass/'; aq aqnode-1 "---\nsession_id: aqnode-1\nstatus: active\n$AQE"; eq "mutation AQ3: without the node of the path the dashboard stops" "${AQR%%|*}" "0 1 0"
apmut aqdict bin/stk 's/^        if not isinstance(data, dict):$/        if False:/'; aq aqnumb-1 "---\n42\n$AQE"; unset APSTK; eq "mutation AQ4: without the check a number still does not stop index, but the reason is lost" "$(printf '%s' "$AQO" | grep -c 'not a list of')" "0"
echo "== AR: a transcript with a line cut short is read all the same (issue 58) =="
# arcut <sid> <where: end|middle>: a transcript of three lines and one that a write left half done
arcut(){ local f="$AP/claude/projects/-x-repo/$1.jsonl"; mkdir -p "$AP/claude/projects/-x-repo"
    printf '{"type":"user","cwd":"/x/repo","timestamp":"2026-12-20T10:00:00Z","uuid":"u1","forkedFrom":{"sessionId":"arparent"}}\n{"type":"custom-title","customTitle":"cut-title"}\n' > "$f"
    if [ "$2" = middle ]; then printf '{"type":"assist\n' >> "$f"; fi
    printf '{"type":"user","cwd":"/x/repo","timestamp":"2026-12-20T11:00:00Z","uuid":"u2"}\n' >> "$f"
    if [ "$2" = end ]; then printf '{"type":"assist' >> "$f"; fi; }
arrow(){ jq -c --arg s "$1" 'select(.session_id==$s)|[.last_uuid,.started_at,.last_activity_at,.forked_from,.custom_title,.n_events,.project_path]'; }
rm -rf "$APS" "$AP/canon" "$AP/claude/projects"; arcut arend end; arcut armid middle; arcut arwhole none
ARW='["u2","2026-12-20T10:00:00Z","2026-12-20T11:00:00Z","arparent","cut-title",3,"/x/repo"]'; ARO=$(ap scan --all); ARC=$?
eq "cut line AR1: control, a whole transcript" "$ARC|$(printf '%s\n' "$ARO" | arrow arwhole)" "0|$ARW"
eq "cut line AR1: scan has the session whose last line is half written" "$(printf '%s\n' "$ARO" | arrow arend)" "$ARW"
eq "cut line AR1: ... and the one with such a line in the middle" "$(printf '%s\n' "$ARO" | arrow armid)" "$ARW"
printf '\000\001 not a transcript\n' > "$AP/claude/projects/-x-repo/arjunk.jsonl"; ARO=$(ap scan --all); ARC=$?
if [ $ARC -eq 0 ] && has "$ARO" "scan: arjunk left out, its transcript cannot be read: $AP/claude/projects/-x-repo/arjunk.jsonl" && has "$ARO" '"session_id":"arwhole"'; then ok "cut line AR2: a file with no line to read is named, and scan goes on"; else ko "cut line AR2: rc=$ARC $ARO"; fi
rm "$AP/claude/projects/-x-repo/arjunk.jsonl"
if has "$(ap scan --all)" "left out"; then ko "cut line AR2: control, nothing to name and something named"; else ok "cut line AR2: control, the other transcripts are not named"; fi
for ARS in arend armid; do ap branch --register --session $ARS >/dev/null; eq "cut line AR3: branch --register has the parent and the title ($ARS)" "$(fmget_forked "$APS/-x-repo/$ARS.md")|$(fmget "$APS/-x-repo/$ARS.md" name)" "arparent|cut-title"; done
eq "cut line AR4: where --session has the folder and the parent" "$(ap where --session arend | jq -c '[.current.cwd,.current.forked_from]')" '["/x/repo","arparent"]'
apmut arscan bin/stk '/|| base=$(jq -Rrn --arg sid/d;s/^\(        base=$(jq -rn --arg sid "$sid" "$timeline" "$f" 2>\/dev\/null)\) \\$/\1 || base=""/'; eq "mutation AR1: without the second reading the session is lost" "$(ap scan --all 2>&1 | grep -v 'left out' | arrow arend)" ""; unset APSTK
echo "== AS: a session born from a fork gets the context, and its parent is found (issue 2) =="
ASX="$T/xdg-as"; mkdir -p "$ASX/session-tracker"; printf 'hook_ask_intent = on\nnaming_policy = warn\n' > "$ASX/session-tracker/config"
ashook(){ printf '{"session_id":"%s","source":"%s","cwd":"/x/repo"}' "$1" "$2" | APENV env -u STK_HOOK_ASK_INTENT -u STK_HOOK_PLACEMENT -u STK_HOOK_PRIMARY_CHECK -u STK_HOOK_TMUX_TAB -u STK_NAMING_POLICY XDG_CONFIG_HOME="$ASX" bash "${APSTK:-$STK}" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext // empty'; }
rm -rf "$APS" "$AP/canon" "$AP/claude/projects"; ASO=$(ashook asfork-1 fork)
if has "$ASO" "stk note --session asfork-1 --allow-unknown --kind intent" && has "$ASO" "/rename wip-" && has "$ASO" "stk branch --register --current"; then ok "fork AS1: the hook asks for the intent, proposes the name and registers the link"; else ko "fork AS1: $ASO"; fi
eq "fork AS1: the log says it" "$(tail -1 "$AP/local/hook.log" | cut -f2-)" "asfork-1	fork	inject:fork"
eq "fork AS1: the same text as on resume" "$ASO" "$(ashook asfork-1 resume)"
eq "fork AS1: control, compact is still skipped" "$(ashook asfork-1 compact)" ""
if has "$(ashook asfork-1 startup)" "--register"; then ko "fork AS1: a new session is asked to register a link"; else ok "fork AS1: control, nothing about a link at startup"; fi
ap note --session asparent --allow-unknown --kind intent "of the parent" >/dev/null; if has "$(ashook asfork-1 fork)" "stk note"; then ok "fork AS2: the intent of the parent is not the one of the child"; else ko "fork AS2: no request"; fi
ap note --session asfork-1 --allow-unknown --kind intent "mine" >/dev/null; ASO=$(ashook asfork-1 fork)
if has "$ASO" "stk branch --register --current" && ! has "$ASO" "stk note"; then ok "fork AS2: with its own intent only the link is asked"; else ko "fork AS2: with an intent: $ASO"; fi
# aslin <sid> <via of the last step, none: no such line> <parent> [grandparent]: the header line that Claude Code
# writes; with a grandparent the copied lines still carry its forkedFrom
aslin(){ local step='{"type":"claude_code_session","id":"%s","via":"%s"}' old="" mark=""; mkdir -p "$AP/claude/projects/-x-repo"
    if [ -n "${4:-}" ]; then old=$(printf "$step," "$4" branch); mark=$(printf ',"forkedFrom":{"sessionId":"%s"}' "$4"); fi
    { if [ "$2" != none ]; then printf "{\"type\":\"derived-from\",\"v\":1,\"sessionId\":\"%s\",\"sessions\":[%s$step,$step]}\n" "$1" "$old" "$3" compact "$3" "$2"; fi
    printf '{"type":"user","cwd":"/x/repo","timestamp":"2026-12-20T10:00:00Z","uuid":"u1"%s}\n' "$mark"
    printf "{\"type\":\"derived-from\",\"v\":1,\"sessionId\":\"%s\",\"sessions\":[$step,$step]}\n" "$1" "$1" fork "$1" compact; } > "$AP/claude/projects/-x-repo/$1.jsonl"; }
asparent(){ ap branch --register --session "$1" >/dev/null; local md="$APS/-x-repo/$1.md"; printf '%s %s %s' "$(if [ -f "$md" ]; then fmget_forked "$md"; else echo none; fi)" "$(ap scan --all | jq -r --arg s "$1" 'select(.session_id==$s)|.forked_from')" "$(ap where --session "$1" | jq -r .current.forked_from)"; }
aslin aschild fork asp1; eq "fork AS3: --fork-session, without forkedFrom: register, scan and where find the parent" "$(asparent aschild)" "asp1 asp1 asp1"
aslin asbranch branch asp1; eq "fork AS3: the same line after /branch" "$(asparent asbranch)" "asp1 asp1 asp1"
aslin asgrand fork asp2 asp1; eq "fork AS3: the fork of a fork is the child of its own parent" "$(asparent asgrand)" "asp2 asp2 asp2"
aslin asold none "" asp1; eq "fork AS3: an older transcript, with forkedFrom only" "$(asparent asold)" "asp1 asp1 asp1"
aslin asplain subprocess asp1; eq "fork AS3: control, a session that another one started or compacted is not a fork" "$(asparent asplain)" "none null null"
aslin asodd none "" asp1; sedi 's/"forkedFrom":{[^}]*}/"forkedFrom":"asp1"/' "$AP/claude/projects/-x-repo/asodd.jsonl"; eq "fork AS4: a forkedFrom of another shape is not a parent, and does not hide the session" "$(asparent asodd)" "none null null"
apmut ashook bin/stk 's/(startup|resume|clear|fork)/(startup|resume|clear)/'; eq "mutation AS1: without fork in the list the hook says nothing" "$(ashook asfork-9 fork)" ""
apmut asline bin/stk 's/^    (\[\.sessions\[\].*$/    null else null end;'"'"'/'; rm -rf "$APS"; eq "mutation AS3: without the line the child is not a branch, and the grandchild has the wrong parent" "$(asparent aschild)|$(asparent asgrand)" "none null null|asp1 asp1 asp1"; unset APSTK
echo "== AT: two hygiene --apply at once (issue 64) =="
# the race made certain: this run lists the stubs while the lock is taken, and one of them goes before it is let in
athyg(){ local i; rm -rf "$APS"; mkdir -p "$APS/-at"; for i in 1 2 3; do printf -- '---\nsession_id: at%s\nstatus: unknown\n---\n## extracted\n\n## user_notes\n' $i > "$APS/-at/at$i.md"; done
    rm -f "$AP/at-held" "$AP/at-out"; ( python3 -ISc 'import fcntl,os,sys,time
f=open(sys.argv[1],"a"); fcntl.flock(f,fcntl.LOCK_EX); open(sys.argv[2],"w").close(); end=time.monotonic()+60
while not (os.path.exists(sys.argv[3]) and "at1.md" in open(sys.argv[3]).read()) and time.monotonic()<end: time.sleep(0.02)
os.remove(sys.argv[4])' "$AP/local/shard.lock" "$AP/at-held" "$AP/at-out" "$APS/-at/at1.md" ) & while [ ! -e "$AP/at-held" ] && kill -0 $! 2>/dev/null; do sleep 0.02; done
    PYTHONUNBUFFERED=1 STK_LOCK_WAIT=60 ap hygiene --apply > "$AP/at-out"; ATR=$?; wait; ATO=$(cat "$AP/at-out"); }
athyg; eq "hygiene AT1: a stub that is already gone does not stop it, the others are removed" "$ATR|$(ls "$APS/-at" | wc -l | tr -d ' ')" "0|0"
eq "hygiene AT1: ... and it is reported, once" "$(printf '%s\n' "$ATO" | grep -A1 'at1.md' | tail -1)|$(printf '%s\n' "$ATO" | grep -c 'already removed')" "    already removed meanwhile|1"
apmut athyg helpers/hygiene.py 's/^        except FileNotFoundError:.*$/        except ZeroDivisionError:/'; athyg; unset APSTK
if [ "$ATR" -eq 1 ] && has "$ATO" FileNotFoundError && [ -e "$APS/-at/at3.md" ]; then ok "mutation AT1: without it the run ends there, with a traceback"; else ko "mutation AT1: rc=$ATR $ATO"; fi
echo "== AU: a value that is not a list, in a field of lists (issue 70) =="
# au <frontmatter lines>: the exit code of where for another folder, and the lists of that record in the index
au(){ apix; aprec "$APC" -a augood active auto 'tags: [ops]'; aprec "$APC" -p auodd active auto "$1"; ap index >/dev/null; AUO=$(ap where --cwd /y --node testnode); AUR="$?|$(aprow auodd '[.tags,.links,.children,.pilots,.piloted_by]')"; }
au 'tags: 5'; eq "odd list AU1: a number is one tag, and where answers for every folder" "$AUR" '0|[["5"],null,null,null,null]'
au 'tags: ops'; eq "odd list AU1: a text is one tag, not its letters" "$AUR" '0|[["ops"],null,null,null,null]'
au 'tags: 007'; eq "odd list AU1: ... as it is written" "$AUR" '0|[["007"],null,null,null,null]'
au $'links: https://x/1\nchildren: {node: n, session_id: c}\npilots: 1\npiloted_by: true'; eq "odd list AU2: the same for the other lists" "$AUR" '0|[null,["https://x/1"],[{"node":"n","session_id":"c"}],["1"],["true"]]'
au $'links:\n  2026-12-20: x'; eq "odd list AU2: ... and for a map with a date as a key, which up to 2.4.0 left the record out" "$AUR" '0|[null,[{"2026-12-20":"x"}],null,null,null]'
au $'tags: [2026, a]\nlinks: []\nchildren:\npilots: null'; eq "odd list AU2: control, a list stays as it is, and so does no value" "$AUR" '0|[[2026,"a"],[],null,null,null]'
apix; aprec "$APC" -a auodd done user 'tags: 5'; aprec "$APC" -b auodd active auto 'tags: [t]'; ap index >/dev/null; eq "odd list AU3: of two records of a session, the row has the tags of both" "$(aprow auodd .tags)" '["5","t"]'
apmut aulist bin/stk 's/^        single = \[k for k in lists .*$/        single = []/'; au 'tags: 5'; unset APSTK; eq "mutation AU1: without it one record stops where for every folder" "$AUR|$(printf '%s' "$AUO" | grep -c "TypeError: 'int' object is not iterable")" "1|[5,null,null,null,null]|1"
echo "== AV: a line cut short in the event log hides no other event (issue 69) =="
# avlog <printf format of the damage>: a log with one event, then that; then a new intent. In AVH what the hook asks for
# (an intent, or only the link), in AVW the folder that where finds by the words of the intent
avlog(){ rm -rf "$APS" "$AP/claude/projects"; mkdir -p "$APS"; printf '{"ts":"2026-12-20T09:00:00Z","event":"note","session_id":"other","kind":"intent","text":"x"}\n'"$1" > "$APS/events.jsonl"
    ap note --session avsid --allow-unknown --kind intent "about the checkout" >/dev/null; avread; }
avread(){ local o; o=$(ashook avsid resume); AVH=asks; if ! has "$o" "stk note" && has "$o" "--register"; then AVH=has; fi; AVW=$(ap where --session avsid --cwd / --node testnode | jq -r '.candidates[0].project_path' 2>/dev/null); }
apix; aprec "$APC" -s avshop active user 'name: shop-checkout-fix'; ap index >/dev/null
avlog ''; eq "cut event AV1: control, a whole log" "$AVH $AVW" "has /x"
avlog '{"ts":"2026-12-20T10:00:00Z","eve\n'; eq "cut event AV1: hook and where see the event after a line cut short" "$AVH $AVW" "has /x"
avlog '{"ts":"2026-12-20T10:00:00Z","session_id":"avsid","te\n'; eq "cut event AV1: ... also when that line is of the same session" "$AVH $AVW" "has /x"
avlog '{"ts":"2026-12-20T10:00:00Z","text":"caff\303\n42\n[1]\n"avsid"\n\000\000\n'; eq "cut event AV1: ... inside a character, and after lines that are not events" "$AVH $AVW" "has /x"
avlog '{"ts":"2026-12-20T10:00:00Z","eve'; eq "cut event AV2: without an end of line, as a crash leaves it, the next event starts a line of its own" "$AVH $AVW|$(wc -l < "$APS/events.jsonl" | tr -d ' ')" "has /x|3"
avlog '{"ts":"2026-12-20T10:00:00Z","te\000\000'; eq "cut event AV2: ... and with the zeros of a power cut" "$AVH $AVW" "has /x"
if has "$(ashook avsid-2 startup)" "stk note --session avsid-2"; then ok "cut event AV1: control, a session without an intent is asked for it"; else ko "cut event AV1: control, nothing asked"; fi
if has "$(ashook avsi startup)" "stk note --session avsi "; then ok "cut event AV1: control, an id that begins another one has not its intent"; else ko "cut event AV1: control, the intent of another session counts"; fi
# every writer of the log, after a line without its end
avlast(){ printf '{"ts":"20' >> "$APS/events.jsonl"; "$@" >/dev/null; tail -1 "$APS/events.jsonl" | jq -c '[.event,.to // .rel]' 2>&1; }
eq "cut event AV3: close" "$(avlast ap close --session avsid --status done)" '["status_change","done"]'
eq "cut event AV3: branch" "$(avlast ap branch --session avsid --name t --child c)" '["status_change","branched"]'
eq "cut event AV3: link" "$(avlast ap link --pilot avsid --piloted other:avpil)" '["link","pilots"]'
avmerge(){ printf '{"session_id":"avsid","encoded_project":"-m","project":"w","project_path":"/x/w","last_activity_at":"2026-12-01T08:00:00Z","last_uuid":"u2","n_events":1}\n' > "$AP/local/manifest.jsonl"
    printf '{"session_id":"avsid","goal":"g","summary":"s","open":[],"proposed_status":"active","pilot_candidates":["avnode"]}\n' > "$AP/dg.jsonl"; STK_REMOTE_ALIASES=avnode APENV $PY "$H/merge.py" "$AP/dg.jsonl" 2>&1; }
printf '{"te":"\303\n42\n' >> "$APS/events.jsonl"; ap link --pilot avsid --piloted other:avpil2 >/dev/null
eq "cut event AV3: merge" "$(avlast avmerge)" '["link","pilots"]'
eq "cut event AV4: merge has the links on both sides of a damaged line" "$(ahf "$(find "$APS" -name avsid.md)" pilots '[.[].session_id]')" '[null,"avpil","avpil2"]'
apmut avread bin/stk "s/jq -Rc --arg s \"\$1\" 'fromjson? | objects | /jq -c --arg s \"\$1\" '/"; avlog '{"ts":"2026-12-20T10:00:00Z","session_id":"avsid","te\n'; eq "mutation AV1: read as one stream, the line hides the event" "$AVH $AVW" "asks "
apmut avend bin/stk 's/^_end_log() {.*$/_end_log() { :; }/'; avlog '{"ts":"2026-12-20T10:00:00Z","eve'; unset APSTK; eq "mutation AV2: without the end of line the next event is lost" "$AVH $AVW" "asks "
echo "== AW: every subcommand answers --help, and refuses an argument it does not know (issue 56) =="
# the subcommands are those of the dispatch, whatever they are; the environment is one where nothing works: a config that
# cannot be read, relative paths, an ssh that says it was called
AWD="$T/aw"; mkdir -p "$AWD/bin" "$AWD/cwd" "$AWD/x/session-tracker/config"; printf '#!/bin/sh\necho called >> "%s"\n' "$AWD/ssh.log" > "$AWD/bin/ssh"; chmod +x "$AWD/bin/ssh"
AWC=$(sed -n '/^# ---- dispatch/,$p' "$STK" | sed -n 's/^    \([a-z-]*\)) *cmd_[a-z_]* .*/\1/p')
awh(){ (cd "$AWD/cwd" && env -u HOME PATH="$AWD/bin:$PATH" STK_LOCAL=rel STK_CANON_MODE=bogus STK_CANON_PATH=rel XDG_CONFIG_HOME="$AWD/x" CLAUDE_CODE_SESSION_ID= bash "${APSTK:-$STK}" "$@" 2>&1 </dev/null); }
eq "help AW1: the list of the subcommands is there" "$(printf '%s\n' "$AWC" | grep -cxE 'scan|index|close|hook|repo-status|shim')" "6"
AWB=""; for c in $AWC; do AWO=$(awh "$c" --help); AWR=$?
    case "$AWR$AWO" in "0  $c "*) ;; *) AWB="$AWB $c:$AWR";; esac
    if [ "$AWO" != "$(awh "$c" -h)" ] || [ "$AWO" != "$(awh -u alias "$c" --help)" ] || [ "$AWO" != "$(awh "$c" --current x --help)" ]; then AWB="$AWB $c:differs"; fi; done
eq "help AW1: each one answers with its own lines and exit 0, with -h, with -u and after other arguments too" "$AWB" ""
eq "help AW1: ... the lines of the usage, all of them, once" "$(for c in $AWC; do awh "$c" --help; done | LC_ALL=C sort | cksum)" "$(awh -h | sed -n '/^Subcommands:/,/^$/p' | sed '1d;$d' | LC_ALL=C sort | cksum)"
eq "help AW1: ... and nothing is written" "$(find "$AWD/cwd" | wc -l | tr -d ' ')" "1"
if has "$(awh scan)" "stk: "; then ok "help AW1: control, without --help that environment stops them"; else ko "help AW1: control: $(awh scan)"; fi
awn(){ rm -f "$AWD/ssh.log"; PATH="$AWD/bin:$PATH" ap -u alias publish "$@" >/dev/null 2>&1; if [ -e "$AWD/ssh.log" ]; then echo ssh; else echo none; fi; }
eq "help AW1: with -u the network is not used; control, without --help it is" "$(awn --help)|$(awn)" "none|ssh"
awcl(){ { sleep 0.3; ap index --help; echo $? > "$AWD/rc"; } 2>/dev/null | true; cat "$AWD/rc"; }   # the reader is gone when the help writes
eq "help AW1: a reader that closes at once does not make it go on with the command" "$(awcl)" "0"
AWO=$(ap foo --help); eq "help AW1: control, an unknown subcommand has no help" "$?|$(printf '%s' "$AWO" | grep -c "unknown command 'foo'")" "1|1"
rm -rf "$APS" "$AP/canon"; ap note --session awsid --allow-unknown --kind intent x >/dev/null; ap close --session awsid --status done --rationale --help >/dev/null
eq "help AW2: the value of a flag is not a request for help" "$(fmget "$APS/_unindexed/awsid.md" status)|$(tail -1 "$APS/events.jsonl" | jq -r .rationale)" "done|--help"
eq "help AW2: every flag with a value is written the way the help looks for" "$(grep -n 'shift 2' "$STK" | grep -cvE '^[0-9]+: +(-u\|)?--[a-z-]+\) +require_arg ')" "0"
# awno <args>: refused with exit 1, one line that names the argument, and no index written
awno(){ rm -rf "$AP/canon"; mkdir -p "$APC"; local o r; o=$(ap "$@"); r=$?; eq "unknown argument AW3: stk $*" "$r|$(printf '%s\n' "$o" | wc -l | tr -d ' ')|$(printf '%s' "$o" | grep -c "^stk: $1: .*'.*bogus")|$(find "$AP/canon" -type f | wc -l | tr -d ' ')" "1|1|1|0"; }
awno index --bogus; awno index bogus; awno dashboard --bogus; awno dashboard --triage bogus; awno sync pull --bogus; awno scan bogus; awno repo-status / bogus; awno publish --bogus; awno note --session awsid --kind past one bogus
ap index >/dev/null; eq "unknown argument AW3: control, index alone and dashboard --triage run" "$(ap index | grep -c sessions)|$(ap dashboard --triage | grep -c TRIAGE)" "1|1"
apmut awval bin/stk 's/^            \[\[ "$prev" =~ .* || return 0$/            return 0/'; rm -rf "$APS"; ap note --session awsid --allow-unknown --kind intent x >/dev/null; ap close --session awsid --status done --rationale --help >/dev/null; eq "mutation AW2: without the look at the flag before, a close is lost" "$(fmget "$APS/_unindexed/awsid.md" status)" "unknown"
apmut awask bin/stk '/^if _help_asked /d'; eq "mutation AW1: without the question the config stops the help" "$(awh index --help | grep -c 'regenerates')" "0"
apmut awcls bin/stk 's/ || \[\[ \$? -ne 1 \]\]; }; then exit 0/; }; then exit 0/'; eq "mutation AW1: without the look at the status it goes on" "$(awcl | grep -c '^0$')" "0"
apmut awidx bin/stk "/|| die \"index: unknown argument/d"; rm -rf "$AP/canon"; ap index --bogus >/dev/null; eq "mutation AW3: without the check a typo writes the index" "$(ls "$AP/canon")" "index.jsonl"; unset APSTK
echo "== AX: a forked session does not count the calls of its parent (issue 68) =="
AXP="$T/ax/projects"; AXS="$T/ax/shard/-x"
# axfix: the transcripts, with ahl and ahc of AH, and a record of each. The copied calls are of 08:00, the others of 10:00
axder(){ printf '{"type":"derived-from","sessionId":"%s","sessions":[{"id":"%s","via":"compact"},{"id":"%s","via":"%s"}]}\n' "$1" "$2" "$2" "$3"; }
axold(){ ahl "$1" 100 "${2:-}" 2026-12-01T08:00:00.000Z; }
axfix(){ rm -rf "$T/ax"; mkdir -p "$AXP/-a" "$AXP/-b" "$AXS"; local m='{"forkedFrom":{"sessionId":"axpar"}}' s='{"sessionId":"axpar"}'
    mkdir -p "$AXP/-a/axpar/subagents" "$AXP/-b/axbra/subagents"
    { axold r1; ahl r3 30; } > "$AXP/-a/axpar.jsonl"; axold s1 "$s" > "$AXP/-a/axpar/subagents/agent-1.jsonl"
    { axder axfor axpar fork; axold r1; ahl r2 7; ahc 1000 1796112000000; } > "$AXP/-b/axfor.jsonl"                     # cost from 08:00, the start of the parent
    { axder axnew axpar fork; axold r1; ahl r2 7; ahc 1000; } > "$AXP/-b/axnew.jsonl"                                   # cost from 09:00, its own
    { axder axgon axlost fork; axold r1; ahl r2 7; ahc 1000 1796112000000; } > "$AXP/-b/axgon.jsonl"                    # the parent has no transcript any more
    { axold r1 "$m"; ahl r2 7; ahc 1000; } > "$AXP/-b/axbra.jsonl"; axold s1 "$s" > "$AXP/-b/axbra/subagents/agent-1.jsonl"; ahl s2 5 '{"sessionId":"axbra"}' > "$AXP/-b/axbra/subagents/agent-2.jsonl"
    { axder axgra axbra fork; axold r1 "$m"; ahl r2 7; ahl r4 9; } > "$AXP/-b/axgra.jsonl"                              # the fork of a fork: the mark names the first one
    { axder axnon axpar fork; axold r1; } > "$AXP/-b/axnon.jsonl"                                                       # no call of its own
    { axder axsub axpar subprocess; axold r1; printf '{"type":"user","message":{"content":"a \\"forkedFrom\\":{ in a text"}}\n'; } > "$AXP/-b/axsub.jsonl"   # started by another session: not a fork
    for f in "$AXP"/*/*.jsonl; do f=$(basename "$f" .jsonl); printf -- '---\nsession_id: %s\nstatus: done\n---\n## extracted\n\n## user_notes\n' "$f" > "$AXS/$f.md"; done; }
axrun(){ $PY "${1:-$H}/usage.py" --shard "$T/ax/shard" --projects "$AXP" 2>&1; }
axu(){ ahu "$1" "$AXS" '[.source,.parent_calls,.by_model["model-a"].output,.subagents.output,.cost_state.coverage]'; }
axfix; AXO=$(axrun)
eq "fork usage AX1: --fork-session: the calls that the parent has too are left out" "$(axu axnew)" '["transcript","excluded",7,null,"complete"]'
eq "fork usage AX1: ... and a cost that goes on from the one of the parent says so" "$(axu axfor)" '["transcript","excluded",7,null,"includes-parent"]'
eq "fork usage AX2: without the transcript of the parent the counts say that they hold its calls" "$(axu axgon)" '["transcript","included",107,null,"includes-parent"]'
eq "fork usage AX3: /branch: the copied subagent files are left out too" "$(axu axbra)" '["transcript","excluded",12,5,"complete"]'
eq "fork usage AX4: the fork of a fork leaves out the calls of both" "$(axu axgra)" '["transcript","excluded",9,null,"absent"]'
eq "fork usage AX5: a fork without a call of its own" "$(axu axnon)" '["no-requests","excluded",null,null,"absent"]'
eq "fork usage AX6: control, the parent and a session that another one started" "$(axu axpar)$(axu axsub)" '["transcript",null,230,100,"absent"]["transcript",null,100,null,"absent"]'
# a record measured before: with counts, after the last write of the transcript, and without the later fields
axbefore(){ local f; for f in "$AXS"/*.md; do printf -- '---\nsession_id: x\nstatus: done\nusage:\n  source: transcript\n  by_model:\n    model-a: {input: 1, output: 555, cache_read: 3, cache_write: 4}\n  cost_state: {coverage: absent}\n  measured_at: "2030-01-01T00:00:00Z"\n---\n## extracted\n\n## user_notes\n' > "$f"; done; }
axout(){ local s; for s in axnew axbra axnon axpar axsub; do ahu $s "$AXS" '.by_model["model-a"].output'; done | paste -sd' ' -; }
axbefore; AXO=$(axrun); eq "fork usage AX7: a record measured by an older version is measured again, that of a fork too; outside the forks what it had more stays" "$(axout)" "7 12 null 555 555"
eq "fork usage AX7: ... once" "$(printf '%s' "$AXO" | grep -c ' 8 records updated')|$(axrun)" "1|[stk] usage: 0 records updated"
rm "$AXP/-a/axpar.jsonl"; printf '{"type":"user"}\n' >> "$AXP/-b/axnew.jsonl"; touch -t 203101010000 "$AXP/-b/axnew.jsonl"; axrun >/dev/null; eq "fork usage AX2: ... also when that transcript goes away later" "$(ahu axnew "$AXS" '[.parent_calls,.by_model["model-a"].output,.cost_state.coverage]')" '["excluded",7,"partial"]'
# a fork whose transcript is cut after the measure, or is of a format not known, measured now or before
axcut(){ { axder "$1" axpar fork; printf '%s\n' "${2:-}"; } > "$AXP/-b/$1.jsonl"; touch -t 203101010000 "$AXP/-b/$1.jsonl"; }
AXK='{"type":"assistant","requestId":"r9","message":{"model":"model-a"}}'
axfix; axrun >/dev/null; axcut axnew; AXO=$(axrun); eq "fork usage AX8: counts that are its own outlive its transcript, and it says so" "$(ahu axnew "$AXS" '[.parent_calls,.by_model["model-a"].output]')|$(printf '%s' "$AXO" | grep -c 'earlier token counts kept')" '["excluded",7]|1'
axfix; axbefore; axcut axnew "$AXK"; axrun >/dev/null; eq "fork usage AX8: counts of before that cannot be measured again may hold the calls of the parent" "$(ahu axnew "$AXS" '[.source,.parent_calls,.by_model["model-a"].output]')" '["transcript","included",555]'
# axmut <name> <python text> <replacement>: a copy of the helpers with that change, run on a new set
axmut(){ rm -rf "$T/axm"; mkdir "$T/axm"; cp "$H"/*.py "$T/axm/"; python3 - "$T/axm/usage.py" "$1" "$2" <<'EOF'
import sys; p, old, new = sys.argv[1:]; s = open(p).read(); assert s.count(old) == 1, f"{old}: {s.count(old)}"; open(p, "w").write(s.replace(old, new))
EOF
    if cmp -s "$H/usage.py" "$T/axm/usage.py"; then ko "mutation AX: '$1' changed nothing"; fi
    axfix; [ -z "${3:-}" ] || axbefore; axrun "$T/axm" >/dev/null; }
axmut 'if parent and parent not in marked:' 'if False:'; eq "mutation AX1: without the look at the parent its calls count" "$(axu axnew | jq -c '.[2]')|$(axu axpar | jq -c '.[2]')" "107|230"
axmut 'if p != path and (d.get("sessionId") or sid) != sid:' 'if False:'; eq "mutation AX3: without the look at the session of the line the parent's subagents count" "$(axu axbra | jq -c '.[2]')|$(axu axnew | jq -c '.[2]')" "112|7"
axmut 'any(epoch(t) >= start for t in copied if t)' 'False'; eq "mutation AX1: without the dates of the copies the cost looks complete" "$(axu axfor | jq -c '.[4]')|$(axu axnew | jq -c '.[4]')" '"complete"|"complete"'
axmut 'mixed = theirs is None and bool(req)' 'mixed = False'; eq "mutation AX2: without it the counts lie in silence" "$(axu axgon | jq -c '.[1:3]')" '["excluded",107]'
axmut ' or ("by_model" in usage and "by_hour" not in usage)' '' before; eq "mutation AX7: without it an old record stays as it is" "$(axout)" "555 555 555 555 555"
axmut ' and old.get("parent_calls") != "excluded"' ''; axcut axnew; axrun "$T/axm" >/dev/null; eq "mutation AX8: without it the counts of the fork go away" "$(ahu axnew "$AXS" '[.source,.by_model]')" '["no-requests",null]'
axmut ' and not none' '' before; eq "mutation AX5: without it the counts of the parent stay" "$(axout)" "7 12 555 555 555"
echo "== AY: a value that is not a list, for who writes the record (issue 72) =="
# ay <frontmatter line>: a record of the staging with that line, for the command that follows
ay(){ rm -rf "$APS" "$AP/canon" "$AP/local/canon" "$AP/local/base" "$AP/claude/projects"; aprec "$APS" -p ayodd active auto "$1"; }
ayf(){ ahf "$APS/-p/ayodd.md" "$1"; }
ay 'tags: ops'; ap close --session ayodd --status done --add-tag x >/dev/null; eq "odd list AY1: close adds a tag to the one there is, not to its letters" "$(ayf status)|$(ayf tags)" '"done"|["ops","x"]'
ay 'tags: 5'; ap close --session ayodd --status done --add-tag x >/dev/null; eq "odd list AY1: ... a number does not stop it" "$(ayf status)|$(ayf tags)" '"done"|["5","x"]'
ay 'tags: 007'; ap close --session ayodd --status done >/dev/null; eq "odd list AY1: ... and stays as it is written, with no tag to add" "$(ayf tags)" '["007"]'
ay 'tags: ""'; ap close --session ayodd --status done --add-tag x >/dev/null; eq "odd list AY1: ... an empty text is no tag" "$(ayf tags)" '["x"]'
ay 'links: https://x/1'; ap close --session ayodd --status done --add-link https://x/2 >/dev/null; eq "odd list AY1: the same for the links" "$(ayf links)" '["https://x/1","https://x/2"]'
ay 'tags: [2026, a]'; ap close --session ayodd --status done --add-tag x >/dev/null; eq "odd list AY1: control, a list stays as it is" "$(ayf tags)" '[2026,"a","x"]'
ay 'pilots: {node: n, session_id: null}'; ap close --session ayodd --status done >/dev/null; eq "odd list AY1: ... and one pilot is a list of one, whose missing id stays missing" "$(ayf pilots)" '[{"node":"n","session_id":null}]'
ay 'tags: ops'; ap branch --session ayodd --add-tag x >/dev/null; eq "odd list AY2: branch" "$(ayf status)|$(ayf tags)" '"branched"|["ops","x"]'
ay $'tags: ops\nlinks: https://x/1'; apmerge ayodd -p >/dev/null; eq "odd list AY3: the merge of a pass" "$(ayf last_indexed_uuid)|$(ayf tags)|$(ayf links)" '"u2"|["ops"]|["https://x/1"]'
ay 'tags: ops'; aprec "$APC" -p ayodd active auto 'tags: [a]'; ap sync pull >/dev/null; eq "odd list AY4: the merge with the canon" "$(ayf tags | jq -c sort)" '["a","ops"]'
apmut ayread helpers/config.py 's/^    single = \[k for k in LIST_FIELDS .*$/    single = []/'; ay 'tags: ops'; ap close --session ayodd --status done --add-tag x >/dev/null; eq "mutation AY1: without it close writes the letters" "$(ayf tags)" '["o","p","s","x"]'
ay 'tags: 5'; ap close --session ayodd --status done >/dev/null; unset APSTK; eq "mutation AY1: ... and a number stops it" "$(ayf status)" '"active"'
echo "== AZ: a value that is one word starting with a dash reaches the helper as a value (issue 74) =="
# az: a session with a transcript and no record, for the command that follows; azf <field>
az(){ rm -rf "$APS" "$AP/canon" "$AP/local/canon"; aptr azsid -p /x; }
azf(){ ahf "$APS/-p/azsid.md" "$1"; }
az; ap close --session azsid --status done --summary "-fix" --add-tag --force --add-tag -t --add-link -l --distill-target -d --class distill >/dev/null
eq "dash AZ1: close" "$(azf status)|$(azf tags)|$(azf links)|$(azf distill_target)|$(grep '^summary:' "$APS/-p/azsid.md")" '"done"|["--force","-t"]|["-l"]|"-d"|summary: -fix'
az; ap close --session azsid --status done --name "-fix" >/dev/null; eq "dash AZ1: ... and its --name, with naming_policy=off" "$(azf status)|$(azf name)" '"done"|"-fix"'
az; AZO=$(APENV env STK_NAMING_POLICY=warn bash "$STK" close --session azsid --status done --name "-fix" 2>&1); AZR=$?
if [ "$AZR" -ne 0 ] && has "$AZO" "refused:" && has "$AZO" "A record invariant" && [ ! -e "$APS/-p/azsid.md" ]; then ok "dash AZ1: the guard on the name reads it, and refuses it for its characters"; else ko "dash AZ1: guard: rc=$AZR $AZO"; fi
az; ap branch --session azsid --name "-fix" --add-tag -t >/dev/null; eq "dash AZ2: branch" "$(azf status)|$(azf name)|$(azf tags)" '"branched"|"-fix"|["-t"]'
# aztitle <title>: a child of azpar with that title, registered
aztitle(){ az; printf '{"type":"user","cwd":"/x","timestamp":"2026-12-01T08:00:00Z","uuid":"u1","forkedFrom":{"sessionId":"azpar"}}\n{"type":"custom-title","customTitle":"%s","sessionId":"azsid"}\n' "$1" > "$AP/claude/projects/-p/azsid.jsonl"; ap branch --register --session azsid >/dev/null; }
azreg(){ if [ -e "$APS/-p/azsid.md" ]; then echo "$(azf name)|$(azf forked_from | jq -r .session_id)"; else echo "no record"; fi; }
aztitle "-fix"; eq "dash AZ3: branch --register, with a title that is such a word" "$(azreg)" '"-fix"|azpar'
aztitle "--node"; eq "dash AZ3: ... or the name of an option" "$(azreg)" '"--node"|azpar'
az; mkdir -p "$APC"; ap index >/dev/null; eq "dash AZ4: where takes such an intent" "$(ap where --cwd /x --intent "-fix" | jq -r .verdict)" "$(ap where --cwd /x --intent "fix" | jq -r .verdict)"
apmut azold bin/stk 's/="\$title"/ "$title"/;s/="\$summary"/ "$summary"/'; aztitle "-fix"; eq "mutation AZ3: as a word of its own the title loses the link with the parent" "$(azreg)" "no record"
az; AZO=$(ap close --session azsid --status done --summary "-fix"); unset APSTK; if has "$AZO" "argument --summary: expected one argument" && [ ! -e "$APS/-p/azsid.md" ]; then ok "mutation AZ1: ... and a summary leaves the session open"; else ko "mutation AZ1: $AZO"; fi
echo "== BA: doctor says which open sessions are about to lose their transcript (issue 50) =="
BA="$T/b[a]"; BAH="$BA/home"; BAS="$BA/local/shard/-b"; mkdir -p "$BAH" "$BA/work/.claude"
# bas <sid> <status> <days since the last write> <entrypoints, comma separated> <open: line, or - for a record that no pass has read> [note]
bas(){ mkdir -p "$BAS" "$BAH/projects/-b"; printf -- '---\nsession_id: %s\nnode: testnode\nstatus: %s\n---\n## extracted\n%s\n\n## user_notes\n%s\n' "$1" "$2" "$([ "$5" = - ] || printf 'goal: g\nopen:%s\ndecisions: []' "$5")" "${6:-}" > "$BAS/$1.md"
    python3 -c 'import json,os,sys,time
p, days, points = sys.argv[1], float(sys.argv[2]), sys.argv[3].split(",")
with open(p, "w") as fh:
    fh.write("{\"type\":\"summary\"}\n" + "".join(json.dumps({"type": "user", "timestamp": "2026-01-01T00:00:00Z", "entrypoint": e, "x": "\"entrypoint\""}) + "\n" for e in points) + "{\"entrypoint\":\"cut")
t = time.time() - days * 86400; os.utime(p, (t, t))' "$BAH/projects/-b/$1.jsonl" "$3" "$4"; }
# bacopy <folder>: stk with the managed settings in a folder of the test, not the ones of this machine
bacopy(){ rm -rf "$BA/$1"; mkdir -p "$BA/$1/bin"; cp "$STK" "$BA/$1/bin/"; cp -R "$H" "$BA/$1/helpers"; printf '\nMANAGED_DIR = os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "..", "managed")\n' > "$BA/line"
    awk -v f="$BA/line" '/^NOTICE_DAYS = /{while ((getline l < f) > 0) print l} {print}' "$H/limits.py" > "$BA/$1/helpers/limits.py"; BASTK="$BA/$1/bin/stk"; }
bacopy r
# ba [user settings] [project settings]: the line about the transcripts; bal: how many it warns about, and which
ba(){ rm -f "$BAH/settings.json" "$BA/work/.claude/settings.json"; [ -z "${1:-}" ] || printf '%s' "$1" > "$BAH/settings.json"; [ -z "${2:-}" ] || printf '%s' "$2" > "$BA/work/.claude/settings.json"
    (cd "$BA/work" && ABENV PATH="$ADPATH2" CLAUDE_DIR="$BAH" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$BA/local" STK_NODE=testnode bash "$BASTK" doctor 2>&1) | grep '^[a-z]*  *transcripts:'; }
bal(){ ba "$@" | sed -n 's/^warn   transcripts: \([0-9]*\) open.*(\([a-z, .]*\)): Claude.*/\1: \2/p'; }
bas openlist active 10 cli $'\n  - finish it'
BAO=$(ba); if has "$BAO" "ok     transcripts: no open session loses its transcript within 7 days: Claude Code deletes a transcript 30 days after its last write (cleanupPeriodDays, the default)"; then ok "transcripts BA1: far from the limit, by the date of the file and not by the ones in it"; else ko "transcripts BA1: $BAO"; fi
bas openlist active 25 cli $'\n  - finish it'
eq "transcripts BA1: an open session near the limit, with the date" "$(ba | cut -d'(' -f1)" "warn   transcripts: 1 open session about to lose the transcript within 7 days, the first on $(python3 -c 'import time; print(time.strftime("%Y-%m-%d", time.gmtime(time.time()+5*86400)))') "
bas closeddd done 25 cli $'\n  - finish it'; bas nothingg active 25 cli ' []'; bas futurenn active 24.5 cli ' []' '- 2026-12-01 (future): later'; bas unreaddd unknown 26 cli -; bas norecord active 25 cli -; rm "$BAS/norecord.md"
eq "transcripts BA2: not a closed one, nor one where a pass found nothing open; yes with a future note, or if no pass has read it" "$(bal)" "3: unreaddd, openlist, futurenn"
bas deskonly active 40 claude-desktop,claude-desktop -; bas deskcont active 40 cli,local-agent -; bas deskfrom active 40 claude-desktop,cli -
eq "transcripts BA3: not the ones started or last continued in Desktop or Cowork, which are kept" "$(bal)" "3: unreaddd, openlist, futurenn"
eq "transcripts BA3: ... unless desktopSessionCleanupPeriodDays gives them a limit" "$(bal '{"desktopSessionCleanupPeriodDays":45}')" "6: unreaddd, openlist, deskonly, deskcont, deskfrom, ..."
rm "$BAS"/desk*.md; bas deskonce active 40 cli,claude-desktop,cli -; if has "$(ba)" "4 open sessions about to lose the transcript within 7 days, the first at its next cleanup (deskonce,"; then ok "transcripts BA3: ... one in the middle does not keep it; past the limit it goes at the next cleanup"; else ko "transcripts BA3: $(ba)"; fi; rm "$BAS/deskonce.md"
# babig <first, last>: a session continued elsewhere, with a line longer than the 64 KiB that the cleanup reads on the outer side
babig(){ bas desklong active 40 "$1" -; python3 -c 'import json,os,sys,time
p, side = sys.argv[1:]; big = json.dumps({"type": "user", "x": "y" * 66000}) + "\n"; s = open(p).read()
open(p, "w").write(big + s if side == "head" else s + "\n" + big); t = time.time() - 40 * 86400; os.utime(p, (t, t))' "$BAH/projects/-b/desklong.jsonl" "$2"; }
babig claude-desktop,cli head; eq "transcripts BA3: ... an entrypoint past the first 64 KiB is not seen by the cleanup, nor here" "$(bal)" "4: desklong, unreaddd, openlist, futurenn"
babig cli,claude-desktop tail; eq "transcripts BA3: ... nor one before the last 64 KiB" "$(bal)" "4: desklong, unreaddd, openlist, futurenn"; rm "$BAS/desklong.md"
eq "transcripts BA4: the period of the settings" "$(ba '{"cleanupPeriodDays":365}' | sed 's/^\(ok\) .* transcript \([0-9]* days\) .*(/\1 \2 /')" "ok 365 days cleanupPeriodDays, $BAH/settings.json)"
eq "transcripts BA4: ... and the ones of the project before the user's" "$(bal '{"cleanupPeriodDays":365}' '{"cleanupPeriodDays":32}')" "2: unreaddd, openlist"
bawarn(){ local o; o=$(ba "$@"); if has "$o" "warn   transcripts: $BA" && has "$o" "I do not know when Claude Code deletes a transcript"; then echo said; else echo "$o"; fi; }
eq "transcripts BA5: a settings file that cannot be read is said, the default is not taken for good" "$(bawarn '{broken')" "said"
eq "transcripts BA5: ... the project's too" "$(bawarn '{}' '[]')" "said"
eq "transcripts BA5: ... and a value that Claude Code refuses" "$(bawarn '{"cleanupPeriodDays":0}')|$(bawarn '{"cleanupPeriodDays":"60"}')|$(bawarn '{"cleanupPeriodDays":20,"desktopSessionCleanupPeriodDays":-1}')" "said|said|said"
eq "transcripts BA5: ... but a blank file sets nothing, and 60.0 is 60" "$(bal '
')|$(ba '{"cleanupPeriodDays":60.0}' | grep -c '^ok .* 60 days after')" "3: unreaddd, openlist, futurenn|1"
# bam: retention() with the managed settings in a folder of the test
bam(){ (cd "$BA/work" && $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import limits; limits.MANAGED_DIR = sys.argv[2]; print(*limits.retention(sys.argv[3])[:2])" "$H" "$BA/managed" "$BAH/settings.json"); }
mkdir -p "$BA/managed/managed-settings.d"; echo '{"cleanupPeriodDays":90}' > "$BA/managed/managed-settings.json"; echo '{broken' > "$BAH/settings.json"; eq "transcripts BA6: a managed period holds, for Desktop too, whatever the other files are" "$(bam)" "90 90"
echo '{"cleanupPeriodDays":12}' > "$BA/managed/managed-settings.d/10-x.json"; eq "transcripts BA6: ... and a file of managed-settings.d comes after" "$(bam)" "12 12"
rm "$BA/managed/managed-settings.json" "$BA/managed/managed-settings.d/10-x.json"; echo '{}' > "$BAH/settings.json"; rm -f "$BA/work/.claude/settings.json"; eq "transcripts BA6: control, without them" "$(bam)" "30 None"
echo '{"desktopSessionCleanupPeriodDays":45}' > "$BAH/settings.json"; echo '{"desktopSessionCleanupPeriodDays":0}' > "$BA/managed/managed-settings.json"; eq "transcripts BA6: ... a managed 0 for Desktop is no limit, whatever the user's is" "$(bam)" "30 None"; rm "$BA/managed/managed-settings.json"
printf 'not a record\n' > "$BAS/openlist.md"; eq "transcripts BA7: a damaged record counts as open, and does not stop doctor" "$(bal)" "3: unreaddd, openlist, futurenn"
# BA8: settings.local.json counts from the main checkout too, in a subfolder and in a worktree of it; settings.json from the folder of the session alone
mkdir -p "$BA/main/.claude" "$BA/main/sub"; git init -q "$BA/main"; git -C "$BA/main" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m x; git -C "$BA/main" worktree add -q "$BA/wt" -b w 2>/dev/null
badays(){ (cd "$1" && $PY -c "import sys; sys.path.insert(0, sys.argv[1]); import limits; limits.MANAGED_DIR = '/none'; print(limits.retention('/none/settings.json')[0])" "${2:-$H}"); }
echo '{"cleanupPeriodDays":20}' > "$BA/main/.claude/settings.local.json"; eq "transcripts BA8: the local settings of the main checkout, from its root, a subfolder and a worktree" "$(badays "$BA/main") $(badays "$BA/main/sub") $(badays "$BA/wt")" "20 20 20"
mv "$BA/main/.claude/settings.local.json" "$BA/main/.claude/settings.json"; eq "transcripts BA8: ... the shared ones from the root alone" "$(badays "$BA/main") $(badays "$BA/main/sub") $(badays "$BA/wt")" "20 30 30"
# bamut <sed>: doctor without that check
bamut(){ bacopy m; sedi "$1" "$BA/m/helpers/limits.py"; if cmp -s "$BA/r/helpers/limits.py" "$BA/m/helpers/limits.py"; then ko "mutation BA: '$1' changed nothing"; fi; }
bamut 's/ in ("done", "dropped", "superseded"):$/ == "x":/'; eq "mutation BA2: without the look at the status a closed one counts" "$(bal | cut -d: -f1)" "4"
bas deskonly active 40 claude-desktop,cli -; bamut 's/^    return entrypoint(head.split(b"\\n")) in DESKTOP or /    return /'; eq "mutation BA3: without the first entrypoint a session started in Desktop counts" "$(bal | cut -d: -f1)" "4"
rm "$BAS/deskonly.md"; babig claude-desktop,cli head; bamut 's/^DESKTOP_WINDOW = .*/DESKTOP_WINDOW = 10**9/'; eq "mutation BA3: with the whole file read, a session that goes is not counted" "$(bal | cut -d: -f1)" "3"; rm "$BAS/desklong.md"
bacopy m; sedi 's/^        except ValueError as e:$/        except ZeroDivisionError as e:/' "$BA/m/helpers/doctor.py"; eq "mutation BA5: without it a broken file stops doctor" "$(ba '{broken')|$(bal | cut -d: -f1)" "|3"; unset BASTK
echo "== BB: every argument of -u reaches the other node as it is, whatever the shell there (issue 84) =="
# bb <env...> -- <text>: a note through -u, with an ssh that gives its words to dash, as a login shell does; -> the text recorded there
BB="$T/bb"; mkdir -p "$BB"; BBSH=$(command -v dash || echo sh); printf '#!/bin/sh\nwhile [ "$1" = -o ]; do shift 2; done; shift; exec %s -c "$*"\n' "$BBSH" > "$BB/ssh"
printf '#!/bin/sh\nexec bash "%s" "$@"\n' "$STK" > "$BB/stk"; chmod +x "$BB/ssh" "$BB/stk"
bb(){ local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; rm -rf "$APS"
  APENV PATH="$BB:$PATH" ${e[@]+"${e[@]}"} bash "${APSTK:-$STK}" -u other note --session bbsid --allow-unknown --kind past "$2" >/dev/null 2>&1; jq -r '.node + "|" + .text' "$APS/events.jsonl" 2>/dev/null; }
eq "-u BB1: an accent, with LC_ALL=C" "$(bb LC_ALL=C -- "caffè")" "other|caffè"
eq "-u BB1: ... with what a shell reads next to it" "$(bb LC_ALL=C -- "it's \"caffè\"; \$HOME \`id\` \\ *")" "other|it's \"caffè\"; \$HOME \`id\` \\ *"
eq "-u BB1: a text of two lines, in any locale" "$(bb -- "one
two")" "other|one
two"
# with every shell there is here, as the login shell there: what each one expands at the start of a word or after `=` and `:`
for s in dash bash zsh; do if command -v "$s" >/dev/null; then BBO=""; sedi "s/exec [a-z\/]* -c/exec $s -c/" "$BB/ssh"
    for v in "~/bin is x" "~root" "a=~/b" "x:~/b" "=x means y" "=ls" "{a,b} # !x" "caffè"; do [ "$(bb -- "$v")" = "other|$v" ] || BBO="$BBO [$v]"; done
    eq "-u BB1: what $s would expand arrives as typed" "$BBO" ""; else skip "-u BB1: $s is not here"; fi; done
sedi "s,exec [a-z]* -c,exec $BBSH -c," "$BB/ssh"
bb -- "end
" >/dev/null; eq "-u BB1: a newline at the end" "$(jq -c .text "$APS/events.jsonl")" '"end\n"'
eq "-u BB1: control, a plain text with spaces" "$(bb -- "a b  c")" "other|a b  c"
rm -rf "$APS"; APENV PATH="$BB:$PATH" LC_ALL=C bash "$STK" -u other close --session bbsid --allow-unknown --status done --summary "è fatto" --add-tag "città" >/dev/null 2>&1
eq "-u BB1: close, its summary and its tag" "$(grep '^summary:' "$APS/_unindexed/bbsid.md")|$(ahf "$APS/_unindexed/bbsid.md" tags)" 'summary: è fatto|["città"]'
if [ "$("$BBSH" -c "printf %s \$'a'")" = a ]; then skip "mutation BB1: %q alone ($BBSH reads \$'...' here)"; else
  apmut bbq bin/stk 's/^\( *remote_args=""; for arg in .* \)remote_args+="$(_rq1 "$arg") "; done$/\1remote_args+="$(printf %q "$arg") "; done/'; eq "mutation BB1: with %q alone the text is broken" "$(bb LC_ALL=C -- "caffè" | grep -c 'caffè')" "0"; unset APSTK; fi
echo "== BC: stk link works with jq 1.6 (issue 85) =="
# before 1.7 a keyword of jq cannot be the name of a variable. The jq of this machine may be newer, so the names are read from the
# source: bcvars <file> lists the variables that its jq programs declare, bckey the ones that are a keyword (the lexer of jq 1.6, src/lexer.l)
bcvars(){ grep -oE -e '--(arg|argjson|slurpfile|rawfile) +[A-Za-z_]+|[^A-Za-z]as +\$[A-Za-z_]+|def +[a-z_]+\([^)]*\)' "$1" | grep -oE '(--(arg|argjson|slurpfile|rawfile) +|\$)[A-Za-z_]+' | sed 's/.*[ $]//' | LC_ALL=C sort -u; }
bckey(){ bcvars "$1" | grep -xE 'def|module|import|include|if|then|else|elif|as|reduce|foreach|end|and|or|not|label|try|catch|__loc__' | paste -sd, -; }
eq "jq BC1: control, the variables are found: with --arg, with --argjson, with as and in a def" "$(bcvars "$STK" | grep -cxE 'conf|tse|e|sid')" "4"
eq "jq BC1: none has the name of a keyword of jq" "$(bckey "$STK")" ""
rm -rf "$APS"; aptr bcsid -p /x; ap link --pilot bcsid --piloted other:x --label "the label" >/dev/null; ap link --pilot bcsid --piloted other:y >/dev/null
eq "jq BC2: link records the event, with its label if it has one" "$(jq -r '"\(.piloted.session_id) \(.label)"' "$APS/events.jsonl" | paste -sd, -)" "x the label,y null"
apmut bcl bin/stk 's/--arg lbl /--arg label /;s/\$lbl/$label/g'; eq "mutation BC1: the name that jq 1.6 refuses is seen" "$(bckey "$APSTK")" "label"; unset APSTK
echo "== BD: stk edit: name, tags and links of a session, and its status stays (issue 22) =="
# bd <status> <source> [frontmatter lines]: a session with a transcript and a record like that; bds: what must not change; bdn: name and lists
bd(){ rm -rf "$APS" "$AP/canon"; aptr bdsid -p /x/foo-repo; aprec "$APS" -p bdsid "$1" "$2" "${3:-}"; }
bds(){ local f; for f in status status_source dormancy_risk; do ahf "$APS/-p/bdsid.md" $f; done | paste -sd, -; }
bdn(){ local f; for f in name name_source tags links; do ahf "$APS/-p/bdsid.md" $f; done | paste -sd, -; }
bd active auto "dormancy_risk: high
tags: [a]"; sleep 60 & BDP=$!; printf '{"pid":%s,"sessionId":"bdsid"}\n' "$BDP" > "$AP/claude/sessions/bd.json"   # not a parent of stk, which would be --current
BDO=$(ap close --session bdsid --status done); if has "$BDO" "is OPEN now"; then ok "edit BD1: control, the session is open in a tab"; else ko "edit BD1: control: $BDO"; fi
BDO=$(ap edit --session bdsid --name foo-x-fix --add-tag b --add-tag a --add-link http://l); BDR=$?; rm "$AP/claude/sessions/bd.json"; kill "$BDP"; wait "$BDP" 2>/dev/null
eq "edit BD1: an open session gets name, tags and links" "$BDR|$(bdn)" '0|"foo-x-fix","user",["a","b"],["http://l"]'
eq "edit BD1: ... its status, who set it and its risk stay" "$(bds)" '"active","auto","high"'
eq "edit BD1: ... its notes too, and the log has no change of status" "$(grep -c 'note in -p' "$APS/-p/bdsid.md")|$(cat "$APS/events.jsonl" 2>/dev/null | wc -l | tr -d ' ')" "1|0"
if has "$BDO" "[stk] edit: bdsid (status active, unchanged)"; then ok "edit BD1: ... and it says so"; else ko "edit BD1: message: $BDO"; fi
APENV CLAUDE_CODE_SESSION_ID=bdsid bash "$STK" edit --current --add-tag c >/dev/null 2>&1; eq "edit BD1: --current, a tag alone leaves the name" "$(bdn)" '"foo-x-fix","user",["a","b","c"],["http://l"]'
eq "edit BD1: ... and the dates of its transcript" "$(ahf "$APS/-p/bdsid.md" last_activity_at)" '"2026-12-01T08:00:00Z"'
ap edit --session bdsid --add-tag -x --add-link --force >/dev/null; eq "edit BD1: a value that starts with a dash" "$(bdn)" '"foo-x-fix","user",["a","b","c","-x"],["http://l","--force"]'
bd done user "dormancy_risk: low"; ap edit --session bdsid --name foo-y-fix >/dev/null; eq "edit BD2: a closed session stays closed" "$(bds)|$(ahf "$APS/-p/bdsid.md" name)" '"done","user","low"|"foo-y-fix"'
# BD3: the guard on the name, before any write
bdg(){ local p="$1" o r w; shift; bd active auto; w=$(cksum < "$APS/-p/bdsid.md"); printf 'contexts: {foo-repo: foo}\n' > "$BB/map.yaml"; o=$(APENV STK_NAMING_POLICY="$p" STK_NAMING_MAP="$BB/map.yaml" bash "$STK" edit --session bdsid "$@" 2>&1); r=$?
    echo "$r|$(printf '%s' "$o" | grep -c refused)|$([ "$w" = "$(cksum < "$APS/-p/bdsid.md")" ] && echo same || echo written)"; }
eq "edit BD3: wip- is refused, with warn and with --force too" "$(bdg warn --name wip-foo-x-fix) $(bdg error --force --name wip-foo-x-fix)" "1|1|same 1|1|same"
eq "edit BD3: another subject is refused with error, --force and warn accept it" "$(bdg error --name bar-x-fix) $(bdg error --force --name bar-x-fix) $(bdg warn --name bar-x-fix)" "1|1|same 0|0|written 0|0|written"
eq "edit BD3: control, a good name, and one of a distill" "$(bdg error --name foo-x-fix) $(bdg error --name foo-x-sk-distill-2026-12-28)" "0|0|written 0|0|written"
# BD4: the next pass, after a /rename to something else: the name of the user stays, status and tags are the pass's as before
bd active auto; ap edit --session bdsid --name foo-x-fix --add-tag b >/dev/null; printf '{"type":"custom-title","customTitle":"wip-foo-other-fix","sessionId":"bdsid"}\n' >> "$AP/claude/projects/-p/bdsid.jsonl"
bdpass(){ ap scan --all | grep '"session_id":"bdsid"' > "$AP/local/manifest.jsonl"; printf '{"session_id":"bdsid","goal":"g","summary":"s","open":[],"tags":["z"],"proposed_status":"done"}\n' > "$AP/dg.jsonl"; APENV $PY "$H/merge.py" "$AP/dg.jsonl" >/dev/null 2>&1; }
bdpass; eq "edit BD4: the scan reads the new title, the merge keeps the name, and goes on deciding the status" "$(jq -r .custom_title "$AP/local/manifest.jsonl")|$(bdn)|$(bds)" 'wip-foo-other-fix|"foo-x-fix","user",["b","z"],null|"done","auto","low"'
bd active auto; ap edit --session bdsid --add-tag b >/dev/null; printf '{"type":"custom-title","customTitle":"wip-foo-other-fix","sessionId":"bdsid"}\n' >> "$AP/claude/projects/-p/bdsid.jsonl"; bdpass; eq "edit BD4: control, without edit --name it takes the title" "$(ahf "$APS/-p/bdsid.md" name)" '"foo-other-fix"'
# BD5: a session that no pass has read: the record is new, and hygiene does not take it for an empty stub
rm -rf "$APS"; aptr bdsid -p /x/foo-repo; ap edit --session bdsid --add-tag b >/dev/null; eq "edit BD5: a new record, not analyzed yet" "$(bds)|$(ahf "$APS/-p/bdsid.md" project_path)" '"unknown","auto",null|"/x/foo-repo"'
eq "edit BD5: hygiene leaves it" "$(ap hygiene | grep -c 'no empty stub')" "1"
apmut bdhyg helpers/hygiene.py 's/ or fm.get("tags") or fm.get("links"))/)/'; eq "mutation BD5: without the look at the tags it would remove it" "$(ap hygiene | grep -c bdsid)" "1"; unset APSTK
sedi 's/^tags: .*/tags: []/' "$APS/-p/bdsid.md"; eq "edit BD5: control, without the tag it is an empty stub" "$(ap hygiene | grep -c bdsid)" "1"
sedi 's,^tags: .*,links: [http://l],' "$APS/-p/bdsid.md"; eq "edit BD5: ... with a link alone it is not" "$(ap hygiene | grep -c 'no empty stub')" "1"
# BD6: what it refuses, with nothing written. bdr <args>
bdr(){ rm -rf "$APS"; local o r; o=$(ap edit "$@"); r=$?; echo "$r|$o|$(find "$APS" -type f 2>/dev/null | wc -l | tr -d ' ')"; }
eq "edit BD6: nothing to change" "$(bdr --session bdsid)" "1|stk: edit: nothing to change (--name, --add-tag or --add-link)|0"
eq "edit BD6: two sessions" "$(bdr --session bdsid --session x --add-tag t)" "1|stk: edit: one session at a time|0"
eq "edit BD6: ... one of them the current one" "$(CLAUDE_CODE_SESSION_ID=x bdr --session bdsid --current --add-tag t)" "1|stk: edit: one session at a time|0"
eq "edit BD6: a relative path in the config" "$(rm -rf "$APS"; cd "$BB" && APENV STK_NAMING_MAP=rel/map.yaml bash "$STK" edit --session bdsid --add-tag t 2>&1 | grep -c 'naming_map=rel/map.yaml relative'; find "$APS" -type f 2>/dev/null | wc -l | tr -d ' ')" "1
0"
eq "edit BD6: a flag of close, an id that nothing has" "$(bdr --session bdsid --add-tag t --status done | cut -c1-35)|$(bdr --session nope --add-tag t | cut -c1-31)" "1|stk: edit: unknown flag '--status|1|stk: edit: no session 'nope':"
# BD7: a session with two records from before, and the other node
aptwo bd7; BDO=$(ap edit --session bd7 --name n); eq "edit BD7: two records, both edited" "$(apboth bd7)|$(printf '%s' "$BDO" | grep -c '2 records, all edited:')" "unknown:n:1 active:n:1 |1"
bd active auto; APENV PATH="$BB:$PATH" bash "$STK" -u testnode edit --session bdsid --add-tag "è due" >/dev/null 2>&1; eq "edit BD7: through -u" "$(ahf "$APS/-p/bdsid.md" tags)" '["è due"]'
apmut bdst helpers/close.py 's/^    if a.status:$/    if True:/'; bd active auto; ap edit --session bdsid --add-tag b >/dev/null; eq "mutation BD1: without the look at --status the status is lost" "$(bds)" 'null,"user","low"'; unset APSTK
echo "== BE: where does not propose a folder of another repository (issue 21) =="
BE="$T/be"; mkdir -p "$BE/old/web/docs" "$BE/new" "$BE/plain/web" "$BE/deep/web/docs" "$BE/mirror"; BE=$(cd "$BE" && pwd -P)
printf 'contexts:\n  web: web\n' > "$BE/map.yaml"
beg(){ git -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}" >/dev/null 2>&1; }
beg "$BE/old/web" init; beg "$BE/old/web" commit --allow-empty -m x; git clone -q "$BE/old/web" "$BE/new/web" 2>/dev/null; beg "$BE/old/web" worktree add "$BE/web-story"
# bew <cwd> <folder of the anchor>: verdict, first candidate, confidence and folder
bew(){ printf '{"session_id":"be1","node":"alpha","project_path":"%s","name":"web-x-fix","name_source":"user","class":"task","status":"done","last_activity_at":"2026-12-01T10:00:00Z"}\n' "$2" > "$BE/i.jsonl"
    ap where --node alpha --cwd "$1" --index "$BE/i.jsonl" --naming-map "$BE/map.yaml" > "$BE/out.json"; jq -r '[.verdict, (.candidates[0]|.kind,.confidence,.project_path)]|map(.//"-")|join(" ")' "$BE/out.json" | sed "s,$BE,B,g"; }
eq "where BE1: the home is in the clone from before: it stays here" "$(bew "$BE/new/web" "$BE/old/web")" "here stay-standalone low B/new/web"
if has "$(cat "$BE/out.json")" "home folder (cluster): $BE/old/web, not proposed: it is not in the repository you are in"; then ok "where BE1: ... and it says which home it left out"; else ko "where BE1: evidence: $(cat "$BE/out.json")"; fi
eq "where BE1: control, another folder of the same repository is proposed" "$(bew "$BE/old/web" "$BE/old/web/docs")" "elsewhere relocate-folder medium B/old/web/docs"
eq "where BE1: from a repository, a home that is in none is left out too" "$(bew "$BE/new/web" "$BE/plain/web")" "here stay-standalone low B/new/web"
eq "where BE1: from a folder that is in no repository the home is proposed" "$(bew "$BE/plain/web" "$BE/old/web")" "elsewhere relocate-folder medium B/old/web"
eq "where BE1: a GIT_DIR in the environment does not make them one repository" "$(export GIT_DIR="$BE/old/web/.git"; bew "$BE/new/web" "$BE/old/web")" "here stay-standalone low B/new/web"
# BE2: a clone and its worktree are one repository, and who opens a worktree means to be there
eq "where BE2: from the worktree, and from the clone" "$(bew "$BE/web-story" "$BE/old/web")|$(bew "$BE/old/web" "$BE/web-story")" "here - - -|here - - -"
git clone -q --bare "$BE/old/web" "$BE/bare/.git" 2>/dev/null; beg "$BE/bare" worktree add "$BE/bare/web-a"; beg "$BE/bare" worktree add "$BE/bare/web-b"
eq "where BE2: the worktrees of a bare repository, and its folder" "$(bew "$BE/bare/web-a" "$BE/bare/web-b")|$(bew "$BE/bare/web-a" "$BE/bare")" "here - - -|here - - -"
# bei <cwd>: the same from a folder whose subject is known from the intent alone
bei(){ printf 'contexts:\n  web: real-target\n' > "$BE/real.yaml"; sed 's/web-x-fix/search-x-fix/' "$BE/i.jsonl" > "$BE/i2.jsonl"; ap where --node alpha --cwd "$1" --index "$BE/i2.jsonl" --naming-map "$BE/real.yaml" --intent "go on with the search" | jq -r '[.verdict, .candidates[0].kind]|join(" ")'; }
bew "$BE/new/web" "$BE/old/web" >/dev/null; eq "where BE2: the home of an intent is under the same rule: from another repository, from no repository" "$(bei "$BE/new/web")|$(bei "$BE/plain/web")" "unknown stay-standalone|elsewhere relocate-folder"
# BE3: the check cannot run: a folder that is not on this disk, no git
eq "where BE3: a home, or a cwd, that is not here: low confidence" "$(bew "$BE/new/web" /gone/web)|$(bew /gone/web "$BE/old/web")" "elsewhere relocate-folder low /gone/web|elsewhere relocate-folder low B/old/web"
if has "$(cat "$BE/out.json")" "they may be in different repositories"; then ok "where BE3: ... and it says why"; else ko "where BE3: evidence: $(cat "$BE/out.json")"; fi
mkdir -p "$BE/bin"; printf '#!/bin/sh\necho "fatal: detected dubious ownership" >&2; exit 128\n' > "$BE/bin/git"; chmod +x "$BE/bin/git"
eq "where BE3: git refuses to answer: low, not another repository" "$(PATH="$BE/bin:$PATH"; bew "$BE/new/web" "$BE/old/web")" "elsewhere relocate-folder low B/old/web"
mkdir -p "$BE/was"; git clone -q "$BE/old/web" "$BE/was/web" 2>/dev/null; beg "$BE/was/web" worktree add "$BE/web-orphan"; mv "$BE/was" "$BE/moved"
eq "where BE3: a worktree whose clone was moved is a repository that git cannot read" "$(bew "$BE/web-orphan" "$BE/old/web")" "elsewhere relocate-folder low B/old/web"
# the words for it change with the version of git: beo has those of 2.43
mkdir -p "$BE/bin2"; printf '#!/bin/sh\necho "fatal: not a git repository: /x/.git/worktrees/w" >&2; exit 128\n' > "$BE/bin2/git"; chmod +x "$BE/bin2/git"
beo(){ (PATH="$BE/bin2:$PATH"; bew "$BE/new/web" "$BE/old/web"); }
eq "where BE3: ... with the words of one version" "$(beo)" "elsewhere relocate-folder low B/old/web"
# BE4: the ownership block. beb <folder of the CLAUDE.md> <primary path>
beb(){ printf '## Node ownership\n- Primary: alpha (`%s`)\n- Secondaries: none\n' "$2" > "$1/CLAUDE.md"; }
beb "$BE/new/web" "$BE/old/web"; eq "where BE4: the block of this very repository names another clone: proposed" "$(bew "$BE/new/web" /x)" "elsewhere relocate-folder high B/old/web"
beb "$BE/web-story" "$BE/old/web"; eq "where BE4: ... but not from a worktree of that clone" "$(bew "$BE/web-story" /x)" "here - - -"
beg "$BE/new/web" worktree add "$BE/new/web/.claude/worktrees/w"
eq "where BE4: the block of the clone holds in a worktree inside it, that does not have the file" "$(bew "$BE/new/web/.claude/worktrees/w" /x)" "elsewhere relocate-folder high B/old/web"
ln -s "$BE/new" "$BE/link"; beb "$BE/new/web" "$BE/link/web"; eq "where BE4: a path through a symbolic link is this folder too" "$(bew "$BE/new/web" /x)" "here - - -"
rm -f "$BE/new/web/CLAUDE.md"; beb "$BE/new" "$BE/new"; eq "where BE4: the block of a folder above speaks of another repository" "$(bew "$BE/new/web" /x)" "here stay-standalone low B/new/web"
mkdir -p "$BE/new/docs"; eq "where BE4: control, from a folder that is in no repository it holds" "$(bew "$BE/new/docs" /x)" "elsewhere relocate-folder high B/new"
beb "$BE/new/web" "~/new/web"; eq "where BE4: a path with ~ is this folder" "$(HOME="$BE"; bew "$BE/new/web" /x)" "here - - -"
apmut be5 helpers/where.py 's/home_path = os.path.expanduser(home_path) .*/pass/'; eq "mutation BE4: ~ as it is written is another folder" "$(HOME="$BE"; bew "$BE/new/web" /x)" "elsewhere relocate-folder low ~/new/web"; unset APSTK
rm -f "$BE/new/CLAUDE.md" "$BE/new/web/CLAUDE.md" "$BE/web-story/CLAUDE.md"
apmut be1 helpers/where.py 's/^        return "stay"$/        return "ok"/;s/ else "other-repo"$/ else "ok"/'
eq "mutation BE1: without the check it sends to the clone from before, and out of the worktree" "$(bew "$BE/new/web" "$BE/old/web")|$(bew "$BE/web-story" "$BE/old/web")" "elsewhere relocate-folder medium B/old/web|elsewhere relocate-folder medium B/old/web"
eq "mutation BE1: control, the same repository does not change" "$(bew "$BE/old/web" "$BE/old/web/docs")" "elsewhere relocate-folder medium B/old/web/docs"; unset APSTK
apmut be6 helpers/where.py 's/ (or any" in p/" in p/'; eq "mutation BE3: any 'not a git repository' is taken for a folder in no repository" "$(beo)" "elsewhere relocate-folder medium B/old/web"; unset APSTK
apmut be2 helpers/where.py 's/ if not k.startswith("GIT_")}/}/'; eq "mutation BE1: with its GIT_DIR git answers the same for both" "$(export GIT_DIR="$BE/old/web/.git"; bew "$BE/new/web" "$BE/old/web")" "here - - -"; unset APSTK
apmut be3 helpers/where.py 's/ if move == "ok" else "low"$//'; eq "mutation BE3: without the look at the check the confidence stays" "$(bew "$BE/new/web" /gone/web)" "elsewhere relocate-folder medium /gone/web"; unset APSTK
apmut be4 helpers/where.py 's/ if declared_in and (repo_of(declared_in) .*\[1\] else/ if declared_in else/'; beb "$BE/new" "$BE/new"; eq "mutation BE4: any block sends out of the repository" "$(bew "$BE/new/web" /x)" "elsewhere relocate-folder high B/new"; rm -f "$BE/new/CLAUDE.md"; unset APSTK
echo "== BF: where looks up the sessions of every subject that the map gives a folder (issue 13) =="
BF="$T/bf"; mkdir -p "$BF"; printf 'contexts:\n  skills-repo: [sr, alfa, beta]\n  beta-repo: beta\npath_overrides:\n  skills-repo/skills/beta: beta\n' > "$BF/map.yaml"; sed 's/\[sr, alfa, beta\]/sr/' "$BF/map.yaml" > "$BF/one.yaml"
# bfr <id> <node> <folder> <name> <status> <day>: a row of the index
bfr(){ printf '{"session_id":"%s","node":"%s","project_path":"%s","name":"%s","name_source":"user","class":"task","status":"%s","last_activity_at":"2026-12-%sT10:00:00Z"}\n' "$@"; }
# bfg <cwd> <name> [map]: exit of the guard on the names
bfg(){ $PY "$H/naming.py" check --cwd "$1" --name "$2" --naming-map "$BF/${3:-map}.yaml" >/dev/null; echo $?; }
# bfw <cwd> [map]: verdict, first candidate with node and folder | the sessions related to it
bfw(){ ap where --node alpha --cwd "$1" --index "$BF/i.jsonl" --naming-map "$BF/${2:-map}.yaml" > "$BF/out.json"; jq -r '([.verdict, (.candidates[0]|.kind,.node,.project_path)]|map(.//"-")|join(" ")) + "|" + ([.candidates[0].related_sessions[]?.session_id]|join(","))' "$BF/out.json"; }
bfr f1 bravo /h/skills-repo/skills/alfa alfa-x-fix active 01 > "$BF/i.jsonl"
eq "where BF1: the work on a skill, in its folder on the other node: the home is the repo there" "$(bfw /g/skills-repo)" "elsewhere relocate-node bravo /h/skills-repo|f1"
if has "$(cat "$BF/out.json")" "subject=sr | alfa | beta, 1 sessions in the cluster"; then ok "where BF1: ... and it names the subjects it looked for"; else ko "where BF1: evidence: $(cat "$BF/out.json")"; fi
eq "where BF1: control, with one subject in the map it is not found" "$(bfw /g/skills-repo one)" "here stay-standalone alpha /g/skills-repo|"
bfr f1 alpha /g/skills-repo/skills/alfa alfa-x-fix active 01 > "$BF/i.jsonl"
eq "where BF2: on this node too the home is the repo, and one is there: only the open session is offered" "$(bfw /g/skills-repo)" "here branch-from-trunk alpha /g/skills-repo/skills/alfa|f1"
# BF3: a subject that has a repo of its own does not take the container with it
{ bfr f2 bravo /h/skills-repo sr-x-fix done 01; bfr f3 charlie /h/beta-repo beta-x-fix active 05; bfr f4 bravo /h/other other-x-fix active 06; } > "$BF/i.jsonl"
eq "where BF3: the later session of another repo is related, and is not the home" "$(bfw /g/skills-repo)" "elsewhere relocate-node bravo /h/skills-repo|f3,f2"
sed -i.bak 1d "$BF/i.jsonl"; eq "where BF3: ... nor if there is nothing else, and here is fine" "$(bfw /g/skills-repo)" "here branch-from-trunk charlie /h/beta-repo|f3"
eq "where BF3: from its own repo that subject finds its home, the container's others do not come in" "$(bfw /g/beta-repo)" "elsewhere relocate-node charlie /h/beta-repo|f3"
# BF4: the folder of one skill, at any depth, has its own row in the map; and the name guard reads the same rows
eq "where BF4: below the folder of a skill the subject is the skill" "$(bfw /g/skills-repo/skills/beta/scripts)|$(jq -r .current.subject "$BF/out.json")" "elsewhere relocate-node charlie /h/beta-repo|f3|beta"
eq "where BF4: the guard on the names takes the same subjects as where" "$(bfg /g/skills-repo alfa-x-fix) $(bfg /g/skills-repo sr-x-fix) $(bfg /g/skills-repo gamma-x-fix) $(bfg /g/skills-repo alfa-x-fix one) $(bfg /g/skills-repo/skills/beta/scripts beta-x-fix)" "0 0 1 1 0"
# BF5: inside the folder also means inside a worktree of it, and the repo is the last folder of that name
{ bfr f5 bravo /h/skills-repo/skills/alfa alfa-old-fix done 01; bfr f6 alpha /g/skills-repo-story/skills/alfa alfa-new-fix active 08; } > "$BF/i.jsonl"
eq "where BF5: in a worktree the work done there counts" "$(bfw /g/skills-repo-story)" "here branch-from-trunk alpha /g/skills-repo-story/skills/alfa|f6,f5"
bfr f1 bravo /h/skills-repo/skills-repo/skills/alfa alfa-x-fix active 01 > "$BF/i.jsonl"
eq "where BF5: a repo in a folder with its own name" "$(bfw /g/skills-repo)" "elsewhere relocate-node bravo /h/skills-repo/skills-repo|f1"
bfr f1 bravo /h/skills-repo/skills/alfa/x other-x-fix active 01 | sed 's/"class"/"tags":["alfa"],"class"/' > "$BF/i.jsonl"; eq "where BF5: a tag is as good as the name" "$(bfw /g/skills-repo)" "elsewhere relocate-node bravo /h/skills-repo|f1"
# ... the folder of an organization may have the name of the repo: the repo next to it is not inside
{ bfr f1 bravo /h/skills-repo/skills-repo sr-x-fix done 01; bfr f3 bravo /h/skills-repo/beta-repo beta-x-fix active 05; } > "$BF/i.jsonl"
eq "where BF5: the repo of a skill under an organization with the name of the container" "$(bfw /g/skills-repo/skills-repo)" "elsewhere relocate-node bravo /h/skills-repo/skills-repo|f3,f1"
bfr f3 bravo /h/skills-repo-labs/beta-repo beta-x-fix active 05 > "$BF/i.jsonl"
eq "where BF5: ... or with a name that begins like it" "$(bfw /g/skills-repo-labs/skills-repo)" "here branch-from-trunk bravo /h/skills-repo-labs/beta-repo|f3"
# BF6: a subject with a number in it, as the guard reads it
printf 'contexts:\n  skills-repo: [sr, "exp{N}"]\n' > "$BF/num.yaml"; { bfr f7 bravo /h/other exp4-x-fix active 01; bfr f8 bravo /h/other expo-x-fix active 02; bfr f9 bravo /h/other exp44x-fix active 03; } > "$BF/i.jsonl"
eq "where BF6: exp{N} finds exp4, as the guard accepts it, and nothing else" "$(bfw /g/skills-repo num | cut -d'|' -f2) $(bfg /g/skills-repo exp4-x-fix num) $(bfg /g/skills-repo expo-x-fix num)" "f7 0 1"
apmut bf6 helpers/where.py 's/^            if tops and len(tops) >= .*/            if tops:/'; bfr f3 bravo /h/skills-repo-labs/beta-repo beta-x-fix active 05 > "$BF/i.jsonl"
eq "mutation BF5: without the look at the depth the organization is taken for the repo" "$(bfw /g/skills-repo-labs/skills-repo)" "elsewhere relocate-node bravo /h/skills-repo-labs|f3"; unset APSTK
apmut bf5 helpers/where.py 's/^        if c\["kind"\] in ("map", "prefix") and/        if c["kind"] == "map" and/'; { bfr f5 bravo /h/skills-repo/skills/alfa alfa-old-fix done 01; bfr f6 alpha /g/skills-repo-story/skills/alfa alfa-new-fix active 08; } > "$BF/i.jsonl"
eq "mutation BF5: without the worktrees it sends to the other node" "$(bfw /g/skills-repo-story)" "elsewhere relocate-node bravo /h/skills-repo|f6,f5"; unset APSTK
apmut bf1 helpers/where.py 's/^    others = .*/    others = []/'; bfr f1 bravo /h/skills-repo/skills/alfa alfa-x-fix active 01 > "$BF/i.jsonl"
eq "mutation BF1: with the first subject alone it is not found" "$(bfw /g/skills-repo)" "here stay-standalone alpha /g/skills-repo|"; unset APSTK
apmut bf3 helpers/where.py 's/^            tops = containers(.*/            tops = [r.get("project_path")]/'; bfr f3 charlie /h/beta-repo beta-x-fix active 05 > "$BF/i.jsonl"
eq "mutation BF3: without the look at the container it sends to the other repo" "$(bfw /g/skills-repo)" "elsewhere relocate-node charlie /h/beta-repo|f3"; unset APSTK
echo "== BG: note, branch and link refuse a second session, and write nothing (issue 87) =="
aptr bg1 -p /x/foo-repo; aptr bg2 -p /x/foo-repo
# bgr <args>: exit, message, files written. The current session is bg2
bgr(){ rm -rf "$APS"; local o r; o=$(APENV CLAUDE_CODE_SESSION_ID=bg2 bash "${APSTK:-$STK}" "$@" 2>&1); r=$?
    echo "$r|$(head -1 <<<"$o")|$(find "$APS" -type f 2>/dev/null | wc -l | tr -d ' ')"; }
for v in "--session bg1 --session bg2" "--session bg1 --current" "--current --session bg1" "--current --current"; do
  eq "note BG1: $v" "$(bgr note $v --kind past x)" "1|stk: note: one session at a time|0"
  eq "branch BG1: $v" "$(bgr branch $v --name a-b-fix --child c)" "1|stk: branch: one session at a time|0"
done
eq "link BG2: two --pilot" "$(bgr link --pilot bg1 --pilot bg2 --piloted other:x)" "1|stk: link: one --pilot at a time|0"
eq "link BG2: two --piloted" "$(bgr link --pilot bg1 --piloted other:x --piloted other:y)" "1|stk: link: one --piloted at a time|0"
eq "BG3: control, one session is written" "$(bgr note --session bg1 --kind past x) $(bgr note --current --kind past x)" "0|[stk] note (past) recorded on testnode:bg1|2 0|[stk] note (past) recorded on testnode:bg2|2"
eq "BG3: control, branch and link" "$(bgr branch --session bg1 --name a-b-fix --child c | cut -d'|' -f1,3) $(bgr link --pilot bg1 --piloted other:x)" "0|2 0|[stk] link testnode:bg1 -> other:x (confidence=low)|1"
eq "BG3: control, close still takes two" "$(bgr close --session bg1 --session bg2 --status done --force >/dev/null; find "$APS" -name 'bg?.md' | wc -l | tr -d ' ')" "2"
apmut bg1 bin/stk 's/|| die "[a-z]*: one [^;]*;/|| true;/'; eq "mutation BG1: without the refusal the last one is written and the first one is lost" "$(bgr note --session bg1 --session bg2 --kind past x) $(bgr link --pilot bg1 --pilot bg2 --piloted other:x)" "0|[stk] note (past) recorded on testnode:bg2|2 0|[stk] link testnode:bg2 -> other:x (confidence=low)|1"; unset APSTK
echo "== BH: a digest made without the end of its conversation does not go in (issue 20) =="
BH="$T/bh"; BHP="$AP/claude/projects/-x-foo-repo"; mkdir -p "$BH" "$BHP" "$AP/local"; rm -rf "$APS" "$AP/canon"
# bhtr <sid> <turns> <characters of a turn>: a conversation with tool calls in between; turn N is at minute N and says "tN "
bhtr(){ jq -nc --argjson n "$2" --argjson len "$3" '
  def at($i): 1796112000 + $i * 60 | todate | sub("Z$"; ".500Z");
  range($n) as $i | {type:(if $i % 2 == 0 then "user" else "assistant" end), uuid:"u\($i)", cwd:"/x/foo-repo", timestamp:at($i), message:{content:[{type:"text", text:("t\($i) " + "x" * $len)}]}},
    {type:"assistant", uuid:"c\($i)", timestamp:at($i), message:{content:[{type:"tool_use", name:"Bash", input:{command:"SECRETCMD"}}]}},
    {type:"user", uuid:"r\($i)", timestamp:at($i), toolUseResult:{}, message:{content:[{type:"tool_result", content:"SECRETOUT"}]}}' > "$BHP/$1.jsonl"; }
bhv(){ ap transcript "$BHP/$1.jsonl"; }
bhbytes(){ bhv "$1" | wc -c | tr -d " "; }
bhsaid(){ bhv "$1" | grep -oE '^\[[^]]*\] (user|assistant): t[0-9]+' | sed 's/.* //' | paste -sd, -; }
bhscan(){ APENV bash "${APSTK:-$STK}" scan --all 2>/dev/null | grep "\"session_id\":\"$1\""; }
bhlast(){ bhscan "$1" | jq -r .last_turn_at; }
# BH1: what is a turn. One line for each kind of entry; only the four with KEEP are said by somebody
cat > "$BHP/bhkind.jsonl" <<'EOF'
{"type":"user","timestamp":"2026-12-01T08:00:00.000Z","origin":{"kind":"human"},"message":{"content":"KEEP1 the goal"}}
{"type":"assistant","timestamp":"2026-12-01T08:01:00.000Z","message":{"content":[{"type":"thinking","thinking":"DROP"},{"type":"text","text":"KEEP2 the answer"}]}}
{"type":"assistant","timestamp":"2026-12-01T08:02:00.000Z","isSidechain":true,"message":{"content":[{"type":"text","text":"DROP subagent"}]}}
{"type":"user","timestamp":"2026-12-01T08:03:00.000Z","isMeta":true,"message":{"content":"DROP meta"}}
{"type":"user","timestamp":"2026-12-01T08:04:00.000Z","isCompactSummary":true,"message":{"content":"DROP summary"}}
{"type":"user","timestamp":"2026-12-01T08:05:00.000Z","origin":{"kind":"task-notification"},"message":{"content":"DROP notification"}}
{"type":"user","timestamp":"2026-12-01T08:06:00.000Z","message":{"content":"<local-command-stdout>DROP output</local-command-stdout>"}}
{"type":"user","timestamp":"2026-12-01T08:07:00.000Z","message":{"content":"<bash-input>DROP command</bash-input>"}}
{"type":"user","timestamp":"2026-12-01T08:08:00.000Z","message":{"content":"<command-message>x</command-message>\n<command-name>/DROP</command-name>\n<command-args>KEEP3 words given to a slash command\n- on two lines</command-args>"}}
{"type":"user","timestamp":"2026-12-01T08:09:00.000Z","message":{"content":"<command-name>/DROP</command-name>\n<command-args></command-args>"}}
{"type":"attachment","timestamp":"2026-12-01T08:10:00.000Z","attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"human"},"prompt":"KEEP4 typed while it works"}}
{"type":"attachment","timestamp":"2026-12-01T08:11:00.000Z","attachment":{"type":"queued_command","commandMode":"task-notification","prompt":"DROP"}}
{"type":"assistant","timestamp":"2026-12-01T08:12:00.000Z","isApiErrorMessage":true,"message":{"content":[{"type":"text","text":"DROP error"}]}}
{"type":"assistant","timestamp":"2026-12-01T08:13:00.000Z","message":"DROP odd"}
{"type":"user","timestamp":7,"message":{"content":"DROP no date"}}
EOF
BHO=$(bhv bhkind); eq "transcript BH1: only what the user and the assistant said" "$(grep -c DROP <<<"$BHO")|$(grep -oE '(user|assistant): KEEP[0-9]' <<<"$BHO" | paste -sd, -)" "0|user: KEEP1,assistant: KEEP2,user: KEEP3,user: KEEP4"
if has "$BHO" "- on two lines"; then ok "transcript BH1: ... the second line of a slash command too"; else ko "transcript BH1: the second line of a slash command is lost"; fi
eq "transcript BH1: ... all of it, and the last line has the time of the last turn" "$(head -1 <<<"$BHO" | cut -d. -f1)|$(tail -1 <<<"$BHO")" "== bhkind: 4 turns, all of them|== end, read_up_to: 2026-12-01T08:10:00.000Z"
eq "scan BH1: counts the same turns" "$(bhscan bhkind | jq -c '[.n_turns, .last_turn_at]')" '[4,"2026-12-01T08:10:00.000Z"]'
# BH2: a long one is the beginning and the end, under the limit of the Bash tool
bhtr bhlong 300 3000; BHO=$(bhv bhlong)
eq "transcript BH2: the first turns, the last ones, and how many are missing" "$(bhsaid bhlong)|$(grep -E '^== [0-9]' <<<"$BHO")|$(tail -1 <<<"$BHO")" "t0,t1,t2,t3,t4,t286,t287,t288,t289,t290,t291,t292,t293,t294,t295,t296,t297,t298,t299|== 281 turns left out here|== end, read_up_to: $(bhlast bhlong)"
BHB=$(bhbytes bhlong); if [ "$BHB" -lt 30000 ] && [ "$BHB" -gt 20000 ]; then ok "transcript BH2: under 30000 bytes"; else ko "transcript BH2: $BHB bytes"; fi
eq "transcript BH2: ... and the first line says which they are" "$(head -1 <<<"$BHO" | cut -d, -f1-2)" "== bhlong: 300 turns, the first 5 and the last 14"
if has "$BHO" SECRET; then ko "transcript BH2: a command or its output is in it"; else ok "transcript BH2: no command and no output"; fi
bhtr bhmany 2000 1; eq "transcript BH2: many short turns stay under the limit too" "$(bhv bhmany | wc -c | awk '{print ($1 > 20000 && $1 < 30000)}')" "1"
bhtr bhshort 20 3000; eq "transcript BH2: 20 turns, the longest that the merge does not check, are all there, shortened" "$(bhv bhshort | head -1 | cut -d. -f1)|$(bhv bhshort | wc -c | awk '{print ($1 < 30000)}')" "== bhshort: 20 turns, all of them, the long ones shortened where it says [|1"
bhtr bhfits 9 3000; eq "transcript BH2: what fits is not shortened, however long a turn is" "$(bhv bhfits | grep -c '\[\.\.\.\]')|$(bhv bhfits | grep '^\[20' | tr -dc x | wc -c | tr -d ' ')" "0|27000"
bhtr bhlast 40 3000; eq "transcript BH2: the first and the last turn keep more than the others" "$(bhv bhlast | grep '^\[20' | awk '{n[NR] = length($0) > 2500} END {for (i = 1; i <= NR; i++) if (n[i]) printf "%s ", (i == 1 ? "first" : i == NR ? "last" : i)}')" "first last "
# the limit is in bytes: the same 20 turns in letters of three bytes; and what does not fit by little takes all the room there is
bhtr bhcjk 20 3000; sedi 's/xxx/語/g' "$BHP/bhcjk.jsonl"; BHB=$(bhbytes bhcjk)
eq "transcript BH2: letters of three bytes: all the turns, under the limit, none of them broken" "$(bhsaid bhcjk | tr ',' '\n' | wc -l | tr -d ' ')|$((BHB > 25000 && BHB < 30000))|$(bhv bhcjk | grep -c $'\xef\xbf\xbd')" "20|1|0"
bhtr bhover 10 3000; BHB=$(bhbytes bhover); eq "transcript BH2: a little over what fits: shortened by that little" "$((BHB > 28000 && BHB < 30000))|$(bhv bhover | grep -c '\[\.\.\.\] x')" "1|10"
bhtr bhone 1 40000; BHB=$(bhbytes bhone); eq "transcript BH2: one long turn takes all the room" "$((BHB > 28000 && BHB < 30000))" "1"
# BH3: the last line of a live session, half written
bhtr bhlive 30 5; printf '{"type":"user","timestamp":"2026-12-02T08:00:00Z","message":{"content":"half' >> "$BHP/bhlive.jsonl"
eq "transcript BH3: a line cut short is one line less" "$(bhsaid bhlive | tr ',' '\n' | wc -l | tr -d ' ')|$(bhv bhlive | tail -1)|$(bhlast bhlive)" "30|== end, read_up_to: 2026-12-01T08:29:00.500Z|2026-12-01T08:29:00.500Z"
printf '{"type":"mode"}\n' > "$BHP/bhnone.jsonl"; eq "transcript BH3: a session where nobody speaks" "$(bhv bhnone | tail -1)|$(bhscan bhnone | jq -c '[.n_turns, .last_turn_at]')" "== end, read_up_to: null, nobody speaks in it|[0,null]"
eq "transcript BH3: a file that is not there, two files, a flag" "$(ap transcript /nope/a.jsonl; echo $?)|$(ap transcript a b; echo $?)|$(ap transcript --all; echo $?)" "stk: transcript: no such file: /nope/a.jsonl
1|stk: transcript: one argument, the file of a transcript (<sid>.jsonl)
1|stk: transcript: one argument, the file of a transcript (<sid>.jsonl)
1"
# BH4: the merge. bhm <sid> <last turn read, in JSON, or - for a digest without the field> ...: its exit, or `out` if that is because
# a digest was left out; stderr in $BH/err
bhm(){ : > "$AP/dg.jsonl"; : > "$AP/local/manifest.jsonl"; while [ $# -gt 0 ]; do bhscan "$1" | jq -c "${BHMAN:-.}" >> "$AP/local/manifest.jsonl"
    jq -nc --arg s "$1" --arg r "$2" '{session_id:$s, goal:"g", summary:"new", open:[], proposed_status:"done"} + (if $r == "-" then {} else {read_up_to:($r | fromjson)} end)' >> "$AP/dg.jsonl"; shift 2; done
    APENV $PY "$(if [ -n "${APSTK:-}" ]; then echo "${APSTK%/bin/stk}/helpers"; else echo "$H"; fi)/merge.py" "$AP/dg.jsonl" >/dev/null 2>"$BH/err"; local r=$?; if [ "$r" = 1 ] && grep -q "made without the end" "$BH/err"; then echo out; else echo "$r"; fi; }
bhst(){ bhscan "$1" | jq -r .scan_status; }
BHEARLY='"2026-12-01T08:10:00.500Z"'
eq "merge BH4: a digest that saw the end goes in, one that did not is left out, exit 1" "$(bhm bhlive "$BHEARLY" bhlong "\"$(bhlast bhlong)\"")|$(ls "$APS/-x-foo-repo")" "out|bhlong.md"
eq "merge BH4: ... it is named, with where it got to" "$(cat "$BH/err")" "merge.py: bhlive: digest left out, read up to 2026-12-01T08:10:00.500Z, and its last turn is at 2026-12-01T08:29:00.500Z: extract it again
merge.py: 1 digests left out, made without the end of the session (see above)"
eq "scan BH4: the one left out is listed again, the other is not" "$(bhst bhlive)|$(bhst bhlong)" "new|unchanged"
eq "merge BH4: control, the same with the time of the end" "$(bhm bhlive '"2026-12-01T08:29:00.500Z"')|$(bhst bhlive)|$(cat "$BH/err")" "0|unchanged|"
sedi 's/^last_indexed_uuid: .*/last_indexed_uuid: old/;s/^summary: new/summary: old/' "$APS/-x-foo-repo/bhlive.md"; BHW=$(cksum < "$APS/-x-foo-repo/bhlive.md")
eq "merge BH4: a record that exists stays as it was, and the session in the queue" "$(bhm bhlive "$BHEARLY")|$(cksum < "$APS/-x-foo-repo/bhlive.md")|$(bhst bhlive)" "out|$BHW|changed"
# BH5: what goes in and what does not
eq "merge BH5: later than the last turn, because the session went on" "$(bhm bhlive '"2026-12-01T09:00:00Z"')" "0"
eq "merge BH5: the time without its fraction, with an offset, without a zone" "$(bhm bhlive '"2026-12-01T08:29:00Z"') $(bhm bhlive '"2026-12-01T09:29:00+01:00"') $(bhm bhlive '"2026-12-01T08:29:00"')" "0 0 0"
eq "merge BH5: copied with the end of its line" "$(bhm bhlive '" 2026-12-01T08:29:00.500Z\n"')" "0"
eq "merge BH5: null, a text, a number" "$(bhm bhlive null) $(bhm bhlive '"the end"') $(bhm bhlive 7)" "out out out"
eq "merge BH5: a digest without the field, as before this version: in, and named" "$(bhm bhlive -)|$(cat "$BH/err")" "0|merge.py: 1 digests of long sessions have no read_up_to, so nothing says that they saw the end: bhlive"
eq "merge BH5: a session of 20 turns is not checked" "$(bhm bhshort null)|$(cat "$BH/err")" "0|"
eq "merge BH5: nor one from the scan of an older version" "$(BHMAN='del(.n_turns, .last_turn_at)' bhm bhlive "$BHEARLY")|$(cat "$BH/err")$(BHMAN='del(.n_turns, .last_turn_at)' bhm bhlive -)|$(cat "$BH/err")" "0|0|"
bhtr bhshort 21 5; eq "merge BH5: control, one of 21 is" "$(bhm bhshort null)" "out"
apmut bh4 helpers/merge.py 's/^    why = blind(dg, m)$/    why = None/'; rm -rf "$APS"; eq "mutation BH4: without the check the blind digest goes in, and the session leaves the queue" "$(bhm bhlive "$BHEARLY")|$(bhst bhlive)" "0|unchanged"; unset APSTK
apmut bh5 helpers/merge.py 's/^LONG = 20$/LONG = 0/'; bhtr bhshort 20 5; eq "mutation BH5: without the threshold a short session is checked" "$(bhm bhshort null)" "out"; unset APSTK
apmut bh3 bin/stk 's/ || out=$(jq -Rrn --arg sid "$sid" "$view" "$1") || die/ || die/'; eq "mutation BH3: read only as a whole, a live session shows nothing" "$(bhsaid bhlive)" ""; unset APSTK
apmut bh2 bin/stk 's/(reverse | fit(19400))/0/'; eq "mutation BH2: without the tail the end is not in the text" "$(bhsaid bhlong)" "t0,t1,t2,t3,t4"; unset APSTK
rm -f "$BHP"/bh*.jsonl
echo "== BI: the hook and dashboard --triage say when a transcript goes (issue 50) =="
BI="$T/bi"; BIH="$BI/home"; BIS="$BI/local/shard/-any"; mkdir -p "$BIH/projects/-any" "$BIS" "$BI/repo/sub" "$BI/repo-other" "$BI/plain"
bigit(){ git -C "$1" -c user.name=t -c user.email=t@example.com "${@:2}" 2>/dev/null; }
bigit "$BI/repo" init -q; bigit "$BI/repo" commit -q --allow-empty -m x; bigit "$BI/repo" worktree add -q "$BI/wt" -b w; bigit "$BI/repo-other" init -q
# bis <sid> <status> <days since the last write> <project folder> [name] [entrypoint]
bis(){ printf -- '---\nsession_id: %s\nnode: testnode\nproject_path: %s\nname: %s\nstatus: %s\n---\n## extracted\ngoal: g\nopen:\n  - finish it\n\n## user_notes\n' "$1" "$4" "${5:-null}" "$2" > "$BIS/$1.md"
    python3 -c 'import os,sys,time
p, days, e = sys.argv[1:]; open(p, "w").write("{\"type\":\"user\",\"entrypoint\":\"%s\"}\n" % e); t = time.time() - float(days) * 86400; os.utime(p, (t, t))' "$BIH/projects/-any/$1.jsonl" "$3" "${6:-cli}"; }
biday(){ python3 -c 'import sys,time; print(time.strftime("%Y-%m-%d", time.gmtime(time.time() + float(sys.argv[1]) * 86400)))' "$1"; }
# bih <cwd> [VAR=value...]: what the hook adds, with the check on and the name proposal off; BISTK is the stk under test
bih(){ local d="$1"; shift; printf '{"session_id":"%s","source":"startup","cwd":"%s"}' "${BISID:-binewses}" "$d" | ABENV STK_NAMING_POLICY=off STK_HOOK_TRANSCRIPT_EXPIRY=on CLAUDE_DIR="$BIH" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$BI/local" STK_NODE=testnode "$@" bash "${BISTK:-$STK}" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext'; }
# biwho <text>: how many it counts and which it names
biwho(){ sed -n 's/^\([0-9]*\) open session.*: \([a-z].*\)\. In your first turn.*/\1: \2/p' <<<"$1"; }
bis bifarses active 10 "$BI/repo"; bis biclosed done 25 "$BI/repo"; bis biothers active 25 "$BI/repo-other"
eq "expiry BI1: nothing to say, no text" "$(bih "$BI/repo")" ""
eq "expiry BI1: ... and the text of the other clauses is the one without the check" "$(bih "$BI/repo" STK_NAMING_POLICY=warn)" "$(bih "$BI/repo" STK_NAMING_POLICY=warn STK_HOOK_TRANSCRIPT_EXPIRY=off)"
bis binearse active 25 "$BI/repo" foo-readme-fix; bis biworktr active 24 "$BI/wt"; bis bisubfol unknown 24.5 "$BI/repo/sub"; bis bigonewt active 23.5 "$BI/repo/.claude/worktrees/gone"
BIO=$(bih "$BI/repo"); eq "expiry BI2: the open sessions of the project near the limit, the first to go first, with subfolders and worktrees; not the ones of another project" "$(biwho "$BIO")" "4: binearse foo-readme-fix, bisubfol, biworktr and 1 more"
if has "$BIO" "the first on $(biday 5): " && has "$BIO" "(cleanupPeriodDays: 30)" && has "$BIO" "Do none of them unless asked"; then ok "expiry BI2: with the date, the rule and what not to do"; else ko "expiry BI2: $BIO"; fi
if [ "${#BIO}" -le 480 ]; then ok "expiry BI2: ${#BIO} characters (at most 480)"; else ko "expiry BI2: ${#BIO} characters, more than 480"; fi
eq "expiry BI2: the same from a worktree and from a subfolder" "$(bih "$BI/wt")|$(bih "$BI/repo/sub")" "$BIO|$BIO"
mkdir -p "$BI/nogit"; printf '#!/bin/sh\nexit 128\n' > "$BI/nogit/git"; chmod +x "$BI/nogit/git"
eq "expiry BI2: ... and where git refuses the repository" "$(bih "$BI/wt" PATH="$BI/nogit:$PATH")" "$BIO"
eq "expiry BI2: another project has its own" "$(biwho "$(bih "$BI/repo-other")")" "1: biothers"
eq "expiry BI2: a folder outside git stands for itself alone" "$(bih "$BI/plain")$(bih "$BI")" ""
mkdir -p "$BI/hm"; bigit "$BI/hm" init -q; ln -s "$BI/hm" "$BI/hml"; bis bihomeds active 25 "$BI/hm/gone" "'it''s'"
eq "expiry BI2: a folder that is gone is not of the repository of the home, reached by a link too; of another repository it is" "$(bih "$BI/hm" HOME="$BI/hml" UV_CACHE_DIR="$UV_CACHE_DIR")|$(biwho "$(bih "$BI/hm")")" "|1: bihomeds it's"; rm "$BIS/bihomeds.md"
sedi 's/^status: done$/status: done # by hand/' "$BIS/biclosed.md"; eq "expiry BI2: a status with a comment, written by hand" "$(bih "$BI/repo")" "$BIO"
eq "expiry BI3: not the session that is starting" "$(BISID=biothers bih "$BI/repo-other")" ""
eq "expiry BI3: off by default" "$(bih "$BI/repo" STK_HOOK_TRANSCRIPT_EXPIRY=)" ""
rm -f "$BI/local/hook.log"; echo '{broken' > "$BIH/settings.json"; eq "expiry BI4: settings that cannot be read, nothing in the text" "$(bih "$BI/repo")" ""
eq "expiry BI4: ... and the log says that it did not look, and why" "$(cut -f4 "$BI/local/hook.log" | head -1)" "unchecked:hook_transcript_expiry $BIH/settings.json cannot be read (JSONDecodeError)"
mkdir -p "$BI/nouv"; for x in bash env python3 jq git sed grep awk cat date mkdir dirname tr; do ln -sf "$(command -v $x)" "$BI/nouv/$x"; done; rm "$BIH/settings.json"
eq "expiry BI5: without uv it works all the same" "$(env PATH="$BI/nouv" bash -c 'command -v uv')|$(bih "$BI/repo" PATH="$BI/nouv")" "|$BIO"
# bimut <sed>: the hook with another limits.py
bimut(){ rm -rf "$BI/m"; mkdir -p "$BI/m/bin"; cp "$STK" "$BI/m/bin/"; cp -R "$H" "$BI/m/helpers"; ln -s "$H/../references" "$BI/m/references"; sedi "$1" "$BI/m/helpers/limits.py"; if cmp -s "$H/limits.py" "$BI/m/helpers/limits.py"; then ko "mutation BI: '$1' changed nothing"; fi; BISTK="$BI/m/bin/stk"; }
bimut 's/^    signal.alarm(5) .*/    raise SystemExit(3)/'; rm "$BI/local/hook.log"
if has "$(bih "$BI/repo" STK_NAMING_POLICY=warn)" "/rename wip-" && grep -q '	unchecked:limits helper-rc=3$' "$BI/local/hook.log"; then ok "expiry BI6: if the helper fails the rest goes out, and the log says it"; else ko "expiry BI6: $(cat "$BI/local/hook.log")"; fi
bimut 's/^    signal.alarm(5) .*/    signal.alarm(1); time.sleep(20)/'; rm "$BI/local/hook.log"; SECONDS=0
eq "expiry BI6: ... and if it takes too long" "$(bih "$BI/repo")$([ "$SECONDS" -lt 12 ] && cut -f4 "$BI/local/hook.log" | head -1)" "unchecked:limits helper-rc=142"
bimut 's/^        if project:$/        if False:/'; eq "mutation BI2: without the look at the project every session gets the others' too" "$(biwho "$(bih "$BI/repo")" | cut -d: -f1)" "5"
bimut 's/^            common = .*/            return top/'; eq "mutation BI2: without the main checkout a worktree sees its own alone" "$(biwho "$(bih "$BI/wt")")" "1: biworktr"; unset BISTK
# BI7: triage, for the sessions of this node; of another node only that node knows
bis bidesk01 active 40 "$BI/repo" desk claude-desktop; bis bilatese active 40 "$BI/repo" late; mkdir -p "$BI/canon"
for x in "bifarses testnode far" "binearse testnode near" "bidesk01 testnode desk" "bilatese testnode late" "bielsewh hubx else"; do set -- $x; printf '{"session_id":"%s","node":"%s","project_path":"/p","name":"%s","status":"active","last_activity_at":"2026-06-20T10:00:00Z"}\n' "$1" "$2" "$3"; done > "$BI/canon/index.jsonl"
bit(){ (cd "$BI/plain" && ABENV CLAUDE_DIR="$BIH" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$BI/local" STK_CANON_PATH="$BI/canon" STK_NODE=testnode "$@" bash "$STK" dashboard --triage 2>&1); }
BIO=$(bit); eq "expiry BI7: triage gives the day for each session that can be resumed, and says which are kept" "$(sed -n 's/^  # \[active\] //p' <<<"$BIO" | sort)" "desk  (transcript kept: Claude Desktop or Cowork)
far  (transcript goes on $(biday 20))
late  (transcript goes at its next cleanup)
near  (transcript goes on $(biday 5))"
eq "expiry BI7: ... and nothing for a session of another node" "$(grep -A1 'hubx/active' <<<"$BIO" | grep -c 'else$')|$(grep 'hubx' <<<"$BIO" | grep -c 'transcript goes')" "1|0"
eq "expiry BI7: near the limit in red, the others not" "$(bit FORCE_COLOR=1 | grep -c $'\033\[1;31m(transcript goes')" "2"
echo '{"cleanupPeriodDays":9007199254740991}' > "$BIH/settings.json"; BIO=$(bit); if has "$BIO" "far  (transcript goes after the year 9999)" && has "$BIO" "claude -r binearse"; then ok "expiry BI7: a period that means never does not stop the triage"; else ko "expiry BI7: $BIO"; fi
echo '{broken' > "$BIH/settings.json"; BIO=$(bit); if has "$BIO" "when Claude Code deletes these transcripts is not known: $BIH/settings.json cannot be read" && ! has "$BIO" "(transcript" && has "$BIO" "claude -r binearse"; then ok "expiry BI7: settings that cannot be read, said once, and no date"; else ko "expiry BI7: $BIO"; fi
rm "$BIH/settings.json"

echo "== BJ: the hook and doctor say when the memory index of a project is not loaded whole (issue 33) =="
BJ="$T/bj"; BJH="$BJ/home"; mkdir -p "$BJH" "$BJ/plain/sub" "$BJ/repo_é.x/sub"; BJR="$BJ/repo_é.x"
bigit "$BJR" init -q; bigit "$BJR" commit -q --allow-empty -m x; bigit "$BJR" worktree add -q "$BJ/wt" -b w; git clone -q --bare "$BJR" "$BJ/bare.git" 2>/dev/null; bigit "$BJ/bare.git" worktree add -q "$BJ/bwt" -b b
# bjdir <folder>: its memory folder, as Claude Code names it (measured on 2.1.355); bjx <lines> <characters> <file> [character]: an index of that size
bjdir(){ printf '%s/projects/%s/memory' "$BJH" "$(printf '%s' "$1" | $PY -c 'import re,sys; print(re.sub("[^A-Za-z0-9]", "-", sys.stdin.buffer.read().decode()), end="")')"; }
bjx(){ mkdir -p "$(dirname "$3")"; $PY -c 'import sys
n, size, path, c = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
rows = ["- x"] * (n - 1); rows.append(c * (size - sum(len(r) + 1 for r in rows))); open(path, "w", encoding="utf-8").write("\n".join(rows) + "\n")' "$1" "$2" "$3" "${4:-y}"; }
bjh(){ local d="$1"; shift; printf '{"session_id":"bjnewses","source":"startup","cwd":"%s"}' "$d" | ABENV -u CLAUDE_CONFIG_DIR STK_NAMING_POLICY=off STK_HOOK_MEMORY_INDEX=on CLAUDE_DIR="$BJH" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$BJ/local" STK_NODE=testnode "$@" bash "${BISTK:-$STK}" hook 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext'; }
bjs(){ bjh "$@" | sed -n 's/^The memory index of this project is \([a-z]*\) its limit: .* has \([0-9]* lines and [0-9]* characters\).*/\1 \2/p'; }
bjlog(){ cut -f4 "$BJ/local/hook.log" | grep -v '^skip:' | tail -1; }
BJM="$(bjdir "$BJR")/MEMORY.md"
bjx 160 20000 "$BJM"; eq "memory BJ1: at 80% of both limits, nothing in the text" "$(bjh "$BJR")" ""
bjx 100 20001 "$BJM"; eq "memory BJ1: just past it, in characters" "$(bjs "$BJR")" "near 100 lines and 20001 characters"
bjx 161 900 "$BJM"; eq "memory BJ1: ... and in lines" "$(bjs "$BJR")" "near 161 lines and 900 characters"
bjx 200 25000 "$BJM"; eq "memory BJ2: all of it is loaded, so not over" "$(bjs "$BJR")" "near 200 lines and 25000 characters"
bjx 100 25001 "$BJM"; eq "memory BJ2: one character over" "$(bjs "$BJR")" "over 100 lines and 25001 characters"
bjx 201 900 "$BJM"; BJO=$(bjh "$BJR"); if has "$BJO" "over its limit: $BJM has 201 lines and 900 characters, and Claude Code loads the first 200 lines or 25000 characters: its end does not reach a session"; then ok "memory BJ2: one line over, and what it means"; else ko "memory BJ2: $BJO"; fi
BJO="${BJO//$BJM/}"; if [ "${#BJO}" -le 300 ]; then ok "memory BJ2: ${#BJO} characters without the path (at most 300)"; else ko "memory BJ2: ${#BJO} characters, more than 300"; fi
bjx 100 19000 "$BJM" é; eq "memory BJ3: characters, not bytes" "$(bjh "$BJR")" ""
bjx 100 19000 "$BJM"; { printf -- '---\nname: x\n---\n<!--\n'; head -c 9000 /dev/zero | tr '\0' z; printf '\n-->\n'; cat "$BJM"; } > "$BJ/x"; cat "$BJ/x" > "$BJM"; eq "memory BJ3: a comment is not loaded, and does not count" "$(bjh "$BJR")" ""
bjx 159 900 "$BJM"; { printf '\357\273\277---\na: 1\nb: 2\n---\n'; cat "$BJM"; } > "$BJ/x"; cat "$BJ/x" > "$BJM"; eq "memory BJ3: ... nor the frontmatter, also after a byte order mark" "$(bjh "$BJR")" ""
bjx 159 900 "$BJM"; { printf -- '---\n---\n'; cat "$BJM"; } > "$BJ/x"; cat "$BJ/x" > "$BJM"; eq "memory BJ3: ... nor an empty one" "$(bjh "$BJR")" ""
{ printf -- '- x\n  <!-- '; head -c 21000 /dev/zero | tr '\0' z; printf ' -->\n- y\n'; } > "$BJM"; eq "memory BJ3: a comment inside an entry is loaded, and counts" "$(bjs "$BJR")" "near 3 lines and 21019 characters"
bjx 100 26000 "$BJM"; eq "memory BJ4: from a subfolder and from a worktree it is the index of the main checkout" "$(bjs "$BJR/sub")|$(bjs "$BJ/wt")" "over 100 lines and 26000 characters|over 100 lines and 26000 characters"
bjx 100 26001 "$(bjdir "$BJ/bare.git")/MEMORY.md"; eq "memory BJ4: a worktree of a bare repository, the one of the repository" "$(bjs "$BJ/bwt")" "over 100 lines and 26001 characters"
mkdir -p "$BJ/sm😀ile"; bjx 100 26005 "$BJH/projects/$(printf '%s' "$BJ" | sed 's/[^A-Za-z0-9]/-/g')-sm--ile/memory/MEMORY.md"; eq "memory BJ4: an emoji in the path is two characters" "$(bjs "$BJ/sm😀ile")" "over 100 lines and 26005 characters"
bjx 100 26002 "$(bjdir "$BJ/plain/sub")/MEMORY.md"; eq "memory BJ4: outside git each folder has its own" "$(bjs "$BJ/plain/sub")|$(bjs "$BJ/plain")" "over 100 lines and 26002 characters|"
eq "memory BJ5: ... and with no index the log says that there was none to look at" "$(bjlog)" "unchecked:hook_memory_index no $(bjdir "$BJ/plain")/MEMORY.md"
bjx 100 26003 "$BJ/own/MEMORY.md"; echo "{\"autoMemoryDirectory\":\"$BJ/own\"}" > "$BJH/settings.json"; eq "memory BJ6: autoMemoryDirectory" "$(bjs "$BJR")" "over 100 lines and 26003 characters"
echo '{"autoMemoryDirectory":"own"}' > "$BJH/settings.json"; eq "memory BJ6: ... a relative one does not count" "$(bjs "$BJR")" "over 100 lines and 26000 characters"
echo '{"autoMemoryEnabled":false}' > "$BJH/settings.json"; eq "memory BJ6: with auto memory off nothing is loaded" "$(bjh "$BJR")|$(bjlog)" "|unchecked:hook_memory_index auto memory is off"
eq "memory BJ6: ... unless the variable turns it on" "$(bjs "$BJR" CLAUDE_CODE_DISABLE_AUTO_MEMORY=0)" "over 100 lines and 26000 characters"; rm "$BJH/settings.json"
eq "memory BJ6: ... and it turns it off" "$(bjh "$BJR" CLAUDE_CODE_DISABLE_AUTO_MEMORY=1)" ""
bjx 100 26004 "$BJH/projects/mine/memory/MEMORY.md"; eq "memory BJ6: CLAUDE_CODE_PROJECT_DIR_NAME, beside CLAUDE_CONFIG_DIR" "$(bjs "$BJR" CLAUDE_CONFIG_DIR="$BJH" CLAUDE_CODE_PROJECT_DIR_NAME=mine)|$(bjs "$BJR" CLAUDE_CODE_PROJECT_DIR_NAME=mine)" "over 100 lines and 26004 characters|over 100 lines and 26000 characters"
eq "memory BJ7: off by default" "$(bjh "$BJR" STK_HOOK_MEMORY_INDEX=)" ""
bjd(){ (cd "$1" && ABENV PATH="$ADPATH2" CLAUDE_DIR="$BJH" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$BJ/local" STK_NODE=testnode bash "$STK" doctor 2>&1) | grep '^[a-z]*  *memory_index:'; }
if has "$(bjd "$BJ/wt")" "warn   memory_index: over the limit: $BJM has 100 lines and 26000 characters"; then ok "memory BJ8: doctor warns"; else ko "memory BJ8: $(bjd "$BJ/wt")"; fi
eq "memory BJ8: ... and says when it did not look" "$(bjd "$BJ/plain")" "ok     memory_index: not checked for this folder: no $(bjdir "$BJ/plain")/MEMORY.md"
bimut 's/^            common = .*/            return top/'; eq "mutation BJ4: without the main checkout a worktree looks at an index that is not there" "$(bjh "$BJ/wt")" ""
bimut 's/ or chars > INDEX_CHARS$//'; bjx 100 25001 "$BJM"; eq "mutation BJ2: without the count of the characters it is not over" "$(bjs "$BJR")" "near 100 lines and 25001 characters"; unset BISTK

echo "== BK: rehome moves a closed session to the project of another folder, as /cd does with an open one (issue 14) =="
BK="$T/bk"; BKO="$BK/old.dir"; BKN="$BK/New dir_é&x|y\\z"; mkdir -p "$BKO" "$BKN" "$BK/other"
bkdir(){ printf '%s/home/projects/%s' "$BK" "$(printf '%s' "$1" | $PY -c 'import re,sys; print(re.sub("[^A-Za-z0-9]", "-", sys.stdin.buffer.read().decode()), end="")')"; }
BKA=$(bkdir "$BKO"); BKB=$(bkdir "$BKN"); BKS=bk000001-aaaa
bkr(){ (cd "$BK" && ABENV -u CLAUDE_CODE_SESSION_ID CLAUDE_DIR="$BK/home" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$BK/local" STK_CANON_PATH="$BK/canon" STK_NODE=testnode STK_LOCK_WAIT=1 ${BKENV:-BKENV=} bash "${BKSTK:-$STK}" "$@" 2>&1); }
# bknew: a closed session of $BKO, of ten days ago, that has worked in two more folders, with its folder beside it, a record and an older /cd
bknew(){ rm -rf "$BK/home" "$BK/local" "$BK/canon"; mkdir -p "$BKA/$BKS/tool-results" "$BK/home/sessions" "$BK/local/shard/-first" "$BK/canon"
  { printf '{"type":"user","cwd":"%s","timestamp":"2026-12-01T10:00:00Z","uuid":"u1","message":{"role":"user","content":"the text says \\"cwd\\":\\"%s\\""}}\n' "$BKO" "$BKO"
    printf '{"type":"relocated","relocatedCwd":"%s","sessionId":"%s"}\n' "$BKO" "$BKS"
    printf '{"type":"assistant","cwd":"%s","timestamp":"2026-12-01T10:01:00Z","uuid":"u2","message":{"role":"assistant","content":"x"}}\n' "$BK/other" "$BKO/sub"
    printf '{"type":"custom-title","customTitle":"stk-bk-fix","sessionId":"%s"}\n' "$BKS"; } > "$BKA/$BKS.jsonl"
  echo '{"customTitle":"stk-bk-fix"}' > "$BKA/$BKS/custom-title.json"; echo out > "$BKA/$BKS/tool-results/a.txt"
  chmod 600 "$BKA/$BKS.jsonl"; touch -t 202612010000 "$BKA/$BKS.jsonl"; cp -p "$BKA/$BKS.jsonl" "$BK/orig.jsonl"
  printf -- '---\nschema: v0\nsession_id: %s\nnode: testnode\nproject: old.dir\nproject_path: %s\nname: stk-bk-fix\nstatus: done\nstatus_source: user\nchildren:\n- {node: testnode, session_id: bkchild}\npilots:\n- {node: bravo, session_id: bkpilot}\nforked_from: {node: testnode, session_id: bkparent}\nlast_indexed_uuid: u2\n---\n## extracted\ngoal: g\n\n## user_notes\n- a note  <!-- nid:1 -->\n## a heading of mine\n' "$BKS" "$BKO" > "$BK/local/shard/-first/$BKS.md"; }
bktree(){ (cd "$BK" && find home local canon -type d | sort; cd "$BK" && find home local canon -type f ! -name '*.lock' -exec cksum {} + | sort -k3); }
bkmd="$BK/local/shard/-first/$BKS.md"
bkmtime(){ $PY -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns, oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$1"; }

bknew; BK0=$(bktree); BKX=$(bkr rehome --session "$BKS" --to "$BKN"); BKC=$?
eq "rehome BK1: without --apply nothing changes" "$BKC|$(bktree)" "0|$BK0"
if has "$BKX" "dry run: nothing changed" && has "$BKX" "$BKA/$BKS.jsonl" && has "$BKX" "$BKB/ (new)" && has "$BKX" "project old.dir -> $(basename "$BKN")" && has "$BKX" "no longer in $BKO/sub"; then ok "rehome BK1: ... and it says what it would do"; else ko "rehome BK1: $BKX"; fi
BKT=$(bkmtime "$BKA/$BKS.jsonl"); BKX=$(bkr rehome --session bk0000 --to "$BKN" --apply); eq "rehome BK2: done, from the prefix of an id" "$?" 0
eq "rehome BK2: the transcript is the one it was, and one line" "$(sed '$d' "$BKB/$BKS.jsonl" | cmp - "$BK/orig.jsonl" && tail -n 1 "$BKB/$BKS.jsonl")" "$(jq -nc --arg s "$BKS" --arg p "$BKN" '{type:"relocated",sessionId:$s,relocatedCwd:$p}')"
eq "rehome BK2: with its date and its mode" "$(bkmtime "$BKB/$BKS.jsonl")" "$BKT"
eq "rehome BK2: the folder beside it went too, and the old project has nothing left" "$(cat "$BKB/$BKS/custom-title.json" "$BKB/$BKS/tool-results/a.txt")|$(ls "$BKA")" '{"customTitle":"stk-bk-fix"}
out|'
eq "rehome BK2: scan sees the new project, in both fields, and the session as read" "$(bkr scan --all | jq -r '[.project_path,.encoded_project,.custom_title,.scan_status]|join("#")')" "$BKN#$(basename "$BKB")#stk-bk-fix#unchanged"
eq "rehome BK2: the record stays where it is with the new project, its links and its notes" "$(ls "$BK"/local/shard/*/*.md)|$(fmget "$bkmd" project)|$(fmget "$bkmd" project_path)|$(fmget "$bkmd" children)$(fmget "$bkmd" pilots)$(fmget "$bkmd" forked_from)|$(sed -n '/^## user_notes/,$p' "$bkmd")" \
  "$bkmd|$(basename "$BKN")|$BKN|[{'node': 'testnode', 'session_id': 'bkchild'}][{'node': 'bravo', 'session_id': 'bkpilot'}]{'node': 'testnode', 'session_id': 'bkparent'}|## user_notes
- a note  <!-- nid:1 -->
## a heading of mine"
BK0=$(bktree); BKX=$(bkr rehome --session "$BKS" --to "$BKN" --apply); eq "rehome BK2: a second time there is nothing to do" "$?|$BKX|$(bktree)" "0|[stk] rehome: $BKS is already in $BKN, nothing to do|$BK0"
bkr sync publish >/dev/null; bkr sync pull >/dev/null; bkr index >/dev/null; eq "rehome BK2: the canon has one record, and a pull does not bring the old project back" "$(jq -r .project_path "$BK/canon/index.jsonl")|$(find "$BK/canon" -name "$BKS.md" | wc -l | tr -d ' ')|$(fmget "$bkmd" project_path)" "$BKN|1|$BKN"
(cd "$BK/other" && BKX=$(ABENV CLAUDE_DIR="$BK/home" XDG_CONFIG_HOME="$T/xdg-none" STK_LOCAL="$BK/local" STK_CANON_PATH="$BK/canon" STK_NODE=testnode bash "$STK" rehome --session "$BKS" --to . --apply)); ln -s "$BKO" "$BK/link"
eq "rehome BK3: --to a relative path" "$(fmget "$bkmd" project_path)" "$BK/other"
bkr rehome --session "$BKS" --to "$BK/link" --apply >/dev/null; eq "rehome BK3: ... and back, through a link: the path is the real one" "$(fmget "$bkmd" project_path)|$(ls "$BKA")" "$BKO|$BKS
$BKS.jsonl"
bknew; rm "$bkmd"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; eq "rehome BK4: a session without a record gets none, and the pass files it in the new project" "$(find "$BK/local/shard" -name '*.md')|$(bkr scan | jq -r '.scan_status+" "+.encoded_project')" "|new $(basename "$BKB")"
bknew; bkr sync publish >/dev/null; rm "$bkmd"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; eq "rehome BK4: a record that only the canon has comes back with the new project" "$(fmget "$bkmd" project_path)" "$BKN"
bknew; mkdir "$BK/local/shard/-second"; cp "$bkmd" "$BK/local/shard/-second/"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; eq "rehome BK4: of two records from before, both" "$(fmget "$bkmd" project_path)|$(fmget "$BK/local/shard/-second/$BKS.md" project_path)" "$BKN|$BKN"
bknew; printf '{"type":"user","cwd":"/cut' >> "$BKA/$BKS.jsonl"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; eq "rehome BK4: after a last line cut short the new one is a line of its own" "$(bkr scan --all | jq -r .project_path)" "$BKN"
# done by hand halfway, as the page said up to 2.4.0: only the transcript moved
bknew; mkdir "$BKB"; mv "$BKA/$BKS.jsonl" "$BKB/"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; eq "rehome BK4: a transcript moved by hand gets the rest" "$(ls "$BKA")|$(ls "$BKB")|$(fmget "$bkmd" project_path)" "|$BKS
$BKS.jsonl|$BKN"

bknew; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; sedi "s/^project: .*/project: old.dir/; s|^project_path: .*|project_path: $BKO|" "$bkmd"; BKX=$(bkr rehome --session "$BKS" --to "$BKN" --apply)
eq "rehome BK4: a pass that had scanned before put the old project back: again, and only the record changes" "$(fmget "$bkmd" project_path)|$(grep -cE '^  (transcript|its folder|one line) ' <<<"$BKX")" "$BKN|0"
# what /cd leaves: the writers read the line too, not scan alone. bkcd: a session without a record, moved, and a note on it
bkcd(){ bknew; rm "$bkmd"; printf '{"type":"relocated","relocatedCwd":"%s","sessionId":"%s"}\n' "$BK/other" "$BKS" >> "$BKA/$BKS.jsonl"; bkr note --session "$BKS" --kind present x >/dev/null; fmget "$(ls "$BK"/local/shard/*/"$BKS.md")" project_path; }
eq "rehome BK4: note on a session moved with /cd has the new project" "$(bkcd)" "$BK/other"
printf '{"type":"user","cwd":"%s","uuid":"u9","message":{"content":"\377"}}\n' "$BKO" >> "$BKA/$BKS.jsonl"; eq "rehome BK4: a line with a byte that is not UTF-8 counts, for scan and for rehome" "$(bkr scan --all | jq -r .project_path)|$(bkr rehome --session "$BKS" --to "$BK/other" | grep -c "no longer in $BKO$")" "$BKO|1"
bknew; mkdir -p "$BKO/.claude/worktrees/w" "$BK/w2/.claude/worktrees/w"; bkr rehome --session "$BKS" --to "$BKO/.claude/worktrees/w" --apply >/dev/null; BKX=$(fmget "$bkmd" project); bkr rehome --session "$BKS" --to "$BK/w2/.claude/worktrees/w" --apply >/dev/null
eq "rehome BK4: into a worktree of the same repo the project stays the repo's, of another one it does not" "$BKX|$(fmget "$bkmd" project)" "old.dir|w"
bknew; mkdir "$BK/home/projects/mine"; BKENV="CLAUDE_CONFIG_DIR=$BK/home CLAUDE_CODE_PROJECT_DIR_NAME=mine"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; BKX=$(ls "$BK/home/projects/mine")
BKENV="CLAUDE_CONFIG_DIR=$BK/home CLAUDE_CODE_PROJECT_DIR_NAME=../out"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; unset BKENV
eq "rehome BK4: CLAUDE_CODE_PROJECT_DIR_NAME, and a value that Claude Code ignores" "$BKX|$(ls "$BKB")|$(ls "$BK/home")" "$BKS
$BKS.jsonl|$BKS
$BKS.jsonl|projects
sessions"

# BK5: what it refuses, with nothing changed, and the same without the check. bkno <what> <words of the reason> <args...>
bkno(){ local what="$1" words="$2" x c; shift 2; BK0=$(bktree); x=$(bkr rehome "$@" --apply); c=$?; if [ "$c" -ne 0 ] && has "$x" "$words" && ! has "$x" Traceback && [ "$(bktree)" = "$BK0" ]; then ok "rehome BK5: refused, $what"; else ko "rehome BK5: $what (exit $c): $x"; fi; }
# bkmut <file> <sed> <what> <args...>: with the check taken out the same command goes on, or fails later
bkmut(){ local f="$1" s="$2" what="$3" x; shift 3; rm -rf "$BK/m"; mkdir -p "$BK/m/bin"; cp "$STK" "$BK/m/bin/"; cp -R "$H" "$BK/m/helpers"; sedi "$s" "$BK/m/$f"; cmp -s "$HERE/../$f" "$BK/m/$f" && ko "mutation BK5: '$s' changed nothing"
  x=$(BKSTK="$BK/m/bin/stk" bkr rehome "$@" --apply); if has "$x" "Nothing changed" || ! has "$x" "[stk] rehome: $BKS -> " && ! has "$x" Traceback; then ko "mutation BK5: $what is refused all the same, or nothing ran: $x"; else ok "mutation BK5: without its check, $what is not refused"; fi; }
bknew; sleep 60 & BKP=$!; printf '{"pid":%s,"sessionId":"%s"}' "$BKP" "$BKS" > "$BK/home/sessions/1.json"
bkno "a session open in a tab, with the way out" "is OPEN now (pid $BKP): type /cd <folder> in it" --session "$BKS" --to "$BKN"
bkmut bin/stk '/rehome: \$sid is OPEN now/d' "an open session" --session "$BKS" --to "$BKN"; kill "$BKP"; wait "$BKP" 2>/dev/null
bknew; BKENV="CLAUDE_CODE_SESSION_ID=$BKS" bkno "the session that asks" "is OPEN now (pid this one)" --session "$BKS" --to "$BKN"
bkno "a folder that is not there" "--to $BK/none is not a folder on this node" --session "$BKS" --to "$BK/none"
bkmut helpers/rehome.py 's/if not os.path.isdir(to):/if False:/' "a folder that is not there" --session "$BKS" --to "$BK/none"
bknew; mkdir "$BKB"; cp "$BKA/$BKS.jsonl" "$BKB/"; bkno "two transcripts of one session" "has 2 transcripts, and one is needed: " --session "$BKS" --to "$BKN"
bkmut helpers/rehome.py 's/    if len(found) != 1:/    found = found[:1]\n    if False:/' "a session with two transcripts" --session "$BKS" --to "$BKN"
bknew; mkdir -p "$BKB/$BKS"; echo mine > "$BKB/$BKS/x"; bkno "two folders beside it" "has 2 folders beside its transcript, and only one can go there: " --session "$BKS" --to "$BKN"
bkmut helpers/rehome.py 's/if len(beside) > 1:/if False:/' "a session with two folders" --session "$BKS" --to "$BKN"
bknew; echo 'no frontmatter' > "$bkmd"; bkno "a record that cannot be read" "unreadable record, left as it is" --session "$BKS" --to "$BKN"
bkmut helpers/rehome.py 's/except (OSError, ValueError) as e:/except KeyError as e:/' "a record that cannot be read" --session "$BKS" --to "$BKN"
bknew; bkr sync publish >/dev/null; mkdir "$BK/canon/testnode/-second"; echo 'no frontmatter' > "$BK/canon/testnode/-second/$BKS.md"; rm "$bkmd"; bkno "a record that cannot be read, and only the canon has" "unreadable record, left as it is" --session "$BKS" --to "$BKN"
bknew; mv "$BKA/$BKS.jsonl" "$BKA/real"; ln -s real "$BKA/$BKS.jsonl"; bkno "a transcript that is a link" "$BKS.jsonl is a link: put the real file in its place" --session "$BKS" --to "$BKN"
bkmut helpers/rehome.py 's/if os.path.islink(p) or os.path.isdir(p) == (p == path):/if False:/' "a link" --session "$BKS" --to "$BKN"
bknew; mv "$BKA/$BKS" "$BKA/real"; ln -s real "$BKA/$BKS"; bkno "a folder beside it that is a link" "$BKS is a link: put the real folder in its place" --session "$BKS" --to "$BKN"
bknew; rm -r "$BKA/$BKS"; mkdir "$BKB"; echo x > "$BKB/$BKS"; bkno "a file where the folder beside it goes" "is not what Claude Code puts there" --session "$BKS" --to "$BKN"
if BKL="$BK/$(printf 'n\377')" && mkdir "$BKL" 2>/dev/null; then bknew; bkno "a folder whose name is not UTF-8" "is not UTF-8, and a transcript cannot hold it" --session "$BKS" --to "$BKL"; else skip "rehome BK5: this disk takes only names in UTF-8"; fi
bknew; BKL="$BK/$(printf 'l%.0s' {1..200})"; mkdir -p "$BKL"; bkno "a path whose project folder is not known" "is too long to know the name" --session "$BKS" --to "$BKL"
bkmut helpers/limits.py 's/return name if len(name) <= 200 else ""/return name/' "a long path" --session "$BKS" --to "$BKL"
bknew; rm -r "$BKA"; bkno "a session without its transcript" "has a record and no transcript on this node" --session "$BKS" --to "$BKN"
bknew; mkdir -p "$BK/canon/bravo/-x"; cp "$bkmd" "$BK/canon/bravo/-x/bkbravo1.md"; bkno "a session of another node" "is a session of node bravo" --session bkbravo1 --to "$BKN"
bkno "an id that nothing has" "no session 'zz'" --session zz --to "$BKN"
bkno "no --to" "--session <id> and --to <folder> required" --session "$BKS"
bkno "an argument it does not know" "unknown argument '--dry-run'" --session "$BKS" --to "$BKN" --dry-run
if BKX=$(bkr -u bravo rehome --session "$BKS" --to "$BKN"); then ko "rehome BK5: -u accepted"; else eq "rehome BK5: refused, on another node with -u" "$(grep -c "supported only with" <<<"$BKX")" 1; fi
python3 - "$BK/local/shard.lock" <<'PYX' & BKP=$!
import fcntl, sys, time
fh = open(sys.argv[1], "a"); fcntl.flock(fh, fcntl.LOCK_EX); open(sys.argv[1] + ".held.lock", "w"); time.sleep(30)
PYX
for _ in {1..100}; do [ -e "$BK/local/shard.lock.held.lock" ] && break; sleep 0.1; done
bkno "while another command writes the records" "another stk process holds" --session "$BKS" --to "$BKN"; kill "$BKP"; wait "$BKP" 2>/dev/null
if [ "$(id -u)" = 0 ]; then skip "rehome BK5: root writes everywhere"; else
  bknew; mkdir "$BKB"; chmod 500 "$BKB"; bkno "a project folder where it cannot write" "$BKB is not a folder where this user can write" --session "$BKS" --to "$BKN"
  bkmut helpers/rehome.py 's/if not os.path.isdir(d) or not os.access(d, os.W_OK | os.X_OK):/if False:/' "a folder where it cannot write" --session "$BKS" --to "$BKN"; chmod 700 "$BKB"
  bknew; chmod 400 "$BKA/$BKS.jsonl"; bkno "a transcript that it cannot write" "$BKS.jsonl cannot be read and written by this user" --session "$BKS" --to "$BKN"
  bkmut helpers/rehome.py 's/if not os.access(path, os.R_OK | os.W_OK):/if False:/' "a transcript that it cannot write" --session "$BKS" --to "$BKN"; chmod 600 "$BKA/$BKS.jsonl"
fi
BKD=$(mktemp -d /dev/shm/stk-bk.XXXXXX 2>/dev/null) || BKD=""
if [ -z "$BKD" ] || [ "$(df -P "$BKD" | awk 'END{print $6}')" = "$(df -P "$BK" | awk 'END{print $6}')" ]; then skip "rehome BK5: no second disk here"; else
  bknew; ln -s "$BKD" "$BKB"; bkno "a project folder on another disk" "is on another disk than" --session "$BKS" --to "$BKN"
  bkmut helpers/rehome.py 's/if os.stat(d).st_dev != os.stat(src).st_dev:/if False:/' "another disk" --session "$BKS" --to "$BKN"
fi
[ -z "$BKD" ] || rm -r "$BKD"

# BK6: stopped before each operation on the disk, killed or with an error, then run again. A write is stopped halfway.
bknew; cat > "$BK/stops.py" <<'PYX'
import errno, glob, os, runpy, shutil, signal, sys
bk, helper, sid, new, note = sys.argv[1:]
home, orig = bk + "/home", open(bk + "/orig.jsonl", "rb").read()
sys.path.insert(0, os.path.dirname(helper))
for d in ("home", "local"): shutil.copytree(f"{bk}/{d}", f"{bk}/{d}.0", symlinks=True)
def run(stop, how):
    """-> (its exit, the operation where it was stopped)"""
    pid = os.fork()
    if pid == 0:
        n = [0]
        def wrap(name, real):
            def f(*a, **k):
                if name == "mkdir" and os.path.isdir(a[0]): return real(*a, **k)
                n[0] += 1
                if n[0] == stop:
                    if name == "write": real(a[0], a[1][:len(a[1]) // 2])
                    open(bk + "/at", "w").write(name)
                    if how == "kill": os.kill(os.getpid(), signal.SIGKILL)
                    raise OSError(errno.ENOSPC, "No space left on device")
                return real(*a, **k)
            return f
        for name in ("mkdir", "write", "fsync", "chmod", "replace", "rename"): setattr(os, name, wrap(name, getattr(os, name)))
        sys.stdout = sys.stderr = open(bk + "/said", "w")
        sys.argv = [helper, "--session", sid, "--node", "testnode", "--to", new, "--projects", home + "/projects", "--shard", bk + "/local/shard", "--apply"]
        code = 0
        try: runpy.run_path(helper, run_name="__main__")
        except SystemExit as e: code = 1 if e.code else 0; print(e.code)
        except BaseException as e: code = 9; print("Traceback", repr(e))
        sys.stdout.flush(); os._exit(code)
    code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    return code, open(bk + "/at").read() if os.path.exists(bk + "/at") else ""
def state(done):
    """what is wrong"""
    t, d = glob.glob(home + f"/projects/*/{sid}.jsonl"), glob.glob(home + f"/projects/*/{sid}/tool-results/a.txt")
    md, bad = glob.glob(bk + f"/local/shard/*/{sid}.md"), []
    if len(t) != 1 or not open(t[0], "rb").read().startswith(orig): bad.append(f"transcripts {t}")
    if len(d) != 1: bad.append(f"folders {d}")
    if len(md) != 1 or note not in open(md[0]).read(): bad.append(f"records {md}")
    if done and not bad:
        import rehome
        if rehome.last_folder(t[0]) != new or os.path.dirname(t[0]) != d[0].split(f"/{sid}/")[0]: bad.append("not in the new project")
        if f"project_path: {new}" not in open(md[0]).read(): bad.append("record of the old project")
    return bad
for how in ("kill", "error"):
    ops, stop = [], 0
    while True:
        stop += 1
        for d in ("home", "local"): shutil.rmtree(f"{bk}/{d}"); shutil.copytree(f"{bk}/{d}.0", f"{bk}/{d}", symlinks=True)
        if os.path.exists(bk + "/at"): os.unlink(bk + "/at")
        code, at = run(stop, how)
        if not at: break
        ops.append(at)
        bad = state(False) + ([] if code == (-9 if how == "kill" else 1) else [f"exit {code} {open(bk + '/said').read()}"])
        if how == "error" and at in ("mkdir", "write", "fsync") and open(glob.glob(home + f"/projects/*/{sid}.jsonl")[0], "rb").read() != orig: bad.append("half a line is left")
        code, _ = run(0, how)
        bad += state(True) + ([f"again: exit {code} {open(bk + '/said').read()}"] if code else [])
        if bad: print(how, stop, at, bad)
    print(how, " ".join(ops))
PYX
BKX=$($PY "$BK/stops.py" "$BK" "$(cd "$H" && pwd -P)/rehome.py" "$BKS" "$BKN" "- a note  <!-- nid:1 -->" 2>&1); BKW="mkdir write fsync chmod replace rename rename"
eq "rehome BK6: stopped at every step there is one transcript with all it had, and the same command does the rest" "$BKX" "kill $BKW
error $BKW"
sed 's/^            os.ftruncate(fd, before.st_size)$/            pass/' "$H/rehome.py" > "$BK/m/helpers/rehome.py"; rm -rf "$BK"/home.0 "$BK"/local.0; bknew
if has "$($PY "$BK/stops.py" "$BK" "$BK/m/helpers/rehome.py" "$BKS" "$BKN" "- a note  <!-- nid:1 -->" 2>&1)" "half a line is left"; then ok "mutation BK6: without the way back a full disk leaves half a line"; else ko "mutation BK6: nothing seen"; fi
bknew; sed 's/if .type == "relocated" then .relocatedCwd else .cwd end/.cwd/' "$STK" > "$BK/m/bin/stk"; bkr rehome --session "$BKS" --to "$BKN" --apply >/dev/null; eq "mutation BK2: scan that does not read the line has the old project" "$(BKSTK="$BK/m/bin/stk" bkr scan --all | jq -r .project_path)" "$BKO/sub"
awk '/^_resolve_encoded\(\)/ { on = 1 } on && /\(\$e \| folder\)/ { sub(/\(\$e \| folder\)/, "$e.cwd"); on = 0 } { print }' "$STK" > "$BK/m/bin/stk"; eq "mutation BK4: note that does not read the line has the old project" "$(cmp -s "$STK" "$BK/m/bin/stk" || BKSTK="$BK/m/bin/stk" bkcd)" "$BKO/sub"
echo "== BL: stk usage, the tokens of a day (usage.by_hour in the record, the transcripts that changed since, what is not counted) =="
BL="$T/bl"; BLP="$BL/claude/projects"; BLC="$BL/canon"; BLR="$BL/local/shard/-p"
blenv(){ env -u STK_TIMEZONE -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_LOCK STK_CANON_GIT=off STK_LOCAL="$BL/local" STK_CANON_PATH="$BLC" CLAUDE_DIR="$BL/claude" XDG_CONFIG_HOME="$T/xdg-none" STK_NODE=testnode TZ=UTC "$@"; }
bl(){ blenv ${BLTZ+STK_TIMEZONE="$BLTZ"} bash "${BLSTK:-$STK}" "$@" 2>&1; }
BLTZ=Europe/Rome
# blt <sid> <file time> <line>...: a transcript; blrec <sid> [frontmatter lines] [node]: a record, in the staging or in the canon of another node
blt(){ local f="$BLP/-p/$1.jsonl" at="$2"; shift 2; mkdir -p "$BLP/-p"; printf '%s\n' "$@" > "$f"; TZ=UTC touch -t "$at" "$f"; }
blrec(){ local d="$BLR"; [ -z "${3:-}" ] || d="$BLC/$3/-p"; mkdir -p "$d"; printf -- '---\nschema: v0\nsession_id: %s\nnode: %s\nproject: shop\nstatus: done\n%s---\n## extracted\n\n## user_notes\n' "$1" "${3:-testnode}" "${2:+$2
}" > "$d/$1.md"; }
blout(){ bl usage "$@" --json | jq -c '[.rows[].output] | add // 0'; }       # output tokens of the range
bldays(){ bl usage "$@" --json | jq -c 'reduce .rows[] as $r ({}; .[$r.day] += $r.output)'; }
blnotes(){ bl usage "$@" --json | jq -r '.notes[]'; }
# sum of the files of the tracker, to see that nothing is written
blsum(){ find "$BL/local" "$BLC" "$BLP" -type f -exec cksum {} + | LC_ALL=C sort | cksum; }
blfix(){ rm -rf "$BL"; mkdir -p "$BL/claude" "$BLC"
    # night: an answer on two lines across the hour, calls around midnight in Rome (23:00 UTC in winter), a subagent
    blt night 202612030000 "$(ahl n1 5 '{}' 2026-12-01T21:59:59.000Z)" "$(ahl n1 10 '{}' 2026-12-01T22:00:01.000Z)" "$(ahl n2 200 '{}' 2026-12-01T22:59:59.999Z)" "$(ahl n3 3000 '{}' 2026-12-01T23:00:00.000Z)"
    mkdir -p "$BLP/-p/night/subagents"; ahl n4 40000 '{"message":{"model":"model-b"}}' 2026-12-02T09:30:00.000Z > "$BLP/-p/night/subagents/agent-1.jsonl"; TZ=UTC touch -t 202612030000 "$BLP/-p/night/subagents/agent-1.jsonl"
    # clock: the 25th of October 2026 has 25 hours in Rome, from 22:00 UTC of the 24th to 23:00 UTC of the 25th
    blt clock 202610270000 "$(ahl k1 1 '{}' 2026-10-24T21:59:00Z)" "$(ahl k2 10 '{}' 2026-10-24T22:00:00Z)" "$(ahl k3 100 '{}' 2026-10-25T22:59:00Z)" "$(ahl k4 1000 '{}' 2026-10-25T23:00:00Z)"
    blrec night 'last_activity_at: 2026-12-02T09:30:00Z'; blrec clock 'last_activity_at: 2026-10-25T23:00:00Z'; bl publish > "$BL/publish.out"; }
blfix
eq "usage BL1: the record has the counts by UTC hour, of the last line of each call" "$(ahu night "$BLR" '.by_hour | map_values(map_values(.output))')" '{"2026-12-01T22Z":{"model-a":210},"2026-12-01T23Z":{"model-a":3000},"2026-12-02T09Z":{"model-b":40000}}'
eq "usage BL1: the hours add up to by_model, for every kind of token" "$(ahu night "$BLR" '[([.by_hour[]["model-a"] // empty] | [(map(.input)|add),(map(.output)|add),(map(.cache_read)|add),(map(.cache_write)|add)]), (.by_model["model-a"] | [.input,.output,.cache_read,.cache_write])] | .[0] == .[1]')" "true"
eq "usage BL1: the index carries them" "$(jq -c 'select(.session_id=="night").usage.by_hour["2026-12-02T09Z"]["model-b"].output' "$BLC/index.jsonl")" "40000"
eq "usage BL2: midnight is the one of the time zone" "$(bldays --since 2026-12-01 --until 2026-12-02)" '{"2026-12-01":210,"2026-12-02":43000}'
eq "usage BL2: ... and in UTC the same records give other days" "$(BLTZ=UTC bldays --since 2026-12-01 --until 2026-12-02)" '{"2026-12-01":3210,"2026-12-02":40000}'
eq "usage BL2: the day on which the clocks go back" "$(bldays --since 2026-10-24 --until 2026-10-26)|$(blout 2026-10-25)" '{"2026-10-24":1,"2026-10-25":110,"2026-10-26":1000}|110'
eq "usage BL2: both ends of a range count, and a range without a start begins with the first call" "$(blout --since 2026-12-02 --until 2026-12-02)|$(bl usage --until 2026-10-25 --json | jq -c '[.since,.until]')" '43000|["2026-10-24","2026-10-25"]'
BLO=$(bl usage 2026-12-02)
eq "usage BL3: the table: title, total, models by output, project" "$(printf '%s\n' "$BLO" | awk '{print $1, $2, $3}' | sed -n '1p;3,8p' | paste -sd'|' -)" "Tokens, 2026-12-02 (Europe/Rome)|total 43.0k 2|by model |model-b 40.0k 1|model-a 3.0k 1|by project |shop 43.0k 2"
eq "usage BL3: ... and it says where the numbers come from" "$(printf '%s\n' "$BLO" | tail -1)" "1 session: 1 from the records, 0 measured now from the transcripts of testnode"
# BL4: what changed after the publish, and what has no record; nothing is written
ahl n5 500000 '{}' 2026-12-02T10:00:00Z >> "$BLP/-p/night.jsonl"; blt loose 202612030000 "$(ahl l1 6000000 '{"cwd":"/x/first"}' 2026-12-02T08:00:00Z)" '{"type":"relocated","relocatedCwd":"/x/tools"}'; BLB=$(blsum)
eq "usage BL4: a transcript that changed after its record, and one without a record, are measured now" "$(bl usage 2026-12-02 --json | jq -c '[.sessions, (.rows | group_by(.project) | map([.[0].project, (map(.output) | add)]))]')" '[{"record":0,"line":0,"transcript":2},[["shop",543000],["tools",6000000]]]'
eq "usage BL4: ... and nothing is written" "$(blsum)" "$BLB"
# BL5: the transcript goes, moves, or gives no counts any more
rm "$BLP/-p/loose.jsonl"; bl publish >/dev/null; mkdir -p "$BLP/-elsewhere"; mv "$BLP/-p/night.jsonl" "$BLP/-p/night" "$BLP/-elsewhere/"; eq "usage BL5: a transcript that moved counts once" "$(blout 2026-12-02)" "543000"
printf '{"type":"user"}\n' > "$BLP/-elsewhere/night.jsonl"; rm -r "$BLP/-elsewhere/night"; eq "usage BL5: one that gives no counts any more leaves those of the record" "$(blout 2026-12-02)" "543000"
bl publish >/dev/null; eq "usage BL5: ... after a publish too" "$(blout 2026-12-02)|$(ahu night "$BLR" '.by_hour["2026-12-02T10Z"]["model-a"].output')" "543000|500000"
rm -r "$BLP/-elsewhere"; eq "usage BL5: without a transcript the record is enough" "$(blout 2026-12-02)|$(blnotes 2026-12-02)" "543000|"
# BL6: a record that has the tokens and not the hours is named on the days that it can regard, and on no other
blfix; BLU='usage: {source: transcript, by_model: {model-a: {input: 1, output: 7000, cache_read: 3, cache_write: 4}}}'
blrec oldrec "last_activity_at: 2026-12-05T10:00:00Z
$BLU"; bl publish >/dev/null
eq "usage BL6: on the day of its last activity" "$(blout 2026-12-05)|$(blnotes 2026-12-05)" "0|testnode: 1 session active in these days, 7.0k output in all, not counted: their records do not say on which day"
eq "usage BL6: after it, nothing to say" "$(blnotes 2026-12-06)" ""
eq "usage BL6: before it, without a known start" "$(blnotes 2026-12-04)" "1 session without the hours ended after these days, and when they began is not known: some of their tokens may be of these days"
blrec oldrec "started_at: 2026-12-04T10:00:00Z
last_activity_at: 2026-12-05T10:00:00Z
$BLU"; bl publish >/dev/null; eq "usage BL6: with a start, from there on" "$(blnotes 2026-12-03)|$(blnotes 2026-12-04 | grep -c 'do not say on which day')" "|1"
blrec oldrec 'last_activity_at: 2026-12-05T10:00:00Z'; bl publish >/dev/null; eq "usage BL6: a record without any count is not a zero" "$(blnotes 2026-12-05)|$(blnotes 2026-12-06)" "1 session of these days never measured: there is a record, and no count of the tokens|"
blt oldrec 202612060000 "$(ahl o1 7 '{}' 2026-12-05T10:00:00Z)"; blrec oldrec "last_activity_at: 2026-12-05T10:00:00Z
$BLU"; eq "usage BL6: where the transcript is still there its hours are measured, by usage and by publish" "$(blout 2026-12-05)|$(blnotes 2026-12-05)|$(bl publish | grep -c ' 1 records updated')|$(ahu oldrec "$BLR" '.by_hour["2026-12-05T10Z"]["model-a"].output')" "7||1|7"
# BL7: the other nodes: with the hours, with an older stk, silent for long
BLH='usage: {source: transcript, by_model: {model-a: {input: 1, output: 900, cache_read: 3, cache_write: 4}}, by_hour: {2026-12-02T11Z: {model-a: {input: 1, output: 900, cache_read: 3, cache_write: 4}}}, measured_at: "2026-12-02T12:00:00Z"}'
blfix; blrec b1 "last_activity_at: 2026-12-02T11:00:00Z
$BLH" bravo; blrec c1 "last_activity_at: 2026-12-02T11:00:00Z
$BLU" charlie; blrec d1 "last_activity_at: 2026-09-02T11:00:00Z
$BLU" delta; blrec e1 'last_activity_at: 2026-12-02T11:00:00Z' echo; bl index >/dev/null
BLV="None of its records has the hours: its stk is of an older version, or what it published since the update is not here"
eq "usage BL7: the node with the hours is counted, the one with an older stk is named" "$(blout 2026-12-02)|$(blnotes 2026-12-02 | sed -n 1,3p | paste -sd'|' -)" "43900|bravo: as of its last measure, 2026-12-02 13:00: what it used later, if anything, is not here|charlie: NOT counted. $BLV (1 session active in these days, 7.0k output in all)|echo: NOT counted. $BLV"
eq "usage BL7: ... also on a day on which it has no session; after its last measure the other one is named too" "$(blnotes 2026-12-04 | cut -d: -f1 | paste -sd, -)|$(blnotes 2026-12-01 | cut -d: -f1 | sed -n 1,2p | paste -sd, -)" "bravo,charlie,echo|charlie,echo"
eq "usage BL7: a node silent for more than a month is named in its own days alone" "$(blnotes 2026-12-04 | grep -c delta)|$(blnotes 2026-09-20 | grep -c '^delta: NOT counted')" "0|1"
blrec f1 'usage: {source: no-requests, measured_at: "2026-12-02T12:00:00Z"}' foxtrot; bl index >/dev/null; eq "usage BL7: a node whose only record has no calls is not an older one" "$(blnotes 2026-12-02 | grep '^foxtrot')" "foxtrot: as of its last measure, 2026-12-02 13:00: what it used later, if anything, is not here"
# one session in the records of two nodes, in both orders of the index: the one with more tokens, and the transcript here when the other has no counts
blfix; blrec two "last_activity_at: 2026-12-02T11:00:00Z
$BLH" bravo; blrec two "last_activity_at: 2026-12-02T10:00:00Z
${BLH//900/5000}" charlie; bl index >/dev/null; BLB=$(blout 2026-12-02); sed 's/2026-12-02T10:00:00Z/2026-12-02T15:00:00Z/' "$BLC/charlie/-p/two.md" > "$BL/two"; cp "$BL/two" "$BLC/charlie/-p/two.md"; bl index >/dev/null
eq "usage BL7: a session that two nodes have counts once, with the larger count" "$BLB|$(blout 2026-12-02)" "48000|48000"
blfix; blrec night 'last_activity_at: 2026-12-02T11:00:00Z' bravo; rm "$BLR/night.md"; rm -rf "$BLC/testnode"; bl index >/dev/null; eq "usage BL7: ... and the transcript here counts when the record of the other node has no count" "$(blout 2026-12-02)" "43000"
# BL8: what cannot be read, and what the record says in another form
blfix; blt odd 202612030000 '{"type":"assistant","requestId":"r1","timestamp":"2026-12-02T10:00:00Z","message":{"model":"model-a","usage":{"tokens_out":9}}}'; BLX="1 session whose transcript cannot be read, or is of a format that stk does not know: what they used since their last measure is not counted"
eq "usage BL8: an unknown format is said" "$(blout 2026-12-02)|$(blnotes 2026-12-02)" "43000|$BLX"
blrec odd 'last_activity_at: 2026-12-02T10:00:00Z'; bl publish >/dev/null; eq "usage BL8: ... also when the record is the one that says it, and only on its days" "$(ahu odd "$BLR" .source)|$(blnotes 2026-12-02)|$(blnotes 2026-12-03)" "\"unknown-format\"|$BLX|"
printf '%s\n' '{"type":"assistant","requestId":"r1","timestamp":"2026-12-03T10:00:00Z","message":{"model":"model-a","usage":{"tokens_out":9}}}' > "$BLP/-p/night.jsonl"; rm -r "$BLP/-p/night"; bl publish >/dev/null
eq "usage BL8: ... and when the record keeps the counts of before, it says that they are not all" "$(ahu night "$BLR" '[.source,.incomplete]')|$(blout 2026-12-02)|$(blnotes 2026-12-02)|$(bl publish | grep -c ' 0 records updated')" '["transcript","unknown-format"]|43000|'"${BLX/1 session/2 sessions}|1"
rm "$BLP/-p/night.jsonl"; eq "usage BL8: ... also once the transcript is gone" "$(blnotes 2026-12-02)|$(blnotes 2026-12-01 | grep -c 'cannot be read')" "${BLX/1 session/2 sessions}|0"
blfix; blrec far 'started_at: "0001-01-01T00:00:00Z"
last_activity_at: "9999-12-31T23:59:59Z"'; bl publish >/dev/null; eq "usage BL8: a date out of the calendar stops nothing" "$(blout 2026-12-02)" "43000"
blfix; blrec odd "last_activity_at: 2026-12-02T10:00:00Z
usage: {by_model: 5, by_hour: {2026-12-02T10Z: [1]}}"; bl publish >/dev/null; eq "usage BL8: a record with something else in the field does not stop the others" "$(blout 2026-12-02)|$(blnotes 2026-12-02)" "43000|$BLX"
blt odd 202612030000 "$(ahl u1 5 '{}' 2026-12-02T10:00:00Z)" "$(ahl u2 60 '{"timestamp":null}')"; blrec odd 'last_activity_at: 2026-12-02T10:00:00Z'; bl publish >/dev/null
eq "usage BL8: a call without a date is in no day, and is said" "$(ahu odd "$BLR" '.by_hour.unknown["model-a"].output')|$(blout 2026-12-02)|$(blnotes 2026-12-02)" "60|43005|testnode: 1 session active in these days, 60 output in all, not counted: their records do not say on which day"
# BL9: nothing there
blfix; eq "usage BL9: a day without calls" "$(bl usage 2026-12-20 | sed -n 2,3p | paste -sd'|' -)" "  no call found in these days|0 sessions: 0 from the records, 0 measured now from the transcripts of testnode"
cp "$BLP/-p/night.jsonl" "$BLP/-p/agent-1.jsonl"; eq "usage BL9: a subagent beside the sessions, as old versions of Claude Code wrote it, is not one" "$(blout 2026-12-02)" "43000"; rm "$BLP/-p/agent-1.jsonl"
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13; do blt "s$i" 202612200000 "$(ahl "s$i" "$i" "{\"cwd\":\"/x/p$i\"}" 2026-12-20T10:00:00Z)"; done
eq "usage BL9: after twelve projects one line has the others, unless it is one alone" "$(bl usage 2026-12-20 | grep -c '^  p[0-9]')|$(blt s14 202612200000 "$(ahl s14 14 '{"cwd":"/x/p14"}' 2026-12-20T10:00:00Z)"; bl usage 2026-12-20 | grep -A1 '^  p3 ' | awk '{print $1,$2,$3}' | paste -sd'|' -)" "13|p3 3 1|2 more 3"; rm "$BLP"/-p/s[0-9]*.jsonl
eq "usage BL9: without a record a session counts as long as its transcript is there, and it says so" "$(blnotes 2026-10-25)|$(blnotes 2026-10-26 | wc -l | tr -d ' ')" "testnode has no transcript and no count older than 2026-10-27: a session without a record that ended before is not counted|1"
rm "$BLC/index.jsonl"; eq "usage BL9: without an index the transcripts are measured, and it says so" "$(blout 2026-12-02)|$(blnotes 2026-12-02 | sed 's/ (.*)//')" "43000|No index of the records here: only the transcripts of this node. To have it: stk publish"
eq "usage BL9: ... with canon_mode=ssh another command brings it" "$(blenv "${ONHOST[@]}" bash "$STK" usage 2026-12-02 --json | jq -r '.notes[]' | grep -c 'To have it: stk sync pull')" "1"
# BL10: today, the time zone of the config, and what is refused
blfix; BLN=$(date -u +%Y-%m-%dT%H:%M:%SZ); blt now "$(date -u +%Y%m%d%H%M)" "$(ahl w1 77 '{}' "$BLN")"
eq "usage BL10: without a day it is today" "$(BLTZ=UTC blout)|$(BLTZ=UTC blout today)|$(BLTZ=UTC blout --since 1d)|$(BLTZ=UTC blout yesterday)" "77|77|77|0"
mkdir -p "$BL/xdg/session-tracker"; echo 'timezone = Asia/Tokyo' > "$BL/xdg/session-tracker/config"; blz(){ blenv XDG_CONFIG_HOME="$BL/xdg" "$@" bash "$STK" usage 2026-12-02 --json | jq -c '[.timezone,([.rows[].output]|add)]'; }
eq "usage BL10: the time zone: the file, the variable before it, the system without either" "$(blz)|$(blz STK_TIMEZONE=UTC)|$(blenv TZ=Europe/Rome bash "$STK" usage 2026-12-02 --json | jq -c '[.timezone,([.rows[].output]|add)]')" '["Asia/Tokyo",43210]|["UTC",40000]|["CET",43000]'
eq "usage BL10: doctor knows the key, and refuses a zone that is not one" "$(blenv XDG_CONFIG_HOME="$BL/xdg" bash "$STK" doctor | grep -E 'timezone')|$(BLTZ=Mars/Base bl doctor | grep -c '^error  timezone: `Mars/Base` is not')" "ok     timezone: Asia/Tokyo|1"
blno(){ local o rc; o=$(bl usage "$@"); rc=$?; eq "usage BL10: refused: $*" "$rc|$(printf '%s\n' "$o" | wc -l | tr -d ' ')|$(printf '%s' "$o" | grep -c '^stk: usage: ')" "1|1|1"; }
blno 2026-13-01; blno 20261202; blno 3d; blno --until 3d; blno 2026-12-01 2026-12-02; blno 2026-12-01 --until 2026-12-02; blno --since 2026-12-02 --until 2026-12-01; blno 2999-01-01; blno --day 2026-12-01; blno ''
BLTZ=Mars/Base; blno 2026-12-01; BLTZ=../etc/passwd; blno 2026-12-01; BLTZ=Europe/Rome
# BL12 (issue 94): what was used stays used when a part of the transcript is gone. blsub: the file of the subagent goes, the session is resumed
blsub(){ blfix; rm -r "$BLP/-p/night"; ahl n6 7 '{}' 2026-12-20T10:00:00Z >> "$BLP/-p/night.jsonl"; }
blnight(){ ahu night "$BLR" '[(.by_model | map_values(.output)), .subagents.output, ([.by_hour[][].output] | add)]'; }
blsub; eq "usage BL12: without the file of a subagent, stk usage gives what the record had and what is new" "$(blout 2026-12-02)|$(blout 2026-12-20)" "43000|7"
bl publish >/dev/null; eq "usage BL12: ... and so does the record" "$(blnight)|$(blout 2026-12-02)" '[{"model-a":3217,"model-b":40000},40000,43217]|43000'
ahl n6 7 '{}' 2026-12-20T10:00:00Z > "$BLP/-p/night.jsonl"; eq "usage BL12: a transcript that got shorter takes nothing away" "$(bl publish | grep -c ' 0 records updated')|$(blnight)" '1|[{"model-a":3217,"model-b":40000},40000,43217]'
ahl n6 9 '{}' 2026-12-20T10:00:00Z >> "$BLP/-p/night.jsonl"; bl publish >/dev/null; eq "usage BL12: an answer that goes on is not counted twice" "$(blnight)" '[{"model-a":3219,"model-b":40000},40000,43219]'
blfix; blrec night "usage: {source: transcript, by_model: {model-a: {input: 3, output: 3210, cache_read: 0, cache_write: 0}, model-b: {input: 1, output: 90000, cache_read: 0, cache_write: 0}}}"; bl publish >/dev/null
eq "usage BL12: what a record without the hours had more has no day" "$(ahu night "$BLR" '[.by_model["model-b"].output, .by_hour.unknown["model-b"], .by_hour.unknown["model-a"]]')" '[90000,{"input":0,"output":50000,"cache_read":0,"cache_write":0},null]'
blsub; mkdir -p "$BLP/-p/night/subagents"; ahl n7 300 '{}' 2026-12-20T11:00:00Z > "$BLP/-p/night/subagents/agent-2.jsonl"; bl publish >/dev/null
eq "usage BL12: subagents that are gone and new ones add up" "$(blnight)|$(bl publish | grep -c ' 0 records updated')" '[{"model-a":3517,"model-b":40000},40300,43517]|1'
blfix; blrec night "last_activity_at: 2026-12-02T09:30:00Z
usage: {source: transcript, subagents: {output: null}, by_model: {model-a: {input: 1, output: 9000, cache_read: 0, cache_write: 0}}}"; bl index >/dev/null
eq "usage BL12: a share of the subagents edited by hand stops neither stk usage nor publish" "$(blout 2026-12-02)|$(bl publish | grep -c ' 1 records updated')|$(blnight)" '43000|1|[{"model-a":9000,"model-b":40000},40000,49000]'
blfix; blrec night "usage: {source: transcript, by_model: 5}"; bl publish >/dev/null; eq "usage BL12: a field edited by hand gives way to the measure" "$(blnight)" '[{"model-a":3210,"model-b":40000},40000,43210]'
# BL11: a parent and its forks on one day: every call once
axfix; rm -rf "$BL"; mkdir -p "$BL/claude" "$BLC"; cp -R "$AXP" "$BLP"; rm "$BLP/-b/axsub.jsonl" "$BLP/-b/axgon.jsonl"
eq "usage BL11: a call that a fork copied counts once, in the day too" "$(blout 2026-12-01)" "$((230+7+7+12+9))"
cp "$AXP/-b/axgon.jsonl" "$BLP/-b/"; eq "usage BL11: a fork whose parent is gone may hold its calls, and it says so" "$(blnotes 2026-12-01 | grep 'fork' | cut -d' ' -f2-)" "session born from a fork may count some calls of the parent too"
rm "$BLP/-b/axgon.jsonl"
ahl r9 5000 > "$BL/sub"; mkdir -p "$BLP/-b/axnew/subagents"; cp "$BL/sub" "$BLP/-b/axnew/subagents/agent-1.jsonl"; blrec axnew; bl publish >/dev/null; BLB=$(ahu axnew "$BLR" '[.parent_calls, .by_model["model-a"].output]')
mv "$BLP/-a/axpar.jsonl" "$BL/par"; rm "$BLP/-b/axnew/subagents/agent-1.jsonl"; touch "$BLP/-b/axnew.jsonl"; bl publish >/dev/null; eq "usage BL12: a fork that loses its parent and a subagent keeps what the subagent used" "$BLB|$(ahu axnew "$BLR" '[.parent_calls, (.by_model["model-a"].output >= 5007)]')" '["excluded",5007]|["excluded",true]'
mv "$BL/par" "$BLP/-a/axpar.jsonl"; rm -r "$BLP/-b/axnew" "$BLR/axnew.md" "$BLC/testnode"; bl index >/dev/null
# mutations: a copy of bin and helpers with one change
blmut(){ rm -rf "$T/blm"; mkdir -p "$T/blm/bin"; cp "$STK" "$T/blm/bin/"; cp -R "$(cd "$H" && pwd)" "$T/blm/helpers"; python3 - "$T/blm/helpers/$1" "$2" "$3" <<'EOF'
import sys; p, old, new = sys.argv[1:]; s = open(p).read(); assert s.count(old) == 1, f"{old}: {s.count(old)}"; open(p, "w").write(s.replace(old, new))
EOF
    if cmp -s "$H/$1" "$T/blm/helpers/$1"; then ko "mutation BL: '$2' changed nothing"; fi; BLSTK="$T/blm/bin/stk"; }
blmut usage.py 'if parent and parent not in marked:' 'if False:'; eq "mutation BL11: without the rule of the forks the copies count" "$(blout 2026-12-01)" "$((230+107+107+12+16+100))"; unset BLSTK
blmut usage.py 'usage = keep_gone(old, usage)' 'pass'; blsub; bl publish >/dev/null; eq "mutation BL12: without it the record loses the subagent" "$(blnight)" '[{"model-a":3217},null,3217]'
blmut usage_report.py 'usage.keep_gone(u, got)' 'got'; blsub; eq "mutation BL12: ... and stk usage too" "$(blout 2026-12-02)" "3000"; unset BLSTK
blmut usage.py 'req[rid] = (' 'req[rid] = req.get(rid) or ('; blfix; eq "mutation BL1: with the first line of a call the hour changes" "$(ahu night "$BLR" '.by_hour["2026-12-01T21Z"]["model-a"].output')" "5"; unset BLSTK; blfix
blmut usage_report.py 'local = lambda at: at.astimezone(zone).date()' 'local = lambda at: at.date()'; eq "mutation BL2: without the time zone the days are the ones of UTC" "$(bldays --since 2026-12-01 --until 2026-12-02)" '{"2026-12-01":3210,"2026-12-02":40000}'
blmut usage_report.py 'if row and usage.is_fresh(had, path)' 'if row'; ahl n5 500000 '{}' 2026-12-02T10:00:00Z >> "$BLP/-p/night.jsonl"; eq "mutation BL4: without the look at the date what came after the publish is missing" "$(blout 2026-12-02)" "43000"
unset BLSTK; blfix; blrec oldrec "last_activity_at: 2026-12-05T10:00:00Z
$BLU"; blrec c1 "last_activity_at: 2026-12-02T11:00:00Z
$BLU" charlie; bl publish >/dev/null
blmut usage_report.py 'if (last and local(last) < since) or (first and local(first) > until):' 'if False:'; eq "mutation BL6: without the look at its dates it is named on every day" "$(blnotes 2026-12-09 | grep -c '^testnode: 1 session active')" "1"
blmut usage_report.py 'if other and no_hours[node]:' 'if False:'; eq "mutation BL7: without it the older node looks like a low consumption" "$(blnotes 2026-12-02 | grep -c 'NOT counted')" "0"
blmut usage_report.py ', key=output)' ', key=lambda r: -output(r))'; blrec two "last_activity_at: 2026-12-02T11:00:00Z
$BLH" bravo; blrec two "last_activity_at: 2026-12-02T10:00:00Z
${BLH//900/5000}" charlie; bl index >/dev/null; eq "mutation BL7: with the smaller count of two nodes tokens are lost" "$(blout 2026-12-02)" "43900"; rm -r "$BLC/bravo" "$BLC/charlie/-p/two.md"; unset BLSTK; bl index >/dev/null
blmut usage.py 'if usage["source"] == "unknown-format" else {}' 'if False else {}'; printf '%s\n' '{"type":"assistant","requestId":"r1","timestamp":"2026-12-03T10:00:00Z","message":{"model":"model-a","usage":{"tokens_out":9}}}' > "$BLP/-p/night.jsonl"; rm -r "$BLP/-p/night"; bl publish >/dev/null; rm "$BLP/-p/night.jsonl"
eq "mutation BL8: without the field nothing says that the counts are not all" "$(blnotes 2026-12-02 | grep -c 'cannot be read')" "0"
unset BLSTK; eq "mutation BL6, BL7: control, with the real code" "$(blnotes 2026-12-09 | grep -c '^testnode')|$(blnotes 2026-12-02 | grep -c 'NOT counted')" "0|1"
unset BLTZ
echo "== BN: the tokens of the sessions without a record (<node>/usage.jsonl) =="
BNF="$BL/local/shard/usage.jsonl"; BNC="$BLC/testnode/usage.jsonl"
bnfix(){ blfix; blt loose 202612030000 "$(ahl l1 6000 '{"cwd":"/x/first"}' 2026-12-02T08:00:00Z)" "$(ahl l2 500 '{"cwd":"/x/tools"}' 2026-12-02T09:00:00Z)" '{"type":"ai-title","aiTitle":"a secret title"}'; blt mute 202612030000 '{"type":"user","timestamp":"2026-12-02T08:00:00Z"}'; }
bnl(){ jq -c "select(.session_id == \"$1\") | $2" "${3:-$BNC}"; }                  # of a line of the file
bnage(){ sedi 's/"measured_at": "[^"]*"/"measured_at": "'"${1:-2000-01-01T00:00:00Z}"'"/' "$BNF"; cp "$BNF" "$BNC"; }   # as if measured then, and not in this same second
bnd(){ blout --since 2026-12-01 --until 2026-12-31; }
bnfix; BLB=$(bnd); bl publish > "$BL/out"
eq "no record BN1: publish writes a line for the session that has calls, in the staging and in the canon" "$(grep -c '0 records updated, 1 sessions without a record$' "$BL/out")|$(jq -r .session_id "$BNF" | paste -sd, -)|$(cmp "$BNF" "$BNC" && echo same)" "1|loose|same"
eq "no record BN1: the line has the counts and the name of the project, and nothing else of what was there" "$(bnl loose '[(keys | join(",")), .project, (.usage | keys | join(",")), .usage.by_hour["2026-12-02T08Z"]["model-a"].output]')|$(grep -c 'secret\|/x/' "$BNF")" '["last_activity_at,project,session_id,usage","tools","by_hour,by_model,cost_state,measured_at,source",6000]|0'
eq "no record BN1: the tokens are the same as before, now from the line, and stay when the transcript is gone" "$BLB|$(bnd)|$(bl usage 2026-12-02 --json | jq -c .sessions)|$(rm "$BLP/-p/loose.jsonl"; bnd)|$(bl publish >/dev/null; bnd)" '49710|49710|{"record":1,"line":1,"transcript":0}|49710|49710'
eq "no record BN1: ... and the answer says where they come from" "$(bl usage 2026-12-02 | grep 'from the records')" "2 sessions: 1 from the records, 1 without a record, 0 measured now from the transcripts of testnode"
eq "no record BN1: what ended before the first line is still not known" "$(blnotes 2026-10-25 | grep -c 'no count older than 2026-10-27')|$(rm "$BLP"/-p/*.jsonl; blnotes 2026-12-02 | grep -c 'no count older than 2026-12-03')|$(blnotes 2026-12-03 | grep -c 'no count older')" "1|1|0"
bnfix; rm -r "$BL/local" "$BLC"; bl publish >/dev/null; eq "no record BN1: the first publish of a node, with no folder yet" "$(jq -r .session_id "$BNC" | sort | paste -sd, -)" "clock,loose,night"
bnfix; TZ=UTC touch -t 202612290000 "$BLP/-p/loose.jsonl"; rm "$BLP/-p/night.jsonl" "$BLP/-p/clock.jsonl" "$BLP/-p/mute.jsonl"; bl publish >/dev/null; eq "no record BN1: a session whose last call was long before the end of its file does not vouch for the days between" "$(blnotes 2026-12-20 | grep -c 'no count older than 2026-12-29')" "1"
# BN2: a line for each session, whatever the number of publishes
bnfix; bl publish >/dev/null; BLB=$(cksum < "$BNF"); bl publish >/dev/null; eq "no record BN2: a publish without news writes nothing" "$(cksum < "$BNF")" "$BLB"
for i in 3 4 5; do ahl "l$i" 10 '{}' 2026-12-20T10:00:00Z >> "$BLP/-p/loose.jsonl"; bl publish >/dev/null; done; eq "no record BN2: a session that goes on keeps its one line" "$(wc -l < "$BNF" | tr -d ' ')|$(bnl loose .usage.by_model[].output)|$(bnd)" "1|6530|49740"
ahl l6 10 '{}' 2026-12-20T11:00:00Z >> "$BLP/-p/loose.jsonl"; eq "no record BN2: ... and what it did since is measured now, once" "$(bnd)|$(bl usage 2026-12-20 --json | jq -c .sessions)" '49750|{"record":0,"line":0,"transcript":1}'
# BN3: never twice
bnfix; bl publish >/dev/null; blrec loose 'last_activity_at: 2026-12-02T09:00:00Z'; bl publish >/dev/null; eq "no record BN3: a record born later takes the place of the line" "$(wc -l < "$BNC" | tr -d ' ')|$(bnd)|$(bl usage 2026-12-02 --json | jq -c .sessions)" '1|49710|{"record":2,"line":0,"transcript":0}'
rm "$BLP/-p/loose.jsonl"; eq "no record BN3: ... also without the transcript" "$(bnd)" "49710"
bnfix; bl publish >/dev/null; rm "$BLP/-p/loose.jsonl"; blrec loose 'last_activity_at: 2026-12-02T09:00:00Z'; bl publish >/dev/null; eq "no record BN3: a record born when the transcript was gone has no counts, and those of the line stay" "$(ahu loose "$BLR" .by_model)|$(bnd)|$(blnotes 2026-12-02 | grep -c 'never measured')" "null|49710|0"
bnfix; bl publish >/dev/null; blrec loose "last_activity_at: 2026-12-02T09:00:00Z
$(ahu loose "$BNC" . 2>/dev/null; printf 'usage: '; bnl loose .usage)" bravo; bl index >/dev/null; eq "no record BN3: a record on another node" "$(bnd)" "49710"
bnfix; bl publish >/dev/null; mkdir -p "$BLC/bravo"; cp "$BNC" "$BLC/bravo/"; eq "no record BN3: a line on two nodes" "$(bnd)" "49710"
mkdir -p "$BLP/-q"; mv "$BLP/-p/loose.jsonl" "$BLP/-q/"; bnage; printf '{"type":"relocated","relocatedCwd":"/x/else"}\n' >> "$BLP/-q/loose.jsonl"; bl publish >/dev/null; rm -r "$BLC/bravo"; eq "no record BN3: a transcript that moved, with its new project" "$(wc -l < "$BNC" | tr -d ' ')|$(bnd)|$(bnl loose .project)" '1|49710|"else"'
bnfix; { printf '{"type":"derived-from","sessions":[{"id":"loose","via":"fork"}]}\n'; cat "$BLP/-p/loose.jsonl"; ahl f1 7 '{}' 2026-12-02T10:00:00Z; } > "$BLP/-p/forked.jsonl"; bl publish >/dev/null; BLB=$(bnd); bnage 2026-12-02T10:30:00Z; rm "$BLP/-p/loose.jsonl"; ahl f2 8 '{}' 2026-12-02T11:00:00Z >> "$BLP/-p/forked.jsonl"; bl publish >/dev/null
eq "no record BN3: a fork has its own calls alone, and those that it makes after its parent is gone" "$BLB|$(bnl forked '[.usage.parent_calls, .usage.by_model[].output]')|$(bnd)" '49717|["excluded",15]|49725'
# BN4: what is gone stays counted
bnfix; mkdir -p "$BLP/-p/loose/subagents"; ahl l7 9000 '{}' 2026-12-02T10:00:00Z > "$BLP/-p/loose/subagents/agent-1.jsonl"; bl publish >/dev/null; rm -r "$BLP/-p/loose"; ahl l8 1 '{}' 2026-12-02T12:00:00Z > "$BLP/-p/loose.jsonl"; bl publish >/dev/null; eq "no record BN4: a subagent gone and a transcript cut short" "$(bnl loose '[.usage.by_model[].output, .usage.subagents.output]')|$(bnd)" "[15501,9000]|58711"
blrec loose; bl publish >/dev/null; eq "no record BN4: ... also for the record born after them" "$(ahu loose "$BLR" '.by_model["model-a"].output')|$(bnd)" "1|58711"
bnfix; printf '{"type":"assistant","requestId":"x","message":{"model":"m","usage":{"tokens":5}}}\n' > "$BLP/-p/odd.jsonl"; ahl u2 60 '{"timestamp":null}' >> "$BLP/-p/loose.jsonl"; TZ=UTC touch -t 202612030000 "$BLP/-p/odd.jsonl" "$BLP/-p/loose.jsonl"; bl publish >/dev/null; rm "$BLP/-p/odd.jsonl" "$BLP/-p/loose.jsonl"
eq "no record BN4: a call without a date and a format not known are said, also when the transcripts are gone" "$(bnd)|$(blnotes 2026-12-02 | grep -c '^testnode: 1 session active in these days, 60 output in all')|$(blnotes 2026-12-03 | grep -c '^1 session whose transcript cannot be read')|$(blnotes 2026-12-04 | grep -c 'cannot be read\|60 output')" "49710|1|1|0"
# BN5: two at once, and a file edited by hand
bnfix; for i in 1 2 3 4 5 6; do blt "m$i" 202612030000 "$(ahl "m$i" 1 '{}' 2026-12-02T08:00:00Z)"; done; rm -f "$BNF" "$BNC"; bl publish > "$BL/o1" & bl publish > "$BL/o2" & wait; eq "no record BN5: two publishes at once" "$(jq -r .session_id "$BNC" | paste -sd, -)|$(bnd)|$(find "$BL/local/shard" "$BLC" -name "*.tmp" | wc -l | tr -d ' ')" "loose,m1,m2,m3,m4,m5,m6|49716|0"
printf '{"session_id":"half","usa\n{"session_id":"m1","usage":{"by_model":7}}\n' >> "$BNF"; ahl l9 4 '{}' 2026-12-02T08:00:00Z >> "$BLP/-p/loose.jsonl"; bl publish >/dev/null; eq "no record BN5: a broken line is kept, told and not counted, and the others are right" "$(grep -c 'half\|"by_model":7' "$BNC")|$(blenv STK_TIMEZONE=Europe/Rome bash "$STK" usage 2026-12-02 --json 2>/dev/null | jq '[.rows[].output] | add')|$(bl usage 2026-12-02 | grep -c '2 lines of .* cannot be read, not counted')|$(wc -l < "$BNC" | tr -d ' ')" "2|49510|1|9"
bnfix; blt num 202612030000 "$(ahl q1 1 '{"cwd":5}' 2026-12-02T08:00:00Z)"; bl publish >/dev/null; eq "no record BN5: a transcript with an odd folder does not stop the others" "$(jq -c '[.session_id,.project]' "$BNC" | paste -sd' ' -)" '["loose","tools"] ["num","(unknown)"]'
for f in '.usage.by_hour = null' '.usage.subagents = 7' '.usage.by_model = 7' 'del(.project)' 'del(.usage.source)'; do bnfix; bl publish >/dev/null; jq -c "$f | .usage.measured_at = \"2099-01-01T00:00:00Z\"" "$BNF" > "$BL/odd"; cp "$BL/odd" "$BNC"; bl publish >/dev/null; printf '%s ' "$?$(blenv bash "$STK" usage 2026-12-02 --json 2>/dev/null | jq -c '[.sessions[]]')$(wc -l < "$BNC" | tr -d ' ')"; done > "$T/bn5"; eq "no record BN5: one field of another type is a broken line, and neither command stops" "$(cat "$T/bn5")" "0[1,1,0]2 0[1,1,0]2 0[1,1,0]2 0[1,1,0]2 0[1,1,0]2 "
bnfix; printf 'bb\naa\n' > "$BNF"; bl publish >/dev/null; BLB=$(cksum < "$BNC"); { printf 'aa\nbb\n'; grep -v '^[ab]' "$BNC"; } > "$BL/two"; cp "$BL/two" "$BNF"; bl publish >/dev/null; eq "no record BN5: broken lines have one order, or two installations would rewrite them in turn" "$(cksum < "$BNC")|$(cmp "$BNF" "$BNC" && echo same)" "$BLB|same"
bnfix; bl publish >/dev/null; sedi 's/"project": "[a-z]*"/"project": ["x"]/' "$BNF"; cp "$BNF" "$BNC"; eq "no record BN5: a project that is not a text is a broken line too" "$(bl usage 2026-12-02 | grep -c 'Traceback\|1 lines of .* cannot be read, not counted')|$(blenv bash "$STK" usage 2026-12-02 --json 2>/dev/null | jq -c .sessions)" '1|{"record":1,"line":0,"transcript":1}'
bnfix; bl publish >/dev/null; sedi 's/"project": "tools"/"project": "t\\ud800"/' "$BNC"; rm "$BNF"; bl sync pull >/dev/null; eq "no record BN5: a name with half a character does not stop the exchange" "$?|$(cmp "$BNF" "$BNC" && echo same)|$(grep -c ud800 "$BNF")" "0|same|1"
# BN6: the two copies: a new staging, an old canon, another installation with the same slug, and a canon on a host
bnfix; bl publish >/dev/null; rm "$BNF"; bl sync pull >/dev/null; eq "no record BN6: pull gives the file to a staging without it" "$(cmp "$BNF" "$BNC" && echo same)" "same"
jq -c '.usage.by_hour["2026-12-02T08Z"]["model-a"].output = 9 | .usage.by_model["model-a"].output = 509' "$BNC" > "$BL/old"; printf '%s\n' "$(bnl loose '.session_id = "second"')" >> "$BL/old"; cp "$BL/old" "$BNC"; bl sync publish >/dev/null; eq "no record BN6: publish takes what only the canon has, and a canon that went back loses nothing" "$(jq -c '[.session_id, .usage.by_model[].output]' "$BNC" | paste -sd' ' -)|$(cmp "$BNF" "$BNC" && echo same)|$(find "$BL/local/base" -name 'usage.jsonl' | wc -l | tr -d ' ')" '["loose",6500] ["second",6500]|same|0'
mkdir -p "$BL/remote"; blenv "${ONHOST[@]}" STK_CANON_PATH="$BL/remote" bash "$STK" publish >/dev/null 2>&1; eq "no record BN6: with canon_mode=ssh, to the host and to the mirror" "$(cmp "$BNF" "$BL/remote/testnode/usage.jsonl" && cmp "$BNF" "$BL/local/canon/testnode/usage.jsonl" && echo same)" "same"
# BN7: out of git, and a store where an older stk had put it in
bnfix; git init -q "$BLC"; git -C "$BLC" config user.email t@example.com; git -C "$BLC" config user.name t; mkdir -p "$BLC/old"; echo '{}' > "$BLC/old/usage.jsonl"; git -C "$BLC" add -A; git -C "$BLC" commit -qm one; blenv STK_CANON_GIT=auto bash "$STK" publish --no-push >/dev/null 2>&1
eq "no record BN7: the file is on disk and not in git, where every publish would add a copy" "$(git -C "$BLC" ls-files | grep -c usage.jsonl)|$(git -C "$BLC" status --porcelain | grep -c usage)|$(ls "$BNC" "$BLC/old/usage.jsonl" | wc -l | tr -d ' ')" "0|0|2"
# mutations
bnmut(){ rm -rf "$T/bnm"; mkdir -p "$T/bnm/bin"; cp "$STK" "$T/bnm/bin/"; cp -R "$(cd "$H" && pwd)" "$T/bnm/helpers"; $PY - "$T/bnm/helpers/$1" "$2" "$3" <<'EOF'
import sys; p, old, new = sys.argv[1:]; s = open(p).read(); assert s.count(old) == 1, f"{old}: {s.count(old)}"; open(p, "w").write(s.replace(old, new))
EOF
    if cmp -s "$H/$1" "$T/bnm/helpers/$1"; then ko "mutation BN: '$2' changed nothing"; fi; bnfix; BLSTK="$T/bnm/bin/stk"; }
bnmut usage_report.py 'row["usage"] = usage.settle(u, had)[0]' 'pass'; mkdir -p "$BLP/-p/loose/subagents"; ahl l7 9000 '{}' 2026-12-02T10:00:00Z > "$BLP/-p/loose/subagents/agent-1.jsonl"; bl publish >/dev/null; rm -r "$BLP/-p/loose"; blrec loose; bl publish >/dev/null; eq "mutation BN4: without the line under it a record born later has less" "$(bnd)" "49710"
bnmut usage_report.py 'row["usage"] = usage.join({"usage": had}, {"usage": u})["usage"]' 'rows[sid + node] = {**row, "usage": u}'; bl publish >/dev/null; mkdir -p "$BLC/bravo"; cp "$BNC" "$BLC/bravo/"; eq "mutation BN3: a line on two nodes would count twice" "$(bnd)" "56210"
bnmut usage.py 'usage, _ = settle(old["usage"], new["usage"])' 'usage = new["usage"]'; bl publish >/dev/null; bnage; ahl l8 1 '{}' 2026-12-02T12:00:00Z > "$BLP/-p/loose.jsonl"; bl publish >/dev/null; eq "mutation BN4: without the rule of what is gone the line goes down" "$(bnl loose '.usage.by_model[].output')" "1"
bnmut usage.py '{*broken, *odd}' '{*odd}'; bl publish >/dev/null; printf 'broken\n' >> "$BNF"; ahl l9 4 '{}' 2026-12-02T08:00:00Z >> "$BLP/-p/loose.jsonl"; bl publish >/dev/null; eq "mutation BN5: a broken line would be lost from the staging" "$(grep -c broken "$BNF")" "0"
bnmut usage.py 'if old.get("parent_calls") == "excluded" != new.get("parent_calls"):' 'if False:'; { printf '{"type":"derived-from","sessions":[{"id":"loose","via":"fork"}]}\n'; cat "$BLP/-p/loose.jsonl"; ahl f1 7 '{}' 2026-12-02T10:00:00Z; } > "$BLP/-p/forked.jsonl"; bl publish >/dev/null; bnage 2026-12-02T10:30:00Z; rm "$BLP/-p/loose.jsonl"; touch "$BLP/-p/forked.jsonl"; bl publish >/dev/null; eq "mutation BN3: without the rule a fork would count the calls of its parent again" "$(bnd)" "56217"
bnmut sync.py '            copy(counts[0], os.path.join(out, usage.COUNTS))' '            pass'; bl publish >/dev/null; eq "mutation BN1: without the copy the canon has no line" "$(ls "$BNC" 2>/dev/null | wc -l | tr -d ' ')" "0"
unset BLSTK

echo "== BM: stk search, what was said and when (the text of the conversations in search.db, the records at question time) =="
BM="$T/bm"; BMP="$BM/claude/projects"; BMD="$BM/local/search.db"; BMR="$BM/local/shard/-p"
bmenv(){ env -u STK_CANON_MODE -u STK_CANON_HOST -u STK_CANON_LOCK -u STK_LOCK_WAIT STK_CANON_GIT=off STK_LOCAL="$BM/local" STK_CANON_PATH="$BM/canon" CLAUDE_DIR="$BM/claude" XDG_CONFIG_HOME="$T/xdg-none" STK_NODE=testnode STK_TIMEZONE=Europe/Rome TZ=UTC "$@"; }
bm(){ bmenv bash "${BMSTK:-$STK}" "$@" 2>&1; }
bmj(){ bmenv bash "${BMSTK:-$STK}" search "$@" --json 2>/dev/null; }
bmf(){ bmj "$@" | jq -r '[.sessions[].session_id] | join(" ")'; }       # the sessions found, latest first
bmmode(){ $PY -c "import os,sys;print(oct(os.stat(sys.argv[1]).st_mode&0o777)[2:])" "$BMD"; }
bmn(){ bmj "$@" | jq -r '.notes[]'; }
bmq(){ $PY - "$BMD" "$1" <<'EOF'
import sqlite3, sys; print("|".join(map(str, sqlite3.connect(sys.argv[1]).execute(sys.argv[2]).fetchone())))
EOF
}
# bml <user|assistant> <text> <time> [jq object of more fields]: a line of a transcript; bmrec <sid> <frontmatter lines> <digest lines> <notes> [node]
bml(){ local x='{}'; [ -z "${4:-}" ] || x="$4"; jq -nc --arg w "$1" --arg t "$2" --arg at "$3" --argjson x "$x" '{type:$w,uuid:($w + $at),timestamp:$at,cwd:"/x/shop",entrypoint:"cli",message:{role:$w,model:"m",content:[{type:"text",text:$t}]}} * $x'; }
bmrec(){ local d="$BMR"; [ -z "${5:-}" ] || d="$BM/canon/$5/-p"; mkdir -p "$d"; printf -- '---\nschema: v0\nsession_id: %s\nnode: %s\n%b---\n## extracted\n%b\n## user_notes\n%b' "$1" "${5:-testnode}" "$2" "$3" "$4" > "$d/$1.md"; }
bmfix(){ rm -rf "$BM"; mkdir -p "$BMP/-p" "$BM/canon"
    { bml user "How do I reach the PRINTER over Zebranet? Perché no" 2026-12-01T22:59:00.000Z; bml assistant "An ACL on zebranet is enough" 2026-12-01T23:01:00.000Z; } > "$BMP/-p/one.jsonl"
    { bml user "the printer is broken" 2026-11-10T10:00:00.000Z; bml assistant "maybe the zebranet-gw host" 2026-11-10T10:01:00.000Z; } > "$BMP/-p/two.jsonl"
    bml user "zebranet status" 2026-12-20T10:00:00.000Z '{"entrypoint":"sdk-cli"}' > "$BMP/-p/prog.jsonl"
    bmrec one 'project: shop-web\nname: shop-vpn-fix\nstatus: done\nlast_activity_at: 2026-12-01T23:01:00Z\n' 'goal: print from home\ndecisions:\n  - no port open on the router\nopen: []\n' '- 2026-12-02 (future): renew the quokka key  <!-- nid:a1 -->\n'
    bmrec far 'project: ops\nname: ops-backup\nstatus: dormant\nlast_activity_at: 2026-11-02T10:00:00Z\n' 'summary: nightly copy\n' '- 2026-11-02 (past): zebranet key expires  <!-- nid:b1 -->\n' laptop
    bm index >/dev/null; }
bmfix
eq "search BM1: nothing is kept before the first stk search, publish included" "$(bm publish | grep -c search)|$([ -e "$BMD" ] && echo made)" "0|"
BMO=$(umask 002; bm search zebranet)
eq "search BM1: the first line: sessions, dates, how many the user wrote" "$(printf '%s\n' "$BMO" | sed -n 2p)" "zebranet: 3 sessions, from 2026-11-02 to 2026-12-02; in 1 of them you wrote it yourself"
eq "search BM1: a session: its day in the time zone, name, node, project, status; passages, decision, how to go on" "$(printf '%s\n' "$BMO" | sed -n 3,7p | sed 's/  */ /g')" "2026-12-02 shop-vpn-fix (testnode, shop-web, done) 2 turns
 you 2026-12-01 23:59 How do I reach the PRINTER over [Zebranet]? Perché no
 claude 2026-12-02 00:01 An ACL on [zebranet] is enough
 decision no port open on the router
 cd /x/shop && claude -r one"
eq "search BM1: a note of another node, and where the text of that node is" "$(printf '%s\n' "$BMO" | grep -c 'note *2026-11-02 *\[zebranet\] key expires')|$(printf '%s\n' "$BMO" | grep -c 'session far on laptop')|$(printf '%s\n' "$BMO" | grep -c 'stk -u laptop search')" "1|1|1"
eq "search BM1: what is left out is counted, and the first run says what it made" "$(printf '%s\n' "$BMO" | grep -c '^Left out: 1 session started by a program (--all)')|$(printf '%s\n' "$BMO" | grep -c "^Made now: $BMD. It keeps the text")|$(bmn zebranet | grep -c '^Made now')" "1|1|0"
chmod 644 "$BMD"; bmf zebranet >/dev/null
eq "search BM2: the file is of its owner alone, with any umask and folder" "$(bmmode)" "600"
eq "search BM2: case, accents, a phrase, the beginning of a word, a word with a sign" "$(bmf ZEBRANET perche)|$(bmf "acl on zebranet")|$(bmf 'print*' 'brok*')|$(bmf zebranet-gw)|$(bmf print)" "one|one|two|two|one"
eq "search BM2: the syntax of the index is text" "$(bmf 'zebranet OR broken')|$(bmf 'zebra"net')|$(bmf 'text:zebranet')|$(bmf NEAR)" "|||"
eq "search BM2: all the words in one turn; apart, they are counted" "$(bmf zebranet printer)|$(bmn zebranet printer | head -1)" "one|1 session more with all the words, but not in the same turn, note or line"
eq "search BM2: --who, --project, --all, --limit" "$(bmf zebranet --who user)|$(bmf zebranet --project OPS)|$(bmf zebranet --all)|$(bmf zebranet --limit 1)|$(bm search zebranet --limit 1 | grep -c '^... 2 more: --limit 2,')" "one|far|prog one two far|one|1"
eq "search BM2: the days: midnight of the time zone, both ends included, notes and digests too" "$(bmj zebranet --until 2026-12-01 | jq -c '[.sessions[] | [.session_id, .turns]]')|$(bmf zebranet --since 2026-12-02)|$(bmf nightly --since 2026-11-02 --until 2026-11-02)|$(bmf nightly --since 2026-11-03)" '[["one",1],["two",1],["far",0]]|one|far|'
eq "search BM2: a name, a goal, a decision, and a note not published yet" "$(bmf shop-vpn-fix)|$(bmf "print from home")|$(bmf router)|$(bm note --session one --kind past "about the wombat" >/dev/null; bmf wombat)" "one|one|one|one"
eq "search BM2: no result says where it looked" "$(bm search qqq | sed -n 1,2p | cut -c1-60)" "qqq: 0 sessions
Searched: the text of 3 sessions of testnode; names, notes a"
eq "search BM2: a project that is not there is said" "$(bmn zebranet --project nope | head -1)" "No session has the project 'nope'"
bmno(){ local o rc; o=$(bm search "$@"); rc=$?; eq "search BM2: refused: $*" "$rc|$(printf '%s\n' "$o" | wc -l | tr -d ' ')|$(printf '%s' "$o" | grep -c '^stk: search: ')" "1|1|1"; }
eq "search BM2: days far away, and a letter that is broken" "$(bmf zebranet --since 0001-01-01 --until 9999-12-31)|$(bmf zebranet --since 0900-01-01)|$(bmf zebranet --until 0001-01-01)|$(bm search "$(printf 'zebranet\377')" | grep -c Traceback)" "one two far|one two far||0"
bmrec far2 'project: ops\n' 'open:\n  - rotate the yak key\n' '- 2026-11-03 (past): yak one  <!-- nid:c1 -->\n' testnode; bmrec far2 'project: ops\n' 'goal: a new goal\nopen: []\n' ''
eq "search BM2: a digest not published yet takes the place of the old one, and the notes of both stay" "$(bmf "yak key")|$(bmf "new goal")|$(bmf "yak one")|$(bmj "yak one" | jq -c '.sessions[0].open')" "|far2|far2|[]"; rm "$BMR/far2.md" "$BM/canon/testnode/-p/far2.md"
bmno; bmno '*'; bmno '??'; bmno a --who me; bmno a --limit 0; bmno a --limit x; bmno a --since 2026-13-01; bmno a --since 2026-12-02 --until 2026-12-01; bmno a --foo; bmno a --update
# BM3: where it goes
eq "search BM3: publish updates the text, and neither it nor sync carries the file" "$(bml user "a pangolin" 2026-12-03T10:00:00.000Z >> "$BMP/-p/two.jsonl"; bm publish >/dev/null; bm sync both >/dev/null; bmq "select count(*) from turn where text like '%pangolin%'")|$(find "$BM/canon" "$BM/local/shard" -name 'search.db*' | wc -l | tr -d ' ')" "1|0"
mkdir -p "$BM/remote"; bmenv "${ONHOST[@]}" STK_CANON_PATH="$BM/remote" bash "$STK" publish >/dev/null 2>&1; eq "search BM3: ... with canon_mode=ssh either" "$(find "$BM/remote" -name '*.md' | grep -c .)|$(find "$BM/remote" -name 'search.db*' | grep -c .)" "1|0"; rm -rf "$BM/local/canon"
# BM4: what was searchable stays so
bmfix; bmf zebranet >/dev/null; rm "$BMP/-p/one.jsonl"; eq "search BM4: a transcript that is gone is still found, and the answer says that the text is here alone" "$(bmf acl)|$(bm search acl | grep -c 'its transcript is gone: the text is kept in search.db alone')" "one|1"
bml user "only this" 2026-12-04T10:00:00.000Z > "$BMP/-p/two.jsonl"; eq "search BM4: one that got shorter" "$(bmf broken)|$(bmf "only this")" "two|two"
mkdir -p "$BMP/-q"; mv "$BMP/-p/two.jsonl" "$BMP/-q/"; printf '{"type":"relocated","relocatedCwd":"/x/new home"}\n' >> "$BMP/-q/two.jsonl"; eq "search BM4: one that moved, once, with its new folder" "$(bmf "only this")|$(bmj "only this" | jq -c '.sessions[0] | [.turns, .cwd]')|$(bm search "only this" | grep -c "cd '/x/new home' && claude -r two")" 'two|[1,"/x/new home"]|1'
BMX=$(printf 'a longer text %.0s' {1..40}); bml user "$BMX" 2026-12-05T10:00:00.000Z > "$BMP/-q/two.jsonl"; bml user "after it" 2026-12-05T10:01:00.000Z >> "$BMP/-q/two.jsonl"; eq "search BM4: one written again, and longer" "$(bmf "a longer text")|$(bmf broken)" "two|two"
bml assistant "the last narwhal" 2026-12-05T10:02:00.000Z > "$BM/line"; head -c 90 "$BM/line" >> "$BMP/-q/two.jsonl"; BMB=$(bmf narwhal); tail -c +91 "$BM/line" >> "$BMP/-q/two.jsonl"; eq "search BM4: a line half written waits for its end" "$BMB|$(bmf narwhal)" "|two"
bml user LONG 2026-12-06T10:00:00.000Z | $PY -c 'print(input().replace("LONG", "filler " * 20000 + "needleword"))' >> "$BMP/-q/two.jsonl"; eq "search BM4: a very long text, to its end" "$(bmf needleword)|$(bmj needleword | jq '.sessions[0].passages[0].text | length < 400')" "two|true"
{ printf '{"type":"derived-from","sessions":[{"id":"two","via":"fork"}]}\n'; cat "$BMP/-q/two.jsonl"; } > "$BMP/-p/fork.jsonl"; eq "search BM4: a message copied by a fork is in both sessions" "$(bmf narwhal)" "two fork"
mkdir -p "$BM/back/projects/-z"; bml user "an old axolotl" 2026-08-01T10:00:00.000Z > "$BM/back/projects/-z/old.jsonl"; bmenv CLAUDE_DIR="$BM/back" bash "$STK" search axolotl >/dev/null 2>&1; eq "search BM4: transcripts restored in another folder are added" "$(bmf axolotl)|$(bmf narwhal)" "old|two fork"
# BM5: together, and stopped halfway. The jq that the second run finds reads five transcripts, and at the sixth kills its parent
bmall(){ bmq "select (select count(*) from turn), (select count(*) from transcript), (select count(*) from turn_fts where turn_fts match 'zebranet')"; }
bmfix; for i in 1 2 3 4 5 6 7 8 9; do { bml user "zebranet $i" 2026-12-01T10:00:00.000Z; bml assistant "yes $i" 2026-12-01T10:01:00.000Z; } > "$BMP/-p/m$i.jsonl"; done
bmf zebranet > "$BM/o1" & bmf zebranet > "$BM/o2" & wait; eq "search BM5: two at once on a new file: no error, no doubles" "$(bmall)|$(cmp "$BM/o1" "$BM/o2" && wc -w < "$BM/o1" | tr -d ' ')" "23|12|13|10"
cat > "$BM/wait.py" <<EOF
import sqlite3, time   # until something is stored, and no longer than 20 seconds
for _ in range(200):
    try:
        if sqlite3.connect("file:$BMD?mode=ro", uri=True).execute("select 1 from transcript").fetchone(): break
    except sqlite3.Error: pass
    time.sleep(0.1)
EOF
rm "$BMD"; mkdir -p "$BM/bin"; printf '#!/bin/bash\nfor i in 1 2 3 4 5; do if ( set -C; : > "%s/turn$i" ) 2>/dev/null; then exec "%s" "$@"; fi; done\npython3 "%s/wait.py"; kill -9 "$PPID"; exit 1\n' "$BM" "$(command -v jq)" "$BM" > "$BM/bin/jq"; chmod +x "$BM/bin/jq"
sed 's/- began > 0.5/- began >= 0/' "$H/search.py" > "$BM/search.py"   # a commit for each transcript, so that there is a half way
mkdir -p "$BM/m/bin"; cp "$STK" "$BM/m/bin/"; cp -R "$(cd "$H" && pwd)" "$BM/m/helpers"; cp "$BM/search.py" "$BM/m/helpers/"; BMSTK="$BM/m/bin/stk"; (PATH="$BM/bin:$PATH" bm search zebranet >/dev/null 2>&1) 2>/dev/null; unset BMSTK
BMB=$(bmq "select count(*) between 1 and 11 from transcript"); eq "search BM5: stopped halfway: some are in, whole, and the next run adds the others" "$BMB|$(bmq "select count(*) from transcript t where not exists (select 1 from turn where turn.session_id = t.session_id)")|$(bmf zebranet | wc -w | tr -d ' ')|$(bmall)|$(bmq "pragma integrity_check")" "1|0|10|23|12|13|ok"
bml user "a late zebranet" 2026-12-09T10:00:00.000Z >> "$BMP/-p/m1.jsonl"; $PY - "$BMD" "$BM/held" <<'EOF' &
import sqlite3, sys, time; db = sqlite3.connect(sys.argv[1], isolation_level=None); db.execute("begin immediate"); open(sys.argv[2], "w").close(); time.sleep(4); db.execute("rollback")
EOF
while [ ! -e "$BM/held" ]; do sleep 0.05; done; BMB=$(bmenv STK_LOCK_WAIT=0.2 bash "$STK" publish 2>&1 | grep -c 'search.db: database is locked\|search not updated (see above), publishing anyway\|index.jsonl: '); BMO=$(bmenv STK_LOCK_WAIT=0.2 bash "$STK" search zebranet 2>/dev/null); wait
eq "search BM5: when another stk holds the file too long, the answer comes from the text already there, and says so" "$(printf '%s\n' "$BMO" | sed -n 1p | cut -d, -f1)|$(printf '%s\n' "$BMO" | grep -c '^The text is the one of the last update')|$BMB|$(bmf late)" "zebranet: 12 sessions|1|3|m1"
# BM6: what a terminal obeys does not get out; a format not known; files that are not ours to change
bmfix; { bml user "$(printf 'red \033[31m zebranet \033[0m \033]0;title\007 \302\233 \342\200\256end')" 2026-12-21T10:00:00.000Z '{"cwd":"/x/a b;\u001b[2J"}'; } > "$BMP/-p/esc.jsonl"; bmrec esc "project: \"p\\\\e[1mq\"\nname: \"n\\\\x07m\"\n" '' ''; bm index >/dev/null
eq "search BM6: no control character in the answer, in neither form" "$(bm search zebranet | LC_ALL=C grep -c "$(printf '[\001-\010\013-\037]')")|$(bmj zebranet | $PY -c 'import json,sys,unicodedata; print(sum(unicodedata.category(c)[0] == "C" for c in json.dumps(json.load(sys.stdin), ensure_ascii=False)))')|$(bmj zebranet | jq -r '.sessions[0].session_id')" "0|0|esc"
printf '%s\n' '{"type":"user","uuid":"a","timestamp":"2026-12-22T10:00:00Z","msg":"zebranet"}' '{"type":"assistant","uuid":"b","timestamp":"2026-12-22T10:00:01Z","message":{"model":"m","parts":["zebranet"]}}' > "$BMP/-p/new1.jsonl"; printf '{"kind":"said","text":"zebranet"}\n' > "$BMP/-p/new2.jsonl"; printf '{"type":"user","isMeta":true,"timestamp":"2026-12-22T10:00:00Z","message":{"content":"x"}}\n' > "$BMP/-p/empty.jsonl"
BMX="2 sessions NOT read, or not in full: some of what was said is in a broken line, or in a form that stk does not know (a new format?)"
{ printf '{"type":"user","uuid":"s","timestamp":"2026-12-22T10:00:00Z","message":{"content":"<command-name>/model</command-name>"}}\n'; printf '{"type":"assistant","uuid":"t","timestamp":"2026-12-22T10:00:01Z","message":{"model":"m","content":[{"type":"tool_use","name":"x"},{"type":"brand_new"}]}}\n'; } > "$BMP/-p/mute.jsonl"
eq "search BM6: a conversation in a format not known is NOT read, one where nobody speaks is" "$(bmn qqq | head -1)|$(bmn qqq | grep -c 'NOT read')" "$BMX|1"
printf '{"type":"custom-title","customTitle":"t"}\n' >> "$BMP/-p/two.jsonl"; eq "search BM6: ... and a line added that says nothing is no alarm" "$(bmn qqq | head -1)" "$BMX"
printf '%s\n' '{"type":"assistant","uuid":"o1","timestamp":"2026-12-22T10:00:01Z","message":"zebranet"}' '{"type":"assistant","uuid":{"a":1},"cwd":{"b":2},"entrypoint":[3],"timestamp":"2026-12-22T10:00:02Z","message":{"content":"a capybara"}}' > "$BMP/-p/odd.jsonl"; bml assistant "x" 2026-12-22T10:00:03Z '{"message":{"content":[{"t":"zebranet"}]}}' >> "$BMP/-p/two.jsonl"
mkdir "$BMP/-p/folder.jsonl"; eq "search BM6: one that cannot be read is told, and does not stop the others" "$(bmf broken)|$(bm search qqq | grep -c 'folder not read: \|^5 sessions NOT read')" "two|2"; rmdir "$BMP/-p/folder.jsonl"
eq "search BM6: odd shapes stop nobody, are told, and also where the rest is readable" "$(bmf capybara)|$(bmf broken)|$(bmn qqq | head -1 | cut -c1-20)" "odd|two|4 sessions NOT read,"
rm "$BMP/-p/odd.jsonl"; eq "search BM6: ... while the transcript is there" "$(bmn qqq | head -1 | cut -c1-20)" "3 sessions NOT read,"
rm -rf "$BM/m"; mkdir -p "$BM/m/bin"; cp -R "$(cd "$H" && pwd)" "$BM/m/helpers"; sed 's/(\.message\.content? \/\/ \.prompt)/(.message.parts? \/\/ .message.content? \/\/ .prompt | if type == "array" then map(if type == "string" then {type: "text", text: .} else . end) else . end)/' "$STK" > "$BM/m/bin/stk"
BMB=$(bmf zebranet); BMO=$(bmq "select count(*) from turn"); BMSTK="$BM/m/bin/stk"; eq "search BM6: a version that knows the new form reads again what is there, with no doubles" "$BMB|$(bmf zebranet)|$(($(bmq "select count(*) from turn") - BMO))|$(bm search qqq | grep -c 'reading again')" "esc one two far|new1 esc one two far|1|0"; unset BMSTK; bmf zebranet >/dev/null
BMO=$(bmenv $PY -c 'import os, runpy, sys; os.environ["PATH"] = "/nowhere"; sys.argv = sys.argv[1:]; sys.path.insert(0, os.path.dirname(sys.argv[0])); runpy.run_path(sys.argv[0], run_name="__main__")' "$H/search.py" --db="$BMD" --projects="$BMP" --turn=x --canon="$BM/canon" --shard="$BM/local/shard" --node=testnode zebranet 2>&1)
eq "search BM6: without jq it is no answer" "$(printf '%s\n' "$BMO" | grep -c 'jq')|$(printf '%s\n' "$BMO" | grep -c 'sessions')" "1|0"
BMO=$($PY -c 'import sqlite3,sys; db=sqlite3.connect(sys.argv[1]); db.execute("pragma user_version = 99"); db.commit()' "$BMD"; cksum < "$BMD"); eq "search BM6: a file of a newer version is refused and left as it is" "$(bm search zebranet | grep -c '^stk: search: .* newer version of stk')|$(cksum < "$BMD")" "1|$BMO"
printf 'not a database, and not empty: %1000s' x > "$BMD"; BMO=$(cksum < "$BMD"); eq "search BM6: a file that is not a database either, and publish goes on" "$(bm search zebranet | grep -c '^stk: search: .* cannot be used')|$(bm publish | grep -c 'not updated (see above), publishing anyway\|index.jsonl: ')|$(cksum < "$BMD")" "1|2|$BMO"
bmfix; bmf zebranet >/dev/null; bmq "select 1" >/dev/null; sed -n "/^uv run --no-project python - /,/^EOF/p" "$H/../references/search.md" | sed '1d;$d' | tee "$T/forget.py" > "$BM/forget.py"; BMO=$($PY "$BM/forget.py" "$BMD" one)
bml user "acl again" 2026-12-09T10:00:00.000Z >> "$BMP/-p/one.jsonl"; eq "search BM6: the documented way to forget a conversation, for good" "$BMO|$(bmf acl)|$(bmf broken)|$(bm search router | grep -c 'its transcript is gone')|$(bmn qqq | grep -c 'NOT read\|text of 2 sessions')|$(bmq "pragma integrity_check")" "2 turns forgotten||two|0|1|ok"
# a jq that makes the conversation forgotten while it is being read
printf '#!/bin/bash\n[ -e "%s/once" ] || { : > "%s/once"; python3 "%s/forget.py" "%s" two >/dev/null; }\nexec "%s" "$@"\n' "$BM" "$BM" "$BM" "$BMD" "$(command -v jq)" > "$BM/jq"; mkdir -p "$BM/bin"; chmod +x "$BM/jq"; mv "$BM/jq" "$BM/bin/"
bml user "an octopus" 2026-12-09T10:00:00.000Z >> "$BMP/-p/two.jsonl"; PATH="$BM/bin:$PATH" bm search octopus >/dev/null; eq "search BM6: ... also while it is being read" "$(ls "$BM/once" | grep -c once)|$(bmf octopus)|$(bmf broken)" "1||"
bmfix; : > "$BMP/-p/void.jsonl"; printf '{"type":"custom-title","customTitle":"t"}\n{"type":"file-history-snapshot","messageId":"m"}\n' > "$BMP/-p/opened.jsonl"; eq "search BM6: a session opened and closed is no alarm" "$(bmf acl)|$(bmn qqq | grep -c 'NOT read')" "one|0"
cp "$BMP/-p/two.jsonl" "$BM/two"; printf '{"type":"user","uuid":"cut","mess\n' >> "$BMP/-p/two.jsonl"; bml user "after the heron" 2026-12-09T10:00:00.000Z >> "$BMP/-p/two.jsonl"; printf '{"type":"user","uui' >> "$BMP/-p/one.jsonl"; eq "search BM6: a broken line is told, and the others are read; a half written one is not broken" "$(bmf heron)|$(bmn qqq | head -1 | cut -c1-19)" "two|1 session NOT read,"
{ cat "$BM/two"; bml user "written again" 2026-12-10T10:00:00.000Z; } > "$BMP/-p/two.jsonl"; eq "search BM6: ... until the transcript is written again without it" "$(bmf "written again")|$(bmf heron)|$(bmn qqq | grep -c 'NOT read')" "two|two|0"
bml user "draft walrus" 2026-12-11T10:00:00.000Z '{"uuid":"same"}' >> "$BMP/-p/two.jsonl"; BMB=$(bmf walrus); { cat "$BM/two"; bml user "a draft walrus and a newt" 2026-12-11T10:00:00.000Z '{"uuid":"same"}'; } > "$BMP/-p/two.jsonl"; BMO=$(bmf newt); { cat "$BM/two"; bml user "something else, and much longer than it was before" 2026-12-11T10:00:00.000Z '{"uuid":"same"}'; } > "$BMP/-p/two.jsonl"
eq "search BM6: a text that grew takes the place of what it was, and another one does not" "$BMB|$BMO|$(bmf walrus newt)|$(bmj walrus | jq .sessions[0].turns)|$(bmq "select count(*) from turn where uuid = 'same'")" "two|two|two|1|1"
rm "$BM/canon/index.jsonl"; eq "search BM6: without an index it says that names and nodes are missing" "$(bmn broken | head -1)" "No index of the records here: no names and no other nodes. To have it: stk publish"
# mutations: a copy of bin and helpers with one change
bmmut(){ rm -rf "$T/bmm"; mkdir -p "$T/bmm/bin"; cp "$STK" "$T/bmm/bin/"; cp -R "$(cd "$H" && pwd)" "$T/bmm/helpers"; $PY - "$T/bmm/helpers/search.py" "$1" "$2" <<'EOF'
import sys; p, old, new = sys.argv[1:]; s = open(p).read(); assert s.count(old) == 1, f"{old}: {s.count(old)}"; open(p, "w").write(s.replace(old, new))
EOF
    if cmp -s "$H/search.py" "$T/bmm/helpers/search.py"; then ko "mutation BM: '$1' changed nothing"; fi; bmfix; BMSTK="$T/bmm/bin/stk"; }
bmmut 'os.fchmod(fd, stat.S_IRUSR | stat.S_IWUSR)' 'pass'; mkdir -p "$BM/local"; (umask 002; : > "$BMD"); (umask 002; bmf zebranet >/dev/null); eq "mutation BM2: without the mode the group reads the text of a file that was there" "$(bmmode)" "664"
bmmut ' or offset > end or tail_hash(fh, offset) != was)' ')'; bmf zebranet >/dev/null; bml user "$(printf 'another text %.0s' {1..90})" 2026-12-05T10:00:00.000Z > "$BMP/-p/two.jsonl"; eq "mutation BM4: without the look at the tail a transcript written again is lost" "$(bmf "another text")" ""
bmmut 'return start + at + 1' 'return size'; { cat "$BMP/-p/two.jsonl"; bml user "the last narwhal" 2026-12-05T10:02:00.000Z; } > "$BM/line"; head -c "$(($(wc -c < "$BM/line") - 40))" "$BM/line" > "$BMP/-p/two.jsonl"; bmf narwhal >/dev/null; cp "$BM/line" "$BMP/-p/two.jsonl"; eq "mutation BM4: without the whole lines the half one is lost" "$(bmf narwhal)" ""
bmmut 'programs = sum(map(by_program, hits))' 'programs = 0'; eq "mutation BM1: ... and who was left out is not told" "$(bmn zebranet | grep -c 'Left out')" "0"
bmmut 'if unicodedata.category(c)[0] != "C"' 'if True'; bml user "$(printf 'zebranet \033]0;title\007')" 2026-12-21T10:00:00.000Z > "$BMP/-p/esc.jsonl"; eq "mutation BM6: without the filter the terminal obeys" "$(bm search zebranet | LC_ALL=C grep -c "$(printf '\033')")" "1"
bmmut 'on conflict do update set text = excluded.text where instr(excluded.text, text) and excluded.text != text' ''; bmf zebranet >/dev/null; { bml user "first" 2026-10-05T10:02:00.000Z; cat "$BMP/-p/two.jsonl"; } > "$BM/line"; cp "$BM/line" "$BMP/-p/two.jsonl"; eq "mutation BM4: without the conflict clause a transcript read again stops the update" "$(bm search first | grep -c '^stk: search: search.db: UNIQUE')" "1"
bmmut ' and sid in digests' ' and False'; bmrec far2 '' 'open:\n  - rotate the yak key\n' '' testnode; bmrec far2 '' 'goal: a new goal\nopen: []\n' ''; eq "mutation BM2: without the rule a closed point is still open" "$(bmf "yak key")" "far2"
bmmut 'strange or other and' 'other and'; bml assistant "x" 2026-12-22T10:00:03Z '{"message":{"content":[{"t":"zebranet"}]}}' >> "$BMP/-p/two.jsonl"; eq "mutation BM6: without the strange ones a part not read is not told" "$(bmn qqq | grep -c 'NOT read')" "0"
bmmut 'after update of text on turn' 'after update of who on turn'; bml user "draft walrus" 2026-12-11T10:00:00.000Z '{"uuid":"same"}' > "$BMP/-p/two.jsonl"; bmf walrus >/dev/null; bml user "a draft walrus and a newt" 2026-12-11T10:00:00.000Z '{"uuid":"same"}' > "$BMP/-p/two.jsonl"; eq "mutation BM6: without the trigger the index does not know the text that grew" "$(bmf newt)" ""
bmmut 'continue   # forgotten' 'pass   # forgotten'; bmf zebranet >/dev/null; $PY "$T/forget.py" "$BMD" two >/dev/null; $PY - "$BMD" <<'EOF'
import sqlite3, sys; db = sqlite3.connect(sys.argv[1]); db.execute("update transcript set read_bytes = 0, program = 'x' where session_id = 'two'"); db.commit()
EOF
printf '#!/bin/bash\n[ -e "%s/once" ] || { : > "%s/once"; python3 "%s/forget.py" "%s" two >/dev/null; }\nexec "%s" "$@"\n' "$BM" "$BM" "$T" "$BMD" "$(command -v jq)" > "$BM/jq"; mkdir -p "$BM/bin"; chmod +x "$BM/jq"; mv "$BM/jq" "$BM/bin/"; PATH="$BM/bin:$PATH" bm search broken >/dev/null; eq "mutation BM6: without the check what is forgotten meanwhile comes back" "$(bmf broken)" "two"
bmmut 'except Exception as e:' 'except KeyError as e:'; mkdir "$BMP/-p/folder.jsonl"; eq "mutation BM6: one that cannot be read would stop all" "$(bmf broken)" ""
unset BMSTK
echo
echo "=== RESULT: $P passed, $F failed, $K skipped ==="
[ "$F" -eq 0 ]
