#!/usr/bin/env bash
# pane-state.sh — classify a tmux worker pane so the orchestrator can
# tell Claude Code's autosuggest text apart from genuine user input.
#
# Output (single line, key=value, machine-parseable):
#   state=<idle|busy|user-typing|autosuggest-only|empty|blocked|absent|over-limit|
#          working-background|working-self-paced|idle-orphan-async> \
#     active=<0|1> window=<idx> name=<windowname> [reset_at=<token>] \
#     [orphan_kinds=<csv>] [bg_shells=<count> bg_reliable=<0|1> bg_cpu=<jiffies>]
#
# A background SHELL is detected from the kernel PROCESS TREE — claude's
# live background-shell child subtrees (your-org/nexus-code#445, made the
# authoritative signal in #455). The status-line `N shell` footer regex is
# only a fallback for when the process tree can't be read (no pane_pid,
# /proc-restricted): it is presentation, so a user-customised/changed
# status bar or a coincidental text match must never be the primary
# detector. A Monitor handle lives inside claude's node process (not a
# child), so it is still read from the footer/heartbeat.
#
# `bg_cpu` is appended only when state=working-background AND the driver
# is a background SHELL (a `run_in_background` job / `& disown`), not a
# Monitor handle (your-org/nexus-code#445). It carries the aggregate
# CPU jiffies (utime+stime) of the background-shell subtrees under
# claude. The watcher's `_idle_probe.sh` diffs it across cycles: while
# it advances the worker is genuinely computing (exempt from the
# idle-without-wrap-up nag), but once it freezes past the orphan grace
# the shell is doing nothing and the window falls back to normal idle
# classification. A Monitor-handle working-background carries NO bg_cpu
# (it is self-waking) and is never capped.
#
# `bg_shells` and `bg_reliable` accompany `bg_cpu` on a shell-driven
# working-background line (your-org/nexus-code#455 refine). `bg_shells` is
# the count of live background-shell child subtrees under claude;
# `bg_reliable` is 1 iff the process-tree walk was authoritative (pgrep +
# /proc readable + a claude node found). The idle probe uses `bg_shells>=1`
# with `bg_reliable=1` to key its idle-with-children exponential-backoff
# long timeout and its wrap-up-with-remaining-children inconsistency
# detector; when `bg_reliable=0` it must not make reap decisions on the
# count and keeps the legacy #445 flat-grace behaviour.
#
# `reset_at` is appended only when state=over-limit, and carries the
# extracted reset-time string (spaces collapsed to `_`, parens stripped,
# capped at 40 chars). Value is `unknown` when the canonical "resets
# <time>" suffix wasn't extractable.
#
# `orphan_kinds` is appended only when state=idle-orphan-async, and
# carries a comma-separated dedup'd list of `kind:id` pairs from the
# heartbeat's `external_waits` array. Caller renders it verbatim in
# the operator-facing `--- idle workers ---` block so the contract
# violation surfaces with the offending job id (e.g.
# `orphan_kinds=slurm:12345284_4,ci:your-org/runs/26304173692`).
# Capped at 80 chars; longer lists are truncated with `…`.
#
# `content_hash` is appended whenever the pane was actually captured
# (every renderer-path emit, and the heartbeat path's idle-refinement
# capture — all the states where a worker can sit between turns: idle
# / autosuggest-only / user-typing / empty / busy). It is a stable
# digest of the pane's TRANSCRIPT region — everything above the
# `❯<NBSP>` input row — with the most volatile glyphs neutralised (see
# `_content_hash`). The watcher's `_idle_probe.sh` diffs it across
# cycles to tell a genuinely-changing pane (real interaction) from a
# static one, which gates the self-expiring operator-engaged mark
# (your-org/your-nexus#205 follow-up): a fragile one-frame bright-text
# read must NOT be the load-bearing signal for holding a window open,
# so sustained content change carries that weight instead. Absent on
# the heartbeat-authoritative busy/blocked early exits (no capture
# taken there); the probe treats those agent-working states as
# implicit change.
#
# State semantics:
#   absent           - window exists in tmux but no live `claude`
#                      process in its pane's process tree (the inner
#                      REPL has truly exited; rendered bytes may
#                      linger via tmux's `remain-on-exit on`). A
#                      `state=absent` row always carries a populated
#                      `name=<window>` because a non-existent window
#                      index is treated as a caller error and exits
#                      3 — see Exit codes below (issue #140).
#   blocked          - permission overlay or rate-limit menu present;
#                      mirrors monitor/watcher/_unstick.sh detection.
#   busy             - spinner row shows an active token counter
#                      (`↓ N tokens` / `↑ N tokens`); agent is working.
#   user-typing      - input row carries the bright-text marker
#                      (`\x1b[38;5;231m`); user has typed real input.
#                      Detected on BOTH the renderer-fallback path
#                      and the heartbeat path (issue #196): a fresh
#                      `idle_prompt` heartbeat proves the agent's
#                      turn ended, but says nothing about the
#                      operator typing into the box afterwards — so
#                      a heartbeat-idle verdict is refined to
#                      `user-typing` when the input row shows the
#                      bright marker. Autosuggest ghost text renders
#                      dim (`\x1b[7m.\x1b[0;2m`, never bright), so it
#                      cannot false-trigger this refinement.
#   autosuggest-only - input row matches the dim-cursor pattern
#                      (`\x1b[7m.\x1b[0;2m`) with no user-typed prefix;
#                      cosmetic suggestion only — orchestrator should
#                      ignore.
#   idle             - empty input box, no busy spinner; safe to paste.
#   empty            - the renderer is in an ambiguous state (no input
#                      row matches any of the positive regexes) BUT the
#                      pane's process tree still contains a live
#                      `claude`. Common during paste re-render and
#                      state-swap transitions. Callers should treat
#                      `empty` as "don't know yet, try again next
#                      cycle" — NOT as "claude is gone".
#   over-limit       - the canonical "You've hit your <flavor> limit ·
#                      resets <time>" notice (flavor: "weekly",
#                      "5-hour", …, or none) is rendered at the bottom
#                      of the pane, OR a fresh StopFailure-hook stamp
#                      (monitor/hooks/over-limit-emit.sh) exists for
#                      the window; claude is functionally suspended
#                      until the usage limit resets. Orchestrator
#                      should schedule a resume rather than treat the
#                      worker as idle. Text detection is anchored to
#                      the bottom ~15 rows so a transcript mention of
#                      the same phrase doesn't false-trigger; the hook
#                      stamp expires after
#                      MONITOR_OVER_LIMIT_STAMP_TTL_SECONDS (default
#                      27h) so a missed Stop-clear can never latch the
#                      state.
#
# Async-signal refinement (issue #183): the four classifications
# below are NOT new top-level branches — they refine the existing
# `idle` verdict. The path: if the renderer (or heartbeat) would
# have emitted `idle`, we look at three async signals and pick the
# more specific class. The signals, in priority order:
#
#   1. monitor_handles > 0 OR background_bash_count > 0
#      → `working-background` (worker has an in-flight async tool
#      handle in claude's own process; they'll be woken when it
#      completes).
#   2. scheduled_wakeup_at > now
#      → `working-self-paced` (worker scheduled a /loop
#      ScheduleWakeup; the harness will resume them then).
#   3. external_waits != [] AND neither (1) nor (2)
#      → `idle-orphan-async` (worker self-declared a slurm job /
#      CI run / etc, OR the PostToolUse auto-detect spotted one,
#      AND they installed no resume mechanism → contract
#      violation, surface to operator).
#   4. None of the above → plain `idle`.
#
# Signal sources, by signal:
#   - background_bash_count (the `bg` signal): the PROCESS TREE is the
#     primary + authoritative source (your-org/nexus-code#455) — claude's
#     live background-shell child subtrees, counted by
#     _pane_background_shells. When that reading is reliable it overrides
#     the footer both up and down. The footer/heartbeat is a FALLBACK for
#     when the tree can't be read (no pane_pid, /proc-restricted). Footer
#     phrasings matched by the fallback: the status-line `N shell[s]` (the
#     real Claude Code v2.1.204 form, e.g. `· 1 shell, 1 monitor ·`) and
#     the legacy `N background bash[es]` form. This false-idle — a worker
#     idling between turns with a live background shell showing ONLY the
#     status line — was your-org/nexus-code#445; #455 removes the reliance
#     on that presentation regex as primary.
#   - monitor_handles (the `mon` signal): heartbeat when fresh, else the
#     pane footer (`N monitor[s] still running` spinner-row or the
#     `· N monitor ·` status-line form). Monitor handles run inside
#     claude's node process, not as child processes, so the process tree
#     cannot see them — the footer/heartbeat is their ONLY source.
#   - `scheduled_wakeup_at` / `external_waits`: heartbeat only.
#     `external_waits` has NO renderer fallback. A worker that
#     hasn't run the PostToolUse hook AND hasn't called
#     `monitor/declare-wait.sh` is by definition silent about its
#     async work; the watcher can't infer it from pane bytes.
#
# Process-liveness gate: the dead-claude check runs FIRST, before the
# heartbeat substrate and before any renderer-pattern matching. When
# tmux reports a pane_pid AND no `claude` descendant lives in its
# tree, we emit `absent` regardless of what stale rendered bytes the
# pane still shows (tmux's `remain-on-exit on` keeps the last frame
# visible after the inner REPL exits — `❯<NBSP>` and dim-cursor bytes
# linger and would otherwise re-classify forever as
# `idle`/`autosuggest-only`/`busy`). Process liveness is ground
# truth; heartbeat and rendered bytes are hints. The gate is skipped
# when pane_pid is empty (fixture mode, or a brand-new window where
# tmux hasn't bound a pid yet) — those fall through to the existing
# classification paths.
#
# Within the renderer fallback, the `absent` ↔ `empty` distinction is
# also process-anchored: when no input row matches, we re-walk the
# descendants — alive ⇒ `empty`, dead ⇒ `absent`. This closes the
# `state=empty` false-positive that PR 55 left open: a brand-new paste
# (or a mid-spinner-swap) shows no input row for a few hundred ms while
# `claude` is unambiguously alive.
#
# Heartbeat substrate (issue #74): when the per-window heartbeat file
# `$NEXUS_STATE_DIR/heartbeat/<window>.json` exists AND its
# `last_activity` is younger than the staleness window (default 30 s,
# `monitor.heartbeat_staleness_seconds`), the helper uses its `state`
# field as authoritative and skips the renderer detection entirely.
# The file is written by `monitor/worker-heartbeat.sh` from the
# per-spawn `--settings` PostToolUse / Notification / UserPromptSubmit
# hooks. State vocabulary in the file maps to the emit vocab as:
#   busy            → busy
#   permission_prompt → blocked
#   idle_prompt     → idle
#   user_prompt     → busy (a fresh prompt counts as ongoing work)
#   any other       → fall through to renderer detection
# Missing or stale file ⇒ renderer path. Pane liveness gates `absent`
# at the top of the script (process check is ground truth), so a dead
# pane emits `absent` whether the heartbeat is fresh, stale, missing,
# or unmapped — the heartbeat path only runs when claude is alive.
#
# Inputs:
#   $1   <window-index>  (e.g. `3`)        — assumed session 0
#        <session>:<window>  (e.g. `0:3`)
#        --fixture <path>                    — read pane bytes from a
#                                              file instead of tmux
#                                              (for tests). Pairs with
#                                              --window/--name/--active.
#
# Exit codes:
#   0  classification produced (always — even `state=absent` exits 0)
#   2  bad usage
#   3  requested tmux window index does not exist (issue #140 — a
#      bogus index used to return `state=absent name=` and exit 0,
#      which masked an orchestrator-side index-typo bug). Distinct
#      from exit 2 so callers can tell "argv shape was wrong" from
#      "argv shape was fine but the index isn't a live window".
#
# The autosuggest (dim-ghost) regexes and the bright-text marker
# `\x1b\[38;5;231m` are centralized in this file. `_detect_autosuggest`
# now accepts TWO shapes, because Claude Code's renderer drifted between
# them (issue `#50`):
#
#   A. `\x1b\[7m.\x1b\[0;2m`  — reverse-video cursor on the suggestion's
#      first char, immediately followed by faint on the rest. Emitted by
#      cc ~2.1.147; the shape all pre-#50 fixtures carry.
#   B. `\x1b\[2m` + content   — a BARE dim run after the chevron, with no
#      reverse-video prefix anywhere on the row. Emitted by cc 2.1.220.
#
# Shape B is the exact drift the pre-#50 version of this note predicted
# ("e.g. emits `\x1b[2m` alone"), and it cost real safety: with only
# shape A, a ghost-bearing row matched NO detector, fell through to the
# `else emit empty` default at the bottom of this file, and so skipped
# `_finalize_idle_verdict` — a worker holding a live background child
# read `empty` instead of `working-background`, and `retire-preflight.sh`
# lost its veto on the irreversible kill path.
#
# ON THE NEXT DRIFT: add a third alternative here rather than replacing
# either existing one (older renderers still appear in captured fixtures
# and inherited panes), AND capture a fixture from the new renderer into
# `monitor/watcher/fixtures/autosuggest-*.ansi` — `test-pane-state.sh`
# auto-discovers it by filename prefix, so the next drift fails a test
# instead of silently disabling this safety check. Same instruction for
# `_detect_user_typing` (`\x1b\[38;5;231m`) if the bright marker moves;
# note the decision order below MUST keep bright text ahead of the dim
# test so a widened dim pattern can never trample real operator input.
#
# Manual sanity check — when the helper's verdict looks wrong, dump
# the same bytes it parses and inspect the input row by eye:
#
#   tmux capture-pane -t 0:<win> -e -p -S -10 | cat -v
#
# `cat -v` renders ESC as `^[`. On the line containing `❯<NBSP>`
# (the input row) look for:
#
#   ^[[7m<char>^[[0;2m...      autosuggest, shape A     → ignore
#   ^[[2m<text>^[[0m...        autosuggest, shape B     → ignore
#   ^[[38;5;231m...            bright user-typed text   → respect
#   ^[[7m ^[[0m  (just a space) empty input box
#
# Above the input row, `↓ <N> tokens` = busy spinner;
# `✻ <Verb>ed for <dur>` = idle banner.

