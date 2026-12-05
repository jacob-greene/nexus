# shellcheck shell=bash
# monitor/watcher/_over_limit.sh — watcher-side wake scheduler for
# panes (orchestrator + workers) that hit the weekly Opus limit.
#
# Issue #87. Architectural premise: when a claude pane renders the
# canonical "You've hit your limit · resets <time>" notice, the
# session is functionally suspended. The orchestrator pane shares
# the same account/budget as workers, so an orchestrator-side
# scheduler can't be assumed alive at the moment it's needed.
# The watcher (pure shell, no claude budget) is the right responsible
# party: it's already polling pane state every cycle, and `tmux
# paste-buffer` requires no LLM mediation.
#
# State substrate: `monitor/.state/over-limit-state.tsv`. One row per
# suspended pane. Atomic-by-rename rewrites; reads are line-grep.
# Survives watcher restart by design — the wake-loop is the load-
# bearing recovery path; losing state would leave a worker stranded.
#
# Row schema (tab-separated):
#
#   <key> <window> <role> <reset_at_token> <reset_epoch>
#       <first_seen_epoch> <next_attempt_epoch> <attempts>
#       <session_id>
#
# `<key>` is `_orchestrator` when the pane is the watcher's TARGET,
# otherwise the window name. `<role>` is `orchestrator` or `worker`.
# All epoch fields are unix seconds.
#
# SESSION IDENTITY (issue #161). `<session_id>` names the claude
# session that owned the pane when the hold was stamped. It is the
# ninth and last field, so a row written by an older revision (eight
# fields) still parses — it simply reads as "session unknown" and the
# identity test below is skipped. Every row-parsing `read` in this
# module MUST name the ninth field: bash's `read` collapses all
# remaining fields into the last variable, so an eight-name read of a
# nine-field row silently corrupts `attempts`.
#
# A tmux window name is NOT a session. A context rotation retires the
# orchestrator session and cold-spawns a replacement into a window of
# the SAME name, so every name-based test in this module still
# resolves and the row outlives the session it describes. The fresh
# session then receives its predecessor's usage-limit recovery brief,
# and — when the rotation lands inside a live hold — inherits the emit
# suppression as well. Recording the session and dropping the row when
# it no longer matches the live one fixes that class, including any
# path that replaces the session without going through
# spawn-fresh-orchestrator.sh. Both the wake loop and the pause
# predicate apply the test, for the same reason the staleness rule is
# applied in both: neither may depend on the other having run.
#
# Public functions:
#
#   _over_limit_reset_at_to_epoch <token> [<now>]
#     Pure parser. Token shapes accepted:
#       "3am_America/Los_Angeles"  → next 3am in LA tz
#       "11pm"                      → next 11pm in caller's tz
#       "midnight_UTC"              → next midnight UTC
#       "unknown" / "" / unparseable → now + safety fallback (6h)
#     Always prints an integer epoch on stdout (return 0).
#
#   _over_limit_record <key> <window> <role> <reset_at_token>
#     Insert-or-refresh a stamp. Preserves first_seen_epoch, attempts
#     AND reset_epoch across refreshes of an unchanged token (so
#     repeated observations of one suspension neither reset progress
#     through backoff nor move the deadline). reset_epoch is recomputed
#     only when the renderer reports a DIFFERENT token, and the result
#     is clamped to first_seen + MAX_HOLD. See "DEADLINE FREEZE" below.
#
#   _over_limit_drop <key> [<window>]
#     Remove the row, atomically, AND retire the hook-written
#     per-window JSON stamp the row was latched off. <window> defaults
#     to the row's own window field. Silent no-op when row absent.
#     Retiring the JSON is load-bearing: `pane-state.sh` reports
#     `state=over-limit` straight from that file, so a row dropped
#     without it leaves a live detector behind and the very next scan
#     re-stamps the row. A window of the same name that appears later
#     (a rotation, a re-used worker name) then re-latches off a stamp
#     written for a pane that no longer exists.
#
#   _over_limit_load <key>
#     Tab-separated row for <key>, or empty on miss. Use IFS=$'\t' read.
#
#   _over_limit_orchestrator_paused
#     Exit 0 when an `_orchestrator` row exists AND is not expired, 1
#     otherwise. Used by main.sh's paste-gate to suppress routine emits
#     to a suspended orchestrator (would pile up unread). Archive still
#     runs. "Expired" is _over_limit_hold_expired: past the absolute
#     ceiling, or past the row's own stored deadline plus the stale
#     grace. The predicate deliberately does NOT depend on the wake loop
#     having run — that dependency is what latched on 2026-09-02.
#     A row the orchestrator's own action-log writes disprove is
#     dropped and does not hold (_over_limit_orchestrator_wrote_since,
#     jacob-greene/nexus#214).
#
#   _over_limit_hold_overridden <emit_body_file>
#     Exit 0 when the paste gate must deliver the body despite a hold:
#     it carries an operator comment. main.sh never holds such an emit.
#
#   _over_limit_hold_expired <first_seen> <reset_epoch> <now>
#     Shared staleness rule. Exit 0 when the hold must stop suppressing.
#
#   _over_limit_session_rotated <window> <role> <row_session_id>
#     Shared identity rule. Exit 0 ONLY on a positive mismatch: the row
#     names a session, the pane names a session, and the two differ.
#     An unknown id on either side exits 1 (no evidence of a rotation),
#     so the module never drops a hold on a guess.
#
#   _over_limit_state_dir
#     Resolve the state directory, or fail LOUDLY. Never returns a
#     relative path.
#
#   _over_limit_keys
#     One key per line. Caller iterates to dispatch wake checks.
#
#   _over_limit_scan_panes <target_window>
#     Probe the orchestrator pane + every worker pane via pane-state.sh.
#     For each pane returning state=over-limit, _over_limit_record it.
#     Idempotent — re-running on a stable suspension just refreshes
#     the row's reset_epoch (no progress reset).
#
#   _over_limit_process_wakes <target_window>
#     The wake loop. For each stamped row whose next_attempt_epoch ≤
#     now, re-probe. If still over-limit: bump backoff (60s → 120s →
#     240s → cap 300s), increment attempts; at MAX_ATTEMPTS (default
#     4) FAIL OPEN — paste the resume brief anyway and drop the row.
#     The paste is deliberate, not optimistic: a suspended pane never
#     repaints on its own and the hook stamp only clears on a
#     successful turn, so "still reads over-limit" is EXPECTED after
#     a genuine reset; the paste triggers the turn that either
#     confirms recovery (Stop hook clears the stamp) or re-stamps
#     with the current reset time (StopFailure hook). This is the
#     anti-latch guarantee: the hold is bounded by
#     reset_epoch + margin + Σbackoff (≈12 min past reset at
#     defaults), never indefinite. If transitioned out — ANY alive
#     state (idle/busy/empty/user-typing/autosuggest-only AND the
#     refined-idle states working-background/working-self-paced/
#     idle-orphan-async): paste the resume brief and drop the row.
#     An UNRECOGNISED state routes through the same MAX_ATTEMPTS
#     fail-open as over-limit, so NO state can hold the gate forever
#     (skeptic finding, PR #526 round 1). If pane-absent or window
#     missing: log + drop. Returns 0 always (logs are advisory).
#
# Env knobs (override config or default):
#   MONITOR_OVER_LIMIT_WAKE_MARGIN_SECONDS    (default 300 = 5 min)
#       Safety margin added to reset_epoch before the first wake
#       attempt. Allows for clock-skew + the rate-limit-bucket-refill
#       not landing on the dot.
#   MONITOR_OVER_LIMIT_INITIAL_BACKOFF_SECONDS (default 60)
#       Delay before the first retry when a wake attempt finds the
#       pane still suspended.
#   MONITOR_OVER_LIMIT_MAX_BACKOFF_SECONDS    (default 300)
#       Cap on the exponential backoff between retries.
#   MONITOR_OVER_LIMIT_MAX_ATTEMPTS           (default 4)
#       Fail OPEN (paste the resume brief + drop the row) after this
#       many still-over-limit wake attempts. Default 4 ≈ 7 min of
#       grace past the reset margin (60+120+240s) before the paste.
#   MONITOR_OVER_LIMIT_MAX_HOLD_SECONDS       (default 90000 = 25h)
#       Absolute per-row hold ceiling. A row older than this
#       (now - first_seen) fails OPEN regardless of pane state or
#       probe outcome — the belt-and-suspenders that bounds EVERY
#       wake path, including a persistently-failing pane-state probe.
#       Must exceed the longest legitimate reset horizon (24h).
#       Evaluated BEFORE the due-gate, so it does not depend on the
#       wake schedule it protects. Also clamps a recomputed deadline.
#   MONITOR_OVER_LIMIT_STALE_GRACE_SECONDS    (default: see below)
#       How far past a row's own stored reset_epoch the hold may keep
#       suppressing. Past it the pause predicate reports NOT paused
#       even while the row lives.
#
#       It must exceed the whole wake sequence, or the predicate would
#       cut short a wake that is still legitimately retrying. The
#       sequence is the wake margin plus every backoff interval that
#       actually elapses. Only MAX_ATTEMPTS-1 intervals elapse, because
#       _over_limit_bump_or_failopen fails open when the NEXT attempt
#       count reaches the cap. At defaults that is 3 intervals, not 4,
#       and the cap is never reached:
#
#           margin 300 + (60 + 120 + 240) = 720s
#
#       An earlier revision of this comment claimed 300 + 4x300 = 1500s.
#       That was wrong on both the interval count and their values
#       (skeptic finding, PR #116). The conclusion survived but the
#       derivation did not, and the relationship was not config-robust:
#       at max_attempts=8 the sequence is 300 + 1620 = 1920s, which
#       exceeds a fixed 1800s grace. So the default is now DERIVED —
#       _over_limit_grace_default returns the larger of 1800 and the
#       measured sequence, and any explicit value still wins.
#
# Logger contract: callers may set `_OVER_LIMIT_LOG_FN` to the name of
# a function that takes one string arg. Default is a noop. Tests pin a
# capturing impl; main.sh wires it to the watcher's `log` helper.
#
# Paster contract: callers may set `_OVER_LIMIT_PASTE_FN` to a function
# accepting `<window> <body_file>`. Default is noop. Tests pin a
# capturing impl; main.sh wires it to `paste_with_retry`.

