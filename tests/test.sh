#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATUSLINE="${ROOT_DIR}/scripts/statusline.sh"
HUD_CTL="${ROOT_DIR}/skills/hud/scripts/hud.sh"

TMP_DIR="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT

export XDG_CACHE_HOME="${TMP_DIR}/cache"
export XDG_CONFIG_HOME="${TMP_DIR}/empty-config"

PASS=0
FAIL=0

strip_ansi() {
  local s="$1" clean="" rest
  while [[ "$s" == *$'\033['* ]]; do
    clean+="${s%%$'\033['*}"
    rest="${s#*$'\033['}"
    s="${rest#*m}"
  done
  printf '%s' "${clean}${s}"
}

pass() { PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

assert_contains() {
  if [[ "$2" == *"$3"* ]]; then pass
  else fail "$1: expected to contain '$3', got: $2"; fi
}

assert_not_contains() {
  if [[ "$2" != *"$3"* ]]; then pass
  else fail "$1: expected NOT to contain '$3', got: $2"; fi
}

assert_eq() {
  if [ "$2" = "$3" ]; then pass
  else fail "$1: expected '$3', got '$2'"; fi
}

assert_fails() {
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then fail "$name: expected command to fail"
  else pass; fi
}

render_plain() {
  local out
  out=$(printf '%s' "$1" | "$STATUSLINE") || return
  strip_ansi "$out"
}

iso_at() {
  date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
    || date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ'
}

touch_at() {
  local stamp
  stamp=$(date -u -d "@$1" '+%Y%m%d%H%M.%S' 2>/dev/null \
    || date -u -r "$1" '+%Y%m%d%H%M.%S')
  TZ=UTC touch -t "$stamp" "$2"
}

NOW_S=$(date +%s)

# ─── 1. Layout, Wide/Narrow Forms & Config Contract ──────────────────────────

# 1. Wide full working session (all 3 rows, 1dp percentages, full labels, bars, reset times).
WIDE_TRANS="${TMP_DIR}/wide.jsonl"
cat > "$WIDE_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","created_at":"$(iso_at $((NOW_S - 900)))","content":"start"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 900)))","input_tokens":10000,"cache_read_tokens":90000,"output_tokens":5000,"tool_calls":[{"name":"run"}]}
{"step_index":2,"type":"GENERIC","created_at":"$(iso_at $((NOW_S - 850)))","content":"done"}
EOF
touch_at "$NOW_S" "$WIDE_TRANS"
PLAIN=$(render_plain "{
  \"cwd\":\"/a/b/my-app\",\"terminal_width\":120,\"agent_state\":\"working\",\"cycle_mode\":\"plan\",
  \"model\":{\"display_name\":\"Gemini 4 Neon (XHigh)\"},\"conversation_title\":\"Ship HUD\",
  \"conversation_id\":\"wide-1\",\"transcript_path\":\"${WIDE_TRANS}\",
  \"context_window\":{\"used_percentage\":18.4,\"total_input_tokens\":500,\"total_output_tokens\":100},
  \"quota\":{\"gemini-5h\":{\"remaining_fraction\":0.82,\"reset_in_seconds\":3600},\"gemini-weekly\":{\"remaining_fraction\":0.93,\"reset_in_seconds\":560580}},
  \"artifact_count\":2,\"subagents\":[{\"status\":\"running\"},{\"status\":\"completed\"}],\"task_count\":1,
  \"sandbox\":{\"enabled\":false},\"workspace\":{\"sandbox\":{\"enabled\":true}},
  \"cost\":{\"total_usd\":0.4213,\"estimated\":true}
}")
assert_eq "wide line count" "$(printf '%s\n' "$PLAIN" | wc -l | tr -d ' ')" "3"
assert_contains "wide row1 core" "$PLAIN" "⚙ WORKING │ PLAN │ Gemini 4 Neon (XHigh) │ ctx ██░░░░░░░░ 18.4% │ …/b/my-app"
assert_contains "wide row2 quota" "$PLAIN" "Gemini 5h ██░░░░░░░░ 18.0% 1h0m / week █░░░░░░░░░ 7.0% 6d11h"
assert_contains "wide row3 metrics" "$PLAIN" "artifacts 2 │ subagents 1/2 │ tasks 1 │ sandbox OFF │ tok 105k (100k↑ 5k↓) │ 100 tok/s │ cache 90.0% │ 15m │ ~\$0.42 │ ▸ Ship HUD"

# 2. Narrow compact forms & rounded percentages (<100 cols).
PLAIN=$(render_plain "{
  \"cwd\":\"/a/b/my-app\",\"terminal_width\":80,\"agent_state\":\"working\",\"cycle_mode\":\"plan\",
  \"model\":{\"display_name\":\"Gemini 4 Neon (XHigh)\"},\"vcs\":{\"type\":\"git\",\"branch\":\"main\",\"dirty\":true},
  \"conversation_id\":\"wide-1\",\"transcript_path\":\"${WIDE_TRANS}\",
  \"context_window\":{\"used_percentage\":72.6},
  \"quota\":{\"gemini-5h\":{\"remaining_fraction\":0.757,\"reset_in_seconds\":3600},\"gemini-weekly\":{\"remaining_fraction\":0.902},\"3p-5h\":{\"remaining_fraction\":0.086},\"3p-weekly\":{\"remaining_fraction\":0.618}},
  \"artifact_count\":2,\"subagents\":[{\"status\":\"running\"},{\"status\":\"completed\"}],\"task_count\":1,
  \"sandbox\":{\"enabled\":true},\"cost\":{\"total_usd\":0.42,\"estimated\":true}
}")
assert_contains "narrow row1" "$PLAIN" "⚙ WORKING │ PLAN │ Gemini 4 Neon (XHigh) │ ctx 73% │ …/my-app │ main*"
assert_contains "narrow row2" "$PLAIN" "Gem 5h 24%/wk 10% │ 3P 5h 91%/wk 38%"
assert_contains "narrow row3" "$PLAIN" "art 2 │ sub 1/2 │ tasks 1 │ sb ON │ tok 105k │ 100 t/s │ cache 90% │ 15m │ ~\$0.42"

