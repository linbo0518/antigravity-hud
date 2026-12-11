#!/bin/bash
set -euo pipefail

# ─── ANSI Palette & Layout Constants (Standard 16-color) ─────────────────────
R=$'\033[0m'
B=$'\033[1m'
I=$'\033[3m'

# Standard 31-36 colors stay legible on dark, light, adaptive, and Solarized themes.
FG_RED=$'\033[31m'
FG_GREEN=$'\033[32m'
FG_YELLOW=$'\033[33m'
FG_BLUE=$'\033[34m'
FG_MAGENTA=$'\033[35m'
FG_CYAN=$'\033[36m'
FG_GRAY=$'\033[90m'

# Reset to terminal default foreground so numbers/titles stay legible on both dark and light themes.
NUM_COLOR="${R}${B}"
SEP="${FG_GRAY} │ ${R}"
PAD="  "

# Precomputed bar segments avoid multibyte string slicing (safe under LC_ALL=C).
BAR_FULL_STEPS=(
  "" "█" "██" "███" "████" "█████"
  "██████" "███████" "████████" "█████████" "██████████"
)
BAR_EMPTY_STEPS=(
  "" "░" "░░" "░░░" "░░░░" "░░░░░"
  "░░░░░░" "░░░░░░░" "░░░░░░░░" "░░░░░░░░░" "░░░░░░░░░░"
)

if ! command -v jq >/dev/null 2>&1; then
  printf '%s\n' "${PAD}${FG_YELLOW}⚠ statusline requires jq${R}"
  exit 0
fi

if [ "${BASH_VERSINFO[0]:-0}" -ge 5 ] || { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -ge 2 ]; }; then
  printf -v NOW_EPOCH '%(%s)T' -1
else
  NOW_EPOCH=$(date +%s 2>/dev/null || printf '0')
fi

TIMEOUT_BIN=""
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN="gtimeout"
fi

CACHE_ROOT="${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/statusline-hud"
CONFIG_FILE="${XDG_CONFIG_HOME:-${HOME:-/tmp}/.config}/statusline-hud/config.json"

AGY_SETTINGS_FILE="${HOME:+${HOME}/.gemini/antigravity-cli/settings.json}"

JQ_CFG_ARGS=(--arg home "${HOME:-}" --arg fallback_pwd "${PWD:-}")
if [ -r "$CONFIG_FILE" ]; then
  JQ_CFG_ARGS+=(--rawfile cfg_raw "$CONFIG_FILE")
else
  JQ_CFG_ARGS+=(--arg cfg_raw "{}")
fi
if [ -n "$AGY_SETTINGS_FILE" ] && [ -r "$AGY_SETTINGS_FILE" ]; then
  JQ_CFG_ARGS+=(--rawfile agy_raw "$AGY_SETTINGS_FILE")
else
  JQ_CFG_ARGS+=(--arg agy_raw "{}")
fi

JQ_TEXT_LIB='
  def strip_ansi:
    gsub("\u001b\\[[0-9;?]*[ -/]*[@-~]"; "")
    | gsub("\u001b\\][^\u0007\u001b]*(\u0007|\u001b\\\\)"; "");

  def clean_str:
    if type == "string" then
      strip_ansi | gsub("[\u0000-\u001f\u007f-\u009f]"; "")
    else "" end;

  def clean_title:
    if type == "string" then
      strip_ansi
      | gsub("[\r\n\t]+"; " ")
      | gsub("[\u0000-\u001f\u007f-\u009f]"; "")
      | gsub("  +"; " ") | sub("^ "; "") | sub(" $"; "")
    else "" end;
'

# ─── Parse stdin & config.json (Single jq pass, NUL-delimited KV stream) ─────
row1=(Status Mode Model Context Path Git)
row2=(GeminiQuota 3pQuota)
row3=(Artifacts Subagents Tasks Sandbox Tokens TokenSpeed Cache Duration Cost Title)
HIDDEN=" " NARROW=1
STATE="idle" CONFIRM_PENDING="false" PENDING_INPUT="0" CYCLE_MODE="" VIM_MODE=""
USED_TENTHS=0 CWD="" PATH_TEXT="" VCS_TYPE="" VCS_BRANCH="" VCS_DIRTY="false"
SANDBOX="false" ARTIFACTS=0 SUBAGENT_RUNNING=0 SUBAGENT_TOTAL=0 BG_TASKS=0
MODEL="" TITLE_FMT="" CONV_ID="" TRANSCRIPT_PATH=""
COST_FMT_VAL="" COST_EST="false" TOK_IN=0 TOK_OUT=0 CUR_CACHE_TENTHS="--"
GEMINI_5H_TENTHS="--" GEMINI_5H_AMT="--" GEMINI_5H_RESET="--"
GEMINI_WEEKLY_TENTHS="--" GEMINI_WEEKLY_AMT="--" GEMINI_WEEKLY_RESET="--"
THIRD_PARTY_5H_TENTHS="--" THIRD_PARTY_5H_AMT="--" THIRD_PARTY_5H_RESET="--"
THIRD_PARTY_WEEKLY_TENTHS="--" THIRD_PARTY_WEEKLY_AMT="--" THIRD_PARTY_WEEKLY_RESET="--"

while IFS= read -r -d '' _k && IFS= read -r -d '' _v; do
  printf -v "$_k" '%s' "$_v"
