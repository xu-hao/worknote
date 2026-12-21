#!/usr/bin/env bash
# Behavioral test suite for worknote (statusline.sh, generate.sh, install.sh).
# Runs strictly inside a temporary HOME and temp directory; never touches real
# ~/.claude, ~/.codex, ~/.gemini, ~/.config, or ~/.local.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/worknote-test.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

TEST_HOME="$TEST_ROOT/home"
FAKE_BIN="$TEST_ROOT/bin"
SPY_BIN="$TEST_ROOT/spy-bin"
WORK="$TEST_ROOT/work"
LOG_DIR="$TEST_ROOT/logs"
mkdir -p "$TEST_HOME" "$FAKE_BIN" "$SPY_BIN" "$WORK" "$LOG_DIR"

export HOME="$TEST_HOME"
export XDG_CONFIG_HOME="$TEST_HOME/.config"
export XDG_DATA_HOME="$TEST_HOME/.local/share"
BASE_PATH="$PATH"
NOTES="$TEST_HOME/.claude/worknote/notes"
STATUSLINE="$TEST_HOME/.claude/worknote/statusline.sh"
GENERATE="$TEST_HOME/.claude/worknote/generate.sh"

REAL_JQ="$(command -v jq)"
PASS_COUNT=0
FAIL_COUNT=0

# Install scripts into temporary HOME using install.sh.
cat > "$FAKE_BIN/claude" <<'EOF'
#!/usr/bin/env bash
set -u
log_dir="${WORKNOTE_CLAUDE_LOG_DIR:-}"
mode="${WORKNOTE_CLAUDE_MODE:-normal}"
prompt="${2:-}"
if [ -n "$log_dir" ]; then
  n=0
  [ -f "$log_dir/count" ] && n=$(cat "$log_dir/count")
  n=$((n + 1))
  printf '%s\n' "$n" > "$log_dir/count"
  printf '%s' "$prompt" > "$log_dir/prompt.${n}"
fi
if [ -n "${WORKNOTE_CLAUDE_DELAY:-}" ]; then
  sleep "$WORKNOTE_CLAUDE_DELAY"
fi
if [ "$mode" = "escalate" ]; then
  if printf '%s' "$prompt" | grep -q "reply with EXACTLY the single word:"; then
    printf 'NEED_MORE\n'
    exit 0
  fi
fi
seq_n=1
if [ -n "$log_dir" ] && [ -f "$log_dir/count" ]; then
  seq_n=$(cat "$log_dir/count")
fi
printf 'CHANGED: yes\nBIG: Build worknote incremental scan\nNOW: Handling update %s cleanly.\n' "$seq_n"
EOF
chmod +x "$FAKE_BIN/claude"

# Lightweight jq spy used ONLY for call/byte accounting tests (not timing).
cat > "$SPY_BIN/jq" <<EOF
#!/usr/bin/env bash
log="\${WORKNOTE_JQ_LOG:-}"
if [ -n "\$log" ]; then
  has_file=0
  for a in "\$@"; do
    case "\$a" in
      *.jsonl)
        has_file=1
        if [ -f "\$a" ]; then
          sz=\$(wc -c < "\$a" | tr -d ' ')
          printf 'FILE %s %s\n' "\$sz" "\$a" >> "\$log"
        fi
        ;;
      *'select((type)=="object" and (.type=="user" or .type=="assistant"))'*)
        printf 'PREDICATE\n' >> "\$log"
        ;;
    esac
  done
  if [ "\$has_file" -eq 0 ] && [ -n "\${WORKNOTE_JQ_CAPTURE_STDIN:-}" ]; then
    tmp_in="\$(mktemp "${TEST_ROOT}/jqin.XXXXXX")"
    cat > "\$tmp_in"
    sz=\$(wc -c < "\$tmp_in" | tr -d ' ')
    printf 'STDIN %s\n' "\$sz" >> "\$log"
    for a in "\$@"; do
      case "\$a" in
        *'| "x"'*)
          printf 'PREDICATE_BYTES %s\n' "\$sz" >> "\$log"
          break
          ;;
        *'message.role):'*)
          printf 'EXTRACT_BYTES %s\n' "\$sz" >> "\$log"
          break
          ;;
      esac
    done
    "$REAL_JQ" "\$@" < "\$tmp_in"
    rc=\$?
    rm -f "\$tmp_in"
    exit \$rc
  fi
fi
exec "$REAL_JQ" "\$@"
EOF
chmod +x "$SPY_BIN/jq"

PATH="$FAKE_BIN:$BASE_PATH" bash "$REPO_ROOT/install.sh" >/dev/null

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

now_ms() {
  python3 -c 'import time; print(int(time.monotonic() * 1000))'
}

claude_count() {
  local log_dir="$1"
  if [ -f "$log_dir/count" ]; then
    cat "$log_dir/count"
  else
    printf '0'
  fi
}