# 3. Omitted fields use defaults; empty quota row is omitted.
assert_eq "wide omitted defaults" \
  "$(render_plain '{"cwd":"/tmp","terminal_width":120}')" \
  $'  ● READY │ ctx ░░░░░░░░░░ 0.0% │ /tmp\n  artifacts 0 │ subagents 0/0 │ tasks 0 │ sandbox OFF │ tok 0 (0↑ 0↓) │ 0m'
assert_eq "narrow omitted defaults" \
  "$(render_plain '{"cwd":"/tmp","terminal_width":80}')" \
  $'  ● READY │ ctx 0% │ /tmp\n  art 0 │ sub 0/0 │ tasks 0 │ sb OFF │ tok 0 │ 0m'

# 4. 99/100 width breakpoint, bidirectional narrow overrides, and inheritance.
CFG_CUSTOM="${TMP_DIR}/cfg-custom"
mkdir -p "${CFG_CUSTOM}/statusline-hud"
printf '%s\n' '{"showMode":false,"showGeminiQuota":false,"showTasks":false,"showTitle":true,"showSandbox":false,"narrow":{"showGeminiQuota":true,"show3pQuota":false,"showTasks":true,"showArtifacts":false,"showTitle":false,"showSandbox":true}}' > "${CFG_CUSTOM}/statusline-hud/config.json"
for cols in 99 100; do
  PLAIN=$(XDG_CONFIG_HOME="$CFG_CUSTOM" render_plain "{
    \"cwd\":\"/tmp\",\"cycle_mode\":\"plan\",\"terminal_width\":$cols,\"conversation_title\":\"My title\",
    \"quota\":{\"gemini-5h\":{\"remaining_fraction\":0.5},\"3p-5h\":{\"remaining_amount\":42}},
    \"task_count\":2,\"artifact_count\":1,\"subagents\":[],\"sandbox\":{\"enabled\":false}
  }")
  if [ "$cols" -eq 99 ]; then
    assert_eq "narrow overrides at 99 cols" "$PLAIN" $'  ● READY │ ctx 0% │ /tmp\n  Gem 5h 50%\n  sub 0/0 │ tasks 2 │ sb OFF │ tok 0 │ 0m'
  else
    assert_eq "ordinary switches at 100 cols" "$PLAIN" $'  ● READY │ ctx ░░░░░░░░░░ 0.0% │ /tmp\n  3P 5h 42 left\n  artifacts 1 │ subagents 0/0 │ tok 0 (0↑ 0↓) │ 0m │ ▸ My title'
  fi
done
printf '%s\n' '{"showModel":false,"showContext":false,"showPath":false,"showArtifacts":false,"showSubagents":false,"showTasks":false,"showSandbox":false,"showTokens":false,"showTokenSpeed":false,"showDuration":false,"narrow":{}}' > "${CFG_CUSTOM}/statusline-hud/config.json"
assert_eq "only Status remains when all optional modules hidden" \
  "$(XDG_CONFIG_HOME="$CFG_CUSTOM" render_plain '{"cwd":"/tmp","model":{"id":"hidden"},"terminal_width":80}')" \
  '  ● READY'
assert_eq "single optional item renders without stray separators" \
  "$(XDG_CONFIG_HOME="$CFG_CUSTOM" render_plain '{"cwd":"/tmp","model":{"id":"hidden"},"conversation_title":"Only title","terminal_width":80}')" \
  $'  ● READY\n  ▸ Only title'

# 5. Very narrow pane preserves selected items, full model name, and multibyte text without pruning.
assert_eq "very narrow pane keeps selected items and full model" \
  "$(render_plain '{"cwd":"/项目/很长的项目名","conversation_title":"✨ 修复标题","task_count":1,"terminal_width":20,"model":{"id":"gemini-4-neon","display_name":"Gemini 4 Neon (XHigh)"},"vcs":{"branch":"feature/很长的分支名"}}')" \
  $'  ● READY │ Gemini 4 Neon (XHigh) │ ctx 0% │ …/很长的项目名 │ feature/很长的分支名\n  art 0 │ sub 0/0 │ tasks 1 │ sb OFF │ tok 0 │ 0m │ ▸ ✨ 修复标题'

# ─── 2. State Priority, Input Boundaries, Theme Safety & Security ────────────

# 6. Confirmation priority, mode/Vim tags, model.id fallback, and payload cache fallback.
PLAIN=$(render_plain '{
  "cwd":"/tmp","terminal_width":120,"agent_state":"tool_use","tool_confirmation_pending":true,"pending_input_count":2,
  "cycle_mode":"accept-edits","vim":{"mode":"NORMAL"},"model":{"id":"gemini-4-custom"},
  "context_window":{"current_usage":{"input_tokens":30000,"cache_read_input_tokens":90000}}
}')
assert_contains "confirm overrides tool_use with pending count" "$PLAIN" "⚠ CONFIRM (+2)"
assert_contains "mode and Vim tag" "$PLAIN" "EDITS [N]"
assert_contains "model.id fallback" "$PLAIN" "gemini-4-custom"
assert_contains "payload current_usage cache fallback" "$PLAIN" "cache 75.0%"
PLAIN=$(render_plain '{"cwd":"/tmp","terminal_width":120,"agent_state":"reviewing","cycle_mode":"auto","vim":{"mode":"VISUAL LINE"}}')
assert_contains "reviewing state and AUTO [VL]" "$PLAIN" "◈ REVIEW │ AUTO [VL]"

# 7. Quota edge cases: disabled hidden, count-only left label, missing remaining fields hidden.
PLAIN=$(render_plain '{
  "cwd":"/tmp","terminal_width":120,
  "quota":{
    "gemini-5h":{"remaining_fraction":0.5,"disabled":true},
    "gemini-weekly":{"remaining_fraction":0.9378,"reset_in_seconds":560580},
    "3p-5h":{"remaining_amount":42,"reset_in_seconds":1800},
    "3p-weekly":{"reset_in_seconds":3600}
  }
}')
assert_not_contains "disabled quota hidden" "$PLAIN" "Gemini 5h"
assert_contains "weekly quota bar retained" "$PLAIN" "Gemini week █"
assert_contains "count-only quota shows left" "$PLAIN" "3P 5h 42 left"
assert_not_contains "missing remaining count bucket hidden" "$PLAIN" "3P week"