_OVER_LIMIT_LOG_FN="${_OVER_LIMIT_LOG_FN:-_over_limit_log_noop}"
_OVER_LIMIT_PASTE_FN="${_OVER_LIMIT_PASTE_FN:-_over_limit_paste_noop}"

_over_limit_log_noop() { :; }
_over_limit_paste_noop() { return 0; }

# Resolve the state directory. NEVER falls back to a relative path.
#
# A `${STATE_DIR:-.}` fallback silently redirected every read and write
# into the CALLER's working directory: `_over_limit_drop` then reported
# success having removed a file that was not the real state file, and
# `_over_limit_orchestrator_paused` read a stranger's row (issue #500).
# Resolution order mirrors bootstrap.sh:
#   STATE_DIR → NEXUS_STATE_DIR → NEXUS_ROOT/monitor/.state → repo layout
# The repo-layout rung only accepts a directory that really is
# `monitor/watcher/` (its sibling `main.sh` must exist), so a stray copy
# of this helper cannot invent a plausible-looking absolute path. When
# nothing resolves the function fails LOUDLY on stderr and returns 1;
# every caller propagates that rather than touching the cwd.
_over_limit_state_dir() {
    if [[ -n "${STATE_DIR:-}" ]]; then
        printf '%s' "$STATE_DIR"; return 0
    fi
    if [[ -n "${NEXUS_STATE_DIR:-}" ]]; then
        printf '%s' "$NEXUS_STATE_DIR"; return 0
    fi
    if [[ -n "${NEXUS_ROOT:-}" ]]; then
        printf '%s/monitor/.state' "$NEXUS_ROOT"; return 0
    fi
    local helper_dir
    helper_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || helper_dir=""
    if [[ -n "$helper_dir" && -f "$helper_dir/main.sh" ]]; then
        printf '%s/.state' "$(cd "$helper_dir/.." && pwd)"
        return 0
    fi
    printf 'over-limit: cannot resolve a state directory (STATE_DIR, NEXUS_STATE_DIR and NEXUS_ROOT are unset, and %s is not a monitor/watcher checkout); refusing to use a relative path\n' \
        "${helper_dir:-<unknown>}" >&2
    return 1
}

_over_limit_state_path() {
    local dir
    dir=$(_over_limit_state_dir) || return 1
    printf '%s/over-limit-state.tsv' "$dir"
}

# Off-time log (operator ask, your-nexus#275): a human-readable,
# consolidated record of what the watcher HELD while the orchestrator was
# over-limit. main.sh appends one line per suppressed emit; the resume
# brief (the special first flushed emit) points the operator here so they
# can see exactly what they missed during the off-time. Freshly started at
# the top of each orchestrator hold (`_over_limit_held_log_start`), so it
# always describes the most-recent incident; the per-emit full bodies stay
# archived under monitor/.state/diffs/ as the permanent record.
_over_limit_held_log_path() {
    local dir
    dir=$(_over_limit_state_dir) || return 1
    printf '%s/over-limit-held.log' "$dir"
}

# Start (truncate + header) the off-time log for a new orchestrator hold.
# Called from _over_limit_record when a fresh `_orchestrator` row appears.
_over_limit_held_log_start() {
    local t0="$1" path pretty
    path=$(_over_limit_held_log_path) || return 1
    mkdir -p "$(dirname "$path")" 2>/dev/null || true
    pretty=$(date -d "@$t0" -Is 2>/dev/null || printf '%s' "$t0")
    printf '# over-limit off-time log — orchestrator hold began %s (epoch %s)\n# one line per emit the watcher held while the pane was over-limit; full bodies under monitor/.state/diffs/\n' \
        "$pretty" "$t0" > "$path" 2>/dev/null || true
}

# Append a held-emit record to the off-time log. Called by main.sh's
# over-limit-suppressed emit branch. Best-effort; never fails the caller.
_over_limit_record_held() {
    local archive="$1" reason="$2" path ts
    path=$(_over_limit_held_log_path) || return 1
    mkdir -p "$(dirname "$path")" 2>/dev/null || true
    ts=$(date -Is 2>/dev/null || date 2>/dev/null || printf '?')
    printf '%s\theld\tarchive=%s\treason=%s\n' "$ts" "$archive" "$reason" \
        >> "$path" 2>/dev/null || true
}

_over_limit_sanitize_key() {
    printf '%s' "$1" | tr -c 'A-Za-z0-9_-' '_'
}

# --- session identity (issue #161) ----------------------------------
#
# Two questions, two sources:
#
#   Which session was suspended?  The hook-written per-window stamp
#     `<state>/over-limit/<window>.json` carries `session_id` — the
#     session whose turn failed with `rate_limit`. That is the most
#     precise answer, so it is preferred. It is absent when the
#     suspension was detected by the renderer scrape instead of the
#     StopFailure hook, and the live source below is the fallback.
#
#   Which session owns the pane now?  For the orchestrator, the pin at
#     `<state>/orchestrator-session-id`, rewritten by the
#     UserPromptSubmit hook on every turn. For a worker, `session_id`
#     in its heartbeat `<state>/heartbeat/<window>.json`.
#
# Both readers fail SOFT: an unresolvable path, an absent file or an
# unparseable body yields the empty string, which the identity test
# reads as "no evidence" and skips. Dropping a live hold on a failed
# read would resume emits into a genuinely frozen pane.

