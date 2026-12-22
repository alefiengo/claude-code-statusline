#!/usr/bin/env bash
# Two-line status line for Claude Code.
# To add a segment: write a function seg_<name> that adds its text with paint
# (or adds nothing when it does not apply) and add it to LINE1 or LINE2 at the end of the file.
#
# Each $(...) starts a process, which costs around 50 ms on Windows. That is why the functions below
# hand their result over in a variable (`out` for segment text, REPLY for helpers) instead of printing it.

# Segments are called by name from LINE1 and LINE2, which ShellCheck cannot follow.
# shellcheck disable=SC2329

cwd='' model='' effort='' lines_added=0 lines_removed=0 ctx='' h5='' h5_reset='' d7='' d7_reset=''
session='' duration_ms='' cache_warm='' cache_expires=''
spend='' spend_reset='' spend_used='' spend_limit=''

# Percentages and dollar amounts are rounded here, in jq, so the shell only handles integers and the
# result does not depend on the locale's decimal separator.
vars=$(jq -r '
  def int: if . == null then "" else (. + 0.5 | floor) end;
  @sh "cwd=\(.workspace.current_dir // .cwd // "")",
  @sh "session=\(.session_name // "" | if length > 30 then .[:29] + "…" else . end)",
  @sh "duration_ms=\(.cost.total_duration_ms // "")",
  @sh "cache_warm=\(if .prompt_cache.warm == null then "" else (.prompt_cache.warm | tostring) end)",
  @sh "cache_expires=\(.prompt_cache.expires_at // "")",
  @sh "model=\(.model.display_name // "")",
  @sh "effort=\(.effort.level // "")",
  @sh "lines_added=\(.cost.total_lines_added // 0)",
  @sh "lines_removed=\(.cost.total_lines_removed // 0)",
  @sh "ctx=\(.context_window.used_percentage | int)",
  @sh "h5=\(.rate_limits.five_hour.used_percentage | int)",
  @sh "h5_reset=\(.rate_limits.five_hour.resets_at // "")",
  @sh "d7=\(.rate_limits.seven_day.used_percentage | int)",
  @sh "d7_reset=\(.rate_limits.seven_day.resets_at // "")",
  @sh "spend=\(.rate_limits.spend_limit.used_percentage | int)",
  @sh "spend_reset=\(.rate_limits.spend_limit.resets_at // "")",
  @sh "spend_used=\(.rate_limits.spend_limit.used_usd | int)",
  @sh "spend_limit=\(.rate_limits.spend_limit.limit_usd | int)"
' 2>/dev/null)
# jq writes CRLF line endings on Windows.
eval "${vars//$'\r'/}"

# Windows paths (C:\dir, \\server\dir): use forward slashes.
case "$cwd" in
  [A-Za-z]:\\* | \\\\*) cwd=${cwd//\\//} ;;
esac

GIT=git
command -v git >/dev/null || GIT=/usr/bin/git

# Sets REPLY to the epoch time $1 in the format $2.
fmt_time() {
  # LC_ALL=C keeps month names in English whatever the user's locale.
  local LC_ALL=C ts=${1%.*}
  # The %()T format needs bash 4.2; macOS ships 3.2.
  printf -v REPLY "%($2)T" "$ts" 2>/dev/null && return
  REPLY=$(LC_ALL=C date -d "@$ts" "+$2" 2>/dev/null || LC_ALL=C date -r "$ts" "+$2" 2>/dev/null)
}

# Palette
C_DIR='1;34'
C_GIT='1;33'
C_ADDED='38;5;114'
C_REMOVED='38;5;174'
C_LABEL='2'
C_SYNC='38;5;117'
C_SESSION='2;3'

# Adds the text $2 to the current segment, in color $1.
paint() { out+=$'\033['"$1m$2"$'\033[0m'; }
# Adds a space, unless the segment is still empty.
gap() { [ -n "$out" ] && out+=' '; }

# The *_color functions set REPLY to a color.
model_color() {
  case "$1" in
    *Opus*) REPLY='1;38;5;141' ;;
    *Sonnet*) REPLY='1;38;5;75' ;;
    *Haiku*) REPLY='1;38;5;80' ;;
    *Fable*) REPLY='1;38;5;215' ;;
    *) REPLY='1;36' ;;
  esac
}

effort_color() {
  case "$1" in
    low) REPLY='38;5;245' ;;
    medium) REPLY='38;5;222' ;;
    high) REPLY='38;5;208' ;;
    xhigh) REPLY='38;5;202' ;;
    max) REPLY='38;5;196' ;;
    *) REPLY='37' ;;
  esac
}

level_color() {
  if (($1 >= 80)); then REPLY='1;31'
  elif (($1 >= 50)); then REPLY='1;33'
  else REPLY='1;32'
  fi
}