wait_for_count() {
  local log_dir="$1" target="$2" tries=0
  while [ "$tries" -lt 80 ]; do
    [ "$(claude_count "$log_dir")" -ge "$target" ] && return 0
    sleep 0.05
    tries=$((tries + 1))
  done
  return 1
}

wait_for_lock_clear() {
  local lock="$1" tries=0
  while [ -d "$lock" ] && [ "$tries" -lt 80 ]; do
    sleep 0.05
    tries=$((tries + 1))
  done
  [ ! -d "$lock" ]
}

status_json() {
  local sid="$1" transcript="$2" dir="${3:-$REPO_ROOT}" pct="${4:-42}"
  "$REAL_JQ" -cn \
    --arg sid "$sid" \
    --arg tp "$transcript" \
    --arg dir "$dir" \
    --argjson pct "$pct" \
    '{session_id:$sid, transcript_path:$tp, workspace:{current_dir:$dir}, context_window:{used_percentage:$pct}}'
}

append_user_text() {
  printf '{"type":"user","message":{"role":"user","content":"%s"}}\n' "$2" >> "$1"
}

append_assistant_text() {
  printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"%s"}]}}\n' "$2" >> "$1"
}

append_tool_only() {
  printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu_1","name":"Bash","input":{"cmd":"ls"}}]}}\n' >> "$1"
  printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_1","content":"file1\\nfile2\\n%s"}]}}\n' "$2" >> "$1"
}

# ---------------------------------------------------------------------------
# Test 1: Idle redraw does not trigger generate.sh or scan the transcript
# ---------------------------------------------------------------------------
test_idle_redraw() {
  local sid="s_idle" tr="$WORK/idle.jsonl" clog="$LOG_DIR/idle" jqlog="$LOG_DIR/idle.jq"
  mkdir -p "$clog"
  append_user_text "$tr" "Start implementing incremental transcript scanning"
  append_assistant_text "$tr" "Reading statusline.sh and generate.sh"

  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 1; then
    fail "idle_redraw: initial message did not trigger generate.sh"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true
  sleep 0.1

  # Verify rendered output contains big picture, detail, metadata, and respects COLUMNS=30.
  local rendered wrapped
  rendered=$(PATH="$FAKE_BIN:$BASE_PATH" COLUMNS=100 WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")")
  wrapped=$(PATH="$FAKE_BIN:$BASE_PATH" COLUMNS=30 WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")")
  if ! printf '%s\n' "$rendered" | grep -q "Build worknote incremental scan"; then
    fail "idle_redraw: rendered output missing BIG line: $rendered"
    return
  fi
  if ! printf '%s\n' "$rendered" | grep -q "42% ctx"; then
    fail "idle_redraw: rendered output missing metadata row: $rendered"
    return
  fi
  local first_line
  first_line=$(printf '%s\n' "$wrapped" | sed -n '1p')
  if [ "${#first_line}" -gt 30 ]; then
    fail "idle_redraw: COLUMNS=30 did not truncate BIG line (len=${#first_line}): $first_line"
    return
  fi

  # Now measure idle redraw through jq spy: zero transcript FILE calls, zero >1KB STDIN, no claude call.
  : > "$jqlog"
  PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    WORKNOTE_JQ_LOG="$jqlog" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  sleep 0.15

  local cnt file_calls pred_calls stdin_calls
  cnt=$(claude_count "$clog")
  file_calls=$(grep -c '^FILE ' "$jqlog" 2>/dev/null || true)
  pred_calls=$(grep -c '^PREDICATE$' "$jqlog" 2>/dev/null || true)
  # statusline.sh parses 5 small metadata fields from stdin JSON; zero transcript scans.
  stdin_calls=$(grep -c '^STDIN ' "$jqlog" 2>/dev/null || true)
  if [ "$cnt" -ne 1 ]; then
    fail "idle_redraw: expected claude count 1, got $cnt"
    return
  fi
  if [ "$file_calls" -ne 0 ] || [ "$pred_calls" -ne 0 ]; then
    fail "idle_redraw: expected 0 transcript jq calls (file_calls=$file_calls, pred_calls=$pred_calls)"
    return
  fi
  if [ "$stdin_calls" -gt 5 ]; then
    fail "idle_redraw: expected no transcript jq STDIN calls (<=5 metadata parses), got $stdin_calls"
    return
  fi
  pass "idle_redraw_no_generate_or_rescan"
}