# Directory holding the hook-written per-window over-limit stamps.
_over_limit_stamp_dir() {
    local dir
    dir=$(_over_limit_state_dir) || return 1
    printf '%s/over-limit' "$dir"
}

# Path of one window's JSON stamp. A window name that could escape the
# stamp directory is refused outright — the caller `rm -f`s this path.
_over_limit_stamp_path() {
    local window="$1" dir
    [[ -n "$window" && "$window" != *"/"* && "$window" != .* ]] || return 1
    dir=$(_over_limit_stamp_dir) || return 1
    printf '%s/%s.json' "$dir" "$window"
}

# Read one string field out of a JSON file. Uses jq when present; the
# sed fallback keeps the module working on a host without it, since
# nothing else here depends on jq. Prints the empty string on any
# miss, including a JSON `null`.
_over_limit_json_field() {
    local file="$1" field="$2" v=""
    [[ -n "$file" && -f "$file" ]] || { printf ''; return 0; }
    if command -v jq >/dev/null 2>&1; then
        v=$(jq -r --arg f "$field" '.[$f] // ""' "$file" 2>/dev/null) || v=""
    else
        v=$(sed -n "s/.*\"${field}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" \
            "$file" 2>/dev/null | head -n1) || v=""
    fi
    [[ "$v" != "null" ]] || v=""
    printf '%s' "$v"
}

# Normalise a session id for storage and for comparison. EVERY read of
# an id goes through this, so the two sides of the comparison can never
# be normalised differently.
#
# An asymmetry here is not cosmetic: it makes two spellings of the SAME
# session compare unequal, which reports a rotation that did not happen
# and drops a LIVE hold — the one direction this module must never fail
# in, because it resumes emits into a frozen pane. An earlier revision
# stripped whitespace on the pin (which is written with a trailing
# newline) but returned the JSON stamp's value verbatim, so a padded
# `session_id` in a hook payload was enough to trip it. Reachability was
# low — the pin writer applies a canonical UUID shape guard
# (`monitor/hooks/orchestrator-session-pin.sh:48`) while the stamp
# writer applies none (`monitor/hooks/over-limit-emit.sh:125`) — but the
# failure direction is the bad one. Skeptic finding, request 002.
#
# The strip lives here rather than inside `_over_limit_json_field`
# because that helper is a general JSON reader; whitespace is not noise
# in every field it might ever read.
_over_limit_normalize_session() {
    local v="$1"
    printf '%s' "${v//[[:space:]]/}"
}

# The session that owned the pane NOW (see the block comment above).
_over_limit_live_session() {
    local window="$1" role="$2" dir pin v
    dir=$(_over_limit_state_dir) || { printf ''; return 0; }
    if [[ "$role" == "orchestrator" ]]; then
        pin="$dir/orchestrator-session-id"
        [[ -f "$pin" ]] || { printf ''; return 0; }
        v=$(head -n1 "$pin" 2>/dev/null) || v=""
        _over_limit_normalize_session "$v"
        return 0
    fi
    [[ -n "$window" && "$window" != *"/"* && "$window" != .* ]] \
        || { printf ''; return 0; }
    v=$(_over_limit_json_field "$dir/heartbeat/$window.json" "session_id")
    _over_limit_normalize_session "$v"
}

# The session to STAMP into a new row: the suspended one when the hook
# recorded it, else whoever owns the pane now.
_over_limit_resolve_session() {
    local window="$1" role="$2" sid="" path
    if path=$(_over_limit_stamp_path "$window" 2>/dev/null); then
        sid=$(_over_limit_normalize_session \
            "$(_over_limit_json_field "$path" "session_id")")
    fi
    [[ -n "$sid" ]] || sid=$(_over_limit_live_session "$window" "$role")
    printf '%s' "$sid"
}

# Exit 0 only on a POSITIVE mismatch — both sides known, and different.
# An unknown id on either side is not evidence of a rotation.
_over_limit_session_rotated() {
    local window="$1" role="$2" row_session="$3" live
    # Normalise the ROW's copy too, so the invariant holds at the point
    # of comparison and not only at the point of writing. A row written
    # by any other revision of this module still compares correctly.
    row_session=$(_over_limit_normalize_session "$row_session")
    [[ -n "$row_session" ]] || return 1
    live=$(_over_limit_live_session "$window" "$role")
    [[ -n "$live" ]] || return 1
    [[ "$live" != "$row_session" ]]
}

# Retire the hook-written per-window stamp. Called from
# _over_limit_drop so the JSON never outlives the TSV row: see the
# _over_limit_drop contract in the header for why a row-only drop
# re-latches. Best-effort — a stamp we cannot remove must not keep the
# row alive.
_over_limit_retire_stamp() {
    local window="$1" path
    [[ -n "$window" ]] || return 0
    path=$(_over_limit_stamp_path "$window" 2>/dev/null) || return 0
    [[ -f "$path" ]] || return 0
    rm -f "$path" 2>/dev/null || true
    "$_OVER_LIMIT_LOG_FN" \
        "over-limit: retired the per-window stamp for '${window}' (${path})"
}

# The session id stored on a row, or empty. Lets a rewrite carry the
# field forward without threading it through every caller's arg list —
# an arity change on the shared helpers is the failure mode that
# silently breaks a running watcher mid-source-set.
_over_limit_row_session() {
    local row
    row=$(_over_limit_load "$1" 2>/dev/null) || { printf ''; return 0; }
    awk -F'\t' 'NR==1 {print $9}' <<<"$row"
}

# Exit 0 when `$1` names a timezone the C library can actually resolve.
#
# WHY THIS EXISTS. An invalid TZ string does NOT make `date` fail. glibc
# resolves the time in UTC and exits 0, so the parser's only guard — the
# epoch being numeric — passes, and a confidently wrong deadline is
# stored with no error and no fallback.
#
# Measured on 2026-09-10 (jacob-greene/nexus#79). A scan-window row
# carried the closing quote of the source line it came from, so the
# extracted token was `3am_America/Los_Angeles"` rather than
# `3am_America/Los_Angeles`. The zone was dropped, 3am resolved in UTC,
# and the deadline rolled to the next occurrence:
#
#   | Token fed to the parser     | Hold from latch |
#   |-----------------------------|-----------------|
#   | `3am_America/Los_Angeles`   | 3.75 h          |
#   | `3am_America/Los_Angeles"`  | 20.75 h         |
#
# Neither the 25 h MAX_HOLD ceiling nor the 27 h stamp TTL clamps
# 20.75 h, so nothing downstream caught it. The guard has to be here.
#
# Two checks, in order. The charset check rejects the stray punctuation
# that caused the incident. The tzdata lookup rejects a syntactically
# clean name that does not exist — glibc treats `PDT` or
# `America/Nowhere` the same way it treated the quoted token, as UTC.
# When the host has no tzdata at all, the charset check is all we can
# offer, so we accept and let the caller proceed.
_over_limit_tz_resolves() {
    local tz="$1" dir
    [[ -n "$tz" ]] || return 1
    [[ "$tz" =~ ^[A-Za-z0-9_+/.-]+$ ]] || return 1
    [[ "$tz" != *..* ]] || return 1
    dir="${TZDIR:-/usr/share/zoneinfo}"
    [[ -d "$dir" ]] || return 0
    [[ -f "$dir/$tz" ]]
}

