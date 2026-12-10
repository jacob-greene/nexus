#!/usr/bin/env bash
# Build synthetic fixtures for state-classifier states that are awkward
# to capture live (user-typing requires the user to actually be typing;
# blocked overlays only appear when a permission prompt fires).
#
# These fixtures replicate the exact byte sequences Claude Code emits.
# Run from the worktree root: monitor/watcher/fixtures/synthesize.sh

set -euo pipefail
cd "$(dirname "$0")"

ESC=$'\x1b'
NBSP=$'\xc2\xa0'

# --- idle: empty input box, past-tense spinner, no token counter -----------
{
    printf '%s\n\n' "${ESC}[39m● Routine watcher emit acknowledged. Workers queued.${ESC}[0m"
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 12s${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # Empty input row: chevron + NBSP + reverse-video space + reset.
    printf '%s\n' "${ESC}[38;5;246m❯${NBSP}${ESC}[7m ${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '  ${ESC}[38;5;246m◉ Opus 4.7 (1M context) │ █▎░░░░░░░▓ 124K/1.0M${ESC}[0m\n'
    printf '  ${ESC}[38;5;246m-- INSERT -- ⏵⏵ bypass permissions on${ESC}[0m\n'
} > idle-empty-synthetic.ansi

# --- idle: a cc 2.1.339+ AskUserQuestion overlay QUOTED above idle chrome --
# The quoted block carries the `N. Type something else` row and the
# lower-case footer, but the idle REPL chrome sits at the bottom. The
# live-ness gate in pane-state.sh::_has_askuq_overlay must reject it.
{
    printf '%s\n' '● Here is the new overlay shape:' '' \
        '  Which color should the demo use?' \
        '  ❯ 1. Blue' \
        '    4. Type something else' \
        '  ↑/↓ to navigate · enter to select · esc to cancel' '' \
        '● That is the row the detector keys on. Continuing.' ''
    cat idle-empty-synthetic.ansi
} > idle-askuq-quoted-cc2.1.341-synthetic.ansi

# --- user-typing: bright-text marker on input row --------------------------
# Per the research-agent's note: typed prefix renders bright (\x1b[38;5;231m)
# with the cursor cell at the end of the typed text.
{
    printf '%s\n\n' "${ESC}[38;5;246m✻ Cogitated for 8s${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # `❯<NBSP>` then bright "review the diff" then reverse-video cursor at end.
    printf '%s\n' "${ESC}[39m❯${NBSP}${ESC}[38;5;231mreview the diff${ESC}[0m${ESC}[7m ${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '  ${ESC}[38;5;246m-- INSERT -- ⏵⏵ bypass permissions on${ESC}[0m\n'
} > user-typing-synthetic.ansi

# --- user-typed prefix + autosuggest tail (cursor between) -----------------
# The orchestrator should classify this as user-typing (bright wins), not
# autosuggest-only — even though the autosuggest dim-marker is present.
{
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 4s${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # `❯<NBSP>` then bright "mer" + reverse-video "g" + dim "e the PR".
    printf '%s\n' "${ESC}[39m❯${NBSP}${ESC}[38;5;231mmer${ESC}[7mg${ESC}[0;2m${ESC}[39m${ESC}[49me the PR${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '  ${ESC}[38;5;246m-- INSERT -- ⏵⏵ bypass permissions on${ESC}[0m\n'
} > user-typing-with-autosuggest-tail-synthetic.ansi

# --- blocked: permission prompt --------------------------------------------
# Mirrors the exact strings _unstick.sh anchors on.
{
    printf '%s\n' '● Bash(cat /etc/shadow)'
    printf '%s\n' '  Do you want to proceed?'
    printf '%s\n' "${ESC}[7m❯ 1. Yes${ESC}[0m"
    printf '%s\n' '  2. Yes, and allow access to /etc/shadow'
    printf '%s\n' '  3. No'
} > blocked-permission-synthetic.ansi

# --- blocked: rate-limit menu ----------------------------------------------
{
    printf '%s\n' 'Claude usage limit reached.'
    printf '%s\n' 'What do you want to do?'
    printf '%s\n' "${ESC}[7m❯ 1. Stop and wait for limit to reset${ESC}[0m"
    printf '%s\n' '  2. Switch to a different model'
} > blocked-ratelimit-synthetic.ansi

# --- blocked: AskUserQuestion chip-bar dialog (Case D, dialog-guard) -------
# Shape rendered by Claude Code when the agent dispatches the
# `AskUserQuestion` tool. The chip-row at the top carries the
# selectable chips + ✔ Submit; the numbered options below match the
# question's choices, with the always-present penultimate `Type
# something.` and trailing `Chat about this` (separated by a
# horizontal rule). The two literal strings `Type something.` and
# `Chat about this` together form the load-bearing detection
# signature — see `_has_askuq_overlay` in `monitor/pane-state.sh`
# and the matching Case-D branch in `monitor/watcher/_unstick.sh`.
{
    printf '%s\n' "${ESC}[2m←${ESC}[0m  ${ESC}[7m☐ option 1${ESC}[0m  ☐ option 2  ✔ Submit  ${ESC}[2m→${ESC}[0m"
    printf '\n'
    printf 'How should we proceed with the migration?\n'
    printf '\n'
    printf '%s\n' "${ESC}[7m❯ 1. Run the backfill in batches${ESC}[0m"
    printf '%s\n' '  2. Run the backfill in one pass'
    printf '%s\n' '  3. Defer the migration to next sprint'
    printf '%s\n' '  4. Type something.'
    printf '%s\n' "${ESC}[2m─────────────────────────────────────────────${ESC}[0m"
    printf '%s\n' '  5. Chat about this'
} > blocked-askuq-synthetic.ansi

# --- over-limit: canonical notice (issue #87) ------------------------------
# Renders in place of the input box when claude's weekly Opus limit is
# exhausted. The middle-dot separator and the (timezone) parenthetical
# are part of the canonical shape; the second line is the in-app
# "/extra-usage" hint Claude Code prints.
{
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 1h 12m${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '%s\n' "${ESC}[39mYou've hit your limit · resets 3am (America/Los_Angeles)${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;246m/extra-usage to finish what you're working on.${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '  ${ESC}[38;5;246m◉ Opus 4.7 (1M context) │ █▎░░░░░░░▓ 124K/1.0M${ESC}[0m\n'
} > over-limit-canonical-synthetic.ansi

# --- over-limit: terse variant (no timezone parenthetical) -----------------
# Some Claude Code versions render the bare time without the (tz). Same
# detection key (the "You've hit your limit · resets <time>" pair) but
# tests reset_at extraction on the shorter shape.
{
    printf '%s\n\n' "${ESC}[38;5;246m✻ Cogitated for 22m${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '%s\n' "${ESC}[39mYou've hit your limit · resets 11pm${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;246m/extra-usage to finish what you're working on.${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
} > over-limit-terse-synthetic.ansi

# --- over-limit: cc 2.1.268 budget-exhaustion notice -----------------------
# Claude Code 2.1.268 added a limit notice with a different shape
# (jacob-greene/nexus#173). It defeated the pre-#173 detector twice over:
# the word "limit" is absent, and the apostrophe in "team's" was not in
# the flavor-token character class. It also carries NO reset time, so the
# old unconditional "resets <time>" companion requirement rejected it as
# well. This fixture is the exact shape, byte for byte.
{
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 41m${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '%s\n' "${ESC}[39mYou've hit your team's shared budget. Switch to another model to continue.${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '  ${ESC}[38;5;246m◉ Opus 4.7 (1M context) │ █▎░░░░░░░▓ 124K/1.0M${ESC}[0m\n'
} > over-limit-shared-budget-cc2.1.268-synthetic.ansi

# --- idle pane whose WINDOW holds the notice as QUOTED SOURCE ---------------
# The 2026-09-10 false latch, reproduced. An agent editing the detector
# had its own file-edit diff rendered onto its pane; the scrape read the
# diff line as a painted notice and the watcher armed a 20.7 h hold on a
# live, working window. The stored token was `3am_America/Los_Angeles"`
# — the trailing double quote is the source line's closing quote.
#
# Unlike idle-overlimit-text-in-scrollback-synthetic.ansi, the text here
# is INSIDE the scan window, not padded out of it. Only the provenance
# filter (`_over_limit_drop_quoted_source`) can reject it. Every line is
# copied verbatim from a real captured pane.
{
    printf '%s\n' "${ESC}[39m● Read the detector and the fixtures${ESC}[0m"
    cat <<'QUOTED_SOURCE'
     107:#   over-limit       - the canonical "You've hit your <flavor> limit ·
      551 +#     You've hit your team's shared budget. Switch to another model to continue.
      334 +    "You've hit your weekly limit · resets 3am (America/Los_Angeles)")
  ⎿  echo "You've hit your team's shared budget. /model to switch models." \
     - `You've hit your team's shared budget. /model to switch models.`
QUOTED_SOURCE
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 8s${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # Empty input row: chevron + NBSP + reverse-video space + reset.
    printf '%s\n' "${ESC}[38;5;246m❯${NBSP}${ESC}[7m ${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
} > idle-overlimit-quoted-source-in-window-synthetic.ansi

# --- idle pane with the over-limit text in scrollback (false-positive guard)
# The user's last turn referenced the over-limit message verbatim — but
# the current pane is idle (empty input box). pane-state.sh must NOT
# classify this as over-limit because the trigger text scrolled out of
# the bottom-15-row anchor window. We pad with filler lines to push the
# scrollback reference above the anchor.
{
    printf '%s\n' "${ESC}[39m● user pasted: \"You've hit your limit · resets 3am (America/Los_Angeles)\"${ESC}[0m"
    printf '%s\n' "${ESC}[39m● Worker: I see — that's the canonical over-limit shape.${ESC}[0m"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
        printf '%s\n' "${ESC}[38;5;240m  ... padding row $i ...${ESC}[0m"
    done
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 8s${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # Empty input row: chevron + NBSP + reverse-video space + reset.
    printf '%s\n' "${ESC}[38;5;246m❯${NBSP}${ESC}[7m ${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
} > idle-overlimit-text-in-scrollback-synthetic.ansi

# --- busy: message queued behind an in-flight turn (jacob-greene/nexus#27) --
# A follow-up pasted into a busy worker is QUEUED. Claude Code then replaces
# the input row with a dim `Press up to edit queued messages` and draws the
# queued text above the box, which pushes the spinner and its token counter
# more than 10 rows above the input row. The one busy marker left in reach
# is `esc to interrupt`, in the footer BELOW the input row. The input row,
# rules and footer replicate a live cc frame byte for byte, with two footer
# items dropped: `1 shell` (which would promote the verdict through the
# background-shell path and mask the defect) and a `gh auth` hint. The
# queued text is neutral filler. Before the fix this pane read as
# `autosuggest-only` (idle); retire-preflight passed it as safe to retire.
{
    printf '%s\n\n' "${ESC}[38;5;174m✻${ESC}[39m ${ESC}[38;5;174mWhisking… (2m 10s · ↓ 4.1k tokens)${ESC}[39m"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        printf '%s\n' "  ${ESC}[48;5;237m  ${ESC}[38;5;231m   queued follow-up line $i${ESC}[39m${ESC}[49m"
    done
    printf '%s\n' "${ESC}[38;5;244m──────────────────────────────${ESC}[39m"
    printf '%s\n' "${ESC}[38;5;246m❯${NBSP}${ESC}[2m${ESC}[39mPress${ESC}[0m${ESC}[39m${ESC}[49m ${ESC}[2mup${ESC}[0m${ESC}[39m${ESC}[49m ${ESC}[2mto${ESC}[0m${ESC}[39m${ESC}[49m ${ESC}[2medit${ESC}[0m${ESC}[39m${ESC}[49m ${ESC}[2mqueued${ESC}[0m${ESC}[39m${ESC}[49m ${ESC}[2mmessages${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m──────────────────────────────${ESC}[39m"
    printf '%s\n' "${ESC}[39m  ${ESC}[38;5;211m⏵⏵ bypass permissions on${ESC}[38;5;246m · esc to interrupt · ← for agents · ↓ to manage${ESC}[39m"
} > busy-queued-message-synthetic.ansi

# --- idle pane quoting the busy hint ABOVE the input row (#27 guard) --------
# The #27 fix reads `esc to interrupt` as busy, but only in the rows BELOW
# the input row. This idle pane carries the phrase in transcript rows just
# above the box, inside the 10-row token-counter window. It must still
# classify `idle`: a scan that strayed above the input row would flip it.
{
    printf '%s\n' "${ESC}[39m● The footer reads \`esc to interrupt\` while a turn runs.${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;246m  ⎿  ✻ Whisking… (esc to interrupt)${ESC}[0m"
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 6s${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # Empty input row: chevron + NBSP + reverse-video space + reset.
    printf '%s\n' "${ESC}[38;5;246m❯${NBSP}${ESC}[7m ${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '  ${ESC}[38;5;246m⏵⏵ bypass permissions on (shift+tab to cycle)${ESC}[0m\n'
} > idle-esc-hint-in-transcript-synthetic.ansi

# --- busy: resumed after an over-limit notice (jacob-greene/nexus#217) ------
# An agent suspended by its limit and then resumed keeps the old notice on
# screen while it works. The notice stays inside the over-limit scrape
# window until ~15 more non-blank rows are painted. This pane carries a
# genuine canonical notice AND a live spinner, token counter and
# `esc to interrupt` footer. It must classify `busy`: live work outranks a
# notice the agent has already moved past. Before the fix it read
# `over-limit`, and the watcher recorded an over-limit-state.tsv row for
# a working agent.
{
    printf '%s\n\n' "${ESC}[38;5;246m✻ Brewed for 1h 12m${ESC}[0m"
    printf '%s\n' "${ESC}[39mYou've hit your limit · resets 3am (America/Los_Angeles)${ESC}[0m"
    printf '%s\n\n' "${ESC}[38;5;246m/extra-usage to finish what you're working on.${ESC}[0m"
    printf '%s\n\n' "${ESC}[39m> continue${ESC}[0m"
    printf '%s\n\n' "${ESC}[39m● Resuming: running the test suite.${ESC}[0m"
    printf '%s\n\n' "${ESC}[38;5;174m✻${ESC}[39m ${ESC}[38;5;174mWhisking… (1m 3s · ↓ 2.1k tokens)${ESC}[39m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # Empty input row: chevron + NBSP + reverse-video space + reset.
    printf '%s\n' "${ESC}[38;5;246m❯${NBSP}${ESC}[7m ${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '%s\n' "${ESC}[39m  ${ESC}[38;5;211m⏵⏵ bypass permissions on${ESC}[38;5;246m · esc to interrupt${ESC}[39m"
} > busy-resumed-after-overlimit-synthetic.ansi

# --- over-limit: stale token row ABOVE the notice (#217 skeptic F1) --------
# Inverse guard for the #217 fix. A live token counter outranks the notice
# only when it sits BELOW the notice. Here the token row is from the turn
# the limit cut off: it sits above the notice, inside the 10-row busy
# window, and the footer has no `esc to interrupt`. The pane is genuinely
# suspended and must classify `over-limit`. A guard that asked only "is
# there a token row within 10 rows of the input" read it as `busy`.
{
    printf '%s\n\n' "${ESC}[38;5;174m✻${ESC}[39m ${ESC}[38;5;174mWhisking… (1m 3s · ↓ 2.1k tokens)${ESC}[39m"
    printf '%s\n' "${ESC}[39mYou've hit your limit · resets 3am (America/Los_Angeles)${ESC}[0m"
    printf '%s\n\n' "${ESC}[38;5;246m/extra-usage to finish what you're working on.${ESC}[0m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    # Empty input row: chevron + NBSP + reverse-video space + reset.
    printf '%s\n' "${ESC}[38;5;246m❯${NBSP}${ESC}[7m ${ESC}[0m${ESC}[39m${ESC}[49m"
    printf '%s\n' "${ESC}[38;5;244m─${ESC}[0m"
    printf '  ${ESC}[38;5;246m⏵⏵ bypass permissions on (shift+tab to cycle)${ESC}[0m\n'
} > over-limit-stale-token-row-above-synthetic.ansi

echo "synthesized $(ls -1 *-synthetic.ansi | wc -l) fixtures"
