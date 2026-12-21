#!/usr/bin/env bash
# worknote — Claude Code status line: a per-session, two-level "what am I working
# on" summary, refreshed only when a new message arrives (no timers, no idle spend).
#   🎯 <big picture: the overarching goal — stable>
#   📌 <detail: what's happening right now, word-wrapped>
#   🌿 <git branch>  ·  <context %>
#
# Installed to ~/.claude/worknote/statusline.sh by install.sh and wired into
# settings.json as the statusLine command. It renders the note AND, only when the
# transcript has gained a user/assistant text message since last time, detaches a
# cheap Haiku call (generate.sh) to refresh this session's note.

input=$(cat)

DIR_BASE="$HOME/.claude/worknote"
NOTES="$DIR_BASE/notes"
GEN="$DIR_BASE/generate.sh"

# Per-session key — both render and refresh use the same session_id.
sid=$(printf '%s' "$input" | jq -r '.session_id // "default"')
PIN_FILE="$NOTES/${sid}.md"

# Coordinates from the session JSON on stdin (local; no tokens).
dir=$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty')
pct=$(printf '%s' "$input" | jq -r '.context_window.used_percentage // empty')
branch=$(git -C "${dir:-.}" branch --show-current 2>/dev/null)
wt=$(printf '%s' "$input" | jq -r '.workspace.git_worktree // .worktree.name // empty')

# Metadata row.
meta=()
[ -n "$branch" ] && meta+=("🌿 $branch")
[ -n "$wt" ]     && meta+=("🌳 $wt")
[ -n "$pct" ]    && meta+=("${pct%%.*}% ctx")
metaline=""
for s in "${meta[@]}"; do
  [ -n "$metaline" ] && metaline+="  ·  "
  metaline+="$s"
done
[ -z "$metaline" ] && metaline="📂 ${dir##*/}"

# Terminal width — Claude Code sets COLUMNS (v2.1.153+); fall back if absent/odd.
maxw=${COLUMNS:-100}
case "$maxw" in (*[!0-9]*) maxw=100;; esac
[ "$maxw" -lt 24 ] && maxw=100

# ---- render -------------------------------------------------------------
if [ -s "$PIN_FILE" ]; then
  big=$(sed -n '1p' "$PIN_FILE")
  now=$(sed -n '2p' "$PIN_FILE")
  if [ -n "$big" ]; then
    bl="🎯 $big"
    [ "${#bl}" -gt "$maxw" ] && bl="${bl:0:$((maxw-1))}…"
    printf '%s\n' "$bl"
  fi
  [ -n "$now" ] && printf '📌 %s\n' "$now" | fold -s -w "$maxw"
  printf '%s' "$metaline"
else
  printf '%s' "$metaline"
fi

# ---- incremental transcript helpers (Linux GNU + macOS BSD, bash 3.2+) ---
MAX_SCAN_BYTES="${WORKNOTE_MAX_SCAN_BYTES:-33554432}"  # 32 MiB bounded cap
case "$MAX_SCAN_BYTES" in (""|*[!0-9]*) MAX_SCAN_BYTES=33554432;; esac
[ "$MAX_SCAN_BYTES" -lt 262144 ] && MAX_SCAN_BYTES=262144

# Parse JSONL line-by-line so one malformed line cannot abort the rest of the slice.
JQ_HAS_TEXT='fromjson?
  | select((type)=="object" and (.type=="user" or .type=="assistant"))
  | (.message.content) as $c
  | (((($c|type)=="string") and (($c|length)>0))
     or ((($c|type)=="array") and (([ $c[] | select(.type=="text") ]|length)>0)))
  | select(.) | "x"'

file_stat() {
  # Output "<inode> <size>" following symlinks (GNU then BSD stat).
  stat -L -c '%i %s' "$1" 2>/dev/null || stat -L -f '%i %z' "$1" 2>/dev/null
}

file_mtime() {
  stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1" 2>/dev/null
}

is_newline_at() {
  # Return 0 if 1-indexed byte $2 of file $1 is LF (0x0a).
  local hex
  hex=$(tail -c +"$2" "$1" 2>/dev/null | head -c 1 | od -An -tx1 | tr -d '[:space:]')
  [ "$hex" = "0a" ]
}