# Convert a reset_at token to a unix epoch. See header for shape rules.
# Always prints an integer epoch; never fails the pipeline.
_over_limit_reset_at_to_epoch() {
    local token="$1" now="${2:-$(date +%s)}"
    local fallback=$(( now + 21600 ))  # 6h safety net
    [[ -n "$token" && "$token" != "unknown" ]] || { printf '%d' "$fallback"; return 0; }
    local time_part tz_part epoch=""
    if [[ "$token" == *_* ]]; then
        time_part="${token%%_*}"
        tz_part="${token#*_}"
    else
        time_part="$token"
        tz_part=""
    fi
    # GNU date is forgiving with phrases like "3am" / "11pm" / "midnight".
    # Wrap the TZ in a subshell env-prefix when present so we don't bleed
    # TZ into the surrounding process.
    if [[ -n "$tz_part" ]]; then
        # An unresolvable zone falls to the 6h net rather than to a
        # silent UTC resolution. A blind 6h hold is recoverable; a
        # confident 20.75h one is not.
        if ! _over_limit_tz_resolves "$tz_part"; then
            "$_OVER_LIMIT_LOG_FN" \
                "over-limit: reset_at token '${token}' names an unresolvable timezone '${tz_part}'; falling back to the blind 6h deadline"
            printf '%d' "$fallback"
            return 0
        fi
        epoch=$(TZ="$tz_part" date -d "$time_part today" +%s 2>/dev/null)
    else
        epoch=$(date -d "$time_part today" +%s 2>/dev/null)
    fi
    [[ "$epoch" =~ ^[0-9]+$ ]] || { printf '%d' "$fallback"; return 0; }
    # If today's target has already passed, the next reset is tomorrow.
    if (( epoch <= now )); then
        epoch=$(( epoch + 86400 ))
    fi
    printf '%d' "$epoch"
}

# Read a row by key. Empty stdout when row absent. Returns 0 on hit
# (truthy use: `row=$(_over_limit_load k); [[ -n $row ]]`).
_over_limit_load() {
    local key="$1" path
    path=$(_over_limit_state_path) || return 1
    [[ -f "$path" ]] || return 1
    awk -F'\t' -v k="$key" '$1 == k { print; found=1; exit } END { exit !found }' "$path"
}

_over_limit_keys() {
    local path
    path=$(_over_limit_state_path) || return 1
    [[ -f "$path" ]] || return 0
    awk -F'\t' 'NF>=1 && $1 != "" { print $1 }' "$path"
}

# Shared staleness rule for a stamped hold. Exit 0 when the hold is
# EXPIRED and must no longer suppress anything. Two independent bounds:
#
#   (a) absolute ceiling  — now - first_seen  > MAX_HOLD  (default 25h)
#   (b) deadline + grace  — now > reset_epoch + STALE_GRACE (default 30m)
#
# (b) is the bound the pause predicate was missing (issue #500): the
# predicate tested only that a row EXISTED, so a row whose own stored
# deadline had passed hours earlier still suppressed every emit. A
# malformed or non-numeric field is treated as "not expired by that
# bound" — the other bound still applies, and the wake loop's fail-open
# remains the terminal backstop.
# Total seconds a wake sequence can legitimately occupy past the stored
# deadline: the wake margin plus every backoff interval that actually
# elapses. _over_limit_bump_or_failopen fails open when the NEXT attempt
# count reaches max_attempts, so only max_attempts-1 intervals run. The
# n-th elapsed interval is `initial << (n-1)`, capped at `cap`.
_over_limit_wake_sequence_seconds() {
    local margin="${MONITOR_OVER_LIMIT_WAKE_MARGIN_SECONDS:-300}"
    local initial="${MONITOR_OVER_LIMIT_INITIAL_BACKOFF_SECONDS:-60}"
    local cap="${MONITOR_OVER_LIMIT_MAX_BACKOFF_SECONDS:-300}"
    local max_attempts="${MONITOR_OVER_LIMIT_MAX_ATTEMPTS:-4}"
    [[ "$margin"       =~ ^[0-9]+$ ]] || margin=300
    [[ "$initial"      =~ ^[0-9]+$ ]] || initial=60
    [[ "$cap"          =~ ^[0-9]+$ ]] || cap=300
    [[ "$max_attempts" =~ ^[0-9]+$ ]] || max_attempts=4
    local total="$margin" n shift_n delay
    for (( n = 1; n < max_attempts; n++ )); do
        shift_n=$(( n - 1 ))
        (( shift_n > 16 )) && shift_n=16
        delay=$(( initial << shift_n ))
        (( delay > cap )) && delay=$cap
        total=$(( total + delay ))
    done
    printf '%d' "$total"
}

# Default stale grace: never shorter than the wake sequence it must not
# cut short, and never below the 1800s floor the module shipped with.
_over_limit_grace_default() {
    local seq floor=1800
    seq=$(_over_limit_wake_sequence_seconds)
    (( seq > floor )) && floor="$seq"
    printf '%d' "$floor"
}

_over_limit_hold_expired() {
    local first_seen="$1" reset_epoch="$2" now="$3"
    local max_hold="${MONITOR_OVER_LIMIT_MAX_HOLD_SECONDS:-90000}"
    [[ "$max_hold" =~ ^[0-9]+$ ]] || max_hold=90000
    local grace="${MONITOR_OVER_LIMIT_STALE_GRACE_SECONDS:-}"
    [[ "$grace" =~ ^[0-9]+$ ]] || grace=$(_over_limit_grace_default)
    if [[ "$first_seen" =~ ^[0-9]+$ ]] && (( now - first_seen > max_hold )); then
        return 0
    fi
    if [[ "$reset_epoch" =~ ^[0-9]+$ ]] && (( now > reset_epoch + grace )); then
        return 0
    fi
    return 1
}

# Exit 0 when the orchestrator is held. A row that exists but is EXPIRED
# by _over_limit_hold_expired does NOT hold the gate: the wake loop is
# the mechanism that clears such a row, and this predicate must not
# depend on the wake loop having run. On 2026-09-02 that dependency
# suppressed 889 emits over 6h36m while the pane itself probed
# `state=busy active=1`.
_over_limit_orchestrator_paused() {
    local path row now window role reset_epoch first_seen session
    path=$(_over_limit_state_path) || return 1
    [[ -f "$path" ]] || return 1
    row=$(awk -F'\t' '$1 == "_orchestrator" { print; found=1; exit } END { exit !found }' "$path") \
        || return 1
    IFS=$'\t' read -r _ window role _ reset_epoch first_seen _ _ session <<<"$row"
    now=$(date +%s)
    _over_limit_hold_expired "$first_seen" "$reset_epoch" "$now" && return 1
    # A row belonging to a session that no longer occupies the pane
    # holds nothing (issue #161). The wake loop is what DROPS such a
    # row, and this predicate must not depend on the wake loop having
    # run — the wake is not due until reset_epoch + margin, while a
    # rotation inside a live hold closes this gate immediately. Same
    # independence argument as the staleness bound above.
    _over_limit_session_rotated "$window" "$role" "$session" && return 1
    # A row the orchestrator's own action-log writes refute holds
    # nothing, and is dropped (jacob-greene/nexus#214). Same
    # independence argument: do not wait for the wake loop.
    if _over_limit_orchestrator_wrote_since "$window" "$first_seen"; then
        "$_OVER_LIMIT_LOG_FN" \
            "over-limit: dropped the _orchestrator row — '${window}' wrote the action log after first_seen=${first_seen}, so it is not suspended"
        _over_limit_drop "_orchestrator" "$window"
        return 1
    fi
    return 0
}