# 8. Orchestrator planner -> executor from agy settings.json with clean fallback.
AGY_HOME="${TMP_DIR}/agy-home"
mkdir -p "${AGY_HOME}/.gemini/antigravity-cli"
printf '%s' '{"model":"Orchestrator (Neon)","orchestrator":{"planner":"Claude Opus 5.5 (High)","executor":"Claude Sonnet 5.5 (High)"}}' > "${AGY_HOME}/.gemini/antigravity-cli/settings.json"
ORCH_PAYLOAD='{"cwd":"/tmp","model":{"id":"Orchestrator (Neon)","display_name":"Orchestrator (Neon)"},"terminal_width":120}'
assert_contains "orchestrator expands planner -> executor" "$(HOME="$AGY_HOME" render_plain "$ORCH_PAYLOAD")" "│ Orchestrator: Claude Opus 5.5 (High) → Claude Sonnet 5.5 (High) │"
assert_contains "non-orchestrator ignores orchestrator settings" "$(HOME="$AGY_HOME" render_plain '{"cwd":"/tmp","model":{"display_name":"Claude Opus 5.5 (High)"},"terminal_width":120}')" "│ Claude Opus 5.5 (High) │"
assert_contains "orchestrator falls back without settings" "$(HOME="${TMP_DIR}/no-agy-home" render_plain "$ORCH_PAYLOAD")" "│ Orchestrator (Neon) │"

# 9. Invalid input, clamping, broken/BOM config fallback, and HOME/root paths.
assert_contains "invalid JSON renders usable default" "$(render_plain 'not json')" "● READY │ ctx 0%"
assert_contains "negative context clamps to 0" "$(render_plain '{"cwd":"/tmp","context_window":{"used_percentage":-5.5}}')" "ctx 0%"
PLAIN=$(render_plain '{"cwd":"/tmp","context_window":{"used_percentage":150},"quota":{"gemini-5h":{"remaining_fraction":1.2}}}')
assert_contains "over-100 context clamps to 100%" "$PLAIN" "ctx 100%"
assert_contains "overfull quota clamps to 0% used" "$PLAIN" "Gem 5h 0%"
assert_contains "trailing slash HOME renders ~" "$(render_plain "{\"cwd\":\"${HOME}/\",\"terminal_width\":80}")" "│ ~"
assert_contains "root cwd renders /" "$(render_plain '{"cwd":"/","terminal_width":80}')" "│ /"

CFG_EDGE="${TMP_DIR}/cfg-edge"
mkdir -p "${CFG_EDGE}/statusline-hud"
printf '{broken json' > "${CFG_EDGE}/statusline-hud/config.json"
assert_contains "broken config falls back to defaults" \
  "$(XDG_CONFIG_HOME="$CFG_EDGE" render_plain '{"cwd":"/tmp","conversation_title":"Shown","terminal_width":120}')" \
  "▸ Shown"
printf '\xef\xbb\xbf{"showTitle":false,"showCost":false}\n' > "${CFG_EDGE}/statusline-hud/config.json"
PLAIN=$(XDG_CONFIG_HOME="$CFG_EDGE" render_plain '{"cwd":"/tmp","conversation_title":"Hidden","cost":{"total_usd":1.25},"terminal_width":120}')
assert_not_contains "BOM config hides title" "$PLAIN" "Hidden"
assert_not_contains "BOM config hides cost" "$PLAIN" '$1.25'

# 10. ANSI CSI/OSC & control character sanitization in untrusted strings.
RAW_ESC=$("$STATUSLINE" <<< '{
  "cwd":"/tmp/dir\u001b[31mred",
  "conversation_title":"clean \u001b[31mRED\u001b[0m \u001b]0;pwn\u0007 title",
  "model":{"display_name":"Model\u001b[2JName"},
  "vcs":{"type":"git","branch":"feat/\u001b[31mbad"},
  "terminal_width":120
}')
assert_not_contains "CSI 2J stripped" "$RAW_ESC" $'\033[2J'
assert_not_contains "OSC payload stripped" "$RAW_ESC" 'pwn'
PLAIN=$(strip_ansi "$RAW_ESC")
assert_contains "sanitized model preserved" "$PLAIN" "ModelName"
assert_contains "sanitized title preserved" "$PLAIN" "clean RED title"

# 11. Cross-theme palette constraint (no hardcoded white 37m or bright 91-97m) & LC_ALL=C UTF-8 safety.
RAW_THEME=$("$STATUSLINE" <<< '{
  "cwd":"/tmp","terminal_width":120,
  "agent_state":"working","tool_confirmation_pending":true,"pending_input_count":1,
  "cycle_mode":"plan","vim":{"mode":"NORMAL"},"model":{"display_name":"Gemini 4"},
  "vcs":{"type":"git","branch":"main","dirty":true},"sandbox":{"enabled":true},
  "context_window":{"used_percentage":75},
  "quota":{"gemini-5h":{"remaining_fraction":0.05},"gemini-weekly":{"remaining_fraction":0.8},"3p-5h":{"remaining_amount":12}},
  "artifact_count":3,"task_count":1,"cost":{"total_usd":1.23,"estimated":true},"conversation_title":"Theme check"
}')
if printf '%s' "$RAW_THEME" | grep -qE $'\033\\[(37|9[1-7])m'; then
  fail "statusline emitted hardcoded white or bright ANSI 91-97m"
else
  pass
fi
assert_contains "theme check renders cleanly" "$(strip_ansi "$RAW_THEME")" "▸ Theme check"