set -u

usage() {
    cat <<'EOF' >&2
usage: pane-state.sh <window-index|session:window>
       pane-state.sh --all [<session>]
       pane-state.sh --fixture <path> [--window <idx>] [--name <s>] [--active 0|1]
                     [--heartbeat-file <path>] [--now <epoch>]
                     [--heartbeat-staleness <seconds>]
                     [--heartbeat-turn-end-staleness <seconds>]
                     [--heartbeat-async-staleness <seconds>]
                     [--over-limit-file <path>]
                     [--pane-pid <pid>] [--bg-cpu <jiffies>]
                     [--bg-shells <count>] [--bg-oldest-start <epoch>]
EOF
    exit 2
}

# ---- arg parsing ----------------------------------------------------------
fixture=
fix_window=0
fix_name=fixture
fix_active=0
all_session=
target=
hb_file_override=
now_override=
staleness_override=
turn_end_staleness_override=
async_staleness_override=
over_limit_file_override=
pane_pid_override=
bg_cpu_override=
bg_shells_override=
bg_oldest_start_override=
while (( $# > 0 )); do
    case "$1" in
        --fixture) fixture="$2"; shift 2;;
        --window)  fix_window="$2"; shift 2;;
        --name)    fix_name="$2"; shift 2;;
        --active)  fix_active="$2"; shift 2;;
        --heartbeat-file)              hb_file_override="$2"; shift 2;;
        --now)                         now_override="$2"; shift 2;;
        --heartbeat-staleness)         staleness_override="$2"; shift 2;;
        --heartbeat-turn-end-staleness) turn_end_staleness_override="$2"; shift 2;;
        --heartbeat-async-staleness)   async_staleness_override="$2"; shift 2;;
        --over-limit-file)             over_limit_file_override="$2"; shift 2;;
        --pane-pid)                    pane_pid_override="$2"; shift 2;;
        --bg-cpu)                      bg_cpu_override="$2"; shift 2;;
        --bg-shells)                   bg_shells_override="$2"; shift 2;;
        --bg-oldest-start)             bg_oldest_start_override="$2"; shift 2;;
        --all)
            shift
            if (( $# > 0 )) && [[ "$1" != -* ]]; then
                all_session="$1"; shift
            else
                all_session=0
            fi
            ;;
        -h|--help) usage;;
        --) shift; target="${1:-}"; break;;
        -*) usage;;
        *)  target="$1"; shift;;
    esac
done

# --- --all: enumerate every window in the session, classify each. ---------
# One line per window, same key=value format. Lets agent callers replace a
# bash loop with a single tool invocation.
if [[ -n "$all_session" ]]; then
    command -v tmux >/dev/null 2>&1 || { echo "tmux unavailable" >&2; exit 1; }
    self="$(realpath "$0" 2>/dev/null || echo "$0")"
    while IFS=: read -r idx _; do
        [[ -z "$idx" ]] && continue
        "$self" "${all_session}:${idx}"
    done < <(tmux list-windows -t "$all_session" -F '#{window_index}:' 2>/dev/null)
    exit 0
fi

# ---- helpers --------------------------------------------------------------
NBSP=$'\xc2\xa0'

_strip_ansi() {
    # Strip CSI escape sequences for plain-text greps.
    sed -E $'s/\x1b\\[[0-9;?]*[a-zA-Z]//g'
}

_has_blocked_overlay() {
    local plain="$1"
    if grep -qE 'What do you want to do\?' <<<"$plain" \
       && grep -qE 'Stop and wait for limit' <<<"$plain"; then
        return 0
    fi
    if grep -qE 'Do you want to proceed\?' <<<"$plain" \
       && grep -qE $'❯[[:space:]]+[0-9]+\\.' <<<"$plain"; then
        return 0
    fi
    if _has_askuq_overlay "$plain"; then
        return 0
    fi
    if _has_trust_overlay "$plain"; then
        return 0
    fi
    return 1
}

# Folder-trust overlay (cc 2.1.232). Claude Code 2.1.232 ended trust
# INHERITANCE for nested git repos — "each repository now requires its
# own trust confirmation" — so a worker spawned into work/<project>/ (a
# nested repo under the nexus root repo) now stops PRE-REPL on:
#
#     Accessing workspace:
#     /path/to/work/<project>
#     Quick safety check: Is this a project you created or one you trust?
#     ❯ 1. Yes, I trust this folder
#       2. No, exit
#     Enter to confirm · Esc to cancel
#
# `--dangerously-skip-permissions` does NOT bypass it. Before this
# detector the frame carried no known signature, so the classifier fell
# through to `empty` — the state retire-preflight reads as SAFE TO KILL.
# A stranded worker awaiting a trust confirmation must classify
# `blocked` so `_unstick.sh`'s Case T can answer it.
#
# TWO DIALOG SHAPES, both measured against the real binary. cc 2.1.260
# dropped the option numbering AND inverted the default selection:
#
#     2.1.220:  ❯ 1. Yes, I trust this folder
#                 2. No, exit
#
#     2.1.260:  ❯ No, exit
#                 Yes, I trust this folder
#
# The pre-2.1.260 detector required the numbered form (`❯ N. Yes, …`),
# so on 2.1.260 it did not match, the pane fell through to `empty`, and
# `retire-preflight.sh` reported `safe=1` on a worker that was in fact
# hung. The chevron may now sit on EITHER option, so the numbering is
# optional and the chevron-selected row may be either option literal.
#
# Three greps AND-ed. The two option literals (`Yes, I trust this
# folder` AND `No, exit`) are the SHAPE — both are present in both
# releases. The chevron sitting on one of those option rows is the
# LIVE-NESS: an agent quoting this comment, or a report describing the
# dialog, carries the prose but not a chevron-selected option row, so it
# does not false-trigger.
#
# `monitor/watcher/_unstick.sh::_handle_unstick_window` carries the same
# three-grep test for Case T. The two MUST stay in step: pane-state
# saying `blocked` while `_unstick` recognises nothing is a worker with
# no recovery path, which is the exact failure this pair fixes.
_has_trust_overlay() {
    local plain="$1"
    grep -qF 'Yes, I trust this folder' <<<"$plain" \
        && grep -qF 'No, exit' <<<"$plain" \
        && grep -qE $'❯[[:space:]]+([0-9]+\\.[[:space:]]*)?(Yes, I trust this folder|No, exit)' <<<"$plain"
}

# AskUserQuestion chip-bar overlay (Case D — dialog-guard). Claude
# Code's `AskUserQuestion` tool renders a numbered-options menu. TWO
# RENDER SHAPES, both measured against the real binary:
#
#   up to 2.1.337  The trailing items are the literal strings `Type
#                  something.` (the free-form input shortcut) and `Chat
#                  about this` (the return-to-chat escape). Detection
#                  requires BOTH so benign prose mentioning either
#                  phrase doesn't false-trigger.
#
#   2.1.339 on     `Chat about this` is gone and the free-form row reads
#                  `N. Type something else` (`N. [ ] Type something
#                  else` in a multi-select question). 2.1.341 also put
#                  the key hints in lower case. Every variant measured
#                  (single, multi-select, tabbed multi-question; 2.1.341
#                  and 2.1.345) ends on a footer row such as
#
#                      ↑/↓ to navigate · enter to select · esc to cancel
#
#                  At 44 columns 2.1.341 drops the first hint and the
#                  footer reads `enter to select · esc to cancel`.
#
#                  One literal is too weak a shape on its own, so this
#                  shape ALSO needs that footer among the last 3
#                  non-blank rows (the live-ness gate Case D uses). A
#                  pane that quotes the dialog keeps the REPL input box
#                  and status line at the bottom, so it does not match.
#                  The footer test is `ASKUQ_V2_FOOTER_RE`: a dialog
#                  key hint (`to navigate`, `enter to select` or `space
#                  to toggle`) before `esc to cancel`. `esc to cancel`
#                  alone is NOT enough: a permission prompt ends on
#                  `tab to amend · esc to cancel`, and a quoted `Type
#                  something else` row above one must not read as a
#                  question (cc-compat skeptic, PR #265, finding 1).
#
# Before this second shape, a worker waiting on a 2.1.341 question
# classified as `empty` (cc-eval-341, jacob-greene/nexus#223).
#
# `monitor/watcher/_unstick.sh::_handle_unstick_window` carries the same
# test for Cases D and W. The two MUST stay in step.
#
# Layer A1 of the dialog-guard (the `PreToolUse` matcher in
# `monitor/orchestrator-settings.json`) blocks the orchestrator from
# ever dispatching `AskUserQuestion`; this overlay detection is the
# Layer B safety net for orchestrator sessions that started without
# the hook (stale install, corrupt settings) and for any future tool
# whose rendered shape carries the same chip-bar signature.
ASKUQ_V2_FOOTER_RE='(to navigate|enter to select|space to toggle).*esc to cancel'
_has_askuq_overlay() {
    local plain="$1"
    if grep -qF 'Type something.' <<<"$plain" \
        && grep -qF 'Chat about this' <<<"$plain"; then
        return 0
    fi
    grep -qE '^[[:space:]]*(❯[[:space:]]+)?[0-9]+\.[[:space:]]+(\[[^]]*\][[:space:]]+)?Type something else[[:space:]]*$' <<<"$plain" \
        && printf '%s\n' "$plain" | grep -v '^[[:space:]]*$' | tail -n 3 \
            | grep -qiE "$ASKUQ_V2_FOOTER_RE"
}

# How many NON-BLANK rows above the input box the over-limit scrape
# reads. See `_over_limit_window` for why the unit is non-blank rows and
# not raw rows.
OVER_LIMIT_SCAN_ROWS=15

# The slice of the pane the over-limit scrape reads.
#
# ANCHOR: strictly above the input box, never at or below it. NOT "the
# last non-blank row at or above the input row" — the input row carries
# the `❯` chevron and is itself non-blank, so that anchor resolves to
# the input row and skips no padding at all.
#
# UNIT: non-blank rows, not raw rows. cc 2.1.260 PINS the input box to
# the BOTTOM of the pane; cc 2.1.220 floats it immediately after the
# content. So on 2.1.260 the blank gap between the transcript and the
# input box is `pane_height - content_rows`, and it grows one-for-one
# with the terminal. Measured input-row positions, same trusted workdir,
# two pane heights:
#
#     binary   | 120x40 pane | 120x60 pane
#     2.1.260  | row 38      | row 58
#     2.1.220  | row  7      | row  7
#
# A fixed RAW-row window therefore fails on a tall enough pane, at any
# size chosen: the old `tail -n 15` already missed the notice on a
# 40-row 2.1.260 pane, where the headline sat 31 rows from the bottom
# behind 30 blank rows. A non-blank-row window is height-independent.
#
# The positional false-positive defence of the old window is kept in a
# height-independent form. A transcript that quotes or paraphrases the
# notice higher up the pane still falls outside the window, and text
# typed into the input box is excluded outright because the window stops
# above it.
#
# Three cases, and the last two must not be conflated:
#
#   NO `❯<NBSP>` row at all — the shape issue #87 described, where the
#     notice replaces the input row. The window degrades to the last
#     OVER_LIMIT_SCAN_ROWS non-blank rows of the whole pane rather than
#     returning nothing.
#   Input row BELOW row 1 — the ordinary case. The window is the rows
#     above it.
#   Input row IS row 1 — no row sits above it, so the window is EMPTY.
#     Falling back to the whole pane here would re-admit the input row
#     and classify text TYPED into the input box as a painted notice.
#     The shape is not reachable on a real Claude Code pane (the box
#     always carries chrome above it), but the guard must not depend on
#     that: an unreachable branch that contradicts the paragraph above
#     is a defect waiting for a renderer change to expose it.
_over_limit_window() {
    local plain="$1" input_ln body
    # Last `❯<NBSP>` row = the Claude input box. Same anchor as
    # `_find_input_row`; the NBSP distinguishes it from a numbered menu
    # option row, which uses `❯ <digit>` with an ASCII space.
    input_ln=$(grep -nF "❯${NBSP}" <<<"$plain" | tail -1 | cut -d: -f1)
    if [[ -z "$input_ln" ]]; then
        body="$plain"
    elif (( input_ln > 1 )); then
        body=$(head -n "$(( input_ln - 1 ))" <<<"$plain")
    else
        return 0
    fi
    printf '%s\n' "$body" \
        | grep -v '^[[:space:]]*$' \
        | tail -n "$OVER_LIMIT_SCAN_ROWS" \
        | _over_limit_drop_quoted_source
}

