#!/usr/bin/env bash
# Stub-CLI tests for agent-send: first call, resume by name, stale session, codex,
# roles, work logs, stopping a running turn, usage-limit fallback, briefs from a file,
# an opencode failure reported as its reason instead of the raw event stream, nested
# delegation (roles, depth limit), claude's permission mode and settings file, agy's
# sandbox line, the turn time limit, claude/agy streaming status and early session ids.
set -u

# resolve the repo from this test's own path
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
AGENT_SEND="$SCRIPT_DIR/../bin/agent-send"
[[ -x $AGENT_SEND ]] || { echo "FAIL: agent-send not executable at $AGENT_SEND" >&2; exit 1; }

# a test run inside a delegated agent must not inherit its nesting
unset ANY_SUBAGENT_DEPTH ANY_SUBAGENT_DELEGATE ANY_SUBAGENT_PARENT

T=$(mktemp -d)
mkdir -p "$T/bin" "$T/work"
# hash agent-send derives from its cwd, so EXIT cleanup removes its state dir too
state_key=$(cd "$T/work" && pwd -P | sha1sum | cut -c1-12)
trap 'rm -rf "$T" "/tmp/any-subagent/$state_key"' EXIT
STATE="/tmp/any-subagent/$state_key"

fail() { # first failing check aborts the run
  echo "FAIL: $1" >&2
  exit 1
}

# a 400-character detail string proves the limit error is surfaced untruncated
filler=$(head -c 400 /dev/zero | tr '\0' x)
# stub claude: dead-id resumes fail like an expired session, --model lim1 hits a usage
# limit, a SLOW turn hangs with a descendant that ignores TERM, a HANG turn reports a
# limit and never exits, the rest return fixed JSON
cat >"$T/bin/claude" <<STUB
#!/usr/bin/env bash
# claude.calls counts invocations; calls.log lines are multi-line messages, not one per call
printf 'call\n' >>'$T/claude.calls'
printf '%s %s\n' "\${ANY_SUBAGENT_DEPTH:-}" "\${ANY_SUBAGENT_DELEGATE:-}" >>'$T/claude.env'
printf '%s\n' "\$*" >>'$T/calls.log'
if [[ " \$* " == *' --resume dead-id '* ]]; then
  echo 'No conversation found' >&2
  exit 1
fi
if [[ " \$* " == *' --model lim1 '* ]]; then
  echo '{"type":"system","subtype":"init","session_id":"claude-sid-1"}'
  echo '429: {"message":"Usage limit reached for 5 hour", "detail":"$filler"}' >&2
  exit 1
fi
if [[ " \$* " == *' --model noisy1 '* ]]; then
  # a failed run whose JSON stream quotes a limit: tool output, not the CLI's own error
  echo '{"type":"item.completed","item":{"type":"command_execution","aggregated_output":"raise QuotaExceeded  # line 429"}}'
  echo 'stream disconnected'
  exit 1
fi
if [[ " \$* " == *HANG* ]]; then
  echo 'Usage limit reached, waiting to retry' >&2
  sleep 30
  exit 0
fi
if [[ " \$* " == *SLOW* ]]; then
  ( trap '' TERM; sleep 30 ) &
  echo \$! >'$T/slow.pid'
  wait
  exit 0
fi
if [[ " \$* " == *PLAIN* ]]; then
  echo 'plain reply'
  exit 0
fi
# claude warns on stderr when a settings file brings its own endpoint and model
[[ " \$* " == *' --settings '* ]] && echo '⚠ claude.ai connectors are disabled' >&2
if [[ " \$* " == *TICK* ]]; then
  echo '{"type":"system","subtype":"hook_started","session_id":"claude-sid-hook"}'
  echo '{"type":"system","subtype":"init","session_id":"claude-sid-tick"}'
  sleep 1.2
  echo '{"type":"assistant"}'
  sleep 30
  exit 0
fi
if [[ " \$* " == *NORES* ]]; then
  echo '{"type":"system","subtype":"init","session_id":"claude-sid-1"}'
  echo '{"type":"result","subtype":"success","is_error":false,"session_id":"claude-sid-1"}'
  exit 0
fi
if [[ " \$* " == *' --model bad1 '* ]]; then
  echo '{"type":"system","subtype":"init","session_id":"claude-sid-bad"}'
  echo '{"type":"result","subtype":"success","is_error":true,"api_error_status":404,"result":"There'\''s an issue with the selected model (bad1)."}'
  exit 1