RAW_C=$(LC_ALL=C "$STATUSLINE" <<< '{"cwd":"/tmp","agent_state":"working","context_window":{"used_percentage":35},"terminal_width":120}')
assert_contains "LC_ALL=C renders progress bar" "$(strip_ansi "$RAW_C")" "████░░░░░░ 35.0%"
if command -v python3 >/dev/null 2>&1; then
  printf '%s' "$RAW_C" | python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")' && pass || fail "LC_ALL=C valid UTF-8"
fi

# ─── 3. Transcript Usage, Subagent Aggregation & Token Speed ─────────────────

# 12. Multi-step turn with parallel tools & CHECKPOINT (excludes prior turn, waits & checkpoint from speed; counts checkpoint in usage).
TURN_TRANS="${TMP_DIR}/turn-multi.jsonl"
cat > "$TURN_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","created_at":"$(iso_at $((NOW_S - 600)))","content":"old"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 600)))","input_tokens":1000,"cache_read_tokens":0,"output_tokens":1000}
{"step_index":2,"type":"USER_INPUT","created_at":"$(iso_at $((NOW_S - 200)))","content":"multi"}
{"step_index":3,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 200)))","input_tokens":5000,"cache_read_tokens":5000,"output_tokens":3000,"tool_calls":[{"name":"edit"},{"name":"run"}],"content":"mentions USER_INPUT"}
{"step_index":4,"type":"GENERIC","created_at":"$(iso_at $((NOW_S - 195)))","content":"mentions PLANNER_RESPONSE"}
{"step_index":5,"type":"GENERIC","created_at":"$(iso_at $((NOW_S - 185)))"}
{"step_index":6,"type":"CHECKPOINT","created_at":"$(iso_at $((NOW_S - 140)))","input_tokens":10000,"cache_read_tokens":90000,"output_tokens":5000}
{"step_index":7,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 80)))","input_tokens":1000,"cache_read_tokens":0,"output_tokens":0,"tool_calls":[{"name":"read"}]}
{"step_index":8,"type":"GENERIC","created_at":"$(iso_at $((NOW_S - 50)))"}
{"step_index":9,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 15)))","input_tokens":2000,"cache_read_tokens":8000,"output_tokens":1500}
EOF
touch_at "$NOW_S" "$TURN_TRANS"
PLAIN=$(render_plain "{\"cwd\":\"/tmp\",\"transcript_path\":\"${TURN_TRANS}\",\"terminal_width\":120}")
assert_contains "multi-step turn speed excludes prior turn, waits, and checkpoint" "$PLAIN" "│ 150 tok/s │"
assert_contains "session tokens include planner and checkpoint usage" "$PLAIN" "tok 133k (122k↑ 11k↓)"
assert_contains "session cache includes checkpoint reads" "$PLAIN" "cache 84.4%"

# 13. Unsampled states: pending turn, CANCELED steps, dropped tool step, and /rewind.
printf '{"step_index":10,"type":"USER_INPUT","created_at":"%s","content":"next"}\n' "$(iso_at "$NOW_S")" >> "$TURN_TRANS"
touch_at "$((NOW_S + 5))" "$TURN_TRANS"
assert_not_contains "new turn without response omits tok/s" \
  "$(render_plain "{\"cwd\":\"/tmp\",\"transcript_path\":\"${TURN_TRANS}\",\"terminal_width\":120}")" \
  "tok/s"

CANCEL_TRANS="${TMP_DIR}/canceled.jsonl"
cat > "$CANCEL_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","status":"DONE","created_at":"$(iso_at $((NOW_S - 120)))"}
{"step_index":1,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"$(iso_at $((NOW_S - 120)))","input_tokens":2000,"cache_read_tokens":8000,"output_tokens":1000,"tool_calls":[{"name":"run"}]}
EOF
touch_at "$NOW_S" "$CANCEL_TRANS"
PLAIN=$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"cancel-1\",\"transcript_path\":\"${CANCEL_TRANS}\",\"terminal_width\":120}")
assert_contains "canceled step retains consumed tokens" "$PLAIN" "tok 11k (10k↑ 1k↓)"
assert_contains "canceled step retains cache hit rate" "$PLAIN" "cache 80.0%"
assert_not_contains "canceled step omits tok/s" "$PLAIN" "tok/s"
cat >> "$CANCEL_TRANS" <<EOF
{"step_index":2,"type":"SYSTEM_MESSAGE","status":"DONE","created_at":"$(iso_at $((NOW_S - 20)))"}
{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"$(iso_at $((NOW_S - 20)))","input_tokens":1000,"cache_read_tokens":0,"output_tokens":1000}
EOF
touch_at "$NOW_S" "$CANCEL_TRANS"
assert_contains "turn after canceled step computes fresh speed" \
  "$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"cancel-1\",\"transcript_path\":\"${CANCEL_TRANS}\",\"terminal_width\":120}")" \
  "│ 50 tok/s │"

MID_CANCEL_TRANS="${TMP_DIR}/mid-cancel.jsonl"
cat > "$MID_CANCEL_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","status":"DONE","created_at":"$(iso_at $((NOW_S - 100)))"}
{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"$(iso_at $((NOW_S - 100)))","input_tokens":1000,"cache_read_tokens":0,"output_tokens":1000,"tool_calls":[{"name":"read"}]}
{"step_index":2,"type":"GENERIC","status":"DONE","created_at":"$(iso_at $((NOW_S - 90)))"}
{"step_index":3,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"$(iso_at $((NOW_S - 50)))","input_tokens":1000,"cache_read_tokens":0,"output_tokens":500}
EOF
touch_at "$NOW_S" "$MID_CANCEL_TRANS"
PLAIN=$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"mid-cancel\",\"transcript_path\":\"${MID_CANCEL_TRANS}\",\"terminal_width\":120}")
assert_contains "mid-turn cancel preserves prior DONE step speed" "$PLAIN" "│ 100 tok/s │"
assert_contains "mid-turn cancel totals both steps" "$PLAIN" "tok 4k (2k↑ 2k↓)"