# ---------------------------------------------------------------------------
# Test 2: Tool-only appends advance offset without triggering generate.sh
# ---------------------------------------------------------------------------
test_tool_only_append() {
  local sid="s_tool" tr="$WORK/tool.jsonl" clog="$LOG_DIR/tool" jqlog="$LOG_DIR/tool.jq"
  mkdir -p "$clog"
  append_user_text "$tr" "Initial message"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  wait_for_count "$clog" 1 || { fail "tool_only: initial trigger failed"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Pad before tool append check so delta << full file.
  append_tool_only "$tr" "$(printf 'p%.0s' $(seq 1 2000))"
  local pre_size delta_pad
  pre_size=$(wc -c < "$tr" | tr -d ' ')
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  sleep 0.15

  : > "$jqlog"
  delta_pad="small-tool-output"
  append_tool_only "$tr" "$delta_pad"
  PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    WORKNOTE_JQ_LOG="$jqlog" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  sleep 0.15

  local cnt max_jq_bytes file_calls
  cnt=$(claude_count "$clog")
  file_calls=$(grep -c '^FILE ' "$jqlog" 2>/dev/null || true)
  max_jq_bytes=$(awk '{if ($2+0 > m) m=$2+0} END{print m+0}' "$jqlog")
  if [ "$cnt" -ne 1 ]; then
    fail "tool_only: tool-only appends triggered generate.sh (count=$cnt)"
    return
  fi
  if [ "$file_calls" -ne 0 ] || [ "$max_jq_bytes" -ge "$pre_size" ]; then
    fail "tool_only: jq scanned full file instead of delta (file_calls=$file_calls, max_jq_bytes=$max_jq_bytes, pre_size=$pre_size)"
    return
  fi

  # Next idle redraw must perform zero transcript jq calls (offset advanced past tool lines).
  : > "$jqlog"
  PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    WORKNOTE_JQ_LOG="$jqlog" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  local idle_stdin idle_pred
  idle_stdin=$(grep -c '^STDIN ' "$jqlog" 2>/dev/null || true)
  idle_pred=$(grep -c '^PREDICATE$' "$jqlog" 2>/dev/null || true)
  if [ "$idle_stdin" -gt 5 ] || [ "$idle_pred" -ne 0 ]; then
    fail "tool_only: offset did not advance after tool-only append (stdin_calls=$idle_stdin, pred_calls=$idle_pred)"
    return
  fi
  pass "tool_only_append_advances_offset_no_generate"
}

# ---------------------------------------------------------------------------
# Test 3: Partial trailing line waits until newline completes, then triggers
# ---------------------------------------------------------------------------
test_partial_and_new_message() {
  local sid="s_part" tr="$WORK/part.jsonl" clog="$LOG_DIR/part"
  mkdir -p "$clog"
  append_user_text "$tr" "First complete message"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  wait_for_count "$clog" 1 || { fail "partial: initial trigger failed"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Write partial line without trailing newline.
  printf '{"type":"user","message":{"role":"user","content":"second ' >> "$tr"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  sleep 0.15
  if [ "$(claude_count "$clog")" -ne 1 ]; then
    fail "partial: incomplete trailing line triggered generate.sh"
    return
  fi

  # Complete the line.
  printf 'message"}}\n' >> "$tr"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 2; then
    fail "partial: completed line did not trigger generate.sh"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true
  if ! grep -q "Handling update 2" "$NOTES/${sid}.md"; then
    fail "partial: note did not update after completed message"
    return
  fi

  # Array-content assistant text message also triggers.
  append_assistant_text "$tr" "Third assistant text reply"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 3; then
    fail "partial: assistant text message did not trigger generate.sh"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true
  pass "new_text_message_and_partial_line"
}

# ---------------------------------------------------------------------------
# Test 4: Truncation and inode replacement reset incremental state cleanly
# ---------------------------------------------------------------------------
test_truncation_and_replacement() {
  local sid="s_reset" tr="$WORK/reset.jsonl" clog="$LOG_DIR/reset"
  mkdir -p "$clog"
  append_user_text "$tr" "Original message before truncation"
  append_tool_only "$tr" "$(printf 'z%.0s' $(seq 1 1500))"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  wait_for_count "$clog" 1 || { fail "reset: initial trigger failed"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Truncate to 0 bytes -> no trigger, no error, state resets to offset 0.
  : > "$tr"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  sleep 0.15
  if [ "$(claude_count "$clog")" -ne 1 ]; then
    fail "reset: truncation to empty triggered generate.sh"
    return
  fi
  local reset_off
  reset_off=$(awk '{print $2}' "$NOTES/${sid}.state" 2>/dev/null || echo "missing")
  if [ "$reset_off" != "0" ]; then
    fail "reset: expected state offset 0 after truncation, got $reset_off"
    return
  fi

  # Append short text message (smaller than old offset!) -> must trigger.
  append_user_text "$tr" "After truncate"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 2; then
    fail "reset: message after truncation did not trigger generate.sh"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Replace file (new inode) with equal-or-larger content -> must trigger.
  local repl="$WORK/reset_repl.jsonl"
  append_user_text "$repl" "Replacement file message with extra padding so size >= old offset"
  append_tool_only "$repl" "replacement-padding"
  mv -f "$repl" "$tr"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 3; then
    fail "reset: inode replacement did not trigger generate.sh"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Also verify 7-day housekeeping cleans old files without removing active lock dir.
  local old_file="$NOTES/old_session.md" old_lock="$NOTES/active.lock"
  printf 'old\n' > "$old_file"
  mkdir -p "$old_lock"
  printf '12345\n' > "$old_lock/pid"
  touch -d '10 days ago' "$old_file" "$old_lock/pid" 2>/dev/null || touch -t 202001010000 "$old_file" "$old_lock/pid"
  append_user_text "$tr" "Trigger housekeeping"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  wait_for_count "$clog" 4 || { fail "reset: housekeeping trigger failed"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || true
  if [ -e "$old_file" ]; then
    fail "reset: 7-day housekeeping did not remove old note file"
    return
  fi
  if [ ! -f "$old_lock/pid" ]; then
    fail "reset: 7-day housekeeping touched file inside lock dir"
    return
  fi
  rm -rf "$old_lock"
  pass "truncation_inode_replacement_and_housekeeping"
}

# ---------------------------------------------------------------------------
# Test 5: Concurrent overlapping calls do not duplicate generate.sh + stale lock
# ---------------------------------------------------------------------------
test_concurrency_and_stale_lock() {
  local sid="s_conc" tr="$WORK/conc.jsonl" clog="$LOG_DIR/conc"
  mkdir -p "$clog"
  append_user_text "$tr" "Concurrent trigger message"

  # Spawn 4 overlapping statusline.sh calls while claude stub takes 0.6s.
  local p1 p2 p3 p4
  local payload
  payload=$(status_json "$sid" "$tr")
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" WORKNOTE_CLAUDE_DELAY=0.6 \
    bash "$STATUSLINE" <<< "$payload" >/dev/null & p1=$!
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" WORKNOTE_CLAUDE_DELAY=0.6 \
    bash "$STATUSLINE" <<< "$payload" >/dev/null & p2=$!
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" WORKNOTE_CLAUDE_DELAY=0.6 \
    bash "$STATUSLINE" <<< "$payload" >/dev/null & p3=$!
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" WORKNOTE_CLAUDE_DELAY=0.6 \
    bash "$STATUSLINE" <<< "$payload" >/dev/null & p4=$!
  wait "$p1" "$p2" "$p3" "$p4"
  wait_for_count "$clog" 1 || { fail "concurrency: no generate.sh run started"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || { fail "concurrency: lock not released"; return; }
  sleep 0.2
  if [ "$(claude_count "$clog")" -ne 1 ]; then
    fail "concurrency: expected exactly 1 claude invocation, got $(claude_count "$clog")"
    return
  fi

  # Live lock holds back a new message until released, then stale lock recovers.
  local lock="$NOTES/${sid}.lock"
  mkdir -p "$lock"
  sleep 30 &
  local holder_pid=$!
  printf '%s\n' "$holder_pid" > "$lock/pid"

  append_user_text "$tr" "Message while lock is held"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  sleep 0.2
  if [ "$(claude_count "$clog")" -ne 1 ]; then
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    fail "concurrency: live lock did not block duplicate generate.sh"
    return
  fi

  # Kill the holder leaving a stale lock dir with dead PID.
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 2; then
    fail "concurrency: stale lock was not recovered and pending message was dropped"
    return
  fi
  wait_for_lock_clear "$lock" || { fail "concurrency: recovered lock not released"; return; }
  pass "concurrent_overlap_and_stale_lock_recovery"
}

# ---------------------------------------------------------------------------
# Test 6: generate.sh extracts exact trailing messages across all TIERS
# ---------------------------------------------------------------------------
test_generate_tiers_and_midfile_seek() {
  local tr="$WORK/tiers.jsonl" clog="$LOG_DIR/tiers" out="$WORK/tiers.md"
  mkdir -p "$clog"

  # Build >130 messages interspersed with tool_result padding > 600 KiB so
  # 256 KiB and 512 KiB tail seeks land mid-line.
  python3 - "$tr" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, "w") as f:
    for i in range(135):
        if i % 3 == 0:
            pad = "T" * 5000 + f"_{i}"
            f.write(json.dumps({
                "type": "user",
                "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": f"tu_{i}", "content": pad}]}
            }) + "\n")
            f.write(json.dumps({
                "type": "assistant",
                "message": {"role": "assistant", "content": [{"type": "tool_use", "id": f"tu_{i}", "name": "Read", "input": {"p": "a" * 300}}]}
            }) + "\n")
        if i % 2 == 0:
            f.write(json.dumps({
                "type": "user",
                "message": {"role": "user", "content": f"  user msg {i}: implementing detail {i}  "}
            }) + "\n")
        else:
            f.write(json.dumps({
                "type": "assistant",
                "message": {"role": "assistant", "content": [{"type": "text", "text": f"assistant msg {i}: step {i} done"}, {"type": "tool_use", "id": f"tx_{i}", "name": "Bash", "input": {"c": "x" * 100}}]}
            }) + "\n")
    # Insert a single >350 KiB tool_result line near the end (between msg 134 and last two).
    f.write(json.dumps({
        "type": "user",
        "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "big", "content": "B" * 360000}]}
    }) + "\n")
    f.write(json.dumps({
        "type": "user",
        "message": {"role": "user", "content": "final user line without trailing newline"}
    }))
PY

  local jq_extract='select(.type=="user" or .type=="assistant")
    | (.message.content) as $c
    | (if ($c|type)=="array" then ($c|map(select(.type=="text")|.text)|join(" ")) else ($c|tostring) end) as $t
    | ($t|gsub("^[[:space:]]+|[[:space:]]+$";"")) as $t
    | select(($t|length)>0)
    | "\(.message.role): \($t)"'

  local ref_all="$WORK/ref_all.txt"
  "$REAL_JQ" -r "$jq_extract" "$tr" > "$ref_all"

  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" WORKNOTE_CLAUDE_MODE="escalate" \
    bash "$GENERATE" "$tr" "$out"

  if [ "$(claude_count "$clog")" -ne 3 ]; then
    fail "tiers: expected 3 escalating claude calls, got $(claude_count "$clog")"
    return
  fi

  local idx=1 spec mm cc expected actual
  for spec in "14:4000" "40:14000" "120:40000"; do
    mm="${spec%%:*}"; cc="${spec##*:}"
    expected="$WORK/exp_${idx}.txt"
    actual="$WORK/act_${idx}.txt"
    tail -n "$mm" "$ref_all" | tail -c "$cc" > "$expected"
    # Strip trailing newline difference produced by bash command substitution.
    python3 - "$clog/prompt.${idx}" "$actual" <<'PY'
import sys
with open(sys.argv[1], "r") as f:
    text = f.read()
marker = "TRANSCRIPT:\n"
_, body = text.split(marker, 1)
with open(sys.argv[2], "w") as out:
    out.write(body)
PY
    # Normalize single trailing newline because $(extract ...) strips trailing \n.
    if ! python3 - "$expected" "$actual" <<'PY'
import sys
e = open(sys.argv[1], "rb").read().rstrip(b"\n")
a = open(sys.argv[2], "rb").read().rstrip(b"\n")
if e != a:
    sys.stderr.write(f"len exp={len(e)} act={len(a)}\n")
    sys.stderr.write(f"exp head={e[:120]!r}\nact head={a[:120]!r}\n")
    sys.stderr.write(f"exp tail={e[-120:]!r}\nact tail={a[-120:]!r}\n")
    sys.exit(1)
PY
    then
      fail "tiers: extracted transcript mismatch at tier $idx ($spec)"
      return
    fi
    idx=$((idx + 1))
  done
  pass "generate_exact_extraction_across_tiers_and_midfile_seek"
}

# ---------------------------------------------------------------------------
# Test 7: Sub-second latency on large (80 MiB) synthetic transcript
# ---------------------------------------------------------------------------
test_large_transcript_latency() {
  local sid="s_big" tr="$WORK/big_80mb.jsonl" clog="$LOG_DIR/big" out="$WORK/big_direct.md"
  mkdir -p "$clog"

  python3 - "$tr" <<'PY'
import json, sys
path = sys.argv[1]
pad_line = json.dumps({
    "type": "user",
    "message": {
        "role": "user",
        "content": [{"type": "tool_result", "tool_use_id": "tu_pad", "content": "x" * 900}]
    }
}) + "\n"
target = 80 * 1024 * 1024
with open(path, "w") as f:
    written = 0
    block = pad_line * 128
    while written < target:
        f.write(block)
        written += len(block)
    for i in range(15):
        role = "user" if i % 2 == 0 else "assistant"
        f.write(json.dumps({
            "type": role,
            "message": {"role": role, "content": [{"type": "text", "text": f"recent message {i} on large transcript"}]}
        }) + "\n")
PY

  local t0 t1 cold_ms idle_ms delta_tool_ms delta_text_ms gen_ms
  # Cold statusline.sh
  t0=$(now_ms)
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  t1=$(now_ms)
  cold_ms=$((t1 - t0))
  wait_for_count "$clog" 1 || { fail "large: cold start did not trigger generate.sh"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Idle redraw
  t0=$(now_ms)
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  t1=$(now_ms)
  idle_ms=$((t1 - t0))

  # Small tool-only append
  append_tool_only "$tr" "small-delta"
  t0=$(now_ms)
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  t1=$(now_ms)
  delta_tool_ms=$((t1 - t0))

  # Small text append
  append_user_text "$tr" "small text delta"
  t0=$(now_ms)
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  t1=$(now_ms)
  delta_text_ms=$((t1 - t0))
  wait_for_count "$clog" 2 || { fail "large: text delta did not trigger generate.sh"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Direct generate.sh (timed without jq spy)
  t0=$(now_ms)
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$GENERATE" "$tr" "$out"
  t1=$(now_ms)
  gen_ms=$((t1 - t0))

  # Verify generate.sh only passed a bounded tail slice (<1 MiB) to jq.
  local gen_jqlog="$LOG_DIR/big_gen.jq"
  : > "$gen_jqlog"
  PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    WORKNOTE_JQ_LOG="$gen_jqlog" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$GENERATE" "$tr" "$out"
  local gen_file_calls gen_max_bytes
  gen_file_calls=$(grep -c '^FILE ' "$gen_jqlog" 2>/dev/null || true)
  gen_max_bytes=$(awk '{if ($2+0 > m) m=$2+0} END{print m+0}' "$gen_jqlog")

  # Verify bounded scan cap works even when fewer than maxmsgs exist after 80 MiB padding.
  local esc_clog="$LOG_DIR/big_esc" esc_jqlog="$LOG_DIR/big_esc.jq"
  mkdir -p "$esc_clog"
  : > "$esc_jqlog"
  WORKNOTE_MAX_SCAN_BYTES=1048576 \
    PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$esc_clog" \
    WORKNOTE_CLAUDE_MODE="escalate" \
    WORKNOTE_JQ_LOG="$esc_jqlog" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$GENERATE" "$tr" "$WORK/big_esc.md"
  local esc_total_bytes
  esc_total_bytes=$(awk '$1=="STDIN"{s+=$2} END{print s+0}' "$esc_jqlog")

  printf 'METRICS: cold_ms=%d idle_ms=%d delta_tool_ms=%d delta_text_ms=%d gen_ms=%d gen_max_bytes=%d esc_capped_total_bytes=%d\n' \
    "$cold_ms" "$idle_ms" "$delta_tool_ms" "$delta_text_ms" "$gen_ms" "$gen_max_bytes" "$esc_total_bytes"

  local ok=1
  if [ "$cold_ms" -ge 1000 ]; then
    fail "large: statusline cold start took ${cold_ms}ms (>=1000ms)"
    ok=0
  fi
  if [ "$idle_ms" -ge 250 ]; then
    fail "large: statusline idle redraw took ${idle_ms}ms (>=250ms)"
    ok=0
  fi
  if [ "$delta_tool_ms" -ge 250 ]; then
    fail "large: statusline tool-only delta took ${delta_tool_ms}ms (>=250ms)"
    ok=0
  fi
  if [ "$delta_text_ms" -ge 250 ]; then
    fail "large: statusline text delta took ${delta_text_ms}ms (>=250ms)"
    ok=0
  fi
  if [ "$gen_ms" -ge 1000 ]; then
    fail "large: generate.sh took ${gen_ms}ms (>=1000ms)"
    ok=0
  fi
  if [ "$gen_file_calls" -ne 0 ] || [ "$gen_max_bytes" -ge 1048576 ]; then
    fail "large: generate.sh scanned too much (file_calls=$gen_file_calls, max_bytes=$gen_max_bytes)"
    ok=0
  fi
  if [ "$esc_total_bytes" -gt 3145728 ]; then
    fail "large: WORKNOTE_MAX_SCAN_BYTES cap not respected across 3 tiers (total_bytes=$esc_total_bytes)"
    ok=0
  fi
  if [ "$ok" -eq 1 ]; then
    pass "large_80mb_transcript_latency"
  fi
}

# ---------------------------------------------------------------------------
# Test 8: statusline.sh respects WORKNOTE_MAX_SCAN_BYTES on tool-only tail
# ---------------------------------------------------------------------------
test_statusline_max_scan_bytes_bounded() {
  local sid="s_cap" tr="$WORK/cap.jsonl" clog="$LOG_DIR/cap" jqlog="$LOG_DIR/cap.jq"
  mkdir -p "$clog"

  # Place a valid text message at byte 0, followed by 5 MiB of tool_result lines.
  python3 - "$tr" <<'PY'
import json, sys
pad = json.dumps({
    "type": "user",
    "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "tu_cap", "content": "c" * 900}]}
}) + "\n"
with open(sys.argv[1], "w") as f:
    f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "ancient message before 5 MiB of tools"}}) + "\n")
    block = pad * 128
    written = 0
    while written < 5 * 1024 * 1024:
        f.write(block)
        written += len(block)