# PROVENANCE filter over the window: drop rows that are QUOTED SOURCE
# TEXT rather than a notice the renderer painted.
#
# Why this exists. On 2026-09-10 at 23:15 PDT the running watcher armed
# a real 20.7 h hold against a live, working window. Nothing was
# limited. The window was an agent editing THIS detector, and the
# file-edit tool had rendered its own diff onto the pane:
#
#       334 +    "You've hit your weekly limit · resets 3am (America/Los_Angeles)")
#
# The scrape read that as a painted notice. The stored token was
# `3am_America/Los_Angeles"` — the trailing double quote is the source
# line's closing quote, and it is the byte-exact proof of provenance.
#
# The positional anchor above is a POSITIONAL defence, and this input
# defeats it: an ordinary tool render puts the text inside the window
# with nobody doing anything unusual. So the window also needs a
# PROVENANCE defence. Three shapes are dropped, each measured against a
# real captured pane, never invented:
#
#   1. A line-number gutter — `334 +`, `107:`, `551 +#`. Emitted by the
#      file-edit diff render, by `Read`, and by `grep -n`. A painted
#      notice never starts with a line number.
#   2. A quote character BEFORE the headline on the same line — the
#      shell-assertion and markdown-quote shapes. The class is the
#      three ASCII quotes: `"`, a backtick, and `'`.
#
#      The single quote was added on jacob-greene/nexus#79. PR #174
#      rewrote the three known single-quoted rows in
#      `docs/reference/dependency-surface.md` to use backticks, which
#      closed those three instances but left the CLASS narrow. A
#      single-quoted notice on a pane whose text this repository did
#      not author still classified.
#
#      WHY THE APOSTROPHE IN "You've" SURVIVES THIS. The rule is
#      positional, not glyph-based: the prefix `^[^"`']*` cannot cross
#      a quote character, so the quote the rule matches is always the
#      FIRST quote on the row, and the headline must start AFTER it.
#      On a painted notice the first quote IS the apostrophe in
#      "You've", and no second headline follows it, so the row is
#      kept. On a quoted source row the first quote is the opening
#      delimiter and the headline follows, so the row is dropped.
#      The five true-positive fixtures and the eight over-limit
#      assertions were measured before and after this widening; all
#      were unchanged.
#   3. A bare diff or bullet marker at the start of the line (`+ `,
#      `- `) — the unquoted diff-render shape.
#
# This narrows the false-positive surface; it does not close it. A
# window that paints the notice verbatim with no quote, no gutter and
# no marker still classifies. That residue is the same bounded one the
# anchor comment describes, and it is tracked on jacob-greene/nexus#79.
_over_limit_drop_quoted_source() {
    grep -vE '^[[:space:]]*[0-9]+[[:space:]]*[:+-]' \
        | grep -vE "^[^\"\`']*[\"\`'].*You.{0,3}ve (hit|reached) your" \
        | grep -vE '^[[:space:]]*[-+][[:space:]]'
}

# Anchor the over-limit notice on the last OVER_LIMIT_SCAN_ROWS
# non-blank rows above the input box. The
# canonical text Claude Code renders is (QUOTED on purpose — see the
# note in the `_OVER_LIMIT_HEADLINE_RE` block below):
#
#     "You've hit your limit · resets 3am (America/Los_Angeles)"
#     "/extra-usage to finish what you're working on."
#
# but the headline VARIES by limit flavor — the 2026-07-14 incident
# (your-org/nexus-code, over-limit emits) rendered
#
#     "You've hit your weekly limit · resets 3am (America/Los_Angeles)"
#
# and the exact-substring match on "You've hit your limit" silently
# missed it, disabling the whole watcher-side hold. The match is now
# a regex tolerating a flavor word between "your" and "limit"
# ("weekly", "5-hour", "usage", …), a hit/reached verb, and any
# apostrophe glyph (the TUI has rendered both ' and ’ historically —
# the pattern anchors on "ve" and skips the apostrophe entirely).
#
# Detection requires the headline, and then EITHER a "resets <time>"
# companion OR a sentence-final full stop on the headline line itself
# (see `_detect_over_limit` for the condition and its rationale), all
# inside `_over_limit_window`. The position anchor is
# load-bearing: a transcript scrollback that paraphrases or quotes
# the notice elsewhere in the pane would otherwise false-trigger
# (issue #87 edge case). The companion-line requirement defends
# against a half-rendered notice (e.g. only the headline visible
# mid-redraw) and matches the canonical two-line shape. A quoted
# verbatim notice inside the window CAN still false-trigger
# (positional defense only); the consequence is bounded by design —
# the watcher's hold is capped by the parsed reset time (6h fallback)
# and fails open with a paste, never latching (_over_limit.sh).

# The headline pattern, factored out so the completeness test in
# `_detect_over_limit` can reuse it verbatim.
#
# Two widenings over the 2.1.220-era pattern
# (`You.{0,3}ve (hit|reached) your ([[:alnum:]-]+ ){0,2}limit`), both
# forced by the cc 2.1.268 budget-exhaustion family
# (jacob-greene/nexus#173). The three forms are QUOTED below, and the
# quotes are load-bearing, not decoration — see the note after them:
#
#     "You've hit your team's shared budget. Switch to another model to continue."
#     "You've hit your team's shared budget. /model to switch models."
#     "You've hit your team's shared budget. Run /usage-credits to raise it …"
#
# Those three lines must stay quoted. Unquoted, they are bare notices
# with no gutter and no marker, so no rule in
# `_over_limit_drop_quoted_source` drops them, and an agent that `cat`s
# this file onto its pane classifies over-limit off this comment block.
# That is the failure this file exists to prevent, and it was measured
# here, not imagined: unquoted these rows classify `over-limit`, quoted
# they classify `absent`. A `#   - ` prefix does NOT fix it — the
# comment's own `#` precedes the marker, so the marker rule never fires.
#
#   1. The flavor tokens are any non-space run, not `[[:alnum:]-]`.
#      "team's" carries an apostrophe, which is not alnum, so the old
#      class rejected the headline outright. Putting the glyph in the
#      class is an encoding trap — the TUI has rendered both ' and ’,
#      and a multibyte ’ inside a bracket expression is byte-dependent.
#      The pattern therefore skips over the glyph, exactly as the
#      "You.{0,3}ve" prefix already does for the same reason.
#   2. The noun is (limit|budget). The 2.1.268 family never uses the
#      word "limit" at all.
#
# The anchor — "You<apostrophe>ve hit/reached your" — is what keeps the
# widening safe. It is a fixed 4-token phrase; the widened parts are
# only the <=2 flavor tokens and the final noun.
_OVER_LIMIT_HEADLINE_RE="You.{0,3}ve (hit|reached) your ([^[:space:]]+ ){0,2}(limit|budget)"

_detect_over_limit() {
    local plain="$1" bottom
    bottom=$(_over_limit_window "$plain")
    grep -qE "$_OVER_LIMIT_HEADLINE_RE" <<<"$bottom" || return 1

    # Companion requirement, CONDITIONAL.
    #
    # THE CONDITION: the "resets <time>" companion is waived only when
    # the headline line ENDS THE SENTENCE — a full stop immediately
    # after the limit/budget noun, on that same line. Matching
    # `<headline>\.` in one regex makes "same line" structural, not a
    # second grep that any other line in the window could satisfy.
    #
    # WHY THAT CONDITION: the companion exists to reject a
    # HALF-RENDERED notice — the renderer painted the headline but not
    # yet the rest. The canonical notice puts the reset time on the
    # SAME line, after a "·" separator, so a half-painted canonical
    # headline stops mid-line with no terminator at all ("You've hit
    # your weekly limit" and nothing more). A full stop is positive
    # evidence that the renderer finished the sentence, which is the
    # thing the companion was standing in for. So the canonical forms
    # keep their companion requirement and the notices that are
    # complete WITHOUT a reset time are admitted.
    #
    # This also fixes a case that PREDATES 2.1.268: "You've hit your
    # monthly spend limit." matches the headline but carries no reset
    # time, so the unconditional companion left it undetected.
    #
    # A notice admitted on this branch has no reset time to extract,
    # so `_extract_over_limit_reset` returns empty and the caller
    # emits reset_at=unknown. The watcher then holds on its bounded 6h
    # fallback (_over_limit.sh) — shorter coverage than a parsed
    # reset, but a hold, where today there is none.
    grep -qE "${_OVER_LIMIT_HEADLINE_RE}\." <<<"$bottom" && return 0

    grep -qE 'resets[[:space:]]+[^[:space:]]' <<<"$bottom" || return 1
    return 0
}

# Extract a single-token reset_at value from the canonical notice.
# Examples (input → output):
#   "resets 3am (America/Los_Angeles)"  → 3am_America/Los_Angeles
#   "resets 11pm"                        → 11pm
#   "resets midnight UTC"                → midnight_UTC
# Strips parens, collapses internal whitespace to `_`, caps at 40 chars.
# Returns empty stdout (rc=1) when the suffix isn't on a recognised
# shape — caller substitutes `unknown`.
#
# Reads the SAME window as `_detect_over_limit`. The two must not
# diverge: a detector that fires on a window the extractor cannot read
# emits `reset_at=unknown`, which drops the watcher's hold from the
# parsed reset time to its blind 6h fallback. On cc 2.1.260 the fixed
# `tail -n 15` window contained neither the headline nor the `resets`
# companion, so both halves failed together.
_extract_over_limit_reset() {
    local plain="$1" bottom raw
    bottom=$(_over_limit_window "$plain")
    # Grab the suffix on the "resets " line, CUT at the next `·`
    # separator — the renderer appends live decoration after the reset
    # time ("… resets 3am (America/Los_Angeles) · Retrying in 8s"
    # while claude retries a soft 429) which would otherwise pollute
    # the token (observed against the real binary in
    # test-realmodel-overlimit.sh). tr removes parens, then a single
    # trailing-punctuation strip, then squeeze ws to `_`.
    raw=$(grep -oE 'resets[[:space:]]+[^[:cntrl:]]+' <<<"$bottom" \
              | head -1 \
              | sed -E 's/[[:space:]]*·.*$//; s/^resets[[:space:]]+//; s/[[:space:]]+$//')
    [[ -n "$raw" ]] || return 1
    raw=$(printf '%s' "$raw" | tr -d '()' | tr -s '[:space:]' '_' | sed 's/_*$//')
    raw="${raw:0:40}"
    [[ -n "$raw" ]] || return 1
    printf '%s' "$raw"
}

# Stable digest of the pane's TRANSCRIPT region — every line strictly
# ABOVE the last `❯<NBSP>` input row — emitted as `content_hash=` so
# the watcher can tell a changing pane from a static one across cycles
# (your-org/your-nexus#205 follow-up: self-expiring, change-corroborated
# operator-engaged mark). Two regions are deliberately excluded /
# neutralised because they mutate WITHOUT any interaction and would
# otherwise read as "changing":
#
#   - the input row and everything below it (status bar): the
#     autosuggest ghost text and the reverse-video cursor live there,
#     and those are exactly the bytes a TUI redraw fabricates — the
#     fragile signal #270 over-trusted. Excluding the row means a
#     dim autosuggest animating in place never counts as change.
#   - all digit runs: elapsed-timer ticks (`Brewed for 34m 45s`),
#     token counters (`↓ 5.7k tokens`), and `+N lines` badges advance
#     on their own. Stripping every digit neutralises them in one
#     stroke.
#
# Trade-off (the "simplest robust definition" — cleanly isolating only
# the timer/token spans is brittle against renderer churn): output
# whose ONLY delta is numeric reads as unchanged. That biases toward
# "not changing", hence toward RELEASING the window — the intended
# direction per the self-expiry mandate (a released-but-wanted window
# is recoverable; a window pinned open on a stale mark is the worse
# failure). Genuine interaction grows the transcript with non-numeric
# text (new prompts, tool calls, prose), which still moves the hash.
# A `busy` pane streams such text every cycle, so its hash keeps
# moving; the probe additionally treats agent-working states as
# implicit change when no hash is present (heartbeat fast-path).
_content_hash() {
    local plain="$1" input_ln region
    input_ln=$(grep -nF "❯${NBSP}" <<<"$plain" | tail -1 | cut -d: -f1)
    if [[ "$input_ln" =~ ^[0-9]+$ ]] && (( input_ln > 1 )); then
        region=$(awk -v e="$input_ln" 'NR < e' <<<"$plain")
    elif [[ "$input_ln" =~ ^[0-9]+$ ]]; then
        region=""                      # input row is line 1 — nothing above
    else
        region="$plain"                # no chevron — digest the whole capture
    fi
    printf '%s' "$region" \
        | tr -d '0-9' \
        | tr -s '[:space:]' ' ' \
        | cksum | cut -d' ' -f1
}

_find_input_row() {
    # Anchor on `❯<NBSP>` — the Claude REPL input chevron. Numbered
    # menu options use `❯ <digit>` (ASCII space), so this distinguishes
    # the input row from overlay rows. Last match wins on the rare
    # off-chance the chevron+NBSP shows up in scrollback.
    local pane_ansi="$1"
    grep -F "❯${NBSP}" <<<"$pane_ansi" | tail -1
}