# Exit 0 when the action log holds a row WRITTEN FROM tmux window `$1`
# with a timestamp after epoch `$2`. `ng log-action` stamps the
# caller's window as `writer-window`. A suspended agent makes no tool
# calls, so such a row disproves an over-limit row for that window.
#
# Measured on 2026-09-22 (jacob-greene/nexus#214). A false
# `_orchestrator` row held 57 emits across 53 minutes. Inside that
# hold the orchestrator wrote `ratelimit-resume-ack`, `window-close`
# and `rotate-session` events. The log disproved the row; nothing read
# it.
#
# Every doubt keeps the hold: no jq, no log, no stamped row, a
# malformed line, or a `watcher` row (the watcher is not the
# orchestrator, whatever pane it was launched from). A `paste-followup`
# into the row's own window is ignored too: the orchestrator never
# pastes into itself, so that row comes from automation, such as a
# detached timer started in its pane, which inherits its TMUX_PANE
# (skeptic finding on jacob-greene/nexus#247). Only the tail of
# the log is read, so the cost stays flat as the log grows.
_over_limit_orchestrator_wrote_since() {
    local window="$1" since="$2" log name ts epoch
    [[ -n "$window" && "$since" =~ ^[0-9]+$ ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    log="${ACTION_LOG:-}"
    if [[ -z "$log" ]]; then
        log="$(_over_limit_state_dir)/action-log.jsonl" || return 1
    fi
    [[ -f "$log" ]] || return 1
    # The row stores the watcher's target, which may be
    # `session:window`; ng stamps the bare window name.
    name="${window##*:}"
    ts=$(tail -n 2000 "$log" 2>/dev/null \
        | jq -rR --arg w "$name" '
            fromjson? | select(type == "object")
            | select(."writer-window" == $w and .agent != "watcher")
            | select((.event == "paste-followup"
                      and ((.window // "") | split(":") | last) == $w) | not)
            | .ts // empty' 2>/dev/null \
        | tail -n 1)
    [[ -n "$ts" ]] || return 1
    epoch=$(date -d "$ts" +%s 2>/dev/null) || return 1
    [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
    (( epoch > since ))
}

# Exit 0 when the paste gate must deliver `$1` despite an orchestrator
# hold: the emit body carries an eligible GitHub comment (an operator
# comment). Called only while the hold is active. Delaying operator
# input has no upside, and a false hold made it wait 53 minutes on
# 2026-09-22 (jacob-greene/nexus#214).
_over_limit_hold_overridden() {
    local body_file="$1"
    [[ -f "$body_file" ]] || return 1
    awk '
        /^--- eligible github comments ---$/ { sec = 1; next }
        /^--- /                              { sec = 0 }
        sec && /id=[0-9]+/                   { found = 1; exit }
        END { exit !found }
    ' "$body_file" || return 1
    "$_OVER_LIMIT_LOG_FN" \
        "over-limit: hold overridden — emit carries an operator comment"
    return 0
}

# Atomic rewrite: read all rows, replace any with matching key, append
# the new row, rename into place.
# `session` ($9) is optional: an omitted value writes an empty ninth
# field, which reads back as "session unknown" and skips the identity
# test. Optional rather than required so an in-memory caller from an
# older source set still writes a well-formed row.
_over_limit_write_row() {
    local key="$1" window="$2" role="$3" token="$4"
    local reset_epoch="$5" first_seen="$6" next_attempt="$7" attempts="$8"
    local session="${9:-}"
    local path tmp dir
    path=$(_over_limit_state_path) || return 1
    dir=$(dirname "$path")
    mkdir -p "$dir" 2>/dev/null || true
    tmp=$(mktemp "${path}.XXXXXX")
    if [[ -f "$path" ]]; then
        awk -F'\t' -v k="$key" '$1 != k' "$path" > "$tmp"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$key" "$window" "$role" "$token" \
        "$reset_epoch" "$first_seen" "$next_attempt" "$attempts" \
        "$session" \
        >> "$tmp"
    mv "$tmp" "$path"
}

_over_limit_record() {
    local key_raw="$1" window="$2" role="$3" token="$4"
    [[ -n "$key_raw" && -n "$window" && -n "$role" ]] || return 1
    local key
    key=$(_over_limit_sanitize_key "$key_raw")
    local now reset_epoch wake_margin first_seen attempts session
    now=$(date +%s)
    reset_epoch=$(_over_limit_reset_at_to_epoch "$token" "$now")
    wake_margin="${MONITOR_OVER_LIMIT_WAKE_MARGIN_SECONDS:-300}"
    [[ "$wake_margin" =~ ^[0-9]+$ ]] || wake_margin=300
    first_seen=$now
    attempts=0
    # The session that owns this suspension (issue #161). Resolved on
    # every refresh, not just on insert: a refresh re-reads a pane that
    # STILL renders over-limit, so the freshest answer is the right one.
    # An unresolvable id falls back to whatever the row already carried,
    # so a transient read failure never erases a known identity.
    session=$(_over_limit_resolve_session "$window" "$role")
    local existing
    if existing=$(_over_limit_load "$key"); then
        local existing_token existing_reset existing_first existing_attempts existing_session
        IFS=$'\t' read -r _ _ _ existing_token existing_reset existing_first _ existing_attempts existing_session \
            <<<"$existing"
        [[ "$existing_first" =~ ^[0-9]+$ ]] && first_seen="$existing_first"
        [[ "$existing_attempts" =~ ^[0-9]+$ ]] && attempts="$existing_attempts"
        [[ -n "$session" ]] || session="$existing_session"
        # DEADLINE FREEZE (issue #500). A reset_at token is a bare
        # wall-clock string with no date ("5:30pm_America/Los_Angeles").
        # _over_limit_reset_at_to_epoch resolves it against TODAY and
        # adds 24h when that instant has already passed. So recomputing
        # it on every 60s refresh moved the deadline — and next_attempt
        # with it — one day further out the moment the wall-clock time
        # passed. The wake never came due, the attempt counter never
        # advanced, and the hold latched. Measured on 2026-09-02: a
        # reset_epoch 19.0h in the future on a row whose first_seen was
        # 6.6h old. Keep the epoch computed at FIRST sight; recompute
        # only when the renderer reports a genuinely different token.
        if [[ "$existing_token" == "$token" && "$existing_reset" =~ ^[0-9]+$ ]]; then
            reset_epoch="$existing_reset"
        fi
    elif [[ "$key" == "_orchestrator" ]]; then
        # Fresh orchestrator hold (no prior row) → start the off-time log
        # so it describes THIS incident from the moment emits begin to be
        # held. Refreshes of an existing hold leave it untouched.
        _over_limit_held_log_start "$now"
    fi
    # Hard upper bound on the deadline. A token change is the one path
    # that still recomputes reset_epoch, so clamp the result to the
    # absolute ceiling: no stored deadline may sit beyond
    # first_seen + MAX_HOLD, which guarantees the wake comes due inside
    # the ceiling instead of being pushed past it.
    local max_hold="${MONITOR_OVER_LIMIT_MAX_HOLD_SECONDS:-90000}"
    [[ "$max_hold" =~ ^[0-9]+$ ]] || max_hold=90000
    (( reset_epoch <= first_seen + max_hold )) || reset_epoch=$(( first_seen + max_hold ))
    local next_attempt=$(( reset_epoch + wake_margin ))
    # Don't push next_attempt into the past if we've been sitting on a
    # stamp longer than the reset window suggested. Lower bound is now.
    (( next_attempt > now )) || next_attempt=$(( now + wake_margin ))
    _over_limit_write_row "$key" "$window" "$role" "$token" \
        "$reset_epoch" "$first_seen" "$next_attempt" "$attempts" "$session"
}

_over_limit_drop() {
    local key_raw="$1" window="${2:-}"
    [[ -n "$key_raw" ]] || return 1
    local key path tmp row
    key=$(_over_limit_sanitize_key "$key_raw")
    path=$(_over_limit_state_path) || return 1
    # Retire the JSON stamp alongside the row. The window comes from the
    # row itself unless the caller named one, because the key is NOT the
    # window for an orchestrator row (`_orchestrator` is a role constant).
    # This runs BEFORE the row rewrite — the row is where the window name
    # lives, so reading it afterwards would read nothing.
    if [[ -z "$window" ]]; then
        row=$(_over_limit_load "$key" 2>/dev/null) || row=""
        [[ -n "$row" ]] && window=$(awk -F'\t' 'NR==1 {print $2}' <<<"$row")
    fi
    _over_limit_retire_stamp "$window"
    [[ -f "$path" ]] || return 0
    tmp=$(mktemp "${path}.XXXXXX")
    awk -F'\t' -v k="$key" '$1 != k' "$path" > "$tmp"
    if [[ -s "$tmp" ]]; then
        mv "$tmp" "$path"
    else
        # Empty result — drop the file entirely so callers can use
        # `[[ -f path ]]` as a "any rows?" probe.
        rm -f "$path"
        rm -f "$tmp"
    fi
}

# Probe one pane via pane-state.sh; emit `state reset_at` on stdout
# (space-separated). Empty stdout on resolver failure.
_over_limit_probe_pane() {
    local window_arg="$1"
    local pane_state_script
    if [[ -n "${NEXUS_ROOT:-}" && -x "$NEXUS_ROOT/monitor/pane-state.sh" ]]; then
        pane_state_script="$NEXUS_ROOT/monitor/pane-state.sh"
    elif [[ -x "$(dirname "${BASH_SOURCE[0]}")/../pane-state.sh" ]]; then
        pane_state_script=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/pane-state.sh
    else
        return 0
    fi
    local hb_args=() line state reset_at
    if [[ -n "${MONITOR_HEARTBEAT_STALENESS_SECONDS:-}" ]] \
        && [[ "$MONITOR_HEARTBEAT_STALENESS_SECONDS" =~ ^[0-9]+$ ]]; then
        hb_args+=(--heartbeat-staleness "$MONITOR_HEARTBEAT_STALENESS_SECONDS")
    fi
    line=$("$pane_state_script" "${hb_args[@]}" "$window_arg" 2>/dev/null) || return 0
    state=$(printf '%s' "$line" | sed -n 's/.*state=\([a-z-]*\).*/\1/p')
    reset_at=$(printf '%s' "$line" | sed -n 's/.*reset_at=\([^ ]*\).*/\1/p')
    [[ -n "$state" ]] || return 0
    printf '%s %s' "$state" "${reset_at:-unknown}"
}

# Scan the orchestrator pane + every worker pane. Stamp any returning
# state=over-limit. Reuses _idle_list_worker_windows from
# _idle_probe.sh for the worker enumeration so the reserved-name
# filter (target / cockpit `services` / `watcher` / `claude` /
# `orchestrator` / `monitor` + registry services) stays in one place.
_over_limit_scan_panes() {
    local target="${1:?target window required}"
    local probe state reset_at
    # Orchestrator pane: name-targeted lookup. tmux's send-keys et al.
    # accept the window NAME, so pane-state.sh — which expects an
    # index or `session:window` — needs the index resolved first.
    local orch_index
    orch_index=$(_over_limit_resolve_window_index "$target")
    if [[ -n "$orch_index" ]]; then
        probe=$(_over_limit_probe_pane "$orch_index")
        if [[ -n "$probe" ]]; then
            read -r state reset_at <<<"$probe"
            if [[ "$state" == "over-limit" ]]; then
                _over_limit_record "_orchestrator" "$target" \
                    "orchestrator" "$reset_at"
            fi
        fi
    fi
    # Workers: only when _idle_probe.sh is sourced (it provides the
    # reserved-name filter). If the lister isn't available, we
    # silently skip worker stamps — orchestrator stamps still work.
    if declare -F _idle_list_worker_windows >/dev/null 2>&1; then
        local name activity_epoch window_index
        while IFS=$'\t' read -r name activity_epoch window_index; do
            [[ -n "$name" ]] || continue
            local probe_target="${window_index:-$name}"
            probe=$(_over_limit_probe_pane "$probe_target")
            [[ -n "$probe" ]] || continue
            read -r state reset_at <<<"$probe"
            if [[ "$state" == "over-limit" ]]; then
                _over_limit_record "$name" "$name" "worker" "$reset_at"
            fi
        done < <(_idle_list_worker_windows)
    fi
}

# Resolve a tmux window name to its index (for pane-state.sh).
# Empty stdout when tmux is missing or the window doesn't exist.
_over_limit_resolve_window_index() {
    local name="$1"
    command -v tmux >/dev/null 2>&1 || return 0
    tmux list-windows -F '#{window_name}|#{window_index}' 2>/dev/null \
        | awk -F'|' -v n="$name" '$1 == n { print $2; exit }'
}

# Build the SPECIAL first flushed emit that lands in the orchestrator's
# input box when the watcher detects resumption. Per the operator ask
# (your-nexus#275) it explains, in order: (a) what happened — the pane
# was over-limit and the watcher HELD its emits rather than piling them
# into a frozen pane; (b) the state now — limit reset, back online, this
# is the first emit since; (c) where to find a log of the off-time (the
# consolidated held-emit log + the per-emit diff archives). Normal
# state-change emits resume after this one. Arguments:
#   $1  reset_at token (display only)
#   $2  duration seconds (display only — formatted to Hh:MMm:SSs)
#   $3  optional: comma-separated list of currently-stamped worker windows
#   $4  optional: first_seen epoch (the hold start T0); when present the
#       brief prints the explicit T0→reset window
_over_limit_compose_resume_brief() {
    local token="$1" duration="$2" workers="$3" first_seen="${4:-}"
    # Pretty-print the token. The first `_` separates the time from
    # the tz; subsequent `_` chars inside the tz (e.g.
    # `America/Los_Angeles`) MUST be preserved. So we split on
    # first `_` only.
    local pretty
    if [[ "$token" == *_* ]]; then
        pretty="${token%%_*} (${token#*_})"
    else
        pretty="$token"
    fi
    local d_h=$(( duration / 3600 ))
    local d_m=$(( (duration % 3600) / 60 ))
    local d_s=$(( duration % 60 ))
    local pretty_dur
    pretty_dur=$(printf '%dh %02dm %02ds' "$d_h" "$d_m" "$d_s")
    local t0_pretty=""
    if [[ "$first_seen" =~ ^[0-9]+$ ]]; then
        t0_pretty=$(date -d "@$first_seen" -Is 2>/dev/null || printf '%s' "$first_seen")
    fi
    local held_log
    held_log=$(_over_limit_held_log_path)
    {
        printf '=== WATCHER: USAGE-LIMIT RECOVERY (read first) ===\n'
        printf '\n'
        printf 'WHAT HAPPENED: this session hit its usage limit and could not\n'
        printf 'complete turns. The watcher detected the over-limit status and HELD\n'
        printf 'its emits (state-change and eligible-comment pastes) instead of\n'
        printf 'piling them into a frozen pane.\n'
        if [[ -n "$t0_pretty" ]]; then
            printf 'The hold ran from %s until the limit reset (%s) — %s.\n' \
                "$t0_pretty" "$pretty" "$pretty_dur"
        else
            printf 'The hold lasted %s (limit reset: %s).\n' "$pretty_dur" "$pretty"
        fi
        printf '\n'
        printf 'STATE NOW: the limit has reset and you are back online. This is the\n'
        printf 'FIRST emit since recovery; normal state-change emits resume after it.\n'
        if [[ -n "$workers" ]]; then
            printf 'Workers still queued for wake: %s (the watcher pastes a resume\n' "$workers"
            printf 'directive into each as it transitions out).\n'
        else
            printf 'No workers were suspended in this window.\n'
        fi
        printf '\n'
        printf 'LOG OF THE OFF-TIME: the emits held while you were inert are recorded\n'
        printf 'at %s\n' "$held_log"
        printf '(one line per held emit); each full body is archived under\n'
        printf 'monitor/.state/diffs/, and current canonical state is in\n'
        printf 'monitor/.state/last-snapshot.txt. Review the held log to see what you\n'
        printf 'missed, then proceed with bootstrap.sh as on any resumption.\n'
    }
}

# Build the worker-side wake brief. Workers carry their own
# conversation context; a terse "resume" suffices.
_over_limit_compose_worker_brief() {
    local token="$1" pretty
    # Same first-underscore-only split as the orchestrator brief.
    if [[ "$token" == *_* ]]; then
        pretty="${token%%_*} (${token#*_})"
    else
        pretty="$token"
    fi
    {
        printf 'Watcher resume: weekly Opus limit reset (%s). You can continue the work you had in flight before suspension.\n' "$pretty"
    }
}

# Format human-readable list of currently-stamped worker windows for
# the orchestrator brief. Empty stdout when no worker rows exist.
_over_limit_worker_summary() {
    local path
    path=$(_over_limit_state_path) || return 1
    [[ -f "$path" ]] || return 0
    awk -F'\t' '$3 == "worker" { print $2 }' "$path" \
        | sort -u \
        | paste -sd, -
}

# Fail-open terminal: compose the appropriate brief, paste it (best
# effort — the point is to break the hold, so a paste failure must not
# keep the row alive), and DROP the row so the emit gate reopens. Used
# both when a genuinely-over-limit pane exhausts its wake attempts and
# when an unrecognised pane state must not be allowed to hold the gate
# forever. Orchestrator gets the special resume brief (with T0); workers
# get the terse brief + a machine-input ledger stamp (stamp-before-paste,
# #293).
_over_limit_failopen() {
    local key="$1" window="$2" role="$3" token="$4" first_seen="$5" now="$6"
    local duration=$(( now - first_seen ))
    (( duration >= 0 )) || duration=0
    local body
    body=$(mktemp)
    if [[ "$role" == "orchestrator" ]]; then
        _over_limit_compose_resume_brief \
            "$token" "$duration" "$(_over_limit_worker_summary)" "$first_seen" > "$body"
    else
        _over_limit_compose_worker_brief "$token" > "$body"
        _machine_input_stamp "$window" "over-limit-wake"
    fi
    "$_OVER_LIMIT_PASTE_FN" "$window" "$body" || true
    rm -f "$body"
    _over_limit_drop "$key" "$window"
}

# "Still suspended" step: increment attempts, and at MAX_ATTEMPTS FAIL
# OPEN (paste + drop) instead of backing off forever. This is the
# anti-latch guarantee — EVERY non-resumption branch routes through here
# so no pane state can suppress emits indefinitely. `state_label` is for
# the log line only. Returns 0.
_over_limit_bump_or_failopen() {
    local key="$1" window="$2" role="$3" token="$4" reset_epoch="$5" \
          first_seen="$6" attempts="$7" now="$8" state_label="$9"
    local new_attempts=$(( attempts + 1 ))
    local max_attempts="${MONITOR_OVER_LIMIT_MAX_ATTEMPTS:-4}"
    [[ "$max_attempts" =~ ^[0-9]+$ ]] || max_attempts=4
    if (( new_attempts >= max_attempts )); then
        # A bare drop here would be a latch: the next _over_limit_scan_panes
        # re-stamps the still-suspended-reading pane with a FRESH reset
        # horizon, so "drop and wait" silently re-arms the suppression
        # forever (the pane never changes precisely BECAUSE we stopped
        # pasting). The wake paste is the probe that breaks the cycle — if
        # the limit genuinely reset the pasted brief lands and the pane
        # recovers; if it is truly still limited, the turn fails, the
        # StopFailure hook re-stamps with the CURRENT reset time, and the
        # next hold starts from accurate data. Cost is one paste; a
        # wrongly-held channel hangs the whole nexus (2026-07-14, 63 emits
        # into a frozen orchestrator).
        "$_OVER_LIMIT_LOG_FN" \
            "over-limit: max wake attempts (${max_attempts}) reached for '${window}' (key=${key}, state=${state_label}); failing OPEN — pasting wake brief and dropping stamp"
        _over_limit_failopen "$key" "$window" "$role" "$token" "$first_seen" "$now"
        return 0
    fi
    _over_limit_apply_backoff "$key" "$window" "$role" "$token" \
        "$reset_epoch" "$first_seen" "$new_attempts" "$now"
    "$_OVER_LIMIT_LOG_FN" \
        "over-limit: '${window}' still suspended (state=${state_label}, attempt ${new_attempts}/${max_attempts}); next probe at $(date -d "@$(_over_limit_load_next_attempt "$key")" -Is 2>/dev/null || echo '?')"
    return 0
}

# Per-row wake decision. Args: tab-row from the state file. Mutates
# state (drops row, updates attempts/next_attempt) and pastes via the
# injected _OVER_LIMIT_PASTE_FN.
_over_limit_evaluate_row() {
    local row="$1" now="$2"
    local key window role token reset_epoch first_seen next_attempt attempts session
    IFS=$'\t' read -r key window role token reset_epoch first_seen next_attempt attempts session \
        <<<"$row"
    [[ -n "$key" ]] || return 0

    # ABSOLUTE anti-latch ceiling — the belt over every per-state
    # suspenders. No hold may outlive first_seen + MAX_HOLD regardless of
    # which branch it takes. This closes the ONE path the per-state
    # fail-opens don't: a persistently-FAILING pane-state probe (empty
    # output — not any pane state) backs off without consuming an attempt,
    # so on a broken pane-state.sh it would retry every 60s forever with
    # the gate closed (skeptic round-2 residual, PR #526). It also
    # backstops any future branch that forgets to bound itself. The
    # longest legitimate reset horizon is 24h ("resets <clock-time>"); the
    # default ceiling adds an hour of margin. A negative delta (bogus
    # future first_seen) never trips it.
    #
    # IT MUST BE EVALUATED BEFORE THE DUE-GATE (issue #500). It used to
    # sit below `(( now >= next_attempt )) || return 0` — inside the very
    # wake it exists to protect. next_attempt is derived from
    # reset_epoch, so when reset_epoch was the corrupted value the wake
    # never arrived and the ceiling was never reached: no ceiling line
    # was logged between 2026-08-26 and the 2026-09-02 incident. A
    # backstop gated on the value it backstops is not a backstop. The
    # cost of running it first is one integer compare per row per tick.
    local max_hold="${MONITOR_OVER_LIMIT_MAX_HOLD_SECONDS:-90000}"  # 25h
    [[ "$max_hold" =~ ^[0-9]+$ ]] || max_hold=90000
    if [[ "$first_seen" =~ ^[0-9]+$ ]] && (( now - first_seen > max_hold )); then
        "$_OVER_LIMIT_LOG_FN" \
            "over-limit: '${window}' (key=${key}) hold exceeded absolute ceiling (${max_hold}s since first_seen); failing OPEN"
        _over_limit_failopen "$key" "$window" "$role" "$token" "$first_seen" "$now"
        return 0
    fi

    # SESSION IDENTITY — the pane may keep its name across a change of
    # occupant (issue #161). A context rotation cold-spawns a new
    # orchestrator session into a window of the SAME name, so the name
    # lookup below still resolves, the healthy new session probes
    # `idle`, and the resumption branch pastes IT the predecessor's
    # recovery brief. Drop the row instead, with NO paste: the brief
    # describes an outage this session never had, and the hold it
    # represents belongs to a session that is gone.
    #
    # LIKE THE CEILING ABOVE, THIS RUNS BEFORE THE DUE-GATE. A rotation
    # inside a live hold is the damaging case: the pause predicate reads
    # the row on every cycle while the wake is not due until
    # reset_epoch + margin, so a check behind the due-gate would leave a
    # healthy session suppressed for up to the whole remaining hold.
    if _over_limit_session_rotated "$window" "$role" "$session"; then
        "$_OVER_LIMIT_LOG_FN" \
            "over-limit: '${window}' (key=${key}) was stamped for session ${session}, which no longer occupies the pane; the session was replaced — dropping stamp without a paste"
        _over_limit_drop "$key" "$window"
        return 0
    fi

    # Not due yet — leave the row alone. `next_attempt` is guarded the
    # same way `first_seen` is above: bash arithmetic evaluates array
    # subscripts, so a non-numeric field is a code path, not a syntax
    # error (skeptic finding, PR #116). A malformed field reads as DUE,
    # which routes the row through the probe and the bounded state
    # machine rather than parking it forever on an unusable schedule.
    if [[ ! "$next_attempt" =~ ^[0-9]+$ ]]; then
        "$_OVER_LIMIT_LOG_FN" \
            "over-limit: '${window}' (key=${key}) has a malformed next_attempt; treating the row as due"
    elif (( now < next_attempt )); then
        return 0
    fi

    local probe_target
    if [[ "$role" == "orchestrator" ]]; then
        probe_target=$(_over_limit_resolve_window_index "$window")
    else
        probe_target=$(_over_limit_resolve_window_index "$window")
    fi
    if [[ -z "$probe_target" ]]; then
        "$_OVER_LIMIT_LOG_FN" \
            "over-limit: window '${window}' (key=${key}) absent at wake; dropping stamp"
        # Pass the window explicitly. This is the path a RETIRED worker
        # window takes, and its JSON stamp is exactly the one a later
        # window of the same name would re-latch off (issue #161).
        _over_limit_drop "$key" "$window"
        return 0
    fi

    local probe state reset_at
    probe=$(_over_limit_probe_pane "$probe_target")
    if [[ -z "$probe" ]]; then
        "$_OVER_LIMIT_LOG_FN" \
            "over-limit: pane-state probe failed for '${window}' (key=${key}); will retry"
        # Apply backoff so we don't busy-loop on a flaky probe.
        _over_limit_apply_backoff "$key" "$window" "$role" "$token" \
            "$reset_epoch" "$first_seen" "$attempts" "$now"
        return 0
    fi
    read -r state reset_at <<<"$probe"

    case "$state" in
        over-limit)
            # Genuinely still suspended — back off, and fail OPEN at the
            # attempt cap rather than latch.
            _over_limit_bump_or_failopen "$key" "$window" "$role" "$token" \
                "$reset_epoch" "$first_seen" "$attempts" "$now" "over-limit"
            ;;
        absent|blocked)
            "$_OVER_LIMIT_LOG_FN" \
                "over-limit: '${window}' (key=${key}) reads ${state}; pane lost during suspension — dropping stamp"
            _over_limit_drop "$key" "$window"
            ;;
        idle|autosuggest-only|empty|busy|user-typing|working-background|working-self-paced|idle-orphan-async)
            # Resumption. ALL of these mean the pane is alive and
            # servicing turns again — the limit has lifted. The three
            # refined-idle states (working-background, working-self-paced,
            # idle-orphan-async; issue #183) are refinements of `idle`,
            # NOT a distinct suspension: an over-limit orchestrator that
            # recovers on its own (a standing Monitor-handle self-wake or
            # an operator prompt, both routine) and then idles under a
            # `· N monitor ·` footer probes as working-background every
            # cycle. Omitting them here left the row in the `*)` branch,
            # which backed off forever with no cap and latched the emit
            # gate closed indefinitely (skeptic finding, PR #526 round 1).
            # Paste the appropriate brief and drop the stamp. We compute
            # duration from first_seen so it reflects total inertness, not
            # just the last retry leg.
            local duration=$(( now - first_seen ))
            (( duration >= 0 )) || duration=0
            local body
            body=$(mktemp)
            if [[ "$role" == "orchestrator" ]]; then
                local workers
                workers=$(_over_limit_worker_summary)
                _over_limit_compose_resume_brief \
                    "$token" "$duration" "$workers" "$first_seen" > "$body"
            else
                _over_limit_compose_worker_brief "$token" > "$body"
                # Stamp the machine-input ledger BEFORE the worker wake
                # paste (stamp-before-paste ordering). This is a
                # watcher-initiated wake into a *worker* pane, so the
                # resulting UserPromptSubmit must be attributed to the
                # machine, not the operator — an unstamped wake leaves
                # machine_epoch stale and falsely marks the window
                # operator-engaged, holding retire-preflight at safe=0
                # until staleness (#293, gap row 6). Orchestrator wakes
                # are NOT stamped: the orchestrator window is not
                # retire-gated (matches the unstamped orchestrator-pane
                # paths, inventory rows 8/9).
                _machine_input_stamp "$window" "over-limit-wake"
            fi
            if "$_OVER_LIMIT_PASTE_FN" "$window" "$body"; then
                "$_OVER_LIMIT_LOG_FN" \
                    "over-limit: '${window}' resumed (suspended ${duration}s); resume brief pasted"
                _over_limit_drop "$key" "$window"
            else
                "$_OVER_LIMIT_LOG_FN" \
                    "over-limit: '${window}' transitioned out but paste failed; will retry next cycle"
                # Paste failed — re-attempt next cycle without
                # consuming an attempt slot (the suspension is gone;
                # the failure is in the paste path).
                _over_limit_apply_backoff "$key" "$window" "$role" "$token" \
                    "$reset_epoch" "$first_seen" "$attempts" "$now"
            fi
            rm -f "$body"
            ;;
        *)
            # Unrecognised pane state — a future pane-state.sh could add
            # one. Treat conservatively as still-suspended, BUT route
            # through the bounded step so even an unknown state cannot
            # back off forever: it hits the same MAX_ATTEMPTS fail-open as
            # `over-limit`. This is the belt-and-suspenders half of the
            # anti-latch guarantee (the known refined-idle states are
            # handled as resumption above; this catches anything new).
            _over_limit_bump_or_failopen "$key" "$window" "$role" "$token" \
                "$reset_epoch" "$first_seen" "$attempts" "$now" "unexpected:${state}"
            ;;
    esac
}

# Compute the next backoff and rewrite the row. Exponential: 60s →
# 120s → 240s → cap at 300s. Initial backoff and cap are configurable
# via env knobs.
_over_limit_apply_backoff() {
    local key="$1" window="$2" role="$3" token="$4"
    local reset_epoch="$5" first_seen="$6" attempts="$7" now="$8"
    local initial="${MONITOR_OVER_LIMIT_INITIAL_BACKOFF_SECONDS:-60}"
    local cap="${MONITOR_OVER_LIMIT_MAX_BACKOFF_SECONDS:-300}"
    [[ "$initial" =~ ^[0-9]+$ ]] || initial=60
    [[ "$cap"     =~ ^[0-9]+$ ]] || cap=300
    # attempts here is the *resulting* attempt count for the row; the
    # first retry uses `initial`, the second uses `2*initial`, etc.
    local shift_n=$(( attempts > 0 ? attempts - 1 : 0 ))
    (( shift_n > 16 )) && shift_n=16  # guard against pathological << overflow
    local delay=$(( initial << shift_n ))
    (( delay > cap )) && delay=$cap
    (( delay < initial )) && delay=$initial
    local next_attempt=$(( now + delay ))
    # Carry the row's session id (issue #161) through the rewrite. Read
    # from the row rather than taken as a ninth argument: every caller
    # of this helper would otherwise need a new argument, and an arity
    # change on a shared helper is what silently breaks a watcher whose
    # in-memory functions call an updated copy on disk.
    local session
    session=$(_over_limit_row_session "$key")
    _over_limit_write_row "$key" "$window" "$role" "$token" \
        "$reset_epoch" "$first_seen" "$next_attempt" "$attempts" "$session"
}

_over_limit_load_next_attempt() {
    local row
    row=$(_over_limit_load "$1") || { printf '0'; return 0; }
    awk -F'\t' '{print $7}' <<<"$row"
}

_over_limit_process_wakes() {
    local target="${1:?target window required}"
    local path now
    path=$(_over_limit_state_path) || return 1
    [[ -f "$path" ]] || return 0
    now=$(date +%s)
    # Snapshot the rows up front so a mid-loop _over_limit_drop /
    # _over_limit_write_row doesn't disturb the iteration.
    local snapshot
    snapshot=$(cat "$path" 2>/dev/null)
    [[ -n "$snapshot" ]] || return 0
    local row
    while IFS= read -r row; do
        [[ -n "$row" ]] || continue
        _over_limit_evaluate_row "$row" "$now"
    done <<<"$snapshot"
}