PY

  local fsize pred_bytes state_off
  fsize=$(wc -c < "$tr" | tr -d ' ')
  : > "$jqlog"
  WORKNOTE_MAX_SCAN_BYTES=524288 \
    PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    WORKNOTE_JQ_LOG="$jqlog" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  sleep 0.15

  pred_bytes=$(awk '$1=="PREDICATE_BYTES"{s+=$2} END{print s+0}' "$jqlog")
  state_off=$(awk '{print $2}' "$NOTES/${sid}.state" 2>/dev/null || echo "missing")
  if [ "$(claude_count "$clog")" -ne 0 ]; then
    fail "statusline_cap: scanned past WORKNOTE_MAX_SCAN_BYTES to trigger on old message (count=$(claude_count "$clog"))"
    return
  fi
  if [ "$pred_bytes" -gt 524288 ] || [ "$pred_bytes" -eq 0 ]; then
    fail "statusline_cap: expected 0 < predicate bytes <= 524288, got $pred_bytes"
    return
  fi
  if [ "$state_off" != "$fsize" ]; then
    fail "statusline_cap: expected state offset $fsize, got $state_off"
    return
  fi

  # A new text message appended afterward still triggers normally.
  append_user_text "$tr" "fresh message after bounded cold start"
  WORKNOTE_MAX_SCAN_BYTES=524288 \
    PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 1; then
    fail "statusline_cap: fresh message after bounded scan did not trigger generate.sh"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true
  pass "statusline_max_scan_bytes_bounded"
}