RW_TRANS="${TMP_DIR}/rewind.jsonl"
cat > "$RW_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","created_at":"$(iso_at $((NOW_S - 600)))"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 600)))","input_tokens":1000,"cache_read_tokens":0,"output_tokens":2000,"tool_calls":[{"name":"read"}]}
{"step_index":2,"type":"GENERIC","created_at":"$(iso_at $((NOW_S - 590)))"}
{"step_index":1,"type":"SYSTEM_MESSAGE","created_at":"$(iso_at $((NOW_S - 20)))"}
{"step_index":2,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 20)))","input_tokens":1000,"cache_read_tokens":0,"output_tokens":1000}
EOF
touch_at "$NOW_S" "$RW_TRANS"
PLAIN=$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"rw-1\",\"transcript_path\":\"${RW_TRANS}\",\"terminal_width\":120}")
assert_contains "rewind keeps consumed tokens" "$PLAIN" "tok 5k (2k↑ 3k↓)"
assert_contains "rewind resets turn speed" "$PLAIN" "│ 50 tok/s │"

NOGEN_TRANS="${TMP_DIR}/no-generic.jsonl"
cat > "$NOGEN_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","created_at":"$(iso_at $((NOW_S - 120)))"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 120)))","input_tokens":100,"cache_read_tokens":0,"output_tokens":1000,"tool_calls":[{"name":"run"}]}
{"step_index":3,"type":"ERROR_MESSAGE","created_at":"$(iso_at $((NOW_S - 40)))","error":"canceled"}
EOF
touch_at "$NOW_S" "$NOGEN_TRANS"
assert_not_contains "tool-call step missing GENERIC omits tok/s" \
  "$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"nogen-1\",\"transcript_path\":\"${NOGEN_TRANS}\",\"terminal_width\":120}")" \
  "tok/s"

# 14. Extreme timing (same-second 1s floor, backwards mtime) & empty vs explicit zero usage.
FAST_TRANS="${TMP_DIR}/fast.jsonl"
cat > "$FAST_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","created_at":"$(iso_at "$NOW_S")"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"$(iso_at "$NOW_S")","input_tokens":100,"cache_read_tokens":0,"output_tokens":100,"tool_calls":[{"name":"read"}]}
{"step_index":2,"type":"GENERIC","created_at":"$(iso_at "$NOW_S")"}
{"step_index":3,"type":"PLANNER_RESPONSE","created_at":"$(iso_at "$NOW_S")","input_tokens":100,"cache_read_tokens":0,"output_tokens":100}
EOF
touch_at "$NOW_S" "$FAST_TRANS"
assert_contains "same-second steps share 1s floor" \
  "$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"fast-1\",\"transcript_path\":\"${FAST_TRANS}\",\"terminal_width\":120}")" \
  "│ 200 tok/s │"
touch_at "$((NOW_S - 5))" "$FAST_TRANS"
assert_contains "backwards mtime excludes skewed step" \
  "$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"fast-1\",\"transcript_path\":\"${FAST_TRANS}\",\"terminal_width\":120}")" \
  "│ 100 tok/s │"

printf '{}\n' > "${TMP_DIR}/zero.jsonl"
assert_contains "transcript without planner usage keeps payload tokens" \
  "$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"zero-1\",\"transcript_path\":\"${TMP_DIR}/zero.jsonl\",\"context_window\":{\"total_input_tokens\":500,\"total_output_tokens\":100}}")" \
  "tok 600"
printf '{"type":"PLANNER_RESPONSE","input_tokens":0,"output_tokens":0}\n' > "${TMP_DIR}/zero.jsonl"
assert_contains "explicit zero transcript usage shows tok 0" \
  "$(render_plain "{\"cwd\":\"/tmp\",\"conversation_id\":\"zero-2\",\"transcript_path\":\"${TMP_DIR}/zero.jsonl\",\"context_window\":{\"total_input_tokens\":500,\"total_output_tokens\":100}}")" \
  "tok 0"

# 15. Nested & cyclic subagents aggregate tokens/cache (main-only tok/s) and pick up updates live.
BRAIN_TMP="${TMP_DIR}/brain"
P_ID="parent-1" S1_ID="sub-1" S2_ID="sub-2"
mkdir -p \
  "${BRAIN_TMP}/${P_ID}/.system_generated/logs" \
  "${BRAIN_TMP}/${P_ID}/.system_generated/subagents" \
  "${BRAIN_TMP}/${S1_ID}/.system_generated/logs" \
  "${BRAIN_TMP}/${S1_ID}/.system_generated/subagents" \
  "${BRAIN_TMP}/${S2_ID}/.system_generated/logs"
P_TRANS="${BRAIN_TMP}/${P_ID}/.system_generated/logs/transcript.jsonl"
S1_TRANS="${BRAIN_TMP}/${S1_ID}/.system_generated/logs/transcript.jsonl"
S2_TRANS="${BRAIN_TMP}/${S2_ID}/.system_generated/logs/transcript.jsonl"
printf '{}\n' > "${BRAIN_TMP}/${P_ID}/.system_generated/subagents/${S1_ID}.json"
printf '{}\n' > "${BRAIN_TMP}/${S1_ID}/.system_generated/subagents/${S2_ID}.json"
printf '{}\n' > "${BRAIN_TMP}/${S1_ID}/.system_generated/subagents/${P_ID}.json"
cat > "$P_TRANS" <<EOF
{"step_index":0,"type":"USER_INPUT","created_at":"$(iso_at $((NOW_S - 100)))"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 20)))","input_tokens":10000,"cache_read_tokens":90000,"output_tokens":1000}
EOF
cat > "$S1_TRANS" <<EOF
{"step_index":0,"type":"SYSTEM_MESSAGE","created_at":"$(iso_at $((NOW_S - 80)))"}
{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"$(iso_at $((NOW_S - 80)))","input_tokens":50000,"cache_read_tokens":50000,"output_tokens":2000}
EOF
cat > "$S2_TRANS" <<EOF
{"step_index":0,"type":"SYSTEM_MESSAGE","created_at":"$(iso_at $((NOW_S - 60)))"}
{"step_index":1,"type":"CHECKPOINT","created_at":"$(iso_at $((NOW_S - 60)))","input_tokens":20000,"cache_read_tokens":80000,"output_tokens":1000}
EOF
touch_at "$NOW_S" "$P_TRANS"
touch_at "$NOW_S" "$S1_TRANS"
touch_at "$NOW_S" "$S2_TRANS"
SUB_PAYLOAD="{\"cwd\":\"/tmp\",\"conversation_id\":\"${P_ID}\",\"transcript_path\":\"${P_TRANS}\",\"cost\":{\"total_usd\":1.23,\"subagent_usd\":0.45,\"estimated\":true},\"terminal_width\":120}"
for run in 1 2; do
  PLAIN=$(render_plain "$SUB_PAYLOAD")
  assert_contains "subagent aggregate tokens ($run)" "$PLAIN" "tok 304k (300k↑ 4k↓)"
  assert_contains "subagent weighted cache ($run)" "$PLAIN" "cache 73.3%"
  assert_contains "turn speed stays main-only ($run)" "$PLAIN" "│ 50 tok/s │"
  assert_contains "unified cost total ($run)" "$PLAIN" '~$1.23'