write_state() {
  local state="$1" ino="$2" off="$3"
  local tmp="$NOTES/.${sid}.state.$$"
  if printf '%s %s\n' "$ino" "$off" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$state" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$tmp" 2>/dev/null
  fi
}

find_scan_end() {
  # Return the byte offset immediately after the last complete newline in
  # [prev_off, cur_size), scanning backward in bounded chunks so cold starts
  # on multi-GB files ending mid-write never stream from byte 0.
  local file="$1" prev_off="$2" cur_size="$3"
  if [ "$cur_size" -le "$prev_off" ]; then
    printf '%s' "$prev_off"
    return 0
  fi
  if is_newline_at "$file" "$cur_size"; then
    printf '%s' "$cur_size"
    return 0
  fi
  local floor="$prev_off"
  if [ $((cur_size - floor)) -gt "$MAX_SCAN_BYTES" ]; then
    floor=$((cur_size - MAX_SCAN_BYTES))
  fi
  local end="$cur_size" trailing=0 chunk=65536
  local remaining step start slice_len partial_len
  while [ "$end" -gt "$floor" ]; do
    if [ "$trailing" -gt 0 ] && is_newline_at "$file" "$end"; then
      printf '%s' "$((cur_size - trailing))"
      return 0
    fi
    remaining=$((end - floor))
    step="$chunk"
    [ "$step" -gt "$remaining" ] && step="$remaining"
    start=$((end - step))
    slice_len=$((end - start))
    partial_len=$(tail -c +"$((start + 1))" "$file" 2>/dev/null | head -c "$slice_len" | tail -n 1 | wc -c | tr -d ' ')
    case "$partial_len" in (""|*[!0-9]*) partial_len="$slice_len";; esac
    if [ "$partial_len" -lt "$slice_len" ]; then
      printf '%s' "$((cur_size - trailing - partial_len))"
      return 0
    fi
    trailing=$((trailing + slice_len))
    end="$start"
    chunk=$((chunk * 2))
  done
  printf '%s' "$prev_off"
}

has_new_message() {
  # Return 0 if [floor, scan_end) contains any user/assistant text message.
  # Scans normal deltas directly and large deltas backwards in doubling chunks,
  # bounded by WORKNOTE_MAX_SCAN_BYTES so cold starts or huge tool-only tails
  # never scan gigabytes back to byte 0.
  local file="$1" floor="$2" scan_end="$3"
  local range_len=$((scan_end - floor))
  [ "$range_len" -le 0 ] && return 1
  if [ "$range_len" -le 262144 ]; then
    tail -c +"$((floor + 1))" "$file" 2>/dev/null | head -c "$range_len" \
      | jq -Rr "$JQ_HAS_TEXT" 2>/dev/null | grep -q .
    return $?
  fi
  local end="$scan_end" chunk=262144 scanned=0
  local remaining step start slice_len aligned first_len read_len
  while [ "$end" -gt "$floor" ] && [ "$scanned" -lt "$MAX_SCAN_BYTES" ]; do
    remaining=$((MAX_SCAN_BYTES - scanned))
    step="$chunk"
    [ "$step" -gt "$remaining" ] && step="$remaining"
    start=$((end - step))
    [ "$start" -lt "$floor" ] && start="$floor"
    slice_len=$((end - start))
    aligned="$start"
    if [ "$start" -gt "$floor" ]; then
      first_len=$(tail -c +"$((start + 1))" "$file" 2>/dev/null | head -c "$slice_len" | head -n 1 | wc -c | tr -d ' ')
      case "$first_len" in (""|*[!0-9]*) first_len="$slice_len";; esac
      if [ "$first_len" -ge "$slice_len" ]; then
        if [ "$step" -ge "$remaining" ]; then
          break
        fi
        chunk=$((chunk * 2))
        continue
      fi
      aligned=$((start + first_len))
    fi
    read_len=$((end - aligned))
    if tail -c +"$((aligned + 1))" "$file" 2>/dev/null | head -c "$read_len" \
       | jq -Rr "$JQ_HAS_TEXT" 2>/dev/null | grep -q .; then
      return 0
    fi
    scanned=$((scanned + read_len))
    end="$aligned"
    chunk=$((chunk * 2))
  done
  return 1
}