# ---------------------------------------------------------------------------
# Test 9: Cold start on large file ending mid-write stays bounded & holds back
# ---------------------------------------------------------------------------
test_cold_start_partial_trailing_line() {
  local sid="s_cold_part" tr="$WORK/cold_part.jsonl" clog="$LOG_DIR/cold_part" jqlog="$LOG_DIR/cold_part.jq"
  mkdir -p "$clog"

  local complete_bytes
  complete_bytes=$(python3 - "$tr" <<'PY'
import json, sys
pad = json.dumps({
    "type": "user",
    "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "tu_cp", "content": "p" * 900}]}
}) + "\n"
with open(sys.argv[1], "w") as f:
    block = pad * 128
    written = 0
    while written < 10 * 1024 * 1024:
        f.write(block)
        written += len(block)
    msg = json.dumps({"type": "user", "message": {"role": "user", "content": "complete message before partial write"}}) + "\n"
    f.write(msg)
    complete_end = f.tell()
    f.write('{"type":"user","message":{"role":"user","content":"incomplete')
print(complete_end)
PY
)

  local t0 t1 elapsed_ms pred_bytes state_off
  : > "$jqlog"
  t0=$(now_ms)
  WORKNOTE_MAX_SCAN_BYTES=524288 \
    PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    WORKNOTE_JQ_LOG="$jqlog" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  t1=$(now_ms)
  elapsed_ms=$((t1 - t0))
  if ! wait_for_count "$clog" 1; then
    fail "cold_partial: complete message before partial trailing line did not trigger generate.sh"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  pred_bytes=$(awk '$1=="PREDICATE_BYTES"{s+=$2} END{print s+0}' "$jqlog")
  local extract_bytes
  extract_bytes=$(awk '$1=="EXTRACT_BYTES"{s+=$2} END{print s+0}' "$jqlog")
  state_off=$(awk '{print $2}' "$NOTES/${sid}.state" 2>/dev/null || echo "missing")
  if [ "$state_off" != "$complete_bytes" ]; then
    fail "cold_partial: expected state offset $complete_bytes (holding back partial line), got $state_off"
    return
  fi
  if [ "$pred_bytes" -gt 524288 ] || [ "$pred_bytes" -eq 0 ]; then
    fail "cold_partial: statusline predicate bytes out of range ($pred_bytes, expected 1..524288)"
    return
  fi
  if [ "$extract_bytes" -gt 524288 ] || [ "$extract_bytes" -eq 0 ]; then
    fail "cold_partial: generate.sh extract bytes out of range ($extract_bytes, expected 1..524288)"
    return
  fi
  if [ "$elapsed_ms" -ge 1000 ]; then
    fail "cold_partial: cold start with partial trailing line took ${elapsed_ms}ms (>=1000ms)"
    return
  fi

  # Also test a >64 KiB boundary alignment case: exact 65536-byte partial tail after '\n'.
  local sid2="s_exact_lf" tr2="$WORK/exact_lf.jsonl" clog2="$LOG_DIR/exact_lf"
  mkdir -p "$clog2"
  local exact_end
  exact_end=$(python3 - "$tr2" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "msg before 64k partial"}}) + "\n")
    end = f.tell()
    f.write("x" * 65536)