fi
echo '{"type":"system","subtype":"init","session_id":"claude-sid-1"}'
echo '{"type":"result","subtype":"success","is_error":false,"session_id":"claude-sid-1","result":"stub reply"}'
STUB

# stub codex: dead-id resumes fail like an expired thread, the rest emit the JSONL event stream
cat >"$T/bin/codex" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>'$T/calls.log'
if [[ "\$*" == 'exec resume dead-id'* ]]; then
  echo 'No thread found' >&2
  exit 1
fi
echo '{"type":"thread.started","thread_id":"codex-tid-1"}'
echo '{"type":"item.completed","item":{"type":"agent_message","text":"stub reply"}}'
STUB
# stub opencode: every run streams a tool call and the agent's text, then fails the way
# opencode v2 does when an unattended run hits a prompt (an error event, exit 1)
cat >"$T/bin/opencode" <<'STUB'
#!/usr/bin/env bash
[[ $1 == session ]] && exit 0 # `session export <id>`: the id is alive
echo '{"type":"step_start","sessionID":"oc-sid-1","part":{"type":"step-start"}}'
echo '{"type":"tool_use","sessionID":"oc-sid-1","part":{"type":"tool","tool":"read","state":{"status":"completed","output":"RAW-TOOL-OUTPUT"}}}'
echo '{"type":"text","sessionID":"oc-sid-1","part":{"type":"text","text":"Searching the web for contour tools."}}'
echo '{"type":"error","sessionID":"oc-sid-1","error":{"type":"unknown","message":"Cancelled a request for input this run cannot answer: Web Search"}}'
exit 1
STUB
# stub agy: every run records its arguments and streams the init and result events
cat >"$T/bin/agy" <<STUB
#!/usr/bin/env bash
printf '%s\\n' "\$*" >>'$T/calls.log'
if [[ " \$* " == *' --conversation dead-cid '* ]]; then
  echo '{"event":"result","result":{"conversation_id":"dead-cid","status":"ERROR","response":"","error":"conversation \"dead-cid\" not found"}}'
  exit 1
fi
if [[ " \$* " == *' --model quota1 '* ]]; then
  echo '{"event":"init","conversation_id":"agy-cid-quota"}'
  echo '{"event":"result","result":{"conversation_id":"agy-cid-1","status":"ERROR","response":"","error":"quota exhausted"}}'
  exit 1
fi
if [[ " \$* " == *TICK* ]]; then
  echo '{"event":"init","conversation_id":""}'
  echo '{"event":"init","conversation_id":"agy-cid-tick"}'
  sleep 1.2
  echo '{"event":"step_update"}'
  sleep 30
  exit 0
fi
echo '{"event":"init","conversation_id":"agy-cid-1"}'
echo '{"event":"result","result":{"conversation_id":"agy-cid-1","status":"SUCCESS","response":"stub reply"}}'
STUB
chmod +x "$T/bin/claude" "$T/bin/codex" "$T/bin/opencode" "$T/bin/agy"

printf '%s\n' '{"roles":{"impl":{"backend":"claude","model":"m1"},"lim":{"backend":"claude","model":"lim1","fallback":"lim2"},"limnofb":{"backend":"claude","model":"lim1"},"noisy":{"backend":"claude","model":"noisy1","fallback":"noisy2"}}}' >"$T/config.json"

run() { # every call happens in $T/work, stubs first on PATH
  (cd "$T/work" && PATH="$T/bin:$PATH" ANY_SUBAGENT_CONFIG="$T/config.json" "$AGENT_SEND" "$@")
}

bg_run() { # run in the background; exec so that $! is agent-send itself, not a wrapper
  (cd "$T/work" && PATH="$T/bin:$PATH" ANY_SUBAGENT_CONFIG="$T/config.json" exec "$AGENT_SEND" "$@") >/dev/null 2>&1 &
}

wait_for() { # $1: file, $2: tenths of a second to wait for it to appear
  local n=0
  while [[ ! -f $1 && $n -lt $2 ]]; do sleep 0.1; n=$((n + 1)); done
  [[ -f $1 ]]
}