_detect_autosuggest() {
    # Two accepted shapes — see the "autosuggest (dim-ghost) regexes"
    # note at the top of this file before touching either.
    local input_row="$1"
    # Shape A (cc ~2.1.147): reverse-video first char of the suggestion,
    # immediately followed by faint/dim on the rest.
    grep -qP $'\x1b\\[7m.\x1b\\[0;2m' <<<"$input_row" && return 0
    # Shape B (cc 2.1.220, issue `#50`): a BARE dim run — `\x1b[2m` with
    # no reverse-video cursor anywhere on the row. Observed live as
    # `\x1b[39m❯<NBSP>\x1b[2mfix the …\x1b[0m\x1b[39m\x1b[49m`, and
    # per-word (`\x1b[2mpost\x1b[0m…\x1b[2mthe\x1b[0m…`) on longer ghosts.
    #
    # The `(?:\x1b\[[0-9;]*m)*[^\x1b]` tail requires the dim run to have
    # actual CONTENT (tolerating further SGR sequences layered on top,
    # e.g. dim+italic), so a content-free `\x1b[2m\x1b[0m` — a dim span
    # that paints nothing — does not read as a ghost.
    #
    # Scope note: this is deliberately NOT anchored to the chevron. The
    # detector only ever receives `_find_input_row`'s single row, so
    # ordinary dim chrome elsewhere in the pane (the `+19 lines (ctrl+o
    # to expand)` hint, tool-result gutters) is already out of reach.
    # Re-anchoring here would duplicate `_find_input_row`'s job and add
    # a second chevron-shaped way for this detector to go dark on the
    # next renderer drift. Do NOT widen the CAPTURE to compensate.
    grep -qP $'\x1b\\[2m(?:\x1b\\[[0-9;]*m)*[^\x1b]' <<<"$input_row"
}

_detect_user_typing() {
    # Bright-white marker that Claude Code emits for user-typed text.
    # See note at top about future renderer changes.
    local input_row="$1"
    grep -qP $'\x1b\\[38;5;231m' <<<"$input_row"
}

_detect_busy() {
    # Active token counter (`↓ 15.2k tokens`, `↑ 480 tokens`) on the
    # spinner row indicates the agent is mid-step. The idle banner
    # uses a past-tense form (`✻ Brewed for 34m 45s`) with no token
    # counter, so absence of this counter = idle.
    #
    # Constraint: scan only the 10 lines immediately preceding the
    # input row. The captured scrollback often holds older
    # `Cogitating… ↓ 5.7k tokens` lines from past steps that have
    # since finished — they would false-trigger if we scanned the
    # whole pane.
    #
    # Second marker (jacob-greene/nexus#27): `esc to interrupt` in the
    # status rows BELOW the input row. A message queued behind an
    # in-flight turn is drawn above the input box and pushes the token
    # counter out of the 10-row window, so the footer hint is the only
    # busy marker left in reach. Only rows below the input row are
    # scanned for it: they hold live chrome, never transcript, so an
    # old `(esc to interrupt …)` spinner line in scrollback cannot
    # match. Without this, a queued-message pane read as idle and
    # retire-preflight passed a live worker as safe to retire.
    local plain="$1" input_ln="$2"
    local start=$(( input_ln - 10 ))
    (( start < 1 )) && start=1
    local window
    window=$(awk -v s="$start" -v e="$input_ln" 'NR>=s && NR<=e' <<<"$plain")
    grep -qE '[↓↑] +[0-9]+(\.[0-9]+)?[kKmM]? +tokens' <<<"$window" && return 0
    awk -v s="$input_ln" 'NR>s' <<<"$plain" | grep -qF 'esc to interrupt'
}

_detect_empty_input() {
    # Empty box: cursor is the first reverse-video cell, contains a
    # space, no autosuggest tail, no bright user text.
    local input_row="$1"
    # Canonical fresh-prompt shape: reverse-video space cursor followed
    # by an inline `\x1b[0m` reset (+ padding) on the same captured row.
    grep -qP $'\x1b\\[7m \x1b\\[0m' <<<"$input_row" && return 0
    # Real Claude Code 2.1.147 renders the *post-turn* idle box with the
    # reverse-video space cursor as the LAST cell of the `❯<NBSP>` row —
    # its `\x1b[0m` reset lands on the following line, so the canonical
    # pattern misses it and the pane mis-classifies as `empty`. Surfaced
    # by the real-binary harness (monitor/cc-harness): in production this
    # is masked because workers carry heartbeat hooks that supply `idle`
    # authoritatively, but the renderer fallback (stale/missing
    # heartbeat, inherited panes) regressed silently. Treat a trailing
    # reverse-video space as an empty box too. The caller's decision
    # order (user-typing > busy > autosuggest > empty) has already ruled
    # out the bright-text and dim-autosuggest cases, so a bare trailing
    # `\x1b[7m ` is unambiguously the empty cursor.
    grep -qP $'\x1b\\[7m $' <<<"$input_row"
}

_pct_encode() {
    # Percent-encode to a single space-free token. Byte-wise (LC_ALL=C)
    # so multi-byte UTF-8 survives a round trip intact.
    printf '%s' "$1" | LC_ALL=C awk '
        BEGIN { for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i }
        {
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c ~ /^[a-zA-Z0-9._~-]$/) printf "%s", c
                else printf "%%%02X", ord[c]
            }
        }'
}