print(end)
PY
)
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog2" \
    bash "$STATUSLINE" <<< "$(status_json "$sid2" "$tr2")" >/dev/null
  wait_for_count "$clog2" 1 || { fail "cold_partial: exact 64k partial tail missed complete msg"; return; }
  wait_for_lock_clear "$NOTES/${sid2}.lock" || true
  local off2
  off2=$(awk '{print $2}' "$NOTES/${sid2}.state" 2>/dev/null || echo "missing")
  if [ "$off2" != "$exact_end" ]; then
    fail "cold_partial: exact 64k partial tail expected offset $exact_end, got $off2"
    return
  fi

  # And a file with no newline within WORKNOTE_MAX_SCAN_BYTES stays bounded at offset 0.
  local sid3="s_nonewline" tr3="$WORK/nonewline.jsonl" clog3="$LOG_DIR/nonewline" jqlog3="$LOG_DIR/nonewline.jq"
  mkdir -p "$clog3"
  python3 - "$tr3" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    f.write('{"type":"user","message":{"role":"user","content":"old"}}\n')
    f.write("n" * (1024 * 1024))
PY
  : > "$jqlog3"
  WORKNOTE_MAX_SCAN_BYTES=524288 \
    PATH="$SPY_BIN:$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog3" \
    WORKNOTE_JQ_LOG="$jqlog3" WORKNOTE_JQ_CAPTURE_STDIN=1 \
    bash "$STATUSLINE" <<< "$(status_json "$sid3" "$tr3")" >/dev/null
  sleep 0.1
  local off3 pred3
  off3=$(awk '{print $2}' "$NOTES/${sid3}.state" 2>/dev/null || echo "missing")
  pred3=$(awk '$1=="PREDICATE_BYTES"{s+=$2} END{print s+0}' "$jqlog3")
  if [ "$off3" != "0" ] || [ "$pred3" -ne 0 ] || [ "$(claude_count "$clog3")" -ne 0 ]; then
    fail "cold_partial: no-newline tail expected offset=0 pred=0 count=0, got off=$off3 pred=$pred3 count=$(claude_count "$clog3")"
    return
  fi
  pass "cold_start_partial_trailing_line"
}