# 1. first call creates the session
out=$(run claude s1 hi) || fail "check 1: agent-send claude s1 exited non-zero"
[[ $out == 'stub reply' ]] || fail "check 1: expected 'stub reply', got: $out"
[[ $(cat "$STATE/claude-s1") == 'claude-sid-1' ]] ||
  fail "check 1: state file claude-s1 does not hold claude-sid-1"

# 2. follow-up resumes by name
out=$(run claude s1 again) || fail "check 2: follow-up exited non-zero"
[[ $out == 'stub reply' ]] || fail "check 2: expected 'stub reply', got: $out"
grep -q -- '--resume claude-sid-1' "$T/calls.log" ||
  fail "check 2: calls.log has no '--resume claude-sid-1'"

# 3. expired session fails loudly and keeps its id
printf 'dead-id\n' >"$STATE/claude-s2"
err=$(run claude s2 x 2>&1 >/dev/null) && fail "check 3: expired session exited zero"
grep -q 'resume failed' <<<"$err" || fail "check 3: stderr lacks 'resume failed'"
[[ $(cat "$STATE/claude-s2") == 'dead-id' ]] ||
  fail "check 3: state file claude-s2 no longer holds dead-id"

# 4. codex sessions: thread id on first call, exec resume on follow-up
out=$(run codex c1 hi) || fail "check 4: codex new session exited non-zero"
[[ $out == 'stub reply' ]] || fail "check 4: expected 'stub reply', got: $out"
[[ $(cat "$STATE/codex-c1") == 'codex-tid-1' ]] ||
  fail "check 4: state file codex-c1 does not hold codex-tid-1"
out=$(run codex c1 again) || fail "check 4: codex follow-up exited non-zero"
[[ $out == 'stub reply' ]] || fail "check 4: follow-up expected 'stub reply', got: $out"
grep -q 'exec resume codex-tid-1' "$T/calls.log" ||
  fail "check 4: calls.log has no 'exec resume codex-tid-1'"

# 5. roles resolve backend and model; unknown roles fail loudly
out=$(run impl r1 hi) || fail "check 5: role impl exited non-zero"
[[ $out == 'stub reply' ]] || fail "check 5: expected 'stub reply', got: $out"
grep -q -- '--model m1' "$T/calls.log" || fail "check 5: claude stub not called with '--model m1'"
err=$(run nosuchrole r1 hi 2>&1 >/dev/null) && fail "check 5: unknown role exited zero"
grep -q 'unknown role' <<<"$err" || fail "check 5: stderr lacks 'unknown role'"

# 6. the wrapper records every turn per session; --log renders it; --note fills the inbox
L="$T/work/.any-subagent"
[[ $(wc -l <"$L/r1/turns.jsonl") -eq 1 ]] || fail "check 6: r1/turns.jsonl does not hold exactly one turn"
jq -e '.spec == "hi" and .report == "stub reply\n" and .exit == 0 and .role == "impl" and .backend == "claude"' \
  "$L/r1/turns.jsonl" >/dev/null || fail "check 6: r1 turn record is wrong: $(cat "$L/r1/turns.jsonl")"
jq -e '.exit != 0' "$L/s2/turns.jsonl" >/dev/null || fail "check 6: expired-session turn not recorded with non-zero exit"
run --log r1 | grep -q 'stub reply' || fail "check 6: --log r1 lacks the report"
run --log nosuch 2>/dev/null && fail "check 6: --log of an unknown session exited zero"
run --note s9 amend 2>/dev/null
grep -q 'amend' "$L/s9/inbox.md" || fail "check 6: --note did not write s9/inbox.md"
printf 'n1\n' >"$L/s9/notes.md"
run --log s9 | grep -q 'n1' || fail "check 6: --log of a notes-only session lacks the notes"

# 7. a running turn can be stopped, refuses a second turn, and reports its status
# the stub registers its TERM-ignoring descendant in slow.pid: fresh per run, and
# awaited, or the descendant assertions below could pass vacuously
rm -f "$T/slow.pid"
bg_run claude slow1 SLOW
slow1=$!
wait_for "$L/slow1/pid" 50 || fail "check 7: slow1/pid never appeared"
wait_for "$T/slow.pid" 50 || fail "check 7: slow1's descendant never registered"
out=$(run --status slow1) || fail "check 7: --status of a running session exited non-zero"
[[ $out == running* ]] || fail "check 7: --status of a running session: $out"
err=$(run claude slow1 again 2>&1 >/dev/null) && fail "check 7: a second turn on a running session exited zero"
grep -q 'already running' <<<"$err" || fail "check 7: stderr lacks 'already running'"
run --stop slow1 2>/dev/null || fail "check 7: --stop of a running session exited non-zero"
wait "$slow1"
rc=$?
[[ $rc -eq 143 ]] || fail "check 7: the stopped agent-send exited $rc, expected 143"
desc=$(cat "$T/slow.pid")
kill -0 "$desc" 2>/dev/null && fail "check 7: the TERM-ignoring descendant $desc outlived --stop"