# The residual text sitting in the input box, as a percent-encoded token.
#
# WHY THIS EXISTS. Every detector above answers "what SHAPE is the input
# row?" — none answers "what does it SAY?". So a pane whose box holds a
# dim autosuggest ghost and a pane whose box is genuinely empty emit
# verdicts that differ by one token and disclose nothing about the text.
# Downstream that gap is load-bearing: `retire-preflight.sh` authorizes an
# irreversible `tmux kill-window` off this line, and the ghost — reliably a
# paraphrase of the agent's own closing recommendation, so it always reads
# like the correct next step — is discarded by that kill unlogged and
# unseen. Ten of them were caught only by an orchestrator's manual
# `capture-pane … | cat -v`, several mutation-class (`merge the PR`,
# `land #56`, `fix the METHODS §9 prose now while you have context`).
# `content_hash` cannot close the gap: it digests only the region ABOVE the
# input row, deliberately, so a ghost animating in place never counts as
# change — an empty box and a ghost-bearing box hash identically.
#
# SHAPE-AGNOSTIC BY DESIGN, and that is the point. It takes everything
# after the `❯<NBSP>` chevron and parses no dim/bright markers at all, so
# unlike `_detect_autosuggest` it CANNOT drift when the renderer changes
# its escape codes (#50). It is a strictly weaker predicate — "is there
# text in the box?" — and answering it needs no knowledge of how Claude
# Code paints dim.
#
# It does NOT classify. Callers must not read a non-empty value as "ghost":
# the caller's own decision order establishes what the text is. In
# `retire-preflight.sh` bright operator text has already vetoed at check 1
# (`user-typing`), so any text still visible downstream is by elimination
# not a submitted operator instruction.
_input_row_text() {
    local input_row="$1" txt
    txt=$(printf '%s' "$input_row" | _strip_ansi)
    # Everything after the chevron; no chevron ⇒ nothing to report.
    [[ "$txt" == *"❯${NBSP}"* ]] || { printf ''; return 0; }
    txt=${txt#*"❯${NBSP}"}
    # Sanitize to one safe line: control bytes become spaces (a word
    # boundary, never a silent join), then runs of whitespace — including
    # the NBSP padding tmux paints — collapse, and the ends are trimmed.
    # No control byte may survive: the encoder would faithfully round-trip
    # one into a real newline in a consumer's decoded output, where it
    # could forge an extra line or an extra field.
    #
    # One sed, not tr|tr|sed. This runs on every pane-state emit that has
    # a capture — i.e. every worker pane on every watcher poll — so the
    # fork count is worth minimising.
    txt=$(printf '%s' "$txt" \
        | sed -E "s/[[:cntrl:]]+/ /g; s/(${NBSP}|[[:space:]])+/ /g; s/^ +//; s/ +\$//")
    [[ -n "$txt" ]] || { printf ''; return 0; }
    # Cap length so one emit line stays bounded regardless of pane width.
    if (( ${#txt} > 200 )); then
        txt="${txt:0:200}…"
    fi
    _pct_encode "$txt"
}

# Walk the pane's process tree for a live `claude` (or `claude-code`)
# process. Returns 0 when one is found, 1 otherwise. Used to disambiguate
# `state=empty` (renderer transient — claude alive) from `state=absent`
# (renderer empty AND no claude in the tree — process is truly gone).
#
# The walk uses `pgrep -P <pid>` recursively because the launcher chain
# inserts intermediate `bash` / `bash -c` layers between the pane's
# top-level pid and the `claude` exec. Limited depth=6 to avoid runaway
# walks on pathological trees.
_pane_has_live_claude() {
    local pane_pid="$1"
    [[ "$pane_pid" =~ ^[0-9]+$ ]] || return 1
    command -v pgrep >/dev/null 2>&1 || return 1
    local depth queue next pid
    queue="$pane_pid"
    for depth in 0 1 2 3 4 5; do
        [[ -n "$queue" ]] || return 1
        # If any pid in this layer IS itself a claude, we're done —
        # unless it's a zombie. A zombie claude has EXITED (only the
        # unreaped table entry lingers, e.g. while tmux is slow to
        # collect a remain-on-exit pane's child); counting it as live
        # would hold the pane out of `absent` for as long as the reap
        # is delayed, exactly the stale-bytes failure this gate exists
        # to prevent.
        for pid in $queue; do
            local comm pstate
            comm=$(ps -o comm= -p "$pid" 2>/dev/null | tr -d '[:space:]')
            case "$comm" in
                claude|claude-code)
                    pstate=$(ps -o state= -p "$pid" 2>/dev/null | tr -d '[:space:]')
                    [[ "$pstate" == Z* ]] || return 0
                    ;;
            esac
        done
        next=""
        for pid in $queue; do
            local kids
            kids=$(pgrep -P "$pid" 2>/dev/null | tr '\n' ' ')
            next+=" $kids"
        done
        queue=$(printf '%s' "$next" | tr -s ' ')
    done
    return 1
}

# Walk the BACKGROUND-SHELL subtrees living under claude in the pane's
# process tree (your-org/nexus-code#445, extended for #455). ONE walk,
# three space-separated fields on stdout: `<count> <cpu> <reliable>`.
#
#   count    number of top-level background-shell subtrees rooted
#            DIRECTLY under claude — the process-truth analogue of the
#            status-line `N shell` token. This is the #455 reliability
#            win: it is derived from the kernel process tree, so it is
#            immune to a user-customised/version-changed status bar and
#            to a regex coincidentally matching unrelated pane text.
#            On the idle path (turn ended) claude's only remaining shell
#            children are `run_in_background` jobs — foreground Bash-tool
#            shells have exited — so this counts exactly the live
#            background shells. A `sleep`-polling background shell still
#            COUNTS (presence, not CPU, is the detector); the orphan-grace
#            below handles the truly-idle/hung case via `cpu`.
#
#   cpu      sum of utime+stime jiffies over every process INSIDE those
#            background-shell subtrees. Emitted as `bg_cpu=<jiffies>` on
#            the `working-background` line so the watcher's idle probe can
#            tell a background job that is genuinely computing (jiffies
#            advancing across cycles) from a truly-orphaned shell doing
#            nothing (jiffies frozen). CORROBORATION substrate for the
#            orphan-grace cap: a `working-background` exemption whose
#            bg_cpu never advances ages out, so a hung/idle background
#            shell can't exempt a window forever. Absolute jiffies (not a
#            rate) — the probe diffs them across cycles; a constant offset
#            is harmless. Semantics unchanged from #445.
#
#   reliable 1 iff this walk is trustworthy as the AUTHORITATIVE
#            background-shell signal: pgrep is present, pane_pid is a
#            numeric pid whose /proc is readable, AND a claude node was
#            found in the tree. When 0 (fixtures, empty pane_pid,
#            /proc-restricted, no claude found) the caller must fall back
#            to the footer/heartbeat signal rather than trust a possibly
#            blind `0`.
#
# What counts, and why the scoping matters: we walk the pane tree and
# tally shell subtrees rooted UNDER claude. This EXCLUDES claude/node
# itself (its idle event loop always ticks, which would defeat a progress
# test) and EXCLUDES MCP-server subprocesses (spawned by claude directly
# as `node`/`python`/`uv`, never through a shell) — an MCP server's steady
# idle CPU must not masquerade as background-compute progress, nor inflate
# the shell count. The launcher shell hosting claude (the pane's own pid)
# is likewise excluded because it sits ABOVE claude, not under it.
# Verified against the live process tree (your-org/nexus-code#455): an
# idle claude with no background job has zero shell children; a real
# `run_in_background` shell (e.g. a supervisor until-loop) is a direct
# claude child and counts; an MCP server is a `uv`/`python` child and does
# not.
#
# Bounded BFS (depth cap) so a pathological tree can't run away. Prints
# `0 0 0` when there is no live claude, no readable /proc, or pgrep is
# unavailable.
_pane_background_shells() {
    local pane_pid="$1"
    if ! [[ "$pane_pid" =~ ^[0-9]+$ ]] || ! command -v pgrep >/dev/null 2>&1; then
        printf '0 0 0'; return 0
    fi
    local total=0 count=0 proc_ok=0 claude_found=0
    # Oldest background-shell subtree ROOT start time, in clock ticks since
    # boot (`/proc/<pid>/stat` field 22). Converted to an epoch by the caller
    # side of this function. This is what makes the with-children episode age
    # DERIVED rather than stored: it cannot be reset by churn in the child
    # count, by a pane rendering, or by a watcher restart (#455 follow-up, the
    # round-2 skeptic's finding). 0 = no background shell / unknown.
    local oldest_ticks=0
    # Queue entries: "pid:below_claude:parent_in_bgshell".
    local queue="${pane_pid}:0:0" depth
    for depth in 0 1 2 3 4 5 6 7 8 9; do
        [[ -n "$queue" ]] || break
        local next="" entry pid below pinbg
        for entry in $queue; do
            IFS=: read -r pid below pinbg <<<"$entry"
            [[ "$pid" =~ ^[0-9]+$ ]] || continue
            # Parse /proc/<pid>/stat: `pid (comm) state ppid ... utime stime`.
            # comm may contain spaces/parens — split on the LAST ') '.
            # Read via `read <` (NOT `$(< file)` — that command-substitution
            # redirect returns EMPTY for non-self pids under the agent
            # sandbox's /proc handling; `read`/`cat` work, which is why
            # _pane_has_live_claude uses ps rather than $(<)). The brace
            # group carries the `2>/dev/null` over the `<` redirection so a
            # pid that exits between pgrep and the read (a stale queue
            # entry) is skipped silently rather than leaking to stderr.
            local stat comm after
            { IFS= read -r stat < "/proc/$pid/stat"; } 2>/dev/null || continue
            [[ -n "$stat" ]] || continue
            proc_ok=1
            after="${stat##*) }"
            comm="${stat%) *}"; comm="${comm#*(}"
            local -a f=($after)
            # after[] is 0-indexed from `state`: utime=idx11, stime=idx12,
            # starttime (stat field 22) = idx19.
            local utime="${f[11]:-}" stime="${f[12]:-}" starttime="${f[19]:-}"
            local is_shell=0 is_claude=0 in_bg=0
            case "$comm" in
                bash|sh|zsh|dash|ksh|fish|-bash|-zsh|-sh) is_shell=1 ;;
                claude|claude.exe|claude-code) is_claude=1 ;;
            esac
            (( is_claude == 1 )) && claude_found=1
            # A background-shell subtree ROOT: a shell directly under claude
            # whose parent was NOT already inside a bg-shell subtree (so a
            # nested subshell of the same job doesn't double-count).
            if (( below == 1 )) && (( is_shell == 1 )) && (( pinbg == 0 )); then
                count=$(( count + 1 ))
                # Track the OLDEST such root: the episode began when the
                # longest-lived background shell started. Shells coming and
                # going cannot move this so long as the eldest survives.
                if [[ "$starttime" =~ ^[0-9]+$ ]] \
                   && { (( oldest_ticks == 0 )) || (( starttime < oldest_ticks )); }; then
                    oldest_ticks="$starttime"
                fi
            fi
            # This node's CPU counts iff it is under claude AND (it is a
            # shell, or its parent was already inside a bg-shell subtree).
            if (( below == 1 )) && { (( is_shell == 1 )) || (( pinbg == 1 )); }; then
                in_bg=1
                if [[ "$utime" =~ ^[0-9]+$ && "$stime" =~ ^[0-9]+$ ]]; then
                    total=$(( total + utime + stime ))
                fi
            fi
            # Descend. Children are "below claude" once this node is (or
            # is) claude; they inherit this node's bg-shell membership.
            local child_below=$(( below == 1 || is_claude == 1 ? 1 : 0 ))
            local kid kids
            kids=$(pgrep -P "$pid" 2>/dev/null | tr '\n' ' ')
            for kid in $kids; do
                [[ "$kid" =~ ^[0-9]+$ ]] || continue
                next+=" ${kid}:${child_below}:${in_bg}"
            done
        done
        queue=$(printf '%s' "$next" | tr -s ' ')
    done
    local reliable=0
    (( proc_ok == 1 && claude_found == 1 )) && reliable=1
    local oldest_epoch=0
    (( oldest_ticks > 0 )) && oldest_epoch=$(_pane_ticks_to_epoch "$oldest_ticks")
    printf '%d %d %d %d' "$count" "$total" "$reliable" "$oldest_epoch"
}

# Convert a `/proc/<pid>/stat` starttime (clock ticks since boot) to a unix
# epoch: boot time (`btime` in /proc/stat) + ticks / CLK_TCK. Echoes 0 when
# either input is unavailable, which callers treat as "unknown" (never as
# "just started").
_pane_ticks_to_epoch() {
    local ticks="$1" btime="" hz=""
    [[ "$ticks" =~ ^[0-9]+$ ]] && (( ticks > 0 )) || { printf '0'; return 0; }
    local line
    while IFS= read -r line; do
        if [[ "$line" == btime\ * ]]; then btime="${line#btime }"; break; fi
    done < /proc/stat 2>/dev/null
    [[ "$btime" =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
    hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
    [[ "$hz" =~ ^[0-9]+$ ]] && (( hz > 0 )) || hz=100
    printf '%d' $(( btime + ticks / hz ))
}

# ---- heartbeat helpers (issue #74) ---------------------------------------
# Default staleness window: 30 s. Overridable per-invocation via
# --heartbeat-staleness, and (for the main watcher path) via
# `monitor.heartbeat_staleness_seconds` in config/nexus.yml — read by
# the watcher's caller before invoking us, then plumbed through with
# the same flag. Keep this file free of yaml dependence; loading
# config here would pull python3+pyyaml into the hot watcher loop.
_HEARTBEAT_STALENESS_DEFAULT=30

# Longer staleness window applied to `last_turn_end`-anchored
# heartbeats — i.e. Stop-derived idle stamps (issue #129 item 3).
# Default 1800 s = 30 min: long enough to bridge a normal "agent
# idled, operator stepped away, then sent a new prompt" cadence
# without re-falling-through to the renderer mid-stretch. The
# dead-claude gate runs first, so over-trusting an idle stamp for
# a dead pane is impossible — it emits `absent` regardless of
# heartbeat freshness. Overridable per-invocation via
# --heartbeat-turn-end-staleness and (for the watcher path) via
# `monitor.heartbeat_turn_end_staleness_seconds`.
_HEARTBEAT_TURN_END_STALENESS_DEFAULT=1800

# Async-signal staleness: how long after `last_activity` the
# heartbeat's `monitor_handles` / `background_bash_count` /
# `scheduled_wakeup_at` / `external_waits` fields are trusted for
# the idle-refinement path (issue #183). Independent of the
# top-level state-classification staleness so the heartbeat can
# remain authoritative for refinement even when the renderer takes
# over for state. Default 60 s — generous enough to bridge a slow
# tool call between PostToolUse fires; short enough that a wedged
# worker doesn't keep its async signals indefinitely.
_HEARTBEAT_ASYNC_STALENESS_DEFAULT=60

_resolve_heartbeat_dir() {
    # Mirrors monitor/ng's STATE_DIR resolver but lighter — no
    # config/load.sh dependency. The watcher exports NEXUS_ROOT
    # into its process tree so the env-path covers prod.
    if [[ -n "${NEXUS_STATE_DIR:-}" ]]; then
        printf '%s/heartbeat' "$NEXUS_STATE_DIR"
        return 0
    fi
    if [[ -n "${NEXUS_ROOT:-}" ]]; then
        printf '%s/monitor/.state/heartbeat' "$NEXUS_ROOT"
        return 0
    fi
    # Script-relative fallback (matches ng's last-ditch).
    local self_dir
    self_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || self_dir="."
    printf '%s/.state/heartbeat' "$self_dir"
}

# Try to use the worker-side heartbeat as authoritative state.
# Echoes the resolved emit-vocab token on stdout when the heartbeat
# is fresh AND maps to a known state; returns 0. Empty stdout +
# return 1 when missing, stale, malformed, or unmapped — the caller
# falls through to renderer detection in that case.
#
# Staleness anchor selection (issue #129 item 3):
#   - Default: `last_activity` (per-event stamp) with the supplied
#     `staleness` threshold (default 30 s). Right for `busy` /
#     `user_prompt` — if no further event lands for 30 s, the agent
#     may be hung; renderer is then the safer signal.
#   - When `last_turn_end` is present (Stop-hook turn_end token),
#     we use it as the staleness anchor instead, with the LONGER
#     threshold `turn_end_staleness` (default 1800 s = 30 min).
#     Rationale: a Stop event proves the agent's turn truly ended;
#     30 s of subsequent silence doesn't invalidate "idle" the way
#     it would for a busy stamp. The dead-claude gate already runs
#     ahead of this path, so over-trusting a Stop-derived idle for
#     a dead pane is impossible — a dead pane emits `absent`
#     regardless of heartbeat freshness.
_classify_from_heartbeat() {
    local hb_file="$1" now="$2" staleness="$3" turn_end_staleness="${4:-$_HEARTBEAT_TURN_END_STALENESS_DEFAULT}"
    [[ -n "$hb_file" ]] || return 1
    [[ -f "$hb_file" ]] || return 1
    [[ -r "$hb_file" ]] || return 1

    local last_activity state last_turn_end
    if command -v jq >/dev/null 2>&1; then
        last_activity=$(jq -r '.last_activity // empty' "$hb_file" 2>/dev/null) || return 1
        state=$(jq -r '.state // empty' "$hb_file" 2>/dev/null) || return 1
        last_turn_end=$(jq -r '.last_turn_end // empty' "$hb_file" 2>/dev/null) || last_turn_end=""
    else
        # jq absent: grep-based fallback. Heartbeat JSON is single-line
        # so a regex against the file content is safe enough.
        local content
        content=$(<"$hb_file") || return 1
        last_activity=$(grep -oE '"last_activity"[[:space:]]*:[[:space:]]*[0-9]+' <<<"$content" | grep -oE '[0-9]+' | tail -1)
        state=$(grep -oE '"state"[[:space:]]*:[[:space:]]*"[^"]+"' <<<"$content" | sed -E 's/.*"([^"]+)"$/\1/')
        last_turn_end=$(grep -oE '"last_turn_end"[[:space:]]*:[[:space:]]*[0-9]+' <<<"$content" | grep -oE '[0-9]+' | tail -1)
    fi

    [[ -n "$last_activity" ]] || return 1
    [[ "$last_activity" =~ ^[0-9]+$ ]] || return 1
    [[ -n "$state" ]] || return 1

    # Pick the staleness anchor + threshold. last_turn_end (when
    # present and well-formed) wins because Stop is a stronger
    # statement of intent than the per-event stamp.
    local anchor_ts="$last_activity" eff_staleness="$staleness"
    if [[ -n "$last_turn_end" ]] && [[ "$last_turn_end" =~ ^[0-9]+$ ]]; then
        anchor_ts="$last_turn_end"
        eff_staleness="$turn_end_staleness"
    fi

    local age=$(( now - anchor_ts ))
    (( age >= 0 )) || age=0
    (( age <= eff_staleness )) || return 1

    case "$state" in
        busy|user_prompt) printf 'busy';        return 0 ;;
        permission_prompt) printf 'blocked';    return 0 ;;
        idle_prompt)       printf 'idle';       return 0 ;;
        *) return 1 ;;
    esac
}

# ---- async-signal refinement helpers (issue #183) -----------------------
#
# These extract the four async signals (monitor_handles,
# background_bash_count, scheduled_wakeup_at, external_waits) used
# to refine the `idle` verdict into one of:
#   working-background / working-self-paced / idle-orphan-async / idle.
#
# Conventions:
#   - Each helper writes a single key=value to stdout, or exits
#     non-zero / empty stdout when it has nothing to say.
#   - The signals come from two sources: the heartbeat JSON (when
#     fresh enough) and the pane-ANSI capture (footer parsing).
#     Heartbeat is authoritative when both have a value; footer
#     fills in only when heartbeat is missing the field.

# Read `monitor_handles` and `background_bash_count` directly from
# the heartbeat JSON. Returns space-separated `<monitor> <bg>` on
# stdout; missing / corrupt / stale heartbeat ⇒ "0 0".
_heartbeat_handle_counts() {
    local hb_file="$1" now="$2" staleness="$3"
    local result="0 0"
    [[ -n "$hb_file" ]] || { printf '%s' "$result"; return; }
    [[ -f "$hb_file" ]] || { printf '%s' "$result"; return; }
    [[ -r "$hb_file" ]] || { printf '%s' "$result"; return; }
    command -v jq >/dev/null 2>&1 || { printf '%s' "$result"; return; }

    local last_activity mon bg
    last_activity=$(jq -r '.last_activity // empty' "$hb_file" 2>/dev/null) || last_activity=""
    [[ "$last_activity" =~ ^[0-9]+$ ]] || { printf '%s' "$result"; return; }
    local age=$(( now - last_activity ))
    (( age >= 0 )) || age=0
    (( age <= staleness )) || { printf '%s' "$result"; return; }

    mon=$(jq -r '.monitor_handles // 0' "$hb_file" 2>/dev/null) || mon=0
    bg=$(jq -r '.background_bash_count // 0' "$hb_file" 2>/dev/null) || bg=0
    [[ "$mon" =~ ^[0-9]+$ ]] || mon=0
    [[ "$bg" =~ ^[0-9]+$ ]] || bg=0
    printf '%d %d' "$mon" "$bg"
}