# ---------------------------------------------------------------------------
# Test 10: Malformed JSONL mid-delta / mid-chunk never drops subsequent turns
# ---------------------------------------------------------------------------
test_malformed_jsonl_recovery() {
  local sid="s_mal" tr="$WORK/mal.jsonl" clog="$LOG_DIR/mal" out="$WORK/mal.md"
  mkdir -p "$clog"
  append_user_text "$tr" "Initial valid message"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  wait_for_count "$clog" 1 || { fail "malformed: initial trigger failed"; return; }
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Append a truncated JSON line, a valid non-object JSON line, and a valid user message.
  printf '{"type":"user","broken\n' >> "$tr"
  printf '123\n' >> "$tr"
  append_user_text "$tr" "valid message after corrupt line"
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog" \
    bash "$STATUSLINE" <<< "$(status_json "$sid" "$tr")" >/dev/null
  if ! wait_for_count "$clog" 2; then
    fail "malformed: statusline.sh dropped valid message after malformed JSONL line"
    return
  fi
  wait_for_lock_clear "$NOTES/${sid}.lock" || true

  # Also test generate.sh with a malformed line and non-object line inside the trailing 256 KiB chunk.
  local tr2="$WORK/mal_gen.jsonl" clog2="$LOG_DIR/mal_gen"
  mkdir -p "$clog2"
  python3 - "$tr2" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    pad = json.dumps({
        "type": "user",
        "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "tu_m", "content": "m" * 2000}]}
    }) + "\n"
    for _ in range(180):
        f.write(pad)
    f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "before corrupt"}}) + "\n")
    f.write('{"type":"assistant","truncated\n')
    f.write('[1,2,3]\n')
    f.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "after corrupt one"}]}}) + "\n")
    f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "after corrupt two"}}) + "\n")