done < <(
  jq -j --arg modules "${row1[*]} ${row2[*]} ${row3[*]}" "${JQ_CFG_ARGS[@]}" "${JQ_TEXT_LIB}"'
    (($cfg_raw | ltrimstr("\ufeff") | fromjson? | objects) // {}) as $cfg |
    def kv($k; $v): "\($k)\u0000\($v)\u0000";
    def switches: if type == "object" then with_entries(select(.value | type == "boolean")) else {} end;

    def is_num: (type == "number") and (isnan | not) and (isinfinite | not);
    # Cap at 1e15 and normalize -0 so jq always emits plain decimal non-negative integers.
    def clean_uint: if is_num and . >= 0 and . <= 1e15 then (floor | if . == 0 then 0 else . end) else 0 end;
    def clamp_pct_tenths:
      if is_num then (if . <= 0 then 0 elif . >= 100 then 1000 else (. * 10 | round) end)
      else 0 end;
    def fmt_usd:
      if is_num and . >= 0 and . <= 1e12 then
        (. * 100 | round) as $c | "\($c / 100 | floor).\(($c % 100) | tostring | if length == 1 then "0" + . else . end)"
      else "" end;

    def fmt_cwd($max_levels):
      if . == "" then ""
      else
        ($home | sub("/+$"; "")) as $h
        | (if ($h != "" and (. == $h or startswith($h + "/"))) then
             {prefix: "~/", rel: .[($h | length):]}
           elif startswith("/") then
             {prefix: "/", rel: .[1:]}
           else
             {prefix: "", rel: .}
           end) as $p
        | ($p.rel | split("/") | map(select(length > 0))) as $segs
        | ($segs | length) as $n
        | if $n == 0 then
            if $p.prefix == "/" then "/" else ($p.prefix | sub("/$"; "")) end
          elif $n > $max_levels then
            "…/" + ($segs[$n - $max_levels:] | join("/"))
          else
            $p.prefix + ($segs | join("/"))
          end
      end;

    def reset_in:
      if (is_num | not) then "--"
      else ((. / 60 | ceil) | if . <= 0 then 0 else . end) as $m
        | if $m >= 1440 then "\(($m / 1440 | floor))d\((($m % 1440) / 60 | floor))h"
          elif $m >= 60 then "\(($m / 60 | floor))h\($m % 60)m"
          else "\($m)m" end
      end;

    def quota($prefix; $key):
      ((.quota?[$key]? | objects | select(.disabled != true)) // {}) as $q
      | (if ($q.remaining_fraction | is_num) then
           $q.remaining_fraction | if . <= 0 then 1000 elif . >= 1 then 0 else ((1 - .) * 1000 | round) end
         else "--" end) as $tenths
      | (if $tenths == "--" and ($q.remaining_amount | is_num) then
           ($q.remaining_amount | clean_uint)
         else "--" end) as $amt
      | kv($prefix + "_TENTHS"; $tenths) + kv($prefix + "_AMT"; $amt)
        + kv($prefix + "_RESET"; ($q.reset_in_seconds | reset_in));

    def cur_cache_tenths:
      (.context_window?.current_usage? // null) as $cu
      | if ($cu | type) == "object" and ($cu.cache_read_input_tokens? | is_num) then
          (($cu.input_tokens? | clean_uint)
            + ($cu.cache_read_input_tokens? | clean_uint)
            + ($cu.cache_creation_input_tokens? | clean_uint)) as $tot
          | if $tot > 0 then
              (($cu.cache_read_input_tokens | clean_uint) * 1000 / $tot | round)
            else "--" end
        else "--" end;

    ((.terminal_width? | clean_uint) < 100) as $narrow
    | (($cfg | switches) + (if $narrow then ($cfg.narrow | switches) else {} end)) as $opts
    | ((.workspace?.current_dir? // .cwd? // "") | clean_str | if . == "" then ($fallback_pwd | clean_str) else . end) as $cwd
    | kv("NARROW"; (if $narrow then 1 else 0 end))
    + kv("HIDDEN"; " " + ($modules | split(" ") | map(select(. != "Status" and $opts["show" + .] == false)) | join(" ")) + " ")
    + kv("STATE"; ((.agent_state // "idle") | tostring | clean_str | if . == "" then "idle" else . end))
    + kv("CONFIRM_PENDING"; (.tool_confirmation_pending? == true))
    + kv("PENDING_INPUT"; (.pending_input_count? | clean_uint))
    + kv("CYCLE_MODE"; (.cycle_mode? | clean_str))
    + kv("VIM_MODE"; (.vim?.mode? | clean_str))
    + kv("USED_TENTHS"; (.context_window?.used_percentage? | clamp_pct_tenths))
    + kv("CWD"; $cwd)
    + kv("PATH_TEXT"; ($cwd | fmt_cwd(if $narrow then 1 else 2 end)))
    + kv("VCS_TYPE"; (.vcs?.type? | clean_str))
    + kv("VCS_BRANCH"; ((.vcs?.branch? // .workspace?.vcs?.branch? // "") | clean_str))
    + kv("VCS_DIRTY"; ((.vcs?.dirty? // .workspace?.vcs?.dirty? // false) == true))
    + kv("SANDBOX"; ([(.sandbox?.enabled?, .workspace?.sandbox?.enabled?) | booleans][0] // false))
    + kv("ARTIFACTS"; (.artifact_count? | clean_uint))
    + kv("SUBAGENT_RUNNING"; (if (.subagents | type) == "array"
        then ([.subagents[] | select(type == "object" and .status == "running")] | length) else 0 end))
    + kv("SUBAGENT_TOTAL"; (if (.subagents | type) == "array" then (.subagents | length) else 0 end))
    + kv("BG_TASKS"; (.task_count? | clean_uint))
    + kv("MODEL"; ((.model?.display_name? // .model?.id? // "") | clean_str) as $m
        | if ($m | startswith("Orchestrator")) then
            (($agy_raw | ltrimstr("\ufeff") | fromjson? | objects) // {}) as $agy
            | (($agy.orchestrator?.planner? // "") | clean_str) as $p
            | (($agy.orchestrator?.executor? // "") | clean_str) as $e
            | if $p != "" and $e != "" then "Orchestrator: \($p) → \($e)" else $m end
          else $m end)
    + kv("TITLE_FMT"; (.conversation_title? | clean_title))
    + kv("CONV_ID"; ((.conversation_id? // .session_id? // "") | clean_str))
    + kv("TRANSCRIPT_PATH"; (.transcript_path? | clean_str))
    + kv("COST_FMT_VAL"; ((.cost?.total_usd? // .cost?.total_cost_usd?) | fmt_usd))
    + kv("COST_EST"; (.cost?.estimated? == true))
    + kv("TOK_IN"; (.context_window?.total_input_tokens? | clean_uint))
    + kv("TOK_OUT"; (.context_window?.total_output_tokens? | clean_uint))
    + kv("CUR_CACHE_TENTHS"; cur_cache_tenths)
    + quota("GEMINI_5H"; "gemini-5h")
    + quota("GEMINI_WEEKLY"; "gemini-weekly")
    + quota("THIRD_PARTY_5H"; "3p-5h")
    + quota("THIRD_PARTY_WEEKLY"; "3p-weekly")
  ' 2>/dev/null
)

# ─── Helpers (Outvar pattern avoids subshell forks) ──────────────────────────
is_uints() {
  local v
  for v in "$@"; do
    [[ "$v" =~ ^[0-9]+$ ]] || return 1
  done
}

visible() { [[ "$HIDDEN" != *" $1 "* ]]; }

print_row() {
  local _key _part="" _line=""
  for _key in "$@"; do
    visible "$_key" || continue
    render_module _part "$_key"
    [ -n "$_part" ] || continue
    _line="${_line}${_line:+$SEP}${_part}"
  done
  if [ -n "$_line" ]; then printf '%s\n' "${PAD}${_line}"; fi
}

fmt_tokens() {
  local _out="$1" n="$2"
  if [ "$n" -ge 1000000 ]; then
    local tenths=$(( (n + 50000) / 100000 ))
    printf -v "$_out" '%s.%sM' "$((tenths / 10))" "$((tenths % 10))"
  elif [ "$n" -ge 1000 ]; then
    printf -v "$_out" '%sk' "$(( (n + 500) / 1000 ))"
  else
    printf -v "$_out" '%s' "$n"
  fi
}

fmt_duration() {
  local _out="$1" mins=$(( $2 / 60 ))
  if [ "$mins" -ge 1440 ]; then
    printf -v "$_out" '%sd%sh' "$((mins / 1440))" "$(((mins % 1440) / 60))"
  elif [ "$mins" -ge 60 ]; then
    printf -v "$_out" '%sh%sm' "$((mins / 60))" "$((mins % 60))"
  else
    printf -v "$_out" '%sm' "$mins"
  fi
}

fmt_metric() {
  printf -v "$1" '%s' "${FG_GRAY}$2 ${NUM_COLOR}$3${R}"
}

fmt_pct() {
  if [ "$NARROW" -eq 0 ]; then
    printf -v "$1" '%s.%s%%' "$(($2 / 10))" "$(($2 % 10))"
  else
    printf -v "$1" '%s%%' "$(( ($2 + 5) / 10 ))"
  fi
}

usage_bar() {
  local out="$1" tenths="$2" color="$FG_GREEN" bar="" filled pct=""
  if [ "$tenths" -ge 900 ]; then color="$FG_RED"
  elif [ "$tenths" -ge 600 ]; then color="$FG_YELLOW"; fi
  if [ "$NARROW" -eq 0 ]; then
    filled=$(( (tenths + 50) / 100 ))
    bar="${color}${BAR_FULL_STEPS[filled]}${FG_GRAY}${BAR_EMPTY_STEPS[10-filled]} "
  fi
  fmt_pct pct "$tenths"
  printf -v "$out" '%s' "${bar}${color}${pct}${R}"
}

format_quota_item() {
  local out="$1" value=""
  if [ "$2" != "--" ]; then usage_bar value "$2"
  elif [ "$3" != "--" ]; then value="${NUM_COLOR}$3 left${R}"
  fi
  if [ -n "$value" ] && [ "$NARROW" -eq 0 ] && [ "$4" != "--" ]; then
    value+=" ${FG_GRAY}$4${R}"
  fi
  printf -v "$out" '%s' "$value"
}

format_quota_pair() {
  local out="$1" label="$2" five="" week="" pair="" week_label="week" slash=" / "
  if [ "$NARROW" -ne 0 ]; then week_label="wk" slash="/"; fi
  format_quota_item five "$3" "$4" "$5"
  format_quota_item week "$6" "$7" "$8"
  [ -z "$five" ] || pair="5h $five"
  [ -z "$week" ] || pair+="${pair:+${FG_GRAY}${slash}}${week_label} $week"
  if [ -n "$pair" ]; then printf -v "$out" '%s' "${FG_GRAY}${label} ${pair}${R}"; fi
}

maybe_gc_cache() {
  local gc_stamp="${CACHE_ROOT}/.last_gc" last_gc=""
  if [ -r "$gc_stamp" ]; then
    read -r last_gc < "$gc_stamp" || true
  fi
  if is_uints "$last_gc" && [ $((NOW_EPOCH - last_gc)) -lt 86400 ] && [ $((NOW_EPOCH - last_gc)) -ge 0 ]; then
    return 0
  fi
  if [ -d "$CACHE_ROOT" ] || mkdir -p "$CACHE_ROOT" 2>/dev/null; then
    printf '%s\n' "$NOW_EPOCH" > "$gc_stamp" 2>/dev/null || true
    find "$CACHE_ROOT" -type f \( -name '*.cache' -o -name '*.tmp.*' \) -mtime +7 -delete 2>/dev/null || true
  fi
}

write_cache_file() {
  local dir="$1" file="$2" content="$3"
  if [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null; then
    printf '%s\n' "$content" > "${file}.tmp.$$" 2>/dev/null \
      && mv -f "${file}.tmp.$$" "$file" 2>/dev/null \
      || rm -f "${file}.tmp.$$" 2>/dev/null || true
    maybe_gc_cache
  fi
}

has_git_dir() {
  [ -n "${GIT_DIR:-}" ] && return 0
  local dir="${1%/}"
  [ -n "$dir" ] || dir="/"
  while :; do
    [ -e "$dir/.git" ] && return 0
    [ "$dir" = "/" ] && return 1
    [[ "$dir" == */* ]] || return 1
    dir="${dir%/*}"
    [ -n "$dir" ] || dir="/"
  done
}

git_cache_key() {
  local _out="$1" cwd="$2" key
  key="${cwd//_/_u}"
  key="${key//\//_s}"
  key="${key//[^A-Za-z0-9._-]/_x}"
  if [ "${#key}" -gt 160 ]; then
    local cksum_out
    cksum_out=$(printf '%s' "$cwd" | cksum 2>/dev/null || printf '0 0')
    key="h_${cksum_out// /_}"
  fi
  printf -v "$_out" '%s' "$key"
}

run_git() {
  local cwd="$1"
  shift
  if [ -n "$TIMEOUT_BIN" ]; then
    "$TIMEOUT_BIN" 2 git -C "$cwd" --no-optional-locks "$@" 2>/dev/null || true
  else
    git -C "$cwd" --no-optional-locks "$@" 2>/dev/null || true
  fi
}

run_git_diff_numstat() {
  local cwd="$1" oid="$2" base="HEAD"
  if [ -z "$oid" ] || [ "$oid" = "(initial)" ]; then
    base=$(run_git "$cwd" hash-object -t tree /dev/null)
    [ -n "$base" ] || return 0
  fi
  run_git "$cwd" -c diff.relative=false diff "$base" --numstat
}

parse_git_status() {
  local cwd="$1"
  if [ -n "$VCS_TYPE" ] && [ "$VCS_TYPE" != "git" ]; then
    return 0
  fi
  [ -d "$cwd" ] || return 0
  has_git_dir "$cwd" || return 0

  local gkey="" gdir="${CACHE_ROOT}/git" gfile=""
  local c_ver="" c_ts="" c_dirty="" c_a="" c_b="" c_flags="" c_ins="" c_del="" c_branch=""
  git_cache_key gkey "$cwd"
  gfile="${gdir}/${gkey}.cache"

  if [ -r "$gfile" ]; then
    IFS=$'\t' read -r c_ver c_ts c_dirty c_a c_b c_flags c_ins c_del c_branch < "$gfile" || true
    if [ "$c_ver" = "v2" ] \
      && is_uints "$c_ts" "$c_a" "$c_b" "$c_ins" "$c_del" \
      && [[ "$c_flags" =~ ^(-|[csmdrut]+)$ ]] \
      && [ $((NOW_EPOCH - c_ts)) -ge 0 ] && [ $((NOW_EPOCH - c_ts)) -le 2 ]; then
      if [ -z "$VCS_BRANCH" ]; then VCS_BRANCH="$c_branch"; fi
      if [ "$c_dirty" = "true" ]; then VCS_DIRTY="true"; fi
      GIT_AHEAD="$c_a" GIT_BEHIND="$c_b"
      GIT_FLAGS=""
      [ "$c_flags" = "-" ] || GIT_FLAGS="$c_flags"
      GIT_INS="$c_ins" GIT_DEL_LINES="$c_del"
      return 0
    fi
  fi

  local _line _oid="" _head="" _ab="" _a="" _b="" _stash=""
  local g_branch="" g_dirty="false" g_has_tracked=0
  local g_c=0 g_s=0 g_m=0 g_d=0 g_r=0 g_u=0 g_t=0
  while IFS= read -r _line; do
    case "$_line" in
      "# branch.oid "*)
        _oid="${_line#\# branch.oid }"
        ;;
      "# branch.head "*)
        _head="${_line#\# branch.head }"
        if [ "$_head" = "(detached)" ]; then
          if [ -n "$_oid" ] && [ "$_oid" != "(initial)" ]; then
            _head="${_oid:0:7}"
          else
            _head="detached"
          fi
        fi
        g_branch="$_head"
        ;;
      "# branch.ab "*)
        _ab="${_line#\# branch.ab }"
        _a="${_ab%% *}"
        _b="${_ab##* }"
        GIT_AHEAD="${_a#+}"
        GIT_BEHIND="${_b#-}"
        ;;
      "# stash "*)
        _stash="${_line#\# stash }"
        if is_uints "$_stash" && [ "$_stash" -gt 0 ]; then g_t=1; fi
        ;;
      "1 "*|"2 "*)
        g_has_tracked=1
        case "${_line:2:1}" in A|M|T|C) g_s=1 ;; R) g_r=1 ;; D) g_d=1 ;; esac
        case "${_line:3:1}" in A|M|T|C) g_m=1 ;; R) g_r=1 ;; D) g_d=1 ;; esac
        ;;
      "u "*)
        g_has_tracked=1
        g_c=1
        ;;
      "? "*)
        g_u=1
        ;;
    esac
  done < <(run_git "$cwd" status --porcelain=v2 --branch --show-stash)

  if (( g_has_tracked || g_u )); then g_dirty="true"; fi
  if [ "$g_has_tracked" -eq 1 ]; then
    local _ins="" _del="" _rest=""
    while IFS=$'\t' read -r _ins _del _rest; do
      if is_uints "$_ins" "$_del"; then
        GIT_INS=$((GIT_INS + _ins))
        GIT_DEL_LINES=$((GIT_DEL_LINES + _del))
      fi
    done < <(run_git_diff_numstat "$cwd" "$_oid")
  fi

  if [[ "$g_branch" == *$'\033'* ]] || [[ "$g_branch" =~ [[:cntrl:]] ]]; then
    g_branch=$(jq -nr --arg s "$g_branch" "${JQ_TEXT_LIB}"'$s | clean_str' 2>/dev/null || printf '%s' "$g_branch" | tr -d '\000-\037\177')
  fi

  is_uints "$GIT_AHEAD" || GIT_AHEAD=0
  is_uints "$GIT_BEHIND" || GIT_BEHIND=0
  GIT_FLAGS=""
  [ "$g_c" -eq 0 ] || GIT_FLAGS+="c"
  [ "$g_s" -eq 0 ] || GIT_FLAGS+="s"
  [ "$g_m" -eq 0 ] || GIT_FLAGS+="m"
  [ "$g_d" -eq 0 ] || GIT_FLAGS+="d"
  [ "$g_r" -eq 0 ] || GIT_FLAGS+="r"
  [ "$g_u" -eq 0 ] || GIT_FLAGS+="u"
  [ "$g_t" -eq 0 ] || GIT_FLAGS+="t"
  if [ -z "$VCS_BRANCH" ]; then VCS_BRANCH="$g_branch"; fi
  if [ "$g_dirty" = "true" ]; then VCS_DIRTY="true"; fi

  local _cache_row="" _c_flags="${GIT_FLAGS:--}"
  printf -v _cache_row 'v2\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
    "$NOW_EPOCH" "$g_dirty" "$GIT_AHEAD" "$GIT_BEHIND" \
    "$_c_flags" "$GIT_INS" "$GIT_DEL_LINES" "$g_branch"
  write_cache_file "$gdir" "$gfile" "$_cache_row"
}

stat_meta() {
  case "${OSTYPE:-}" in
    darwin*|*bsd*) stat -f '%m %z' "$@" 2>/dev/null || true ;;
    *)             stat -c '%Y %s' "$@" 2>/dev/null || true ;;
  esac
}

read_transcript() {
  local cid="$1" tpath="$2" mtime="${3:-}" size="${4:-}" cache_dir="${CACHE_ROOT}/transcript"
  local cache_file="" cache_hit=0
  local c_ver="" c_mtime="" c_size="" s_in="" s_out="" s_cr="" first_ts="0" tok_speed="0"
  T_IN="--" T_OUT="--" T_CR="--" T_FIRST_TS=0 T_SPEED=0

  if ! is_uints "$mtime" "$size"; then
    read -r mtime size <<< "$(stat_meta "$tpath")" || true
  fi

  if [[ "$cid" =~ ^[A-Za-z0-9._-]+$ ]] && is_uints "$mtime" "$size"; then
    cache_file="${cache_dir}/${cid}.cache"
    if [ -r "$cache_file" ]; then
      read -r c_ver c_mtime c_size s_in s_out s_cr first_ts tok_speed < "$cache_file" || true
      if [ "$c_ver" = "v4" ] && [ "$c_mtime" = "$mtime" ] && [ "$c_size" = "$size" ] \
        && is_uints "$first_ts" "$tok_speed" \
        && { is_uints "$s_in" "$s_out" || [ "$s_in:$s_out" = '--:--' ]; } \
        && { is_uints "$s_cr" || [ "$s_cr" = '--' ]; }; then
        cache_hit=1
      fi
    fi
  fi

  if [ "$cache_hit" -eq 0 ]; then
    is_uints "$mtime" || mtime=0
    local parsed=""
    parsed=$(
      jq -n -R -r --argjson mtime "$mtime" '
        def parse_ts: (strings | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? | select(. > 0)) // 0;
        def finite_pos: (type == "number") and (isnan | not) and (isinfinite | not) and . > 0;
        def reset_turn: .step_start = 0 | .step_end = 0 | .step_out = 0 | .turn_secs = 0 | .turn_out = 0 | .turn_ended = false;
        def close_step($fallback):
          (if .step_end > 0 then .step_end else $fallback end) as $end
          | (if .step_start > 0 and $end >= .step_start then
               .turn_secs += ($end - .step_start) | .turn_out += .step_out
             else . end)
          | .step_start = 0 | .step_end = 0 | .step_out = 0;
        def add_usage($x):
          if any($x | .input_tokens, .output_tokens, .cache_read_tokens, .cache_creation_tokens, .cache_creation_input_tokens; type == "number") then
            (($x.input_tokens // 0) + ($x.cache_read_tokens // 0)
              + ($x.cache_creation_tokens // $x.cache_creation_input_tokens // 0)) as $input
            | .total_in += $input
            | .total_out += ($x.output_tokens // 0)
            | .cache_read += ($x.cache_read_tokens // 0)
            | if $input > 0 and $x.cache_read_tokens == null then .missing_cache = true else . end
          else . end;
        reduce (inputs | fromjson? | objects) as $x (
          ({first_ts: 0, last_step: null, total_in: null, total_out: null, cache_read: 0, missing_cache: false} | reset_turn);
          ($x.created_at? | parse_ts) as $ts
          | (if .first_ts == 0 then .first_ts = $ts else . end)
          | (if ($x.step_index? | type) == "number" then $x.step_index else null end) as $step
          | (if .turn_ended or ($x.type? == "USER_INPUT")
                or ($step != null and .last_step != null and $step < .last_step) then reset_turn
             elif ($x.type? == "GENERIC") then
                (if .step_start > 0 and $ts > .step_end then .step_end = $ts else . end)
             else close_step(0) end)
          | (if $step != null then .last_step = $step else . end)
          | if ($x.type? == "PLANNER_RESPONSE") then
              add_usage($x)
              | if ($x.status? == null or $x.status? == "DONE") then
                  (if ($x.output_tokens? | finite_pos) and $ts > 0 then
                     .step_out = $x.output_tokens | .step_start = $ts | .step_end = 0
                   else . end)
                  | .turn_ended = (
                      ((($x.tool_calls? | type) == "array" and ($x.tool_calls | length) > 0)
                       or (($x.truncated_fields? | type) == "array" and ($x.truncated_fields | index("tool_calls") != null)))
                      | not)
                else
                  .turn_ended = true
                end
            elif ($x.type? == "CHECKPOINT") then
              add_usage($x)
            else . end
        )
        | close_step($mtime)
        | [.total_in // "--", .total_out // "--",
           (if .total_in != null and (.missing_cache | not) then .cache_read else "--" end),
           .first_ts,
           (if .turn_out > 0 then
              (.turn_out / ([.turn_secs, 1] | max) | round)
            else 0 end)] | @tsv
      ' < "$tpath" 2>/dev/null
    ) || true
    read -r s_in s_out s_cr first_ts tok_speed <<< "$parsed" || true
    is_uints "$s_in" "$s_out" || [ "$s_in:$s_out" = '--:--' ] || return 0
    is_uints "$s_cr" || [ "$s_cr" = '--' ] || s_cr="--"
    is_uints "$first_ts" || first_ts=0
    is_uints "$tok_speed" || tok_speed=0

    if [ -n "$cache_file" ]; then
      write_cache_file "$cache_dir" "$cache_file" "v4 ${mtime} ${size} ${s_in} ${s_out} ${s_cr} ${first_ts} ${tok_speed}"
    fi
  fi

  T_IN="$s_in"
  T_OUT="$s_out"
  T_CR="$s_cr"
  T_FIRST_TS="$first_ts"
  T_SPEED="$tok_speed"
}

load_session_tokens() {
  local tpath=""
  if [ -n "$TRANSCRIPT_PATH" ] && [ -r "$TRANSCRIPT_PATH" ]; then
    tpath="$TRANSCRIPT_PATH"
  elif [[ "$CONV_ID" =~ ^[A-Za-z0-9._-]+$ ]] && [ -n "${HOME:-}" ]; then
    local alt="${HOME}/.gemini/antigravity-cli/brain/${CONV_ID}/.system_generated/logs/transcript.jsonl"
    [ -r "$alt" ] && tpath="$alt"
  fi
  [ -n "$tpath" ] || return 0

  local -a cids=("$CONV_ID") paths=("$tpath")
  local sub_re='^(.+)/([A-Za-z0-9._-]+)/\.system_generated/logs/transcript\.jsonl$'
  if { visible Tokens || visible Cache; } && [[ "$tpath" =~ $sub_re ]]; then
    local brain_root="${BASH_REMATCH[1]}"
    local -a queue=("${BASH_REMATCH[2]}")
    local qi=0 cur="" sdir="" jf="" sid="" stp=""
    while [ "$qi" -lt "${#queue[@]}" ]; do
      cur="${queue[qi]}"
      qi=$((qi + 1))
      sdir="${brain_root}/${cur}/.system_generated/subagents"
      [ -d "$sdir" ] || continue
      for jf in "$sdir"/*.json; do
        [ -e "$jf" ] || break
        sid="${jf##*/}"
        sid="${sid%.json}"
        [[ "$sid" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        [[ " ${queue[*]} " != *" $sid "* ]] || continue
        queue+=("$sid")
        stp="${brain_root}/${sid}/.system_generated/logs/transcript.jsonl"
        if [ -r "$stp" ]; then
          cids+=("$sid")
          paths+=("$stp")
        fi
      done
    done
  fi

  local -a mtimes=() sizes=()
  local _m="" _s="" batch_ok=0
  while IFS=' ' read -r _m _s; do
    mtimes+=("$_m")
    sizes+=("$_s")
  done < <(stat_meta "${paths[@]}")
  [ "${#mtimes[@]}" -eq "${#paths[@]}" ] && batch_ok=1

  local i=0 has_usage=0 sum_in=0 sum_out=0 sum_cr=0
  local T_IN="--" T_OUT="--" T_CR="--" T_FIRST_TS=0 T_SPEED=0
  for ((i = 0; i < ${#paths[@]}; i++)); do
    _m="" _s=""
    if [ "$batch_ok" -eq 1 ]; then
      _m="${mtimes[i]}"
      _s="${sizes[i]}"
    fi
    read_transcript "${cids[i]}" "${paths[i]}" "$_m" "$_s"
    if [ "$i" -eq 0 ]; then
      if [ "$T_FIRST_TS" -gt 0 ]; then SESSION_FIRST_TS="$T_FIRST_TS"; fi
      SESSION_TOK_SPEED="$T_SPEED"
    fi
    [ "$T_IN" != '--' ] || continue
    has_usage=1
    sum_in=$((sum_in + T_IN))
    sum_out=$((sum_out + T_OUT))
    if [ "$sum_cr" != '--' ] && [ "$T_CR" != '--' ]; then
      sum_cr=$((sum_cr + T_CR))
    else
      sum_cr="--"
    fi
  done

  if [ "$has_usage" -eq 1 ]; then
    DISP_IN="$sum_in"
    DISP_OUT="$sum_out"
    if [ "$sum_in" -gt 0 ] && [ "$sum_cr" != '--' ]; then
      SESSION_CACHE_TENTHS=$(( (sum_cr * 2000 + sum_in) / (2 * sum_in) ))
    fi
  fi
}

# ─── Module Renderers & Row Composition ──────────────────────────────────────
render_status() {
  local _out="$1" res="" state_up=""
  if [ "$CONFIRM_PENDING" = "true" ]; then
    res="${FG_YELLOW}${B}⚠ CONFIRM${R}"
  else
    case "$STATE" in
      idle)           res="${FG_GREEN}${B}● READY${R}" ;;
      working)        res="${FG_CYAN}${B}⚙ WORKING${R}" ;;
      tool_use)       res="${FG_MAGENTA}${B}🔧 TOOL${R}" ;;
      reviewing)      res="${FG_YELLOW}${B}◈ REVIEW${R}" ;;
      error)          res="${FG_RED}${B}✖ ERROR${R}" ;;
      thinking)       res="${FG_YELLOW}${B}◆ THINKING${R}" ;;
      authenticating) res="${B}⏳ AUTH${R}" ;;
      initializing)   res="${B}⏳ INIT${R}" ;;
      *)
        state_up=$(printf '%s' "$STATE" | tr '[:lower:]' '[:upper:]')
        res="${B}⏳ ${state_up}${R}"
        ;;
    esac
  fi
  if [ "$PENDING_INPUT" -gt 0 ]; then
    res="${res} ${FG_YELLOW}(+${PENDING_INPUT})${R}"
  fi
  printf -v "$_out" '%s' "$res"
}

render_mode() {
  local _out="$1" res="" mode_up="" vim_tag=""
  case "$CYCLE_MODE" in
    plan)         res="${FG_BLUE}${B}PLAN${R}" ;;
    accept-edits) res="${FG_YELLOW}${B}EDITS${R}" ;;
    auto)         res="${FG_RED}${B}AUTO${R}" ;;
    "")           res="" ;;
    *)
      mode_up=$(printf '%s' "$CYCLE_MODE" | tr '[:lower:]' '[:upper:]')
      res="${B}${mode_up}${R}"
      ;;
  esac
  if [ -n "$VIM_MODE" ]; then
    case "$VIM_MODE" in
      NORMAL)        vim_tag="N" ;;
      INSERT)        vim_tag="I" ;;
      VISUAL)        vim_tag="V" ;;
      "VISUAL LINE") vim_tag="VL" ;;
      *)             vim_tag="$VIM_MODE" ;;
    esac
    res+="${res:+ }${FG_CYAN}[${vim_tag}]${R}"
  fi
  printf -v "$_out" '%s' "$res"
}

render_git() {
  local _out="$1" res="" status="" diff=""
  local GIT_AHEAD=0 GIT_BEHIND=0 GIT_FLAGS="" GIT_INS=0 GIT_DEL_LINES=0
  if [ -n "$CWD" ] && command -v git >/dev/null 2>&1; then parse_git_status "$CWD"; fi
  [ -n "$VCS_BRANCH" ] || return 0
  if [ "$VCS_DIRTY" = true ]; then res="${FG_RED}${VCS_BRANCH}"
  else res="${FG_BLUE}${VCS_BRANCH}"; fi
  if [ "$NARROW" -eq 0 ]; then
    [[ "$GIT_FLAGS" != *c* ]] || status+="${FG_RED}="
    [[ "$GIT_FLAGS" != *s* ]] || status+="${FG_GREEN}+"
    [[ "$GIT_FLAGS" != *m* ]] || status+="${FG_YELLOW}!"
    [[ "$GIT_FLAGS" != *d* ]] || status+="${FG_RED}✘"
    [[ "$GIT_FLAGS" != *r* ]] || status+="${FG_MAGENTA}»"
    [[ "$GIT_FLAGS" != *u* ]] || status+="${FG_GRAY}?"
    [[ "$GIT_FLAGS" != *t* ]] || status+="${FG_CYAN}\$"
    [ "$GIT_AHEAD" -eq 0 ] || status+="${FG_CYAN}↑${GIT_AHEAD}"
    [ "$GIT_BEHIND" -eq 0 ] || status+="${FG_CYAN}↓${GIT_BEHIND}"
    if [ -n "$status" ]; then
      res+=" ${FG_GRAY}[${status}${FG_GRAY}]"
    elif [ "$VCS_DIRTY" = true ]; then
      res+="${FG_YELLOW}*"
    fi
    [ "$GIT_INS" -eq 0 ] || diff+="${FG_GREEN}+${GIT_INS}"
    [ "$GIT_DEL_LINES" -eq 0 ] || diff+="${diff:+ }${FG_RED}−${GIT_DEL_LINES}"
    [ -z "$diff" ] || res+=" ${FG_GRAY}(${diff}${FG_GRAY})"
  elif [ "$VCS_DIRTY" = true ]; then
    res+="${FG_YELLOW}*"
  fi
  printf -v "$_out" '%s' "${res}${R}"
}

render_module() {
  local _out="$1" _key="$2" _val="" _in="" _out_tok="" _prefix="" _label=""
  printf -v "$_out" ''
  case "$_key" in
    Status) render_status "$_out" ;;
    Mode)   render_mode "$_out" ;;
    Model)  [ -z "$MODEL" ] || printf -v "$_out" '%s' "${FG_MAGENTA}${I}${MODEL}${R}" ;;
    Context)
      usage_bar _val "$USED_TENTHS"
      printf -v "$_out" '%s' "${FG_GRAY}ctx ${_val}"
      ;;
    Path) [ -z "$PATH_TEXT" ] || printf -v "$_out" '%s' "${FG_CYAN}${PATH_TEXT}${R}" ;;
    Git)  render_git "$_out" ;;
    GeminiQuota)
      _label="Gemini"; [ "$NARROW" -eq 0 ] || _label="Gem"
      format_quota_pair "$_out" "$_label" "$GEMINI_5H_TENTHS" "$GEMINI_5H_AMT" "$GEMINI_5H_RESET" \
        "$GEMINI_WEEKLY_TENTHS" "$GEMINI_WEEKLY_AMT" "$GEMINI_WEEKLY_RESET"
      ;;
    3pQuota)
      format_quota_pair "$_out" 3P "$THIRD_PARTY_5H_TENTHS" "$THIRD_PARTY_5H_AMT" "$THIRD_PARTY_5H_RESET" \
        "$THIRD_PARTY_WEEKLY_TENTHS" "$THIRD_PARTY_WEEKLY_AMT" "$THIRD_PARTY_WEEKLY_RESET"
      ;;
    Artifacts)
      _label="artifacts"; [ "$NARROW" -eq 0 ] || _label="art"
      fmt_metric "$_out" "$_label" "$ARTIFACTS"
      ;;
    Subagents)
      _label="subagents"; [ "$NARROW" -eq 0 ] || _label="sub"
      fmt_metric "$_out" "$_label" "$SUBAGENT_RUNNING/$SUBAGENT_TOTAL"
      ;;
    Tasks)     fmt_metric "$_out" tasks "$BG_TASKS" ;;
    Sandbox)
      _label="sandbox"; [ "$NARROW" -eq 0 ] || _label="sb"
      if [ "$SANDBOX" = "true" ]; then
        printf -v "$_out" '%s' "${FG_GRAY}${_label} ${FG_GREEN}${B}ON${R}"
      else
        printf -v "$_out" '%s' "${FG_GRAY}${_label} OFF${R}"
      fi
      ;;
    Tokens)
      fmt_tokens _val "$(( DISP_IN + DISP_OUT ))"
      fmt_metric _val tok "$_val"
      if [ "$NARROW" -eq 0 ]; then
        fmt_tokens _in "$DISP_IN"
        fmt_tokens _out_tok "$DISP_OUT"
        _val+=" ${FG_GRAY}(${_in}↑ ${_out_tok}↓)${R}"
      fi
      printf -v "$_out" '%s' "$_val"
      ;;
    TokenSpeed)
      if [ "$SESSION_TOK_SPEED" -gt 0 ]; then
        _label="tok/s"; [ "$NARROW" -eq 0 ] || _label="t/s"
        printf -v "$_out" '%s' "${NUM_COLOR}${SESSION_TOK_SPEED}${R}${FG_GRAY} ${_label}${R}"
      fi
      ;;
    Cache)
      if [ "$SESSION_CACHE_TENTHS" != "--" ]; then
        fmt_pct _val "$SESSION_CACHE_TENTHS"
        fmt_metric "$_out" cache "$_val"
      fi
      ;;
    Duration)
      if [ "$SESSION_FIRST_TS" -gt 0 ] && [ "$NOW_EPOCH" -ge "$SESSION_FIRST_TS" ]; then
        fmt_duration _val "$((NOW_EPOCH - SESSION_FIRST_TS))"
      else
        _val="0m"
      fi
      printf -v "$_out" '%s' "${FG_GRAY}${_val}${R}"
      ;;
    Cost)
      if [ -n "$COST_FMT_VAL" ]; then
        _prefix='$'
        [ "$COST_EST" != true ] || _prefix='~$'
        printf -v "$_out" '%s' "${FG_YELLOW}${_prefix}${COST_FMT_VAL}${R}"
      fi
      ;;
    Title) [ -z "$TITLE_FMT" ] || printf -v "$_out" '%s' "${FG_GRAY}▸ ${R}${TITLE_FMT}" ;;
  esac
}

SESSION_CACHE_TENTHS="$CUR_CACHE_TENTHS" SESSION_FIRST_TS=0 SESSION_TOK_SPEED=0 DISP_IN="$TOK_IN" DISP_OUT="$TOK_OUT"
if visible Tokens || visible TokenSpeed || visible Cache || visible Duration; then load_session_tokens; fi

print_row "${row1[@]}"
print_row "${row2[@]}"
print_row "${row3[@]}"