# killing agent-send itself (a harness timeout) takes the backend's group with it
rm -f "$T/slow.pid"
bg_run claude slow2 SLOW
slow2=$!
wait_for "$L/slow2/pid" 50 || fail "check 7: slow2/pid never appeared"
wait_for "$T/slow.pid" 50 || fail "check 7: slow2's descendant never registered"
kill -TERM "$slow2"
wait "$slow2"
rc=$?
[[ $rc -eq 143 ]] || fail "check 7: agent-send killed by TERM exited $rc, expected 143"
desc=$(cat "$T/slow.pid")
kill -0 "$desc" 2>/dev/null && fail "check 7: the descendant outlived agent-send"
[[ -f $L/slow2/pid ]] && fail "check 7: slow2/pid outlived agent-send"

jq -e '.exit == 143' <<<"$(tail -1 "$L/slow1/turns.jsonl")" >/dev/null ||
  fail "check 7: the stopped turn is not recorded with exit 143: $(tail -1 "$L/slow1/turns.jsonl")"
out=$(run --status slow1) || fail "check 7: --status of a stopped session exited non-zero"
[[ $out == idle* ]] || fail "check 7: --status of a stopped session: $out"
err=$(run --stop slow1 2>&1 >/dev/null) || fail "check 7: --stop of an idle session exited non-zero"
grep -q 'not running' <<<"$err" || fail "check 7: stderr lacks 'not running'"
run --status nosuch 2>/dev/null && fail "check 7: --status of an unknown session exited zero"
run --stop nosuch 2>/dev/null && fail "check 7: --stop of an unknown session exited zero"

# 8. a usage-limited turn retries once on the role's fallback model; other failures never retry
: >"$T/calls.log"
run lim f1 hi >"$T/f1.out" 2>"$T/f1.err" || fail "check 8: the fallback retry exited non-zero"
[[ $(cat "$T/f1.out") == 'stub reply' ]] || fail "check 8: expected 'stub reply', got: $(cat "$T/f1.out")"
grep -q -- '--model lim2' "$T/calls.log" || fail "check 8: calls.log has no '--model lim2'"
grep -- '--model lim2' "$T/calls.log" | grep -q -- '--resume' &&
  fail "check 8: the fallback retry resumed lim1's session instead of starting fresh"
grep -q 'usage limit' "$T/f1.err" || fail "check 8: stderr lacks 'usage limit'"
grep -qF "$filler" "$T/f1.err" || fail "check 8: stderr lacks the full 400-character limit detail"
[[ $(wc -l <"$L/f1/turns.jsonl") -eq 2 ]] || fail "check 8: f1/turns.jsonl does not hold exactly two turns"
jq -e '.exit == 1' <<<"$(head -1 "$L/f1/turns.jsonl")" >/dev/null ||
  fail "check 8: the limited turn is not recorded with exit 1: $(head -1 "$L/f1/turns.jsonl")"
jq -e '.exit == 0 and .model == "lim2"' <<<"$(tail -1 "$L/f1/turns.jsonl")" >/dev/null ||
  fail "check 8: the fallback turn is not recorded with exit 0 and model lim2: $(tail -1 "$L/f1/turns.jsonl")"