done
printf '{"step_index":2,"type":"PLANNER_RESPONSE","created_at":"%s","input_tokens":100000,"cache_read_tokens":0,"output_tokens":0}\n' "$(iso_at $((NOW_S + 1)))" >> "$S2_TRANS"
touch_at "$((NOW_S + 1))" "$S2_TRANS"
PLAIN=$(render_plain "$SUB_PAYLOAD")
assert_contains "updated subagent refreshes total tokens" "$PLAIN" "tok 404k (400k↑ 4k↓)"
assert_contains "updated subagent refreshes weighted cache" "$PLAIN" "cache 55.0%"

# ─── 4. Real Git Repository Status ───────────────────────────────────────────

if command -v git >/dev/null 2>&1; then
  init_repo() {
    mkdir -p "$1"
    git -C "$1" init -q -b main
    git -C "$1" config user.email "test@example.com"
    git -C "$1" config user.name "Test"
  }
  render_git_case() {
    XDG_CACHE_HOME="$3" render_plain "{\"cwd\":\"$1\",\"terminal_width\":$2}"
  }

  # 16. Full real git lifecycle: unborn, clean + ahead/behind, flags & diff, narrow, detached, conflict/rename/delete.
  GIT_REPO="${TMP_DIR}/git-repo"
  init_repo "$GIT_REPO"
  printf '1\n2\n3\n' > "$GIT_REPO/a.txt"
  git -C "$GIT_REPO" add a.txt
  printf '1\n2x\n3\n4\n' > "$GIT_REPO/a.txt"
  assert_contains "git unborn staged+modified" "$(render_git_case "$GIT_REPO" 120 "${TMP_DIR}/gc-unborn")" "main [+!] (+4)"

  printf 'b1\nb2\n' > "$GIT_REPO/b.txt"
  printf 'r1\n' > "$GIT_REPO/r.txt"
  git -C "$GIT_REPO" add a.txt b.txt r.txt && git -C "$GIT_REPO" commit -q -m "init"
  PLAIN=$(render_git_case "$GIT_REPO" 120 "${TMP_DIR}/gc-clean")
  assert_contains "git clean branch" "$PLAIN" "│ main"
  assert_not_contains "git clean omits brackets" "$PLAIN" "main ["

  GIT_REMOTE="${TMP_DIR}/git-remote.git"
  GIT_OTHER="${TMP_DIR}/git-other"
  git init -q --bare -b main "$GIT_REMOTE"
  git -C "$GIT_REPO" remote add origin "$GIT_REMOTE"
  git -C "$GIT_REPO" push -q -u origin main
  git clone -q "$GIT_REMOTE" "$GIT_OTHER"
  git -C "$GIT_OTHER" config user.email "test@example.com"
  git -C "$GIT_OTHER" config user.name "Test"
  printf 'remote\n' > "$GIT_OTHER/remote.txt"
  git -C "$GIT_OTHER" add remote.txt && git -C "$GIT_OTHER" commit -q -m "remote" && git -C "$GIT_OTHER" push -q
  git -C "$GIT_REPO" fetch -q
  printf 'local\n' > "$GIT_REPO/local.txt"
  git -C "$GIT_REPO" add local.txt && git -C "$GIT_REPO" commit -q -m "local"
  assert_contains "git ahead/behind on clean repo" "$(render_git_case "$GIT_REPO" 120 "${TMP_DIR}/gc-ab")" "main [↑1↓1]"

  printf 'stash\n' >> "$GIT_REPO/a.txt"
  git -C "$GIT_REPO" stash push -q -m "s1"
  printf 'c1\nc2\n' > "$GIT_REPO/c.txt"
  git -C "$GIT_REPO" add c.txt
  printf '\000\001\002' > "$GIT_REPO/bin.dat"
  git -C "$GIT_REPO" add bin.dat
  printf '1\n20\n3\n4\n' > "$GIT_REPO/a.txt"
  rm "$GIT_REPO/b.txt"
  git -C "$GIT_REPO" mv r.txt r2.txt
  printf 'u1\nu2\nu3\n' > "$GIT_REPO/u.txt"
  for run in 1 2; do
    assert_contains "git wide flags and diff ($run)" "$(render_git_case "$GIT_REPO" 120 "${TMP_DIR}/gc-full")" "main [+!✘»?$↑1↓1] (+3 −3)"
  done
  PLAIN=$(render_git_case "$GIT_REPO" 80 "${TMP_DIR}/gc-full")
  assert_contains "git narrow shows dirty star" "$PLAIN" "main*"
  assert_not_contains "git narrow omits flags" "$PLAIN" "[+!"

  git -C "$GIT_REPO" checkout -q --detach HEAD
  DETACH_SHA=$(git -C "$GIT_REPO" rev-parse --short=7 HEAD)
  assert_contains "git detached HEAD uses short sha" "$(render_git_case "$GIT_REPO" 120 "${TMP_DIR}/gc-detach")" "${DETACH_SHA} [+!✘»?$] (+3 −3)"

  GIT_CONF="${TMP_DIR}/git-conf"
  init_repo "$GIT_CONF"
  printf 'l1\nl2\n' > "$GIT_CONF/f.txt"
  git -C "$GIT_CONF" add f.txt && git -C "$GIT_CONF" commit -q -m "base"
  rm "$GIT_CONF/f.txt"
  assert_contains "git deletion-only diff" "$(render_git_case "$GIT_CONF" 120 "${TMP_DIR}/gc-del")" "main [✘] (−2)"
  git -C "$GIT_CONF" checkout -q -- f.txt
  mv "$GIT_CONF/f.txt" "$GIT_CONF/f2.txt"
  git -C "$GIT_CONF" add -N f2.txt
  assert_contains "git worktree rename" "$(render_git_case "$GIT_CONF" 120 "${TMP_DIR}/gc-ren")" "main [»]"
  git -C "$GIT_CONF" reset -q -- f2.txt && mv "$GIT_CONF/f2.txt" "$GIT_CONF/f.txt"
  git -C "$GIT_CONF" checkout -q -b other
  printf 'other\nl2\n' > "$GIT_CONF/f.txt"
  git -C "$GIT_CONF" commit -q -am "other"
  git -C "$GIT_CONF" checkout -q main
  printf 'ours\nl2\n' > "$GIT_CONF/f.txt"
  git -C "$GIT_CONF" commit -q -am "ours"
  git -C "$GIT_CONF" merge --no-edit other >/dev/null 2>&1 || true
  assert_contains "git merge conflict" "$(render_git_case "$GIT_CONF" 120 "${TMP_DIR}/gc-conf")" "main [=]"

  # 17. Synthetic fallback without local repo and missing cwd isolation.
  assert_contains "non-git cwd keeps payload dirty fallback" \
    "$(render_plain '{"cwd":"/tmp","vcs":{"type":"git","branch":"main","dirty":true},"terminal_width":120}')" \
    "main*"
  PLAIN=$(render_plain "{\"cwd\":\"${GIT_REPO}/does-not-exist/sub\",\"vcs\":{\"type\":\"git\",\"branch\":\"remote-main\",\"dirty\":true},\"terminal_width\":120}")
  assert_contains "missing cwd keeps payload vcs fallback" "$PLAIN" "remote-main*"
  assert_not_contains "missing cwd does not inspect ancestor repo" "$PLAIN" "[+!"