# Adds a labeled usage bar.
bar() {
  local v=$2 half full i filled='' rest=''
  half=$(((v * 2 + 5) / 10))
  ((half > 20)) && half=20
  full=$((half / 2))
  for ((i = 0; i < full; i++)); do filled+='━'; done
  ((half % 2)) && { filled+='╸'; ((i++)); }
  for (( ; i < 10; i++)); do rest+='─'; done
  level_color "$v"
  paint "$C_LABEL" "$1"
  gap
  paint "$REPLY" "$filled"
  paint 2 "$rest"
  gap
  paint "$REPLY" "$v%"
}

# Adds the reset time $1 in the format $2, if there is one.
reset_time() {
  [ -z "$1" ] && return
  fmt_time "$1" "$2"
  gap
  paint "$C_LABEL" "↻ $REPLY"
}

# Line 1 segments
seg_dir() { [ -n "$cwd" ] && paint "$C_DIR" "${cwd##*/}"; }

seg_git() {
  local line branch='' dirty='' ahead=0 behind=0
  if [ -n "$cwd" ]; then
    # The "# branch" headers come first, then one line per change.
    while IFS= read -r line; do
      case "$line" in
        '# branch.head (detached)') ;;
        '# branch.head '*) branch=${line#'# branch.head '} ;;
        '# branch.ab '*)
          line=${line#'# branch.ab +'}
          ahead=${line% -*}
          behind=${line#* -}
          ;;
        '#'*) ;;
        *) dirty='*'; break ;;
      esac
    done < <("$GIT" --no-optional-locks -C "$cwd" status --porcelain=v2 --branch 2>/dev/null)
  fi
  if [ -n "$branch" ]; then
    paint "$C_GIT" "$branch$dirty"
    ((ahead > 0)) && { gap; paint "$C_SYNC" "↑$ahead"; }
    ((behind > 0)) && { gap; paint "$C_SYNC" "↓$behind"; }
  fi
  seg_diff
}

seg_session() { [ -n "$session" ] && paint "$C_SESSION" "$session"; }

seg_duration() {
  [ -z "$duration_ms" ] && return
  local min=$((${duration_ms%.*} / 60000)) rest
  if ((min >= 60)); then
    printf -v rest '%02d' $((min % 60))
    paint "$C_LABEL" "◷ $((min / 60))h${rest}m"
  else
    paint "$C_LABEL" "◷ ${min}m"
  fi
}

seg_cache() {
  [ -z "$cache_warm" ] && return
  local left
  if [ "$cache_warm" = true ] && [ -n "$cache_expires" ]; then
    # EPOCHSECONDS needs bash 5.
    left=$(((${cache_expires%.*} - ${EPOCHSECONDS:-$(date +%s)}) / 60))
    if ((left <= 0)); then paint '38;5;245' 'cache cold'
    elif ((left <= 10)); then paint '1;33' "cache ${left}m"
    else paint '1;32' "cache ${left}m"
    fi
  else
    paint '38;5;245' 'cache cold'
  fi
}

seg_model() {
  [ -z "$model" ] && return
  model_color "$model"
  paint "$REPLY" "$model"
  [ -z "$effort" ] && return
  effort_color "$effort"
  gap
  paint "$REPLY" "$effort"
}

seg_diff() {
  [ "$lines_added" = 0 ] && [ "$lines_removed" = 0 ] && return
  gap
  paint "$C_ADDED" "+$lines_added"
  gap
  paint "$C_REMOVED" "-$lines_removed"
}

# Line 2 segments
seg_ctx() { [ -n "$ctx" ] && bar ctx "$ctx"; }

seg_5h() {
  [ -z "$h5" ] && return
  bar 5h "$h5"
  reset_time "$h5_reset" %H:%M
}

seg_7d() {
  [ -z "$d7" ] && return
  bar 7d "$d7"
  reset_time "$d7_reset" '%b %d %H:%M'
}

# Spend limit, only behind a Claude apps gateway that sets one.
seg_spend() {
  [ -z "$spend" ] && return
  bar spend "$spend"
  [ -n "$spend_used" ] && [ -n "$spend_limit" ] && { gap; paint "$C_LABEL" "\$$spend_used/\$$spend_limit"; }
  reset_time "$spend_reset" '%b %d %H:%M'
}

out=''
paint 2 '│'
SEP=" $out "

# Sets REPLY to the given segments, with separators between those that are not empty.
render() {
  local text='' f
  for f in "$@"; do
    out=''
    "$f"
    [ -n "$out" ] && text+="${text:+$SEP}$out"
  done
  REPLY=$text
}

LINE1=(seg_dir seg_session seg_git seg_model seg_cache seg_duration)
LINE2=(seg_ctx seg_5h seg_7d seg_spend)

render "${LINE1[@]}"
printf '%s' "$REPLY"
render "${LINE2[@]}"
[ -n "$REPLY" ] && printf '\n%s' "$REPLY"
exit 0