n0=$(wc -l <"$T/claude.calls")
run limnofb f2 hi >/dev/null 2>"$T/f2.err" && fail "check 8: a usage limit without a fallback exited zero"
grep -q 'usage limit' "$T/f2.err" || fail "check 8: stderr lacks 'usage limit' without a fallback"
[[ $(wc -l <"$T/claude.calls") -eq $((n0 + 1)) ]] || fail "check 8: a usage limit without a fallback retried"
printf 'dead-id\n' >"$STATE/claude-f3"
run lim f3 x >/dev/null 2>"$T/f3.err" && fail "check 8: a non-limit failure on a fallback role exited zero"
grep -q 'resume failed' "$T/f3.err" || fail "check 8: stderr lacks 'resume failed'"
[[ $(wc -l <"$L/f3/turns.jsonl") -eq 1 ]] || fail "check 8: f3/turns.jsonl does not hold exactly one turn"
# a limit string inside the JSON event stream is tool output, not an error: no retry
n0=$(wc -l <"$T/claude.calls")
run noisy f4 x >/dev/null 2>"$T/f4.err" && fail "check 8: a limit string in tool output retried the turn"
[[ $(wc -l <"$T/claude.calls") -eq $((n0 + 1)) ]] || fail "check 8: limit-shaped tool output retried on the fallback"
[[ $(wc -l <"$L/f4/turns.jsonl") -eq 1 ]] || fail "check 8: f4/turns.jsonl does not hold exactly one turn"

# 9. a brief comes from a file (-f) or stdin (-) as written; an empty one is refused
# single quotes keep the shell from expanding the backticks and $( ) in the brief
# shellcheck disable=SC2016
brief='Fix `parse_args` in $(echo x) at $HOME/src.
Second line with "quotes" and a backslash \\ end.'
printf '%s\n' "$brief" >"$T/brief.md"
run impl b1 -f "$T/brief.md" >/dev/null 2>&1 || fail "check 9: -f exited non-zero"
[[ $(jq -j '.spec' "$L/b1/turns.jsonl") == "$brief" ]] ||
  fail "check 9: -f spec is not the file's text: $(jq -j '.spec' "$L/b1/turns.jsonl")"
run impl b2 - <"$T/brief.md" >/dev/null 2>&1 || fail "check 9: - exited non-zero"
[[ $(jq -j '.spec' "$L/b2/turns.jsonl") == "$brief" ]] ||
  fail "check 9: stdin spec is not the piped text: $(jq -j '.spec' "$L/b2/turns.jsonl")"
run --note b3 -f "$T/brief.md" 2>/dev/null || fail "check 9: --note -f exited non-zero"
grep -qF -- "$brief" "$L/b3/inbox.md" || fail "check 9: --note -f did not queue the file's text"
: >"$T/empty.md"
run impl b4 -f "$T/empty.md" >/dev/null 2>&1 && fail "check 9: an empty -f file exited zero"
run impl b4 - </dev/null >/dev/null 2>&1 && fail "check 9: empty stdin exited zero"
run impl b4 -f "$T/nosuch.md" >/dev/null 2>&1 && fail "check 9: a missing -f file exited zero"
[[ -e $L/b4/turns.jsonl ]] && fail "check 9: a refused message still ran a turn"

# 10. a failed opencode run reports its error and the agent's last text, not the event stream
# the stub exits before agent-send polls its session id, so the resume turn is seeded
for turn in new resume; do
  [[ $turn == resume ]] && printf 'oc-sid-1\n' >"$STATE/opencode-oc1"
  out=$(run opencode oc1 hi 2>"$T/oc1.err") && fail "check 10 ($turn): a failed opencode run exited zero"
  grep -qF 'Cancelled a request for input this run cannot answer: Web Search' <<<"$out" ||
    fail "check 10 ($turn): the reply lacks the error message: $out"
  grep -qF 'Searching the web for contour tools.' <<<"$out" ||
    fail "check 10 ($turn): the reply lacks the agent's last text: $out"
  grep -qE '^\{|RAW-TOOL-OUTPUT' <<<"$out" && fail "check 10 ($turn): the reply holds the raw event stream: $out"
  jq -e '.report | test("RAW-TOOL-OUTPUT") | not' <<<"$(tail -1 "$L/oc1/turns.jsonl")" >/dev/null ||
    fail "check 10 ($turn): the turn record holds the raw event stream"
done
grep -q 'resume failed' "$T/oc1.err" || fail "check 10: a failed resume lacks 'resume failed'"

# 11. nested delegation: off by default; on, a role delegates only to its own list, up to max_depth
ANY_SUBAGENT_DEPTH=1 ANY_SUBAGENT_DELEGATE=impl run impl n1 hi >/dev/null 2>"$T/n.err" &&
  fail "check 11: a nested call with nesting off exited zero"