fi

# ─── 5. /hud Control Script (hud.sh) End-to-End & Safety ─────────────────────

export XDG_CONFIG_HOME="${TMP_DIR}/hud-cfg"
export HUD_SETTINGS_FILE="${TMP_DIR}/hud-settings.json"
HUD_CONFIG_FILE="${XDG_CONFIG_HOME}/statusline-hud/config.json"

# 18. doctor diagnostics & read-only commands never create user config.
DOC_FIRST=$("$HUD_CTL" doctor)
assert_contains "first run suggests activation" "$DOC_FIRST" "activate: /statusline "
"$HUD_CTL" preview 80 >/dev/null
"$HUD_CTL" unset narrow.showCost >/dev/null
[ ! -e "$XDG_CONFIG_HOME" ] && pass || fail "preview/unset without config must not create config dir"

printf '{"model":"Gemini 4","statusLine":{"type":"command","command":"~/old.sh","enabled":false,"stack_with_default":true}}\n' > "$HUD_SETTINGS_FILE"
DOC_OUT=$("$HUD_CTL" doctor)
assert_contains "doctor flags OTHER COMMAND" "$DOC_OUT" "OTHER COMMAND"
assert_contains "doctor flags enabled=false" "$DOC_OUT" "statusLine.enabled is false"
assert_contains "doctor flags stack_with_default" "$DOC_OUT" "stack_with_default is true"
assert_contains "doctor smoke passes" "$DOC_OUT" "smoke:    OK"

SYM_PLUG="${TMP_DIR}/symlinked-plugin"
ln -s "$ROOT_DIR" "$SYM_PLUG"
printf '{"statusLine":{"type":"command","command":"%s/scripts/statusline.sh","enabled":true}}\n' "$SYM_PLUG" > "$TMP_DIR/sym-settings.json"
assert_contains "doctor recognizes symlinked script as ACTIVE" "$(HUD_SETTINGS_FILE="$TMP_DIR/sym-settings.json" "$HUD_CTL" doctor)" "ACTIVE ->"

# 19. set/toggle/unset/reset verified via preview, atomic rejection on bad input/JSON, and BOM support.
"$HUD_CTL" set showCost=false narrow.showTasks=false >/dev/null
"$HUD_CTL" toggle narrow.showCost >/dev/null
PREV_80=$("$HUD_CTL" preview 80)
assert_contains "narrow toggle enables cost" "$PREV_80" '~$0.42'
assert_contains "narrow preview uses short quota" "$PREV_80" 'Gem 5h 18%/wk 7% │ 3P 5h 30%/wk 15%'
assert_contains "narrow preview uses t/s" "$PREV_80" ' t/s '
assert_not_contains "narrow hides tasks" "$PREV_80" 'tasks 1'
assert_not_contains "preview strips ANSI" "$PREV_80" $'\033['
PREV_120=$("$HUD_CTL" preview 120)
assert_contains "wide preview keeps tasks" "$PREV_120" 'tasks 1'
assert_contains "wide preview keeps tok/s" "$PREV_120" ' tok/s '
assert_not_contains "wide hides cost" "$PREV_120" '~$0.42'

"$HUD_CTL" unset narrow.showCost >/dev/null
PREV_80=$("$HUD_CTL" preview 80)
assert_not_contains "unset narrow restores inherited hidden cost" "$PREV_80" '~$0.42'
assert_not_contains "unset preserves remaining narrow override" "$PREV_80" 'tasks 1'
"$HUD_CTL" unset narrow >/dev/null
assert_contains "unset narrow restores inherited tasks" "$("$HUD_CTL" preview 80)" 'tasks 1'