# Pane-footer parse. Claude Code surfaces async-handle counts in
# two places: the spinner row above the input (`✻ Cooked for 4s ·
# 1 monitor still running`) and the status line below the input.
# The spinner row carries the canonical phrasing
# `N monitor[s] still running` / `N background bash[es] [still ]running`;
# the status line carries a shorter form that only renders when
# the count is non-zero.
#
# CRITICAL — the status-line phrasing drifted (your-org/nexus-code#445).
# Real Claude Code (verified v2.1.204) renders background shells as a
# `N shell[s]` token, NOT `N background bash[es]`, and combines the two
# counters when both are live:
#
#   -- INSERT -- ⏵⏵ bypass permissions on · gh auth login ·
#      1 shell, 1 monitor · ← for agents
#
# i.e. ` · <cmd> · 1 shell, 1 monitor · ← for agents`. The two
# counters share one ` · … · ` segment, joined by `, `. Standalone
# forms are ` · 2 shells · ` (no monitor) and ` · 1 monitor · ` (no
# shell). This was the proj-x false-idle root cause: a worker
# idling between turns with a live background shell only ever shows
# the status-line form (the spinner "still running" form appears only
# during active tool execution), and the old regex matched neither
# `shell` nor the combined `, N monitor` boundary — so
# background_bash_count stayed 0 and the idle-refinement never emitted
# `working-background`.
#
# Strategy: scan the bottom 15 rows (the spinner sits ~3 rows above
# the input chevron; bigger margin protects against extra status-bar
# rows). Monitor: prefer the spinner "still running" form; else the
# status-line count bounded by ` · `/`, ` on the left and ` · `/`, `
# on the right (accepts both `· 1 monitor ·` and `1 shell, 1 monitor ·`).
# Background shells: the modern `N shell[s]` token bounded by ` · ` on
# the left and `,`/` · ` on the right (`· 2 shells ·`, `· 1 shell,`),
# OR the legacy `N background bash[es] [still ]running` spinner/status
# forms (kept for back-compat + the #183 synthetic fixtures). The
# middle-dot / comma boundaries anchor on the status-line separators,
# which never appear around unrelated transcript prose.
_footer_handle_counts() {
    local plain="$1"
    local bottom mon=0 bg=0
    bottom=$(tail -n 15 <<<"$plain")
    if [[ "$bottom" =~ ([0-9]+)[[:space:]]+monitor[s]?[[:space:]]+still[[:space:]]+running ]]; then
        mon="${BASH_REMATCH[1]}"
    elif [[ "$bottom" =~ [·,][[:space:]]+([0-9]+)[[:space:]]+monitor[s]?[[:space:]]*[·,] ]]; then
        mon="${BASH_REMATCH[1]}"
    fi
    if [[ "$bottom" =~ ·[[:space:]]+([0-9]+)[[:space:]]+shell[s]?[[:space:]]*[·,] ]]; then
        bg="${BASH_REMATCH[1]}"
    elif [[ "$bottom" =~ ([0-9]+)[[:space:]]+background[[:space:]]+(bash|process|bashes|processes)[[:space:]]+(still[[:space:]]+)?running ]]; then
        bg="${BASH_REMATCH[1]}"
    elif [[ "$bottom" =~ ·[[:space:]]+([0-9]+)[[:space:]]+background[[:space:]]+(bash|process|bashes|processes)[[:space:]]+· ]]; then
        bg="${BASH_REMATCH[1]}"
    fi
    printf '%d %d' "$mon" "$bg"
}