grep -q 'nested delegation is off' "$T/n.err" || fail "check 11: stderr lacks 'nested delegation is off'"
grep -q -- '--- delegation ---' "$T/calls.log" && fail "check 11: nesting off, yet a brief offered delegation"
jq '.nested = {enabled: true, max_depth: 2} | .roles.impl.delegate = ["impl"] | .roles.impl.use = "routine coding" |
  .roles.lead = {backend: "codex", delegate: ["impl"]}' "$T/config.json" >"$T/c2.json" && mv "$T/c2.json" "$T/config.json"
mkdir -p "$T/home/.claude"
: >"$T/calls.log"
HOME="$T/home" run lead n2 hi >/dev/null || fail "check 11: a depth-0 codex turn exited non-zero"
grep -q -- '--- delegation ---' "$T/calls.log" || fail "check 11: a role with a delegate list was not offered delegation"
grep -q -- '- impl: claude · m1 — routine coding' "$T/calls.log" || fail "check 11: the brief does not list the impl role with its use"
grep -q -- '- lim:' "$T/calls.log" && fail "check 11: the brief lists a role outside the delegate list"
grep -qF "$T/home/.claude" "$T/calls.log" || fail "check 11: codex cannot write the nested CLI's state dir"
run impl n3 hi >/dev/null || fail "check 11: a depth-0 claude turn exited non-zero"
[[ $(tail -1 "$T/claude.env") == '1 impl' ]] || fail "check 11: the depth-1 agent got '$(tail -1 "$T/claude.env")', not '1 impl'"
jq -e '.depth == 0 and .parent == null' "$L/n3/turns.jsonl" >/dev/null || fail "check 11: a top-level turn record has the wrong depth or parent"
: >"$T/calls.log"
run --delegate none impl n4 hi >/dev/null || fail "check 11: --delegate none exited non-zero"
[[ $(tail -1 "$T/claude.env") == '1 ' ]] || fail "check 11: --delegate none still passed a delegate list"
grep -q -- '--- delegation ---' "$T/calls.log" && fail "check 11: --delegate none still offered delegation"
run --delegate lim impl n5 hi >/dev/null 2>"$T/n.err" && fail "check 11: --delegate widened the role's list"
grep -q 'not in the delegate list' "$T/n.err" || fail "check 11: stderr lacks 'not in the delegate list'"
: >"$T/calls.log"
ANY_SUBAGENT_DEPTH=1 ANY_SUBAGENT_DELEGATE=impl ANY_SUBAGENT_PARENT=n2 run impl n6 hi >/dev/null ||
  fail "check 11: an allowed depth-1 call exited non-zero"
[[ $(tail -1 "$T/claude.env") == '2 ' ]] || fail "check 11: the depth-2 agent got '$(tail -1 "$T/claude.env")', not '2 '"
grep -q -- '--- delegation ---' "$T/calls.log" && fail "check 11: an agent at max depth was offered delegation"
jq -e '.depth == 1 and .parent == "n2"' "$L/n6/turns.jsonl" >/dev/null || fail "check 11: the nested turn record lacks its depth and parent"
ANY_SUBAGENT_DEPTH=2 ANY_SUBAGENT_DELEGATE=impl run impl n7 hi >/dev/null 2>"$T/n.err" && fail "check 11: a call past max_depth exited zero"
grep -q 'depth limit' "$T/n.err" || fail "check 11: stderr lacks 'depth limit'"
ANY_SUBAGENT_DEPTH=1 ANY_SUBAGENT_DELEGATE=impl run lim n8 hi >/dev/null 2>"$T/n.err" && fail "check 11: a role outside the delegate list exited zero"
grep -q 'not in the delegate list' "$T/n.err" || fail "check 11: stderr lacks 'not in the delegate list'"

# 12. a claude turn skips permission checks: a headless turn cannot answer a permission prompt
: >"$T/calls.log"
run claude a1 hi >/dev/null || fail "check 12: a claude turn exited non-zero"
grep -q -- '--dangerously-skip-permissions' "$T/calls.log" || fail "check 12: claude was not started with --dangerously-skip-permissions"
grep -q -- '--permission-mode' "$T/calls.log" && fail "check 12: claude was still started with a --permission-mode"

# 13. an agy role is told to run the delegation command outside its terminal sandbox
jq '.roles.agylead = {backend: "agy", delegate: ["impl"]}' "$T/config.json" >"$T/c3.json" && mv "$T/c3.json" "$T/config.json"
: >"$T/calls.log"
run agylead g1 hi >/dev/null || fail "check 13: a depth-0 agy turn exited non-zero"
grep -qF 'Run this command outside your terminal sandbox: inside it the role config is unreadable and the CLI it starts can fail to log in.' "$T/calls.log" ||
  fail "check 13: the agy brief does not say to run the delegation command outside the sandbox"