cp "$HUD_CONFIG_FILE" "$TMP_DIR/before.json"
for bad_arg in unknownKey=true showTitle=maybe; do
  assert_fails "set rejects $bad_arg" "$HUD_CTL" set showCost=true "$bad_arg"
  cmp -s "$TMP_DIR/before.json" "$HUD_CONFIG_FILE" && pass || fail "set mutated config on $bad_arg"
done

mkdir -p "$(dirname "$HUD_CONFIG_FILE")"
printf '%s\n' '{"show_title":true,"narrow":{"showTitle":"yes"}}' > "$HUD_CONFIG_FILE"
DOC_WARN=$("$HUD_CTL" doctor)
assert_contains "doctor flags unknown config key" "$DOC_WARN" 'unknown key "show_title"'
assert_contains "doctor flags invalid nested type" "$DOC_WARN" 'invalid type for "narrow.showTitle"'

for bad_cfg in '' '{broken json'; do
  printf '%s' "$bad_cfg" > "$HUD_CONFIG_FILE"
  assert_contains "doctor flags malformed config (${bad_cfg:-empty})" "$("$HUD_CTL" doctor)" "INVALID JSON"
  assert_fails "set refuses to overwrite malformed config (${bad_cfg:-empty})" "$HUD_CTL" set showTitle=true
  cmp -s "$HUD_CONFIG_FILE" <(printf '%s' "$bad_cfg") && pass || fail "set overwrote malformed config"
done

printf '\xef\xbb\xbf{"showCost":false}\n' > "$HUD_CONFIG_FILE"
"$HUD_CTL" set showTitle=false >/dev/null
PREV_BOM=$("$HUD_CTL" preview 120)
assert_not_contains "BOM set preserves prior showCost=false" "$PREV_BOM" '~$0.42'
assert_not_contains "BOM set applies new showTitle=false" "$PREV_BOM" '▸ '

"$HUD_CTL" reset >/dev/null
[ ! -e "$HUD_CONFIG_FILE" ] && pass || fail "reset removes config.json"

# 20. apply-settings preserves unrelated settings (incl. BOM) and enforces 0600 permissions.
printf '\xef\xbb\xbf{"model":"Gemini 4","statusLine":{"type":"command","command":"~/old.sh","enabled":false,"stack_with_default":true}}\n' > "$HUD_SETTINGS_FILE"
"$HUD_CTL" apply-settings >/dev/null
assert_eq "apply-settings preserves model" "$(jq -r '.model' "$HUD_SETTINGS_FILE")" "Gemini 4"
assert_eq "apply-settings sets enabled=true" "$(jq -r '.statusLine.enabled' "$HUD_SETTINGS_FILE")" "true"
assert_eq "apply-settings preserves stack_with_default" "$(jq -r '.statusLine.stack_with_default' "$HUD_SETTINGS_FILE")" "true"
assert_eq "apply-settings enforces 0600 permissions" "$(stat -c '%a' "$HUD_SETTINGS_FILE" 2>/dev/null || stat -f '%Lp' "$HUD_SETTINGS_FILE")" "600"
DOC_ACTIVE=$("$HUD_CTL" doctor)
assert_contains "doctor reports active HUD" "$DOC_ACTIVE" "Environment ready; HUD enabled"
assert_not_contains "active HUD omits activation command" "$DOC_ACTIVE" "activate: /statusline"

jq '.statusLine.enabled = false' "$HUD_SETTINGS_FILE" > "$TMP_DIR/disabled.json"
DOC_DISABLED=$(HUD_SETTINGS_FILE="$TMP_DIR/disabled.json" "$HUD_CTL" doctor)
assert_contains "disabled HUD gives recovery command" "$DOC_DISABLED" "/statusline enable"
assert_contains "disabled HUD summary states disabled" "$DOC_DISABLED" "HUD configured but disabled"

# 21. Sandbox-inaccessible directories (chmod 000) are detected and never silently overwritten.
if [ "$(id -u)" -ne 0 ]; then
  LOCKED_CFG="${TMP_DIR}/locked-cfg"
  LOCKED_SET="${TMP_DIR}/locked-set"
  mkdir -p "${LOCKED_CFG}/statusline-hud" "$LOCKED_SET"
  printf '{"showCost":false}\n' > "${LOCKED_CFG}/statusline-hud/config.json"
  printf '{"model":"keep"}\n' > "${LOCKED_SET}/settings.json"
  chmod 000 "$LOCKED_CFG" "$LOCKED_SET"

  DOC_LOCKED=$(XDG_CONFIG_HOME="$LOCKED_CFG" HUD_SETTINGS_FILE="${LOCKED_SET}/settings.json" "$HUD_CTL" doctor)
  assert_contains "doctor flags inaccessible settings" "$DOC_LOCKED" "inaccessible (permission denied or sandboxed)"
  assert_contains "doctor avoids false not-enabled summary" "$DOC_LOCKED" "HUD status unknown (settings inaccessible)"
  assert_not_contains "doctor omits activate hint when inaccessible" "$DOC_LOCKED" "activate: /statusline"
  assert_fails "set refuses inaccessible config" env XDG_CONFIG_HOME="$LOCKED_CFG" "$HUD_CTL" set showTitle=false
  assert_fails "reset refuses inaccessible config" env XDG_CONFIG_HOME="$LOCKED_CFG" "$HUD_CTL" reset
  assert_fails "apply-settings refuses inaccessible settings" env HUD_SETTINGS_FILE="${LOCKED_SET}/settings.json" "$HUD_CTL" apply-settings

  chmod 700 "$LOCKED_CFG" "$LOCKED_SET"
  assert_eq "inaccessible config untouched" "$(jq -c . "${LOCKED_CFG}/statusline-hud/config.json")" '{"showCost":false}'
  assert_eq "inaccessible settings untouched" "$(jq -c . "${LOCKED_SET}/settings.json")" '{"model":"keep"}'
fi

printf 'Tests finished: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