acquire_lock() {
  # Portable mkdir lock with stale-lock recovery (dead PID or >60s without PID).
  local lock="$1"
  if mkdir "$lock" 2>/dev/null; then
    return 0
  fi
  local reap="${lock}.reap"
  if ! mkdir "$reap" 2>/dev/null; then
    local reap_mt now
    reap_mt=$(file_mtime "$reap")
    now=$(date +%s)
    case "$reap_mt" in (""|*[!0-9]*) return 1;; esac
    [ $((now - reap_mt)) -gt 60 ] || return 1
    rm -rf "$reap" 2>/dev/null || true
    mkdir "$reap" 2>/dev/null || return 1
  fi
  if mkdir "$lock" 2>/dev/null; then
    rm -rf "$reap" 2>/dev/null || true
    return 0
  fi
  local stale=0 pid="" lock_mt now
  [ -f "$lock/pid" ] && read -r pid < "$lock/pid" 2>/dev/null || true
  case "$pid" in
    ""|*[!0-9]*)
      lock_mt=$(file_mtime "$lock")
      now=$(date +%s)
      case "$lock_mt" in
        ""|*[!0-9]*) stale=0;;
        *) [ $((now - lock_mt)) -gt 60 ] && stale=1;;
      esac
      ;;
    *)
      kill -0 "$pid" 2>/dev/null || stale=1
      ;;
  esac
  if [ "$stale" -eq 1 ]; then
    rm -rf "$lock" 2>/dev/null || true
    if mkdir "$lock" 2>/dev/null; then
      rm -rf "$reap" 2>/dev/null || true
      return 0
    fi
  fi
  rm -rf "$reap" 2>/dev/null || true
  return 1
}

# ---- refresh ONLY on a new message (event-driven, no timers) -------------
transcript=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
if [ -n "$transcript" ] && [ -f "$transcript" ] && [ -x "$GEN" ]; then
  mkdir -p "$NOTES"
  STATE="$NOTES/${sid}.state"
  LOCK="$NOTES/${sid}.lock"
  st=$(file_stat "$transcript")
  cur_ino="${st%% *}"
  cur_size="${st##* }"
  case "$cur_ino:$cur_size" in
    *[!0-9:]*|:*|*:) cur_ino=""; cur_size="";;
  esac
  if [ -n "$cur_ino" ] && [ -n "$cur_size" ]; then
    prev_ino=""; prev_off=0; state_reset=0
    if [ -f "$STATE" ]; then
      read -r prev_ino prev_off < "$STATE" 2>/dev/null || true
    else
      state_reset=1
    fi
    case "$prev_off" in (""|*[!0-9]*) prev_off=0; state_reset=1;; esac

    if [ "$cur_ino" != "$prev_ino" ] || [ "$cur_size" -lt "$prev_off" ]; then
      prev_off=0
      state_reset=1
    fi

    # Idle redraw: identical inode and size — O(1) stat only, zero transcript read.
    if [ "$state_reset" -eq 1 ] || [ "$cur_size" -ne "$prev_off" ]; then
      scan_end=$(find_scan_end "$transcript" "$prev_off" "$cur_size")
      if [ "$scan_end" -gt "$prev_off" ]; then
        if has_new_message "$transcript" "$prev_off" "$scan_end"; then
          if acquire_lock "$LOCK"; then
            write_state "$STATE" "$cur_ino" "$scan_end"
            find "$NOTES" -maxdepth 1 -type f -mtime +7 -delete 2>/dev/null   # housekeeping only
            # Detach so the render never waits on the LLM call. setsid (Linux) or nohup (macOS).
            if command -v setsid >/dev/null 2>&1; then
              setsid bash "$GEN" "$transcript" "$PIN_FILE" "$LOCK" </dev/null >/dev/null 2>&1 &
            else
              nohup bash "$GEN" "$transcript" "$PIN_FILE" "$LOCK" </dev/null >/dev/null 2>&1 &
            fi
            disown 2>/dev/null || true
          fi
        else
          write_state "$STATE" "$cur_ino" "$scan_end"
        fi
      elif [ "$state_reset" -eq 1 ]; then
        write_state "$STATE" "$cur_ino" "$scan_end"
      fi
    fi
  fi
fi

exit 0   # never let a skipped refresh blank the status line