: >"$T/calls.log"
HOME="$T/home" run lead g2 hi >/dev/null || fail "check 13: a depth-0 codex turn exited non-zero"
grep -q 'outside your terminal sandbox' "$T/calls.log" && fail "check 13: a codex brief carries the agy sandbox line"

# 14. a turn that outlasts turn_timeout_s is stopped, recorded with exit 124 and never retried
jq '.turn_timeout_s = 1 | .roles.hang = {backend: "claude", model: "m1", fallback: "m2"}' "$T/config.json" >"$T/c4.json" && mv "$T/c4.json" "$T/config.json"
: >"$T/claude.calls"
run hang t1 HANG >/dev/null 2>"$T/t1.err"
rc=$?
[[ $rc -eq 124 ]] || fail "check 14: a turn past turn_timeout_s exited $rc, expected 124"
grep -q "turn_timeout_s (1s)" "$T/t1.err" || fail "check 14: stderr does not name the limit: $(cat "$T/t1.err")"
jq -e '.exit == 124' <<<"$(tail -1 "$L/t1/turns.jsonl")" >/dev/null ||
  fail "check 14: the timed-out turn is not recorded with exit 124: $(tail -1 "$L/t1/turns.jsonl")"
[[ -f $L/t1/pid ]] && fail "check 14: t1/pid outlived the timed-out turn"
[[ $(wc -l <"$T/claude.calls") -eq 1 ]] || fail "check 14: the timed-out turn was retried on the fallback model"
# a turn that ignores TERM is KILLed 10 s after the limit, not left to run
SECONDS=0
(trap "" TERM && run hang t3 HANG >/dev/null 2>&1)
rc=$?
[[ $rc -eq 124 ]] || fail "check 14: a TERM-ignoring turn past the limit exited $rc, expected 124"
[[ $SECONDS -lt 20 ]] || fail "check 14: a TERM-ignoring turn ran ${SECONDS}s past a 1 s limit"
jq '.turn_timeout_s = "soon"' "$T/config.json" >"$T/c4.json" && mv "$T/c4.json" "$T/config.json"
err=$(run impl t2 hi 2>&1 >/dev/null)
rc=$?
[[ $rc -eq 2 ]] || fail "check 14: a turn_timeout_s that is no number exited $rc, expected 2"
grep -q 'turn_timeout_s' <<<"$err" || fail "check 14: stderr does not name the bad key: $err"
[[ -d $L/t2 ]] && fail "check 14: a bad turn_timeout_s still started a turn"

# 15. a claude role's settings file reaches the CLI, and the CLI's warnings do not hide the reply
jq 'del(.turn_timeout_s) | .roles.ds = {backend: "claude", model: "ds1", settings: "~/ds.json"}' "$T/config.json" >"$T/c5.json" && mv "$T/c5.json" "$T/config.json"
: >"$T/calls.log"
out=$(HOME="$T/home" run ds d1 hi) || fail "check 15: a role with a settings file exited non-zero"
grep -qF -- "--settings $T/home/ds.json" "$T/calls.log" || fail "check 15: claude was not started with the role's settings file"
[[ $out == 'stub reply' ]] || fail "check 15: the reply is '$out', not 'stub reply'"
[[ $(cat "$STATE/claude-d1") == 'claude-sid-1' ]] || fail "check 15: state file claude-d1 does not hold claude-sid-1"
out=$(HOME="$T/home" run ds d1 PLAIN) || fail "check 15: a follow-up without a JSON line exited non-zero"
[[ $out == 'plain reply' ]] || fail "check 15: a follow-up without a JSON line replied '$out', not 'plain reply'"

