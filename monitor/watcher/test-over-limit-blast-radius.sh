#!/usr/bin/env bash
# Tests for the blast-radius bounds on the orchestrator over-limit hold
# (jacob-greene/nexus#214).
#
# The defect: one false `_orchestrator` row in over-limit-state.tsv held
# EVERY watcher emit, operator comments included. On 2026-09-22 it held
# 57 emits across 53 minutes, while the orchestrator it named was
# writing action-log events. Two bounds, each pinned here:
#
#   1. The action log disproves the row. A `ng log-action` call made
#      FROM the row's window after the row's first_seen is a tool call
#      that succeeded, so that orchestrator is not suspended. The pause
#      predicate drops the row and stops holding.
#   2. An emit that carries an operator comment is never held.
#
# Coverage:
#   - `ng log-action` stamps the caller's tmux window as writer-window
#   - an orchestrator write inside the hold drops the row, unpauses
#   - writes that do NOT disprove the row keep the hold: a write
#     before first_seen, a write from another window, a `watcher`
#     agent row, and a legacy row with no writer-window
#   - a `session:window` row target matches a bare window name
#   - a `paste-followup` into the row's own window (automation in the
#     orchestrator pane) does not disprove the row
#   - an emit body with an eligible-comment row overrides the hold;
#     bodies without one do not
#   - both main.sh paste gates consult the override
#
# Mutation-test the module with
#   OVER_LIMIT_SRC=/path/to/mutant.sh bash test-over-limit-blast-radius.sh
#
# Run: bash monitor/watcher/test-over-limit-blast-radius.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_repo_root=$(cd "$_test_dir/../.." && pwd)
HELPER="${OVER_LIMIT_SRC:-$_repo_root/monitor/watcher/_over_limit.sh}"
MAIN="$_repo_root/monitor/watcher/main.sh"
NG="$_repo_root/monitor/ng"
[[ -f "$HELPER" ]] || { echo "helper not found: $HELPER" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq required for these tests" >&2; exit 2; }

. "$_test_dir/_test_helpers.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STATE_DIR="$WORK/.state"
mkdir -p "$STATE_DIR"
export STATE_DIR
unset ACTION_LOG
ALOG="$STATE_DIR/action-log.jsonl"

# tmux stub: `display-message` answers with $MOCK_WINDOW_NAME. Nothing
# else is called by the paths under test.
STUB_DIR="$WORK/bin"
mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/tmux" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == display-message ]] && printf '%s\n' "${MOCK_WINDOW_NAME:-}"
exit 0
STUB
chmod +x "$STUB_DIR/tmux"
export PATH="$STUB_DIR:$PATH"

# shellcheck source=/dev/null
. "$HELPER"

iso() { date -d "@$1" -Is; }

# Seed an `_orchestrator` row latched $1 seconds ago, with a reset far
# enough out that _over_limit_hold_expired never fires.
seed_row() {
    local ago="$1" target="${2:-orchestrator}" now
    now=$(date +%s)
    rm -f "$STATE_DIR/over-limit-state.tsv"
    : > "$ALOG"
    _over_limit_write_row "_orchestrator" "$target" "orchestrator" "10:30pm" \
        "$(( now + 3600 ))" "$(( now - ago ))" "$(( now + 3900 ))" 0 ""
}

# One action-log row: log_row <epoch> <agent> [writer-window].
log_row() {
    if [[ -n "${3:-}" ]]; then
        printf '{"ts":"%s","agent":"%s","event":"spawn","writer-window":"%s"}\n' \
            "$(iso "$1")" "$2" "$3" >> "$ALOG"
    else
        printf '{"ts":"%s","agent":"%s","event":"spawn"}\n' "$(iso "$1")" "$2" >> "$ALOG"
    fi
}

expect_paused() {
    if _over_limit_orchestrator_paused; then
        printf '  PASS: %s\n' "$1"; PASS=$(( PASS + 1 ))
    else
        printf '  FAIL: %s — hold released\n' "$1" >&2; FAIL=$(( FAIL + 1 ))
    fi
}

expect_released() {
    if _over_limit_orchestrator_paused; then
        printf '  FAIL: %s — still held\n' "$1" >&2; FAIL=$(( FAIL + 1 ))
    else
        printf '  PASS: %s\n' "$1"; PASS=$(( PASS + 1 ))
    fi
}

echo '=== ng log-action stamps the writer window ==='
NGSTATE="$WORK/ngstate"
env -u NEXUS_ROOT NEXUS_STATE_DIR="$NGSTATE" TMUX=fake TMUX_PANE=%1 \
    MOCK_WINDOW_NAME=orchestrator \
    "$NG" log-action monitor --event spawn >/dev/null 2>&1
got=$(jq -r '."writer-window" // "MISSING"' "$NGSTATE/action-log.jsonl" 2>/dev/null | tail -1)
assert_eq "writer-window is the caller's tmux window" "$got" "orchestrator"
env -u NEXUS_ROOT -u TMUX -u TMUX_PANE NEXUS_STATE_DIR="$NGSTATE" \
    "$NG" log-action monitor --event spawn >/dev/null 2>&1
got=$(tail -1 "$NGSTATE/action-log.jsonl" | jq -r 'has("writer-window")')
assert_eq "no writer-window outside tmux" "$got" "false"

echo '=== an orchestrator write inside the hold disproves the row ==='
seed_row 600
expect_paused "precondition: fresh row with empty action log holds"
log_row "$(( $(date +%s) - 60 ))" monitor orchestrator
expect_released "write from the row's window after first_seen releases the hold"
if _over_limit_load "_orchestrator" >/dev/null 2>&1; then
    printf '  FAIL: disproved row still on disk\n' >&2; FAIL=$(( FAIL + 1 ))
else
    printf '  PASS: disproved row is dropped\n'; PASS=$(( PASS + 1 ))
fi

echo '=== session:window row target matches a bare window name ==='
seed_row 600 "nexus:orchestrator"
log_row "$(( $(date +%s) - 60 ))" monitor orchestrator
expect_released "session-qualified target is disproved by its window's write"

echo '=== writes that do not disprove the row keep the hold ==='
seed_row 600
log_row "$(( $(date +%s) - 900 ))" monitor orchestrator
expect_paused "orchestrator write BEFORE first_seen keeps the hold"
seed_row 600
log_row "$(( $(date +%s) - 60 ))" monitor worker-a
expect_paused "write from another window keeps the hold"
seed_row 600
log_row "$(( $(date +%s) - 60 ))" watcher orchestrator
expect_paused "watcher-agent row keeps the hold"
seed_row 600
log_row "$(( $(date +%s) - 60 ))" monitor
expect_paused "legacy row with no writer-window keeps the hold"
seed_row 600
printf 'not json\n' >> "$ALOG"
expect_paused "malformed action-log line keeps the hold"
log_row "$(( $(date +%s) - 60 ))" monitor orchestrator
expect_released "a malformed line does not hide a later orchestrator write"
seed_row 600
rm -f "$ALOG"
expect_paused "missing action log keeps the hold"

echo '=== automation in the orchestrator pane does not disprove the row ==='
# A detached timer started in the orchestrator pane inherits its
# TMUX_PANE, so its `paste-followup` into that pane is stamped
# writer-window=orchestrator although no model turn ran.
seed_row 600
( setsid env -u NEXUS_ROOT NEXUS_STATE_DIR="$STATE_DIR" TMUX=fake TMUX_PANE=%2 \
    MOCK_WINDOW_NAME=orchestrator \
    "$NG" log-action monitor --event paste-followup \
        --extra window=orchestrator >/dev/null 2>&1 )
got=$(tail -1 "$ALOG" | jq -r '."writer-window" // "MISSING"')
assert_eq "precondition: background write stamped as the orchestrator" "$got" "orchestrator"
expect_paused "paste-followup into the row's own window keeps the hold"
seed_row 600
printf '{"ts":"%s","agent":"monitor","event":"paste-followup","window":"nexus:orchestrator","writer-window":"orchestrator"}\n' \
    "$(iso "$(( $(date +%s) - 60 ))")" >> "$ALOG"
expect_paused "session-qualified self-paste keeps the hold"
seed_row 600
printf '{"ts":"%s","agent":"monitor","event":"paste-followup","window":"worker-a","writer-window":"orchestrator"}\n' \
    "$(iso "$(( $(date +%s) - 60 ))")" >> "$ALOG"
expect_released "orchestrator paste-followup into a worker releases the hold"

echo '=== an operator comment overrides the hold ==='
body="$WORK/body"
printf '%s\n' 'poll' '--- eligible github comments ---' \
    '  id=4242 repo=o/r issue=7 author=operator: please look' \
    '--- end ---' > "$body"
if _over_limit_hold_overridden "$body"; then
    printf '  PASS: body with an eligible comment overrides\n'; PASS=$(( PASS + 1 ))
else
    printf '  FAIL: body with an eligible comment was held\n' >&2; FAIL=$(( FAIL + 1 ))
fi
printf '%s\n' 'poll' '--- idle ---' '  w1 idle 300s' > "$body"
if _over_limit_hold_overridden "$body"; then
    printf '  FAIL: body with no comment overrode the hold\n' >&2; FAIL=$(( FAIL + 1 ))
else
    printf '  PASS: body with no comment does not override\n'; PASS=$(( PASS + 1 ))
fi
printf '%s\n' 'poll' '--- requests ---' '  id=99 from=w1' > "$body"
if _over_limit_hold_overridden "$body"; then
    printf '  FAIL: id= outside the comment section overrode the hold\n' >&2; FAIL=$(( FAIL + 1 ))
else
    printf '  PASS: id= in another section does not override\n'; PASS=$(( PASS + 1 ))
fi

echo '=== both main.sh paste gates consult the override ==='
n_gate=$(grep -c '_over_limit_orchestrator_paused' "$MAIN")
n_over=$(grep -cE '&& ! _over_limit_hold_overridden ' "$MAIN")
assert_eq "paste gates in main.sh" "$n_gate" "2"
assert_eq "gates carrying the override" "$n_over" "2"

th_summary_and_exit
