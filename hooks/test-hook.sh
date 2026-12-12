#!/bin/bash
# Smoke tests for claude-monitor-hook.sh. Run: bash hooks/test-hook.sh
set -u
HOOK="$(cd "$(dirname "$0")" && pwd)/claude-monitor-hook.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export CLAUDE_MONITOR_EVENTS_FILE="$TMP/ev.jsonl"
fail=0
check() { # name, expected line count delta, jq assertion on last line, stdin, [env -i?]
  local name="$1" want="$2" assert="$3" input="$4" before after out
  before=$( (wc -l < "$CLAUDE_MONITOR_EVENTS_FILE") 2>/dev/null || echo 0)
  out=$(printf '%s' "$input" | ${CLEAN_ENV:+env -i HOME=$HOME PATH=/usr/bin:/bin CLAUDE_MONITOR_EVENTS_FILE=$CLAUDE_MONITOR_EVENTS_FILE} bash "$HOOK"; echo "rc=$?")
  after=$( (wc -l < "$CLAUDE_MONITOR_EVENTS_FILE") 2>/dev/null || echo 0)
  if [ "$out" != "rc=0" ]; then echo "FAIL $name: stdout/exit was '$out'"; fail=1; return; fi
  if [ $((after - before)) -ne "$want" ]; then echo "FAIL $name: wrote $((after - before)) lines, want $want"; fail=1; return; fi
  if [ "$want" -gt 0 ] && ! tail -n1 "$CLAUDE_MONITOR_EVENTS_FILE" | jq -e "$assert" >/dev/null; then
    echo "FAIL $name: assertion '$assert' on: $(tail -n1 "$CLAUDE_MONITOR_EVENTS_FILE")"; fail=1; return; fi
  echo "ok   $name"
}

check "git repo cwd" 1 '.git_branch != null and .event_id and (.ts|test("\\.[0-9]{3}Z$"))' \
  '{"session_id":"s1","hook_event_name":"Stop","cwd":"'"$PWD"'"}'
check "non-git cwd (no branch)" 1 '(has("git_root")|not) and .session_id=="s1"' \
  '{"session_id":"s1","hook_event_name":"Stop","cwd":"/"}'
# Regression: an empty extra field (no tty/claude/git, e.g. desktop sessions) used to drop the whole line.
CLEAN_ENV=1 check "minimal env (GUI-like), non-git cwd" 1 '.session_id=="s1" and (has("git_root")|not)' \
  '{"session_id":"s1","hook_event_name":"Notification","notification_type":"idle_prompt","cwd":"/"}'
check "SessionStart has env names only" 1 '(.env_names|type=="array") and (.env_names|index("HOME")) and (tostring|contains(env.HOME)|not)' \
  '{"session_id":"s1","hook_event_name":"SessionStart","source":"startup","cwd":"/"}'
big=$(printf 'x%.0s' $(seq 1 20000))
check "huge field truncated < 4KB" 1 '(tostring|length) < 4000' \
  '{"session_id":"s1","hook_event_name":"Stop","cwd":"/","last_assistant_message":"'"$big"'"}'
# D-021: account from the desktop env, else from the config dir's .claude.json.
mkdir -p "$TMP/cfg"
printf '{"oauthAccount":{"accountUuid":"u-file","organizationUuid":"o-file","emailAddress":"a@file.test"}}' > "$TMP/cfg/.claude.json"
CLAUDE_CONFIG_DIR="$TMP/cfg" check "account from config dir" 1 '.account_uuid=="u-file" and .account_email=="a@file.test" and .account_org=="o-file"' \
  '{"session_id":"s1","hook_event_name":"SessionStart","source":"startup","cwd":"/"}'
CLAUDE_CODE_ACCOUNT_UUID=u-env CLAUDE_CODE_USER_EMAIL=b@env.test CLAUDE_CONFIG_DIR="$TMP/cfg" check "account from env wins" 1 \
  '.account_uuid=="u-env" and .account_email=="b@env.test"' '{"session_id":"s1","hook_event_name":"Stop","cwd":"/"}'
CLAUDE_CONFIG_DIR="$TMP/nowhere" check "missing config: no account, line kept" 1 '(has("account_uuid")|not)' \
  '{"session_id":"s1","hook_event_name":"UserPromptSubmit","prompt":"hi","cwd":"/"}'
CLAUDE_CONFIG_DIR="$TMP/cfg" check "no file read on other events" 1 '(has("account_uuid")|not)' \
  '{"session_id":"s1","hook_event_name":"Stop","cwd":"/"}'
# D-022: a huge Edit keeps its tool name and file path; a huge gh pr create keeps the PR.
patch=$(printf '"line %s",' $(seq 1 400)); patch="[${patch%,}]"
check "huge Edit keeps tool_name" 1 '.truncated and .tool_name=="Edit" and .tool_input.file_path=="/x.swift"' \
  '{"session_id":"s1","hook_event_name":"PostToolUse","cwd":"/","tool_name":"Edit","tool_input":{"file_path":"/x.swift","old_string":"a","new_string":"b"},"tool_response":{"structuredPatch":'"$patch"',"filePath":"/x.swift"}}'
check "huge Bash keeps the PR" 1 '.tool_name=="Bash" and .tool_response.gitOperation.pr.action=="created"' \
  '{"session_id":"s1","hook_event_name":"PostToolUse","cwd":"/","tool_name":"Bash","tool_input":{"command":"gh pr create"},"tool_response":{"stdout":"x","gitOperation":{"pr":{"number":7,"url":"https://github.com/o/r/pull/7","action":"created"}},"lines":'"$patch"'}}'
check "malformed input" 0 '' 'not json'
check "empty input" 0 '' ''
awk 'length($0) >= 4000 { print "FAIL line over 4KB"; exit 1 }' "$CLAUDE_MONITOR_EVENTS_FILE" || fail=1

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "SOME FAILED"; exit 1; }