# 16. claude streams to a live file: --status advances and a stopped first turn keeps its id
bg_run claude k1 TICK
k1=$!
wait_for "$L/k1/pid" 50 || fail "check 16: k1/pid never appeared"
moved=0
for _ in $(seq 1 50); do
  out=$(run --status k1) || fail "check 16: --status of a running claude turn exited non-zero"
  started_ts=${out#*started }
  started_ts=${started_ts%%,*}
  last_ts=${out##*last activity }
  [[ $started_ts != "$last_ts" ]] && { moved=1; break; }
  sleep 0.1
done
[[ $moved -eq 1 ]] || fail "check 16: --status last activity never moved during a streaming turn: $out"
run --stop k1 2>/dev/null || fail "check 16: --stop of a streaming claude turn exited non-zero"
wait "$k1"
rc=$?
[[ $rc -eq 143 ]] || fail "check 16: the stopped claude turn exited $rc, expected 143"
[[ -f $STATE/claude-k1 && $(cat "$STATE/claude-k1") == 'claude-sid-tick' ]] ||
  fail "check 16: a stopped first claude turn did not keep claude-sid-tick"
jq -e '.session_id == "claude-sid-tick" and .exit == 143' <<<"$(tail -1 "$L/k1/turns.jsonl")" >/dev/null ||
  fail "check 16: the stopped claude turn record lacks the session id or exit 143: $(tail -1 "$L/k1/turns.jsonl")"

# 17. a failed first claude turn returns the reason and leaves no session file
out=$(run -m bad1 claude x1 hi 2>"$T/x1.err") && fail "check 17: a failed first claude turn exited zero"
[[ $out == "There's an issue with the selected model (bad1). (API error 404)" ]] ||
  fail "check 17: expected the failure reason, got: $out"
! grep -q '^{' <<<"$out" || fail "check 17: the failure reply holds raw event JSON: $out"
[[ ! -e $STATE/claude-x1 ]] || fail "check 17: a failed first claude turn left a session file"
err=$(run claude x2 NORES 2>&1 >/dev/null) && fail "check 17: a JSON-only claude turn with no result exited zero"
grep -q 'claude returned no result' <<<"$err" || fail "check 17: no-result claude turn lacks stderr message: $err"

# 18. agy streams session ids, flags a dead conversation, and keeps its id on a quota error
out=$(run agy g3 hi) || fail "check 18: a new agy session exited non-zero"
[[ $out == 'stub reply' ]] || fail "check 18: expected 'stub reply', got: $out"
[[ -f $STATE/agy-g3 && $(cat "$STATE/agy-g3") == 'agy-cid-1' ]] ||
  fail "check 18: state file agy-g3 does not hold agy-cid-1"
printf 'dead-cid\n' >"$STATE/agy-g4"
err=$(run agy g4 x 2>&1 >/dev/null) && fail "check 18: a dead agy conversation exited zero"
grep -q 'resume failed' <<<"$err" || fail "check 18: a dead agy conversation lacks 'resume failed': $err"
[[ $(cat "$STATE/agy-g4") == 'dead-cid' ]] || fail "check 18: a dead agy conversation changed the session file"
printf 'agy-cid-1\n' >"$STATE/agy-g5"
err=$(run -m quota1 agy g5 x 2>&1 >/dev/null) && fail "check 18: an agy quota error exited zero"
grep -q 'resume failed' <<<"$err" && fail "check 18: an agy quota error reported 'resume failed': $err"
[[ $(cat "$STATE/agy-g5") == 'agy-cid-1' ]] || fail "check 18: an agy quota error changed the session file"
bg_run agy g6 TICK
g6=$!
wait_for "$L/g6/pid" 50 || fail "check 18: g6/pid never appeared"
wait_for "$STATE/agy-g6" 50 || fail "check 18: agy-g6 state file never appeared before stop"
run --stop g6 2>/dev/null || fail "check 18: --stop of a streaming agy turn exited non-zero"
wait "$g6"
rc=$?
[[ $rc -eq 143 ]] || fail "check 18: the stopped agy turn exited $rc, expected 143"
[[ $(cat "$STATE/agy-g6") == 'agy-cid-tick' ]] ||
  fail "check 18: a stopped first agy turn did not keep agy-cid-tick: $(cat "$STATE/agy-g6")"
jq -e '.session_id == "agy-cid-tick" and .exit == 143' <<<"$(tail -1 "$L/g6/turns.jsonl")" >/dev/null ||
  fail "check 18: the stopped agy turn record lacks the session id or exit 143: $(tail -1 "$L/g6/turns.jsonl")"
run -m quota1 agy g7 hi >/dev/null 2>&1 && fail "check 18: a failed first agy turn exited zero"
[[ ! -e $STATE/agy-g7 ]] || fail "check 18: a failed first agy turn left a session file"

echo "all checks passed"