PY
  PATH="$FAKE_BIN:$BASE_PATH" WORKNOTE_CLAUDE_LOG_DIR="$clog2" \
    bash "$GENERATE" "$tr2" "$out"

  local ref="$WORK/mal_ref.txt" act="$WORK/mal_act.txt"
  "$REAL_JQ" -Rr 'fromjson?
    | select((type)=="object" and (.type=="user" or .type=="assistant"))
    | (.message.content) as $c
    | (if ($c|type)=="array" then ($c|map(select(.type=="text")|.text)|join(" ")) else ($c|tostring) end) as $t
    | ($t|gsub("^[[:space:]]+|[[:space:]]+$";"")) as $t
    | select(($t|length)>0)
    | "\(.message.role): \($t)"' "$tr2" | tail -n 14 | tail -c 4000 > "$ref"
  python3 - "$clog2/prompt.1" "$act" <<'PY'
import sys
body = open(sys.argv[1]).read().split("TRANSCRIPT:\n", 1)[1]
open(sys.argv[2], "w").write(body)
PY
  if ! python3 - "$ref" "$act" <<'PY'
import sys
e = open(sys.argv[1], "rb").read().rstrip(b"\n")
a = open(sys.argv[2], "rb").read().rstrip(b"\n")
if e != a:
    sys.stderr.write(f"exp={e!r}\nact={a!r}\n")
    sys.exit(1)
PY
  then
    fail "malformed: generate.sh dropped turns after malformed JSONL line"
    return
  fi
  pass "malformed_jsonl_recovery"
}

test_idle_redraw
test_tool_only_append
test_partial_and_new_message
test_truncation_and_replacement
test_concurrency_and_stale_lock
test_generate_tiers_and_midfile_seek
test_large_transcript_latency
test_statusline_max_scan_bytes_bounded
test_cold_start_partial_trailing_line
test_malformed_jsonl_recovery

printf '\nSUMMARY: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