# Read `scheduled_wakeup_at` (epoch seconds) from the heartbeat.
# Returns the epoch on stdout when fresh AND > now, empty
# otherwise. The classifier interprets a non-empty stdout as
# "self-paced wakeup pending".
_heartbeat_scheduled_wakeup_at() {
    local hb_file="$1" now="$2" staleness="$3"
    [[ -n "$hb_file" ]] || return 1
    [[ -f "$hb_file" ]] || return 1
    [[ -r "$hb_file" ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1

    local last_activity swa
    last_activity=$(jq -r '.last_activity // empty' "$hb_file" 2>/dev/null) || last_activity=""
    [[ "$last_activity" =~ ^[0-9]+$ ]] || return 1
    local age=$(( now - last_activity ))
    (( age >= 0 )) || age=0
    (( age <= staleness )) || return 1

    swa=$(jq -r '.scheduled_wakeup_at // empty' "$hb_file" 2>/dev/null) || swa=""
    [[ "$swa" =~ ^[0-9]+$ ]] || return 1
    (( swa > now )) || return 1
    printf '%s' "$swa"
}

# Read `external_waits` from the heartbeat and emit a
# comma-separated `<kind>:<id>[,<kind>:<id>…]` summary on stdout
# (capped at 80 chars; longer lists are truncated with `…`).
# Returns 1 with empty stdout when the array is missing, empty, or
# the heartbeat is stale — i.e. there's no orphan-async signal.
_heartbeat_external_waits_summary() {
    local hb_file="$1" now="$2" staleness="$3"
    [[ -n "$hb_file" ]] || return 1
    [[ -f "$hb_file" ]] || return 1
    [[ -r "$hb_file" ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1

    local last_activity
    last_activity=$(jq -r '.last_activity // empty' "$hb_file" 2>/dev/null) || last_activity=""
    [[ "$last_activity" =~ ^[0-9]+$ ]] || return 1
    local age=$(( now - last_activity ))
    (( age >= 0 )) || age=0
    (( age <= staleness )) || return 1

    local summary
    summary=$(jq -r '
        if (.external_waits | type) == "array" then
            (.external_waits | map("\(.kind):\(.id)") | join(","))
        else
            empty
        end
    ' "$hb_file" 2>/dev/null) || return 1
    [[ -n "$summary" ]] || return 1

    # 80-char cap. The `…` is multi-byte; subtract its byte
    # length defensively.
    local cap=80
    if (( ${#summary} > cap )); then
        summary="${summary:0:$(( cap - 1 ))}…"
    fi
    printf '%s' "$summary"
}

# Refine a verdict of `idle` into one of the four async-signal
# states. Emits a single line of the form:
#     <state>[<TAB>orphan_kinds=<csv>]
# on stdout. Caller splits on TAB. The TAB-delimited extra field
# (rather than a separate global) keeps the refinement composable
# with `$(…)` capture — subshells can't write back to the caller's
# variables but they can emit additional structured columns. The
# pattern mirrors `list_idle_transitions` in `_idle_probe.sh`.
#
# Caller passes the pane-plain bytes (for footer parsing), the
# heartbeat path (either may be empty), and the process-tree
# background-shell reading (`pt_bg` count + `pt_reliable`) measured
# once by the caller via _pane_background_shells.
_refine_idle_with_async_signals() {
    local pane_plain="$1" hb_file="$2" now="$3" async_staleness="$4"
    local pt_bg="${5:-0}" pt_reliable="${6:-0}"
    [[ "$pt_bg" =~ ^[0-9]+$ ]] || pt_bg=0

    local hb_mon=0 hb_bg=0
    if [[ -n "$hb_file" ]] && [[ -f "$hb_file" ]]; then
        read -r hb_mon hb_bg < <(_heartbeat_handle_counts \
            "$hb_file" "$now" "$async_staleness")
    fi
    local foot_mon=0 foot_bg=0
    if [[ -n "$pane_plain" ]]; then
        read -r foot_mon foot_bg < <(_footer_handle_counts "$pane_plain")
    fi
    # Monitor handles run INSIDE claude's node process (async tool
    # handles, not child processes), so the process tree can't see them
    # — the footer/heartbeat remains their only source. Heartbeat takes
    # precedence when it reports a positive count; else fall back to the
    # footer. A heartbeat that reports 0 is "no signal" not "definitely
    # zero" (the hook can't introspect claude's internal handle list),
    # so we OR the two sources.
    local mon=$(( hb_mon > foot_mon ? hb_mon : foot_mon ))
    # Background SHELLS are live child processes of claude, so the
    # process tree is GROUND TRUTH for them (your-org/nexus-code#455).
    # When the tree reading is reliable it is AUTHORITATIVE — it
    # overrides the footer regex both UP (a customised/changed status
    # bar that no longer renders the `N shell` token) and DOWN (a regex
    # coincidentally matching unrelated pane text). The footer/heartbeat
    # is consulted ONLY as a fallback when the tree reading is not
    # trustworthy (fixtures, empty pane_pid, /proc-restricted, no claude
    # found). Any residual footer false-positive on the fallback path is
    # still backstopped by the bg_cpu orphan-grace.
    local bg
    if (( pt_reliable == 1 )); then
        bg="$pt_bg"
    else
        bg=$(( hb_bg > foot_bg ? hb_bg : foot_bg ))
    fi

    if (( mon > 0 )) || (( bg > 0 )); then
        # Signal the DRIVER so the caller can scope the orphan-grace
        # cap (your-org/nexus-code#445). A background SHELL (bg>0) is
        # fire-and-forget — claude is NOT woken when it finishes, so a
        # hung one lingers and must be grace-capped via bg_cpu. A
        # Monitor handle (mon>0, bg==0) is self-waking — claude resumes
        # the instant it fires — so it must NEVER be aged out. The
        # `bg_shell=1` marker is consumed by _finalize_idle_verdict and
        # not propagated to the emit line.
        if (( bg > 0 )); then
            printf 'working-background\tbg_shell=1'
        else
            printf 'working-background'
        fi
        return 0
    fi

    if _heartbeat_scheduled_wakeup_at "$hb_file" "$now" "$async_staleness" >/dev/null; then
        printf 'working-self-paced'
        return 0
    fi

    local waits_summary
    if waits_summary=$(_heartbeat_external_waits_summary "$hb_file" "$now" "$async_staleness"); then
        if [[ -n "$waits_summary" ]]; then
            printf 'idle-orphan-async\torphan_kinds=%s' "$waits_summary"
            return 0
        fi
    fi

    printf 'idle'
    return 0
}

# ---- gather pane state ----------------------------------------------------
if [[ -n "$fixture" ]]; then
    [[ -f "$fixture" ]] || { echo "fixture not found: $fixture" >&2; exit 2; }
    pane_ansi=$(<"$fixture")
    win_active="$fix_active"
    win_index="$fix_window"
    win_name="$fix_name"
else
    [[ -z "$target" ]] && usage
    if [[ "$target" =~ ^[0-9]+$ ]]; then
        win="0:$target"
        win_index="$target"
    elif [[ "$target" =~ ^[^:]+:[0-9]+$ ]]; then
        win="$target"
        win_index="${target##*:}"
    else
        usage
    fi
    if ! command -v tmux >/dev/null 2>&1; then
        echo "state=absent active=0 window=${win_index} name="
        exit 0
    fi
    # Bogus-index fail-loud (issue #140). We previously emitted
    # `state=absent name=` + exit 0 for a non-existent window index,
    # which is indistinguishable on stdout from a real window whose
    # claude died (`state=absent name=<actual>`). Operators reading
    # `state=absent` for a typo'd index then concluded "the window is
    # gone" and acted on it. The fix: surface the caller error on
    # stderr, exit 3, emit nothing on stdout so a grep-style probe
    # (`pane-state.sh <idx> | grep state=absent`) cannot false-match.
    #
    # Detection: ask tmux what `#{window_index}` it RESOLVED $win to.
    # Older tmux (2.x) errors on a bogus -t target with rc≠0 + empty
    # stdout; newer tmux (3.x on ubuntu-latest CI) gracefully falls
    # back to the session's active window, returning rc=0 + valid
    # data for the WRONG window. Comparing the resolved index to the
    # requested one catches both modes uniformly.
    actual_idx=$(tmux display-message -p -t "$win" '#{window_index}' 2>/dev/null)
    if [[ -z "$actual_idx" ]] || [[ "$actual_idx" != "$win_index" ]]; then
        echo "pane-state.sh: no such tmux window: ${win_index}" >&2
        exit 3
    fi
    win_name=$(tmux display-message -p -t "$win" '#{window_name}' 2>/dev/null) || win_name=
    win_active=$(tmux display-message -p -t "$win" '#{window_active}' 2>/dev/null) || win_active=0
    [[ -z "$win_active" ]] && win_active=0
    # Pane pid drives the live-claude check that distinguishes `empty`
    # from `absent` when no input row matches. `display-message -p -t
    # <win>` targets the window's active pane.
    pane_pid=$(tmux display-message -p -t "$win" '#{pane_pid}' 2>/dev/null) || pane_pid=
    # -J joins wrapped lines so a multi-line autosuggest renders on one
    # logical row, matching the regexes below.
    pane_ansi=$(tmux capture-pane -t "$win" -p -e -J -S -25 2>/dev/null) || pane_ansi=
fi
# Fixture path: no live process to inspect by default, so the pid check
# is bypassed (callers asserting on `state=empty` against a fixture file
# rely on the renderer-only path). The `--pane-pid` flag is the test-
# surface escape hatch — supply a known-dead pid to exercise the
# liveness gate against a fixture that would otherwise classify alive.
pane_pid="${pane_pid_override:-${pane_pid:-}}"

# Set once the pane is captured (renderer path, or the heartbeat
# idle-refinement capture). Appended to every emit as `content_hash=`
# so the watcher can diff transcript content across cycles. Empty on
# the heartbeat-authoritative busy/blocked fast path (no capture there).
pane_content_hash=""

emit() {
    local state="$1"
    shift
    local extra=""
    if (( $# > 0 )); then
        # Caller passes optional extra fields verbatim (e.g.
        # `reset_at=<token>`). Join with single spaces.
        local IFS=' '
        extra=" $*"
    fi
    [[ -n "$pane_content_hash" ]] && extra+=" content_hash=$pane_content_hash"
    # input_text: what the input box SAYS (see _input_row_text). Computed
    # lazily here, from whatever bytes this path happens to have loaded, so
    # every emit that HAS a capture carries it — the renderer path and the
    # heartbeat idle-refinement path alike — and paths with no capture
    # (heartbeat busy/blocked fast path, `absent`) simply omit it rather
    # than paying a tmux call to invent one. Emitted ONLY when non-empty,
    # so the field's mere presence means "there is text in the box" and
    # existing consumers see a byte-identical line for an empty box.
    if [[ -n "${pane_ansi:-}" ]]; then
        local _row _txt
        # Reuse the row the classifier already found where one exists
        # (renderer path sets `input_row`, heartbeat refinement sets
        # `hb_input_row`); only grep the capture again when neither did.
        _row="${input_row:-${hb_input_row:-}}"
        [[ -n "$_row" ]] || _row=$(_find_input_row "$pane_ansi")
        if [[ -n "$_row" ]]; then
            _txt=$(_input_row_text "$_row")
            [[ -n "$_txt" ]] && extra+=" input_text=$_txt"
        fi
    fi
    printf 'state=%s active=%s window=%s name=%s%s\n' \
        "$state" "$win_active" "$win_index" "$win_name" "$extra"
}

# 0a. Process-liveness gate (hoisted). Runs before the heartbeat path
#     and before any renderer matching. tmux's `remain-on-exit on`
#     keeps the dead pane visible with stale bytes — the chevron, dim
#     cursor, and bright markers all linger after the inner REPL
#     exits, so any regex-only classifier would forever return
#     `idle`/`autosuggest-only`/`busy` for a pane that's actually
#     gone. Process check is ground truth: when no `claude`
#     descendant lives in pane_pid's tree, emit `absent`.
#
#     Skipped when pane_pid is empty: fixture mode (no real process
#     to check) and the rare "newly-spawned window without a
#     pane_pid yet" path both fall through to the existing
#     classification chain.
if [[ -n "$pane_pid" ]] && ! _pane_has_live_claude "$pane_pid"; then
    emit absent
    exit 0
fi

# Resolve the over-limit stamp path early so multiple downstream
# checks can re-use it. The check itself fires AFTER the blocked-
# overlay detection (see 1b below) — when the rate-limit menu is
# up, `_unstick.sh:case_B` needs `state=blocked` to fire its
# auto-Enter cascade. Once the menu is dismissed (or never rendered
# because the hook beat the menu's redraw), the over-limit stamp
# takes over for the entire suspension. Issue #129 item 4 + the
# brief's "case-B cascade MUST still fire" constraint.
ol_file=""
if [[ -n "$over_limit_file_override" ]]; then
    ol_file="$over_limit_file_override"
elif [[ -n "${NEXUS_STATE_DIR:-}" ]] && [[ -n "$win_name" ]]; then
    ol_file="$NEXUS_STATE_DIR/over-limit/$win_name.json"
elif [[ -n "${NEXUS_ROOT:-}" ]] && [[ -n "$win_name" ]]; then
    ol_file="$NEXUS_ROOT/monitor/.state/over-limit/$win_name.json"
fi

_emit_over_limit_from_stamp() {
    local f="$1" reset_at=unknown v
    if command -v jq >/dev/null 2>&1; then
        v=$(jq -r '.reset_at // empty' "$f" 2>/dev/null)
        if [[ -n "$v" ]] && [[ "$v" != "null" ]]; then
            # Mirror the renderer's reset_at normalisation: strip
            # parens, collapse whitespace to `_`, cap at 40 chars.
            v=$(printf '%s' "$v" | tr -d '()' | tr -s '[:space:]' '_' | sed 's/_*$//')
            v="${v:0:40}"
            [[ -n "$v" ]] && reset_at="$v"
        fi
    fi
    emit over-limit "reset_at=$reset_at"
}

# Resolve a stamp's own `reset_at` token to an epoch, relative to the
# instant the stamp was WRITTEN.
#
# This deliberately mirrors `_over_limit_reset_at_to_epoch` in
# `monitor/watcher/_over_limit.sh`. pane-state.sh sources nothing, by
# design, so the two are separate copies. `test-pane-state.sh` pins
# them to the same answers over a shared token table, so a change to
# one that is not made to the other fails the suite.
#
# One semantic difference, and it is deliberate. The watcher's copy
# resolves "3am" against TODAY, because it re-reads a live notice. A
# stamp can be a day old and its token is a bare wall-clock string with
# no date, so this copy resolves against the stamp's own `ts`.
# Resolving a 28h-old stamp against today would name an instant the
# notice never described. That is the trap the DEADLINE FREEZE guard
# closes on the watcher side.
#
# Prints nothing and returns 1 when the token is missing, is `unknown`,
# names a timezone that does not resolve, or does not parse. Every one
# of those cases leaves the TTL as the only bound, which is the
# behaviour that shipped before.
_over_limit_stamp_tz_resolves() {
    local tz="$1" dir
    [[ -n "$tz" ]] || return 1
    [[ "$tz" =~ ^[A-Za-z0-9_+/.-]+$ ]] || return 1
    [[ "$tz" != *..* ]] || return 1
    dir="${TZDIR:-/usr/share/zoneinfo}"
    [[ -d "$dir" ]] || return 0
    [[ -f "$dir/$tz" ]]
}

_over_limit_stamp_reset_epoch() {
    local token="$1" ts="$2" time_part tz_part day epoch
    [[ -n "$token" && "$token" != "unknown" && "$token" != "null" ]] || return 1
    [[ "$ts" =~ ^[0-9]+$ ]] || return 1
    if [[ "$token" == *_* ]]; then
        time_part="${token%%_*}"
        tz_part="${token#*_}"
    else
        time_part="$token"
        tz_part=""
    fi
    if [[ -n "$tz_part" ]]; then
        _over_limit_stamp_tz_resolves "$tz_part" || return 1
        day=$(TZ="$tz_part" date -d "@$ts" +%Y-%m-%d 2>/dev/null) || return 1
        [[ -n "$day" ]] || return 1
        epoch=$(TZ="$tz_part" date -d "$day $time_part" +%s 2>/dev/null)
    else
        day=$(date -d "@$ts" +%Y-%m-%d 2>/dev/null) || return 1
        [[ -n "$day" ]] || return 1
        epoch=$(date -d "$day $time_part" +%s 2>/dev/null)
    fi
    [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
    # The reset named by a notice is always AFTER the notice.
    (( epoch <= ts )) && epoch=$(( epoch + 86400 ))
    printf '%d' "$epoch"
}

# Anti-latch TTL on the hook-written stamp. The stamp's cleanup
# contract is "the Stop hook on the next successful turn removes it"
# — but a pane whose settings lost the Stop entry (respawn with stale
# settings, manual launch) would otherwise read over-limit FOREVER,
# and a permanently-suppressed watcher channel is a deadlock worse
# than any wasted paste. A stamp older than the TTL (default 27h:
# the longest "resets <clock-time>" horizon is 24h, plus margin) is
# treated as expired — ignored and best-effort deleted, falling
# through to the renderer detection, which re-detects a GENUINE
# ongoing suspension from the live pane text.
#
# THE STAMP'S OWN `reset_at` IS THE PRIMARY BOUND (jacob-greene/nexus#79).
# The TTL used to be the only rule, so a stamp whose stated reset had
# passed an hour ago kept suppressing for the rest of 27h. Measured on
# 2026-08-24: three stamps all named a 7:10pm reset, all were 27 minutes
# past it, none expired, and one of the three windows was visibly
# running a tool call. The TTL is the wrong instrument for that, because
# it measures the stamp's AGE and the question is whether the suspension
# the stamp describes is over.
#
# Two bounds now, either sufficient:
#   (a) the stamp's own reset, plus a grace — when `reset_at` parses.
#   (b) the 27h TTL — the backstop, and the only bound when `reset_at`
#       is absent, `unknown`, or unparseable.
#
# The grace exists because the reset instant is the earliest the pane
# can resume, not the instant it does. It defaults to 1800s, the same
# floor the watcher's `_over_limit_grace_default` uses, so both sides of
# the system forgive the same overrun.
# Returns 0 when the stamp is expired (caller skips it).
_over_limit_stamp_expired() {
    local f="$1" now ts ttl grace token reset_epoch
    ttl="${MONITOR_OVER_LIMIT_STAMP_TTL_SECONDS:-97200}"
    [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=97200
    grace="${MONITOR_OVER_LIMIT_STAMP_GRACE_SECONDS:-1800}"
    [[ "$grace" =~ ^[0-9]+$ ]] || grace=1800
    now="${now_override:-$(date +%s)}"
    ts=""
    if command -v jq >/dev/null 2>&1; then
        ts=$(jq -r '.ts // empty' "$f" 2>/dev/null)
    fi
    # No parseable ts (jq missing / corrupt stamp): fall back to the
    # file's mtime so a corrupt stamp still ages out.
    if ! [[ "$ts" =~ ^[0-9]+$ ]]; then
        ts=$(date +%s -r "$f" 2>/dev/null) || ts=""
    fi
    [[ "$ts" =~ ^[0-9]+$ ]] || return 0  # unreadable ⇒ treat as expired (fail open)
    # (a) The stamp's own stated reset. Same normalisation the emit path
    #     uses, so both read one token shape.
    if command -v jq >/dev/null 2>&1; then
        token=$(jq -r '.reset_at // empty' "$f" 2>/dev/null)
        if [[ -n "$token" ]] && [[ "$token" != "null" ]]; then
            token=$(printf '%s' "$token" | tr -d '()' | tr -s '[:space:]' '_' | sed 's/_*$//')
            token="${token:0:40}"
            if reset_epoch=$(_over_limit_stamp_reset_epoch "$token" "$ts"); then
                (( now > reset_epoch + grace )) && return 0
            fi
        fi
    fi
    # (b) Backstop.
    (( now - ts > ttl ))
}

# 0. Heartbeat substrate (issue #74). When the per-window heartbeat
#    file is fresh, claude's own hook signal is authoritative — it
#    cuts through renderer ambiguity (paste re-render, mid-spinner,
#    scroll). Stale, missing, malformed, or unmapped state ⇒ fall
#    through to the renderer detection below. We resolve the file
#    path AFTER win_name is known so each window gets its own
#    heartbeat keyed on the tmux window name.
if [[ -z "$hb_file_override" ]]; then
    hb_dir=$(_resolve_heartbeat_dir)
    hb_file="$hb_dir/$win_name.json"
else
    hb_file="$hb_file_override"
fi
hb_now="${now_override:-$(date +%s)}"
hb_staleness="${staleness_override:-$_HEARTBEAT_STALENESS_DEFAULT}"
[[ "$hb_staleness" =~ ^[0-9]+$ ]] || hb_staleness=$_HEARTBEAT_STALENESS_DEFAULT
hb_turn_end_staleness="${turn_end_staleness_override:-$_HEARTBEAT_TURN_END_STALENESS_DEFAULT}"
[[ "$hb_turn_end_staleness" =~ ^[0-9]+$ ]] || hb_turn_end_staleness=$_HEARTBEAT_TURN_END_STALENESS_DEFAULT
hb_async_staleness="${async_staleness_override:-$_HEARTBEAT_ASYNC_STALENESS_DEFAULT}"
[[ "$hb_async_staleness" =~ ^[0-9]+$ ]] || hb_async_staleness=$_HEARTBEAT_ASYNC_STALENESS_DEFAULT

# Wrapper that refines `idle` into the four-way async classifier.
# Other states pass through unchanged. The renderer fallback
# branches further down also need this refinement; centralising
# it here keeps the three call sites aligned. Sets the global
# `refined_state` and `refined_extra` so the caller can pass both
# to `emit` without subshell variable-propagation woes.
refined_state=""
refined_extra=""
_finalize_idle_verdict() {
    local raw="$1"
    refined_extra=""
    if [[ "$raw" != "idle" ]]; then
        refined_state="$raw"
        return 0
    fi
    # Measure the background-shell process subtree ONCE
    # (your-org/nexus-code#455): the count+reliability feed the bg
    # detection (authoritative when reliable) and the cpu feeds the
    # orphan-grace. Test overrides short-circuit the /proc walk:
    #   --bg-shells N  → count=N, reliable=1 (exercise the process-tree
    #                    authoritative path in fixtures).
    #   --bg-cpu N     → legacy cpu-only injection; leaves the tree
    #                    reading UNreliable so the footer/heartbeat drives
    #                    bg (preserves pre-#455 fixture semantics).
    #   --bg-oldest-start EPOCH → inject the oldest background-shell start
    #                    epoch (the DERIVED episode start) for fixtures.
    local pt_count=0 pt_cpu=0 pt_reliable=0 pt_oldest=0
    if [[ -n "$bg_shells_override" ]]; then
        pt_count="$bg_shells_override"; pt_reliable=1
        pt_cpu="${bg_cpu_override:-0}"
        pt_oldest="${bg_oldest_start_override:-0}"
    elif [[ -n "$bg_cpu_override" ]]; then
        pt_cpu="$bg_cpu_override"; pt_reliable=0
        pt_oldest="${bg_oldest_start_override:-0}"
    else
        read -r pt_count pt_cpu pt_reliable pt_oldest \
            < <(_pane_background_shells "${pane_pid:-}")
    fi
    local out
    out=$(_refine_idle_with_async_signals \
        "${pane_plain:-}" "$hb_file" "$hb_now" "$hb_async_staleness" \
        "$pt_count" "$pt_reliable")
    # Split on the first TAB. Refinement output is either
    # `<state>` or `<state>\t<extra>`.
    local raw_extra=""
    if [[ "$out" == *$'\t'* ]]; then
        refined_state="${out%%$'\t'*}"
        raw_extra="${out#*$'\t'}"
    else
        refined_state="$out"
    fi
    # A `bg_shell=1` marker (your-org/nexus-code#445) is INTERNAL — it
    # flags a SHELL-driven working-background (grace-capped) vs a
    # Monitor-handle one (self-waking, never aged out). Consume it
    # here; only a genuine emit-extra (`orphan_kinds=…`) propagates.
    local bg_shell=0
    if [[ "$raw_extra" == "bg_shell=1" ]]; then
        bg_shell=1
    elif [[ -n "$raw_extra" ]]; then
        refined_extra="$raw_extra"
    fi
    # Attach the background-shell CPU counter to a SHELL-driven
    # `working-background` verdict so the watcher's idle probe can age
    # out an orphaned (non-computing) background shell. Uses the
    # `--bg-cpu` override when supplied (fixtures/tests), else measures
    # the live pane subtree. NOT emitted for a Monitor-handle
    # working-background: absence of `bg_cpu=` tells the probe to leave
    # that exemption uncapped.
    if [[ "$refined_state" == "working-background" ]] && (( bg_shell == 1 )); then
        [[ "$pt_cpu" =~ ^[0-9]+$ ]] || pt_cpu=0
        [[ "$pt_count" =~ ^[0-9]+$ ]] || pt_count=0
        # Emit the live background-shell COUNT and the reliability of the
        # process-tree walk alongside the CPU counter (your-org/nexus-code#455
        # refine). The watcher's idle probe needs `bg_shells` to key its
        # idle-with-children backoff + the wrap-up-with-children inconsistency
        # detector, and `bg_reliable` to know whether the count is
        # authoritative (process-tree ground truth) or a footer-fallback
        # guess it must not make reap decisions on. On the fallback path
        # (pt_reliable=0) the count is 0/unknown and the probe keeps the
        # legacy #445 flat orphan-grace behaviour.
        #
        # `bg_oldest_start` is the start epoch of the OLDEST background-shell
        # root — the with-children EPISODE start, read straight off the
        # process tree. The probe derives the episode age from it instead of
        # storing a clock, so no child-count churn, no pane rendering (an
        # `autosuggest-only` ghost cycle), and no watcher restart can reset
        # the absolute ceiling (#455 follow-up, round-2 skeptic finding).
        [[ "$pt_oldest" =~ ^[0-9]+$ ]] || pt_oldest=0
        refined_extra="${refined_extra:+$refined_extra }bg_shells=$pt_count bg_reliable=$pt_reliable bg_cpu=$pt_cpu bg_oldest_start=$pt_oldest"
    fi
}

if [[ -n "$win_name" ]] || [[ -n "$hb_file_override" ]]; then
    if hb_state=$(_classify_from_heartbeat "$hb_file" "$hb_now" "$hb_staleness" "$hb_turn_end_staleness"); then
        # When the heartbeat says `idle`, we still want to refine
        # into working-background / working-self-paced /
        # idle-orphan-async if the async signals warrant it. The
        # refinement reads the same heartbeat file (plus the pane
        # footer when present), so we materialise pane_plain
        # eagerly here on the heartbeat path. Heartbeat-path
        # workers haven't read pane_ansi yet; do a small capture
        # ONLY when refinement applies (when raw verdict is idle).
        if [[ "$hb_state" == "idle" ]]; then
            # Lazy footer capture: only when refinement is needed
            # AND we're not in fixture mode (where pane_ansi was
            # supplied). Cost: one tmux call. Skipped on fixture
            # path because the fixture bytes are already in
            # pane_ansi (set later in the file). We re-use any
            # already-loaded pane_ansi instead.
            if [[ -z "${pane_ansi:-}" ]] && [[ -z "$fixture" ]] \
               && command -v tmux >/dev/null 2>&1; then
                pane_ansi=$(tmux capture-pane -t "$win" -p -e -J -S -25 2>/dev/null) || pane_ansi=
            fi
            if [[ -n "${pane_ansi:-}" ]]; then
                pane_plain=$(printf '%s' "$pane_ansi" | _strip_ansi)
                pane_content_hash=$(_content_hash "$pane_plain")
                # Operator-typing refinement (issue #196). The
                # heartbeat's `idle_prompt` only proves the agent's
                # turn ended — the hook cannot see the operator
                # typing into the input box afterwards, and the
                # Stop-anchored staleness window (default 30 min)
                # means the renderer fallback may not run for the
                # whole stretch, leaving genuine typing invisible
                # to every caller. Check the bright-text marker on
                # the input row and emit `user-typing` instead.
                # Autosuggest ghost text is dim-only and cannot
                # false-trigger; the blocked-overlay case never
                # reaches here (its heartbeat state is
                # `permission_prompt` → blocked).
                hb_input_row=$(_find_input_row "$pane_ansi")
                if [[ -n "$hb_input_row" ]] && _detect_user_typing "$hb_input_row"; then
                    emit user-typing
                    exit 0
                fi
            fi
            _finalize_idle_verdict "$hb_state"
            hb_state="$refined_state"
        fi
        emit "$hb_state" ${refined_extra:+"$refined_extra"}
        exit 0
    fi
fi

if [[ -z "$pane_ansi" ]]; then
    emit absent
    exit 0
fi

pane_plain=$(printf '%s' "$pane_ansi" | _strip_ansi)
# Transcript-region digest for the change-corroboration signal
# (your-org/your-nexus#205 follow-up). Computed once here so every
# renderer-path emit below carries it.
pane_content_hash=$(_content_hash "$pane_plain")

# 1. Blocked overlay first — its prompt rows contain `❯` too and would
#    otherwise be misclassified as the Claude input row. This MUST
#    run before the over-limit-stamp check (1b) so that when the
#    rate-limit interactive menu is up, the watcher's case-B cascade
#    (`monitor/watcher/_unstick.sh`) still sees `state=blocked` and
#    fires the auto-Enter that dismisses it. The hook-driven
#    over-limit stamp (1b) takes over once the menu is gone.
if _has_blocked_overlay "$pane_plain"; then
    emit blocked
    exit 0
fi

# 1b. Over-limit stamp from the StopFailure hook (issue #129 item 4).
#     `monitor/hooks/over-limit-emit.sh` writes
#     `$STATE_DIR/over-limit/<window>.json` exclusively for
#     error_type=rate_limit events. When present (and the rate-limit
#     menu isn't currently up), the worker is functionally suspended
#     until the weekly Opus reset — emit `state=over-limit` from the
#     structured signal. The renderer scrape at 1c remains as a
#     fallback for inherited panes / forks without
#     `worker-settings.json`. Cleared by the Stop hook on the next
#     successful turn.
if [[ -n "$ol_file" ]] && [[ -f "$ol_file" ]]; then
    if _over_limit_stamp_expired "$ol_file"; then
        # Stale stamp (Stop-clear never fired). Drop it and fall
        # through — the renderer scrape below re-detects a genuine
        # ongoing suspension; a recovered pane classifies normally.
        rm -f "$ol_file" 2>/dev/null || true
    else
        _emit_over_limit_from_stamp "$ol_file"
        exit 0
    fi
fi

# 1c. Over-limit text scrape (issue #87 fallback). The canonical
#     "You've hit your limit · resets <time>" text replaces the
#     input row; detected before the input-row search because the
#     chevron is absent in this state. Now serves as a fallback for
#     panes that didn't fire the StopFailure hook under our watch.
#
#     Live work outranks the notice (jacob-greene/nexus#217). The
#     scrape window slides, so a resumed agent keeps its old notice in
#     reach for ~15 more non-blank rows while it paints a live spinner.
#     An agent cannot be suspended and running at once, so when an
#     input row exists and live work is painted AFTER the notice, skip
#     the scrape and let step 3 classify. Live work is either marker
#     `_detect_busy` reads: `esc to interrupt` below the input row
#     (live chrome), or a token counter between the last notice row
#     and the input row. A token row ABOVE the notice is the turn the
#     limit cut off, not live work, and must not mask a real
#     suspension (#217 skeptic F1). No input row is the shape where the
#     notice replaces the box; that path is unchanged. Because the
#     watcher records an over-limit-state.tsv row only from a
#     `state=over-limit` verdict, this also stops a busy pane from
#     re-latching that row.
ol_input_ln=$(grep -nF "❯${NBSP}" <<<"$pane_plain" | tail -1 | cut -d: -f1)
ol_notice_ln=$(grep -nE "$_OVER_LIMIT_HEADLINE_RE" <<<"$pane_plain" | tail -1 | cut -d: -f1)
if [[ -n "$ol_input_ln" ]] \
   && { awk -v s="$ol_input_ln" 'NR>s' <<<"$pane_plain" | grep -qF 'esc to interrupt' \
        || awk -v s="${ol_notice_ln:-0}" -v e="$ol_input_ln" 'NR>s && NR<e' <<<"$pane_plain" \
             | grep -qE '[↓↑] +[0-9]+(\.[0-9]+)?[kKmM]? +tokens'; }; then
    :
elif _detect_over_limit "$pane_plain"; then
    reset_at=$(_extract_over_limit_reset "$pane_plain") || reset_at=unknown
    [[ -n "$reset_at" ]] || reset_at=unknown
    emit over-limit "reset_at=$reset_at"
    exit 0
fi

# 2. Locate the Claude input row (line containing `❯<NBSP>`). Use the
#    plain-text variant for the line-number anchor — busy detection
#    needs to scan only the immediate vicinity.
input_row=$(_find_input_row "$pane_ansi")
if [[ -z "$input_row" ]]; then
    # No input chevron found. Three interpretations, ordered:
    #   (a) Claude TUI is mid-render (issue #47): the chevron was
    #       briefly cleared and not yet re-painted, even though the
    #       pane is alive and busy. The token-counter spinner is a
    #       strong "claude is alive and generating" marker
    #       independent of chevron presence; prefer `busy`.
    #   (b) Claude is alive but rendering a non-spinner intermediate
    #       state (paste re-render, status-bar swap). Emit `empty` —
    #       a transient state the orchestrator should re-poll
    #       rather than treat as a dead process.
    #   (c) No live claude in the pane's process tree: the inner
    #       REPL has truly exited (or this pane never hosted one).
    #       Emit `absent`.
    bottom_ln=$(wc -l <<<"$pane_plain")
    if _detect_busy "$pane_plain" "$bottom_ln"; then
        emit busy
        exit 0
    fi
    if [[ -n "$pane_pid" ]] && _pane_has_live_claude "$pane_pid"; then
        emit empty
        exit 0
    fi
    emit absent
    exit 0
fi
input_ln=$(grep -nF "❯${NBSP}" <<<"$pane_plain" | tail -1 | cut -d: -f1)
[[ -z "$input_ln" ]] && input_ln=$(wc -l <<<"$pane_plain")

# 3. Inspect input-row contents and busy spinner.
busy=0
has_autosuggest=0
has_bright=0
empty_input=0

_detect_busy "$pane_plain" "$input_ln" && busy=1
_detect_user_typing "$input_row" && has_bright=1
_detect_autosuggest "$input_row" && has_autosuggest=1
_detect_empty_input "$input_row" && empty_input=1

# 4. Decide. Order matters — bright user text supersedes everything
#    (orchestrator must never trample real user input). Busy comes
#    next so an autosuggest visible during a long-running step is not
#    mistaken for an idle ready-to-paste pane.
#
# The `idle` branch is refined into working-background /
# working-self-paced / idle-orphan-async / idle by
# `_finalize_idle_verdict` per issue #183. Other branches pass
# through. `extra_fields` carries `orphan_kinds=…` when the refine
# picks idle-orphan-async (only emit-extra populated in this file).
if (( has_bright )); then
    emit user-typing
elif (( busy )); then
    emit busy
elif (( has_autosuggest )); then
    # An autosuggest ghost is a RENDERING of the input row. It says nothing
    # about whether the process tree has live children, and ghost text renders
    # identically to real input — the very signal that must not be trusted.
    # Refine it exactly as the empty-input branch is refined
    # (your-org/nexus-code#455 follow-up, round-2 skeptic): a worker holding a
    # live background shell is `working-background` whether or not its input
    # row happens to be drawing a ghost that poll. Treating the ghost as
    # evidence of "no children" let a single cosmetic cycle silently reset the
    # watcher's absolute ceiling.
    #
    # Fails CLOSED: `_finalize_idle_verdict` only PROMOTES an idle verdict
    # (idle → working-background / working-self-paced / idle-orphan-async).
    # When the tree cannot be walked it falls back to the footer/heartbeat and,
    # failing those too, leaves the verdict unrefined — so an UNKNOWN child set
    # is never mistaken for an EMPTY one. Only when nothing promotes does the
    # pane read `autosuggest-only`, its original meaning: idle, ready to paste.
    _finalize_idle_verdict idle
    if [[ "$refined_state" == "idle" ]]; then
        emit autosuggest-only
    else
        emit "$refined_state" ${refined_extra:+"$refined_extra"}
    fi
elif (( empty_input )); then
    _finalize_idle_verdict idle
    emit "$refined_state" ${refined_extra:+"$refined_extra"}
else
    emit empty
fi
