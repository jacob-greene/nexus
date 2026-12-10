#!/usr/bin/env bash
# Unit tests for `ng dashboard` and its sub-verbs (cmd_dashboard /
# cmd_dashboard_get / cmd_dashboard_put / _overview_number in
# monitor/ng).
#
# Run: bash monitor/watcher/test-ng-dashboard.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.
#
# Strategy: PATH-shadow `gh` to capture endpoint+method and to return
# canned issue meta. Drive `ng dashboard get|put` and inspect captured
# argv + stdout + the side effects on $STATE_DIR (cache file, freshness
# timestamp).
#
# Coverage map (from your-org/nexus-code#60):
#   cmd_dashboard dispatch — usage on missing / unknown subcommand.
#   _overview_number — config-pinned (github.overview_issue_number)
#     short-circuits cache + live API; cache file short-circuits
#     live API; live API issues label-filtered GET on cold path and
#     writes the cache.
#   cmd_dashboard_get — extracts only middle between
#     <!-- NEXUS_DASHBOARD_START --> and <!-- NEXUS_DASHBOARD_END -->;
#     misses markers → structured die; missing body → die.
#   cmd_dashboard_put — splice-merges new middle into the existing
#     issue body (preserves prefix + suffix); empty body input → die;
#     missing markers → die; cache file mirrors new middle; freshness
#     timestamp file written under $STATE_DIR.
#
# Size budget (jacob-greene/nexus, dashboard-bound): the dashboard grew
# unbounded to 213 KB / 195 lines because nothing checked it at write
# time. DASH_MAX_* in monitor/ng is the check; these tests pin its
# asymmetry and its accounting:
#   _dashboard_stats_tsv — per-section bytes/lines/entries/largest-entry;
#     entries = top-level list items AND markdown table rows (the shape
#     `## In-flight` is actually written in), separator rows excluded;
#     a multi-line entry is charged its continuation lines.
#   cmd_dashboard_validate — HARD failure (exit 1) on any budget breach,
#     each DASH_MAX_* rule isolated by a fixture that trips only it.
#   cmd_dashboard_put — LOUD warning, never blocks: an operator must be
#     able to push a status update in a hurry. Body lands intact.
#   cmd_dashboard_get — default stdout stays byte-compatible (warning is
#     stderr-only); `--stat` prints the breakdown and NEVER the body,
#     which is the context blowout the flag exists to prevent.
#   Every breach message carries the REMEDY (prune to live windows,
#     archive the old body), not merely the number.

set -uo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/_test_helpers.sh"

WORK=$(mktemp -d -t nexus-ng-dashboard-XXXXXX)
trap 'rm -rf "$WORK"' EXIT

# --allow-default so the stub falls through to printf "$2" on unknown
# keys (e.g. nexus.root default, monitor.interval_seconds default).
setup_fake_nexus "$WORK/nexus" --allow-default
NG="$FAKE_NEXUS/monitor/ng"

# config/load.sh defaults to no pinned overview number (overview_issue_number
# returns the supplied default ""). Specific tests override this by
# regenerating load.sh inline.
write_pinned_overview() {
    local pinned="${1:-}"   # numeric value, or "" for unset
    cat > "$FAKE_NEXUS/config/load.sh" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in
    github.repo)                    printf 'default-org/default-repo' ;;
    github.user_login)              printf 'test-user' ;;
    github.overview_issue_number)   printf '%s' '$pinned' ;;
    *) [[ \$# -ge 2 ]] && { printf '%s' "\$2"; exit 0; }; exit 2 ;;
esac
STUB
    chmod +x "$FAKE_NEXUS/config/load.sh"
}
write_pinned_overview ""

STUB_DIR="$WORK/bin"
CAPTURE="$WORK/gh-calls.txt"
BODY_CAPTURE="$WORK/gh-body.txt"

# `gh` stub:
#   GET    /repos/.../issues?labels=nexus:overview... — returns a
#          single-element array carrying number=37 (the "live" overview).
#          MOCK_API_ATTEMPT_FAIL=N: first N calls return [] so we can
#          exercise the retry-with-backoff path.
#   GET    /repos/.../issues/<n>                       — returns canned
#          body with DASH_START..DASH_END markers or honors MOCK_BODY.
#   PATCH  /repos/.../issues/<n>                       — returns the
#          html_url. The piped JSON body is captured for inspection.
#   anything else                                      — empty JSON.
make_gh_stub "$STUB_DIR/gh" "$CAPTURE" --with-body-capture "$BODY_CAPTURE" <<'CASES'
    */issues\?labels=nexus:overview*|*/issues?labels=nexus:overview*)
        # Two patterns: gh sometimes URL-encodes `?` differently, but
        # _overview_number passes the literal `?labels=` in the endpoint
        # path — so the second pattern wins.
        attempt_state="${MOCK_ATTEMPT_STATE_FILE:-/dev/null}"
        attempt=0
        if [[ -f "$attempt_state" ]]; then
            attempt=$(<"$attempt_state")
        fi
        attempt=$(( attempt + 1 ))
        printf '%d' "$attempt" > "$attempt_state"
        if [[ -n "${MOCK_API_ATTEMPT_FAIL:-}" && \
              "$attempt" -le "$MOCK_API_ATTEMPT_FAIL" ]]; then
            printf '[]'
        else
            printf '[{"number":37,"title":"Nexus overview"}]'
        fi
        ;;
    */issues/[0-9]*)
        # Numeric-tail path: GET /repos/.../issues/<n> or PATCH same.
        # `[0-9]*` is load-bearing — if a caller (e.g. _overview_number
        # die-in-subshell) yields an empty issue number, the endpoint
        # becomes `/issues/` (no digit). Refusing to match falls into
        # the catchall `{}` arm so the test surfaces the upstream
        # failure instead of papering over it.
        # Per-test body override lives in $MOCK_BODY_FILE if set; else
        # canned full body with markers + a 3-line dashboard middle.
        if [[ "$method" == "PATCH" ]]; then
            printf '%s' '{"html_url":"https://mock.example/issues/37"}'
            return 0 2>/dev/null || exit 0
        fi
        if [[ -n "${MOCK_BODY_FILE:-}" && -f "${MOCK_BODY_FILE:-}" ]]; then
            jq -Rs '{body: .}' < "$MOCK_BODY_FILE"
        else
            printf '%s' '{"body":"prefix line\n<!-- NEXUS_DASHBOARD_START -->\nold middle line 1\nold middle line 2\n<!-- NEXUS_DASHBOARD_END -->\nsuffix line\n"}'
        fi
        ;;
    *)
        printf '%s' '{}'
        ;;
CASES

NEUTRAL_CWD="$WORK/neutral"
mkdir -p "$NEUTRAL_CWD"

run_ng() {
    local _out_var="$1" _err_var="$2" _rc_var="$3"; shift 3
    local _stdout _stderr _rc _out_tmp _err_tmp
    _out_tmp=$(mktemp); _err_tmp=$(mktemp)
    : > "$CAPTURE"; : > "$BODY_CAPTURE"
    # Reset the attempt counter per call so MOCK_API_ATTEMPT_FAIL is
    # consistent within a single ng invocation.
    : > "$WORK/gh-attempt"
    ( cd "$NEUTRAL_CWD" && run_hermetic \
        NEXUS_STATE_DIR="$WORK/state" \
        PATH="$STUB_DIR:$PATH" \
        MOCK_BODY_FILE="${MOCK_BODY_FILE:-}" \
        MOCK_API_ATTEMPT_FAIL="${MOCK_API_ATTEMPT_FAIL:-}" \
        MOCK_ATTEMPT_STATE_FILE="$WORK/gh-attempt" \
        -- "$NG" "$@" ) >"$_out_tmp" 2>"$_err_tmp"
    _rc=$?
    _stdout=$(<"$_out_tmp"); _stderr=$(<"$_err_tmp")
    rm -f "$_out_tmp" "$_err_tmp"
    printf -v "$_out_var" '%s' "$_stdout"
    printf -v "$_err_var" '%s' "$_stderr"
    printf -v "$_rc_var"  '%s' "$_rc"
}

# ---- Test 1: dispatch — missing / unknown subcommand --------------------

echo '=== ng dashboard (no subcommand) → usage on stderr, exit 1 ==='
run_ng out err rc dashboard
assert_eq        "exit 1"                            "$rc" "1"
assert_contains  "stderr names get|put"              "$err" "ng dashboard get|put"

echo '=== ng dashboard bogus → usage on stderr, exit 1 ==='
run_ng out err rc dashboard bogus
assert_eq        "exit 1"                            "$rc" "1"
assert_contains  "stderr names get|put"              "$err" "ng dashboard get|put"

# ---- Test 2: _overview_number — config-pinned short-circuits ----------

echo '=== github.overview_issue_number=99 → no live API call ==='
write_pinned_overview 99
# Pre-populate the cache file with a different number to prove the
# pinned value (99) wins over both cache and live API.
mkdir -p "$WORK/state"
printf '111' > "$WORK/state/overview-number"
run_ng out err rc dashboard get
assert_eq        "exit 0"                            "$rc" "0"
calls=$(<"$CAPTURE")
assert_contains  "GET hits pinned number 99"         "$calls" "/repos/default-org/default-repo/issues/99"
assert_not_contains "no labels lookup when pinned"   "$calls" "labels=nexus:overview"
assert_not_contains "no fallback to cache=111"       "$calls" "/issues/111"
write_pinned_overview ""

# ---- Test 3: _overview_number — cache file wins over live API --------

echo '=== overview_issue_number unset, cache=88 → no live API call ==='
mkdir -p "$WORK/state"
printf '88' > "$WORK/state/overview-number"
run_ng out err rc dashboard get
assert_eq        "exit 0"                            "$rc" "0"
calls=$(<"$CAPTURE")
assert_contains  "GET hits cached number 88"         "$calls" "/repos/default-org/default-repo/issues/88"
assert_not_contains "no labels lookup when cached"   "$calls" "labels=nexus:overview"
rm -f "$WORK/state/overview-number"

# ---- Test 4: _overview_number — live API on cold path, then cache ------

echo '=== cold path → labels GET → writes cache file ==='
rm -rf "$WORK/state"
run_ng out err rc dashboard get
assert_eq        "exit 0"                            "$rc" "0"
calls=$(<"$CAPTURE")
assert_contains  "labels-filtered lookup on cold"    "$calls" "/repos/default-org/default-repo/issues?labels=nexus:overview&state=open"
assert_contains  "GET hits resolved number 37"       "$calls" "/repos/default-org/default-repo/issues/37"
# Side effect: cache file written.
assert_file_exists "overview-number cache file"      "$WORK/state/overview-number"
cached=$(<"$WORK/state/overview-number")
assert_eq        "cache file content = 37"           "$cached" "37"

# ---- Test 5: _overview_number — retry/backoff on transient empty -------
#
# MOCK_API_ATTEMPT_FAIL=2 → first two label-filtered calls return [],
# third returns the canned single-element array. _overview_number
# retries up to 3 times with exponential backoff — so the third
# attempt is the success.

echo '=== labels GET returns [] twice, succeeds on third → exit 0 ==='
rm -rf "$WORK/state"
MOCK_API_ATTEMPT_FAIL=2 run_ng out err rc dashboard get
assert_eq        "exit 0 after retry"                "$rc" "0"
# 3 labels-filter calls captured in argv.
labels_calls=$(grep -c "labels=nexus:overview" <<<"$(<"$CAPTURE")" || true)
assert_eq        "3 labels-filter calls captured"    "$labels_calls" "3"

# ---- Test 6: _overview_number — all retries fail → structured die ------

echo '=== labels GET returns [] all 3 times → exit 1, die message ==='
rm -rf "$WORK/state"
MOCK_API_ATTEMPT_FAIL=99 run_ng out err rc dashboard get
assert_eq        "exit 1 after all retries fail"     "$rc" "1"
assert_contains  "die message names 3 attempts"      "$err" "3 attempts"
assert_contains  "die message names pin escape"      "$err" "github.overview_issue_number"

# ---- Test 7: cmd_dashboard_get — extracts only middle between markers ---

echo '=== ng dashboard get → middle-only output ==='
write_pinned_overview 37
rm -rf "$WORK/state"
run_ng out err rc dashboard get
assert_eq        "exit 0"                            "$rc" "0"
# Canned body's middle has exactly two lines.
assert_contains  "middle line 1 in output"           "$out" "old middle line 1"
assert_contains  "middle line 2 in output"           "$out" "old middle line 2"
# Prefix/suffix lines should NOT appear in the middle-only output.
assert_not_contains "no prefix line"                 "$out" "prefix line"
assert_not_contains "no suffix line"                 "$out" "suffix line"
# Side effect: middle cached at $STATE_DIR/dashboard.md.
assert_file_exists "dashboard.md cache"              "$WORK/state/dashboard.md"
cached_middle=$(<"$WORK/state/dashboard.md")
assert_contains  "cache mirrors middle line 1"       "$cached_middle" "old middle line 1"
assert_not_contains "cache excludes prefix"          "$cached_middle" "prefix line"

# ---- Test 8: cmd_dashboard_get — missing markers → die ----------------

echo '=== overview body lacks markers → exit 1 ==='
no_markers="$WORK/no-markers.body"
printf 'just a body without markers\n' > "$no_markers"
MOCK_BODY_FILE="$no_markers" run_ng out err rc dashboard get
assert_eq        "exit 1 on no markers"              "$rc" "1"
assert_contains  "die mentions markers missing"      "$err" "dashboard markers missing"

# ---- Test 9: cmd_dashboard_get — empty body → die ---------------------

echo '=== overview body empty → exit 1 ==='
empty_body="$WORK/empty.body"
: > "$empty_body"
MOCK_BODY_FILE="$empty_body" run_ng out err rc dashboard get
assert_eq        "exit 1 on empty body"              "$rc" "1"
assert_contains  "die names empty body"              "$err" "empty body"

# ---- Test 10: cmd_dashboard_put — splice merges new middle ------------

echo '=== ng dashboard put → PATCH body preserves prefix/suffix ==='
new_middle="$WORK/new-middle.md"
printf 'NEW DASHBOARD LINE A\nNEW DASHBOARD LINE B\n' > "$new_middle"
rm -rf "$WORK/state"
run_ng out err rc dashboard put --body-file "$new_middle"
assert_eq        "exit 0"                            "$rc" "0"
assert_contains  "stdout prints PATCH html_url"      "$out" "https://mock.example/issues/37"
calls=$(<"$CAPTURE")
assert_contains  "PATCH endpoint hits issue 37"      "$calls" "-X PATCH /repos/default-org/default-repo/issues/37"
# The PATCH body has shape {"body": "<full merged content>"} — extract
# and inspect.
merged=$(jq -r '.body' < "$BODY_CAPTURE")
assert_contains  "merged body keeps prefix line"     "$merged" "prefix line"
assert_contains  "merged body keeps suffix line"     "$merged" "suffix line"
assert_contains  "merged body has new line A"        "$merged" "NEW DASHBOARD LINE A"
assert_contains  "merged body has new line B"        "$merged" "NEW DASHBOARD LINE B"
assert_not_contains "old middle line 1 dropped"      "$merged" "old middle line 1"
assert_not_contains "old middle line 2 dropped"      "$merged" "old middle line 2"
# Markers still in place around the new middle.
assert_contains  "DASH_START preserved"              "$merged" "<!-- NEXUS_DASHBOARD_START -->"
assert_contains  "DASH_END preserved"                "$merged" "<!-- NEXUS_DASHBOARD_END -->"

# Side effects:
#   - dashboard.md cache mirrors the new middle (not the merged body).
#   - dashboard-updated.ts written as a freshness marker.
cached_middle=$(<"$WORK/state/dashboard.md")
assert_contains  "cache reflects new line A"         "$cached_middle" "NEW DASHBOARD LINE A"
assert_not_contains "cache excludes prefix"          "$cached_middle" "prefix line"
assert_file_exists "freshness timestamp written"     "$WORK/state/dashboard-updated.ts"
ts_content=$(<"$WORK/state/dashboard-updated.ts")
# date -Is shape: YYYY-MM-DDThh:mm:ss±HH:MM (or +0000).
if [[ "$ts_content" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2} ]]; then
    printf '  PASS: freshness timestamp has ISO-8601 shape\n'
    PASS=$(( PASS + 1 ))
else
    printf '  FAIL: freshness timestamp not ISO-8601: %q\n' "$ts_content" >&2
    FAIL=$(( FAIL + 1 ))
fi

# ---- Test 11: cmd_dashboard_put — empty body → die --------------------

echo '=== ng dashboard put with empty body → exit 1 ==='
: > "$WORK/empty-put.md"
run_ng out err rc dashboard put --body-file "$WORK/empty-put.md"
assert_eq        "exit 1 on empty body"              "$rc" "1"
assert_contains  "die names empty dashboard body"    "$err" "empty dashboard body"

# ---- Test 12: cmd_dashboard_put — body file missing → die ------------

echo '=== ng dashboard put --body-file /nonexistent → exit 1 ==='
run_ng out err rc dashboard put --body-file "$WORK/does-not-exist.md"
assert_eq        "exit 1"                            "$rc" "1"
assert_contains  "die names missing body file"       "$err" "body file not found"

# ---- Test 13: cmd_dashboard_put — overview body lacks markers → die ----

echo '=== overview body lacks markers + put → exit 1, no PATCH ==='
MOCK_BODY_FILE="$no_markers" run_ng out err rc dashboard put --body-file "$new_middle"
assert_eq        "exit 1 on no markers"              "$rc" "1"
assert_contains  "die mentions markers missing"      "$err" "dashboard markers missing"
calls=$(<"$CAPTURE")
assert_not_contains "no PATCH on marker failure"     "$calls" "-X PATCH"

# ---- Test 14: cmd_dashboard_put — unknown flag → die ------------------

echo '=== ng dashboard put --bogus → exit 1 ==='
run_ng out err rc dashboard put --bogus value --body-file "$new_middle"
assert_eq        "exit 1"                            "$rc" "1"
assert_contains  "die names unknown flag"            "$err" "unknown flag: --bogus"

# ---- Test 15: cmd_dashboard_scaffold — emits all required sections ----

echo '=== ng dashboard scaffold → all six required sections, exit 0 ==='
run_ng out err rc dashboard scaffold
assert_eq        "exit 0"                            "$rc" "0"
for _s in "## Identity" "## Infra" "## Services" "## In-flight" \
          "## Awaiting operator" "## Recent landings"; do
    assert_contains "scaffold has '$_s'"             "$out" "$_s"
done
# Identity section must POINT at the identity block, not duplicate it.
assert_not_contains "scaffold ## Identity is a pointer, not a copy" \
                    "$out" "nexus-identity:start"

# ---- Test 16: cmd_dashboard_validate — complete body → exit 0 ---------

echo '=== ng dashboard validate (complete body) → exit 0 ==='
complete_dash="$WORK/complete-dash.md"
printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\nx\n## Awaiting operator\nx\n## Recent landings\nx\n' > "$complete_dash"
run_ng out err rc dashboard validate --body-file "$complete_dash"
assert_eq        "exit 0 on complete body"           "$rc" "0"
assert_contains  "validate reports OK"               "$out" "all 6 required sections present"

# ---- Test 17: cmd_dashboard_validate — incomplete → exit 1, names gaps -

echo '=== ng dashboard validate (incomplete body) → exit 1, lists missing ==='
incomplete_dash="$WORK/incomplete-dash.md"
printf '## Identity\nx\n## Infra\nx\n' > "$incomplete_dash"
run_ng out err rc dashboard validate --body-file "$incomplete_dash"
assert_eq        "exit 1 on incomplete body"         "$rc" "1"
# Multi-word section names must print intact (no word-splitting).
assert_contains  "names '## Awaiting operator'"      "$err" "## Awaiting operator"
assert_contains  "names '## Recent landings'"        "$err" "## Recent landings"
# The verdict must reach stdout on failure too (#132), with the counts.
assert_contains  "FAIL verdict on stdout"            "$out" "dashboard validate: FAIL (4 missing, 0 duplicated, 0 over budget)"
assert_not_contains "no FAIL verdict on stderr"      "$err" "dashboard validate: FAIL"

echo '=== scaffold minus one section → FAIL verdict on stdout, exit 1 (#132) ==='
run_ng out err rc dashboard scaffold
printf '%s\n' "$out" | grep -v '^## Services$' > "$WORK/scaffold-minus-one.md"
run_ng out err rc dashboard validate --body-file "$WORK/scaffold-minus-one.md"
assert_eq        "exit 1 unchanged"                  "$rc" "1"
assert_eq        "stdout is exactly the verdict"     "$out" "dashboard validate: FAIL (1 missing, 0 duplicated, 0 over budget)"

# ---- Test 17b: empty stdin / terminal stdin (#216, #200) ---------------

echo '=== ng dashboard validate, no flag, empty stdin → names the source (#216) ==='
_err_tmp=$(mktemp)
PATH="$STUB_DIR:$PATH" STATE_DIR="$WORK/state" NEXUS_STATE_DIR="$WORK/state" \
    "$NG" dashboard validate </dev/null >/dev/null 2>"$_err_tmp"
rc=$?; err=$(<"$_err_tmp")
assert_eq        "exit 1 on empty stdin"             "$rc" "1"
assert_contains  "says no flag and stdin was empty"  "$err" "empty dashboard body (no --body-file given; stdin was empty)"
: > "$WORK/empty-validate.md"
run_ng out err rc dashboard validate --body-file "$WORK/empty-validate.md"
assert_eq        "exit 1 on empty body file"         "$rc" "1"
assert_not_contains "file case does not blame stdin" "$err" "stdin was empty"
run_ng out err rc dashboard validate --help
assert_contains  "usage names stdin as the default"  "$out$err" "[--body-file <path> | body on stdin]"

if command -v script >/dev/null 2>&1; then
    echo '=== ng dashboard validate, no flag, stdin is a TTY → refuses, no hang (#200) ==='
    # `script` gives the child a pseudo-terminal on stdin. The `sleep`
    # keeps script's own stdin open, so a `cat` on the pty would block
    # until the timeout (exit 124) rather than see EOF.
    tty_out=$(sleep 8 | PATH="$STUB_DIR:$PATH" NEXUS_STATE_DIR="$WORK/state" \
        script -qec "timeout 5 '$NG' dashboard validate; echo inner_rc=\$?" /dev/null 2>&1)
    assert_not_contains "no timeout (exit 124)"       "$tty_out" "inner_rc=124"
    assert_contains  "exit 1 on terminal stdin"       "$tty_out" "inner_rc=1"
    assert_contains  "names the terminal-stdin cause" "$tty_out" "stdin is a terminal"
else
    echo '  SKIP: `script` not installed; TTY-stdin case not exercised'
fi

# ---- Test 18: scaffold output passes validate (schema self-consistency) -

echo '=== ng dashboard scaffold | validate → exit 0 (schema is self-consistent) ==='
run_ng out err rc dashboard scaffold
printf '%s\n' "$out" > "$WORK/scaffolded.md"
run_ng out2 err2 rc2 dashboard validate --body-file "$WORK/scaffolded.md"
assert_eq        "scaffold passes its own validate"  "$rc2" "0"

# ---- Test 19: cmd_dashboard_put — warns (not blocks) on missing sections

echo '=== ng dashboard put (missing sections) → WARNS on stderr but still PATCHes ==='
run_ng out err rc dashboard put --body-file "$incomplete_dash"
assert_eq        "exit 0 — warn, never block"        "$rc" "0"
assert_contains  "stderr carries the WARNING"        "$err" "WARNING"
assert_contains  "warn lists a missing section"      "$err" "## Services"
calls=$(<"$CAPTURE")
assert_contains  "PATCH still issued despite warn"   "$calls" "-X PATCH"

# ---- size-budget fixtures ----------------------------------------------
#
# Each fixture carries all six required sections so the ONLY thing that
# can fail is the size budget — that isolation is what makes the
# assertions below meaningful. Each trips exactly one DASH_MAX_* rule.

# (a) too many entries in one section: 30 > DASH_MAX_SECTION_ENTRIES (24),
#     while section bytes stay well under DASH_MAX_SECTION_BYTES.
many_entries_dash="$WORK/many-entries-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\n'
    for _i in $(seq 1 30); do printf -- '- window w%02d · topic · busy\n' "$_i"; done
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$many_entries_dash"

# (b) one bullet with a long prose tail: > DASH_MAX_ENTRY_BYTES (800),
#     while entry COUNT (1) and section bytes stay in budget. This is the
#     shape the real runaway took — narrative hanging off a single entry.
big_entry_dash="$WORK/big-entry-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\n'
    printf -- '- window w01 · topic · busy\n'
    for _i in $(seq 1 40); do
        printf '  narrative line %02d padding padding padding padding\n' "$_i"
    done
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$big_entry_dash"

# (c) death by a thousand cuts: every section under its own byte budget,
#     but the total exceeds DASH_MAX_BYTES (12000). Prose only, so the
#     entry rules cannot fire.
total_bytes_dash="$WORK/total-bytes-dash.md"
: > "$total_bytes_dash"
for _s in "## Identity" "## Infra" "## Services" "## In-flight" \
          "## Awaiting operator" "## Recent landings"; do
    printf '%s\n' "$_s" >> "$total_bytes_dash"
    for _i in $(seq 1 40); do
        printf 'prose line %02d padding padding padding padding padding padding\n' \
            "$_i" >> "$total_bytes_dash"
    done
done

# ---- Test 20: validate — oversize body → exit 1 + actionable advice ----

echo '=== ng dashboard validate (too many entries) → exit 1, names the rule ==='
run_ng out err rc dashboard validate --body-file "$many_entries_dash"
assert_eq        "exit 1 on entry-count breach"      "$rc" "1"
assert_contains  "stderr names the size budget"      "$err" "over size budget"
assert_contains  "names the offending section"       "$err" "## In-flight has 30 entries"
# The warning must say what to DO, not merely that a number is large.
assert_contains  "advice: prune to live windows"     "$err" "tmux list-windows"
assert_contains  "advice: history belongs in reports" "$err" "ng report-init"
assert_contains  "advice: archive before pruning"    "$err" "ng upload"
assert_contains  "advice: where to retune"           "$err" "DASH_MAX_"
# Schema is intact, so the missing-section path must NOT fire.
assert_not_contains "no false missing-section report" "$err" "missing required section"
assert_contains  "FAIL verdict counts the breach"    "$out" "dashboard validate: FAIL (0 missing, 0 duplicated, 1 over budget)"

echo '=== ng dashboard validate (one huge entry) → exit 1, entry-bytes rule ==='
run_ng out err rc dashboard validate --body-file "$big_entry_dash"
assert_eq        "exit 1 on entry-bytes breach"      "$rc" "1"
assert_contains  "names single-entry byte breach"    "$err" "## In-flight has a single entry of"
# Multi-line bullets are charged their full weight — the count rule must
# not fire on a single bullet, proving the bytes came from continuation.
assert_not_contains "entry COUNT rule stays quiet"   "$err" "entries (budget"

echo '=== ng dashboard validate (sections small, total large) → exit 1 ==='
run_ng out err rc dashboard validate --body-file "$total_bytes_dash"
assert_eq        "exit 1 on total-bytes breach"      "$rc" "1"
assert_contains  "names the whole-dashboard budget"  "$err" "whole dashboard is"
# Per-section rules must stay quiet: this fixture is death by a thousand cuts.
assert_not_contains "no per-section byte breach"     "$err" "is 4"

# (d) ONE section over DASH_MAX_SECTION_BYTES (4000) while the whole body
#     stays under DASH_MAX_BYTES (12000) and no entry rule can fire (prose
#     only, no list items or table rows). Without this fixture the
#     section-bytes axis is unasserted in the positive direction — raising
#     the constant to 40000, or deleting its branch outright, left the
#     suite green. Caught by the skeptic pass on jacob-greene/nexus#36.
one_big_section_dash="$WORK/one-big-section-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\n'
    # ~60 chars x 90 lines = ~5.4 KB in this section; total stays ~5.5 KB.
    for _i in $(seq 1 90); do
        printf 'prose line %02d padding padding padding padding padding\n' "$_i"
    done
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$one_big_section_dash"

echo '=== ng dashboard validate (one fat section, small total) → exit 1 ==='
run_ng out err rc dashboard validate --body-file "$one_big_section_dash"
assert_eq        "exit 1 on section-bytes breach"    "$rc" "1"
assert_contains  "names the section byte breach"     "$err" "## In-flight is 4873 bytes (budget 4000)"
# Isolation: the total is well under budget and there are no entries at all,
# so no other rule may fire.
assert_not_contains "total-bytes rule stays quiet"   "$err" "whole dashboard is"
assert_not_contains "entry rules stay quiet"         "$err" "entries (budget"
assert_not_contains "entry-bytes rule stays quiet"   "$err" "single entry of"

# (e) the real format: `## In-flight` is written as a markdown TABLE, so
#     the entry rules must count table rows or they are dead code on the
#     one section that actually ran away. 30 data rows > 24.
table_rows_dash="$WORK/table-rows-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\n'
    printf '| Window | State | Work |\n|---|---|---|\n'
    for _i in $(seq 1 30); do printf '| `w%02d` | busy | topic |\n' "$_i"; done
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$table_rows_dash"

echo '=== ng dashboard validate (30-row In-flight table) → exit 1 on entries ==='
run_ng out err rc dashboard validate --body-file "$table_rows_dash"
assert_eq        "exit 1 on table-row entry breach"  "$rc" "1"
# 30 data rows + 1 header row = 31; the `|---|` separator must NOT count.
assert_contains  "counts table rows, not separator"  "$err" "## In-flight has 31 entries"

echo '=== ng dashboard validate (3-row In-flight table) → exit 0 ==='
small_table_dash="$WORK/small-table-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\n'
    printf '| Window | State | Work |\n|---|---|---|\n'
    for _i in 1 2 3; do printf '| `w%02d` | busy | topic |\n' "$_i"; done
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$small_table_dash"
run_ng out err rc dashboard validate --body-file "$small_table_dash"
assert_eq        "a live-windows-sized table passes" "$rc" "0"

# ---- Test 20b2: prose after a table is NOT charged to the last row (#120) --
#
# A markdown table row cannot span lines, so a table-row entry ends at the
# first non-table line. Before the fix, a blank line plus a 2400-byte
# paragraph after a one-row table was charged to that row (~2413 bytes),
# tripping the entry-bytes rule on a 13-byte row. A multi-line BULLET must
# still be charged its continuation lines — that is the runaway shape.

prose_2400=$(head -c 2400 /dev/zero | tr '\0' 'p')

echo '=== table row + blank + 2400 B prose → no entry-bytes breach (#120) ==='
table_prose_dash="$WORK/table-prose-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\n'
    printf '| a | b |\n|---|---|\n| row1 | x |\n\n%s\n' "$prose_2400"
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$table_prose_dash"
run_ng out err rc dashboard validate --body-file "$table_prose_dash"
assert_eq        "trailing prose is not a table entry" "$rc" "0"
assert_not_contains "no entry-bytes false positive"    "$err" "single entry of"
stat_line=$(LC_ALL=C bash -c '. <(sed -n "/^_dashboard_stats_tsv() {/,/^}/p" "$1"); _dashboard_stats_tsv "$2"' _ "$NG" "$table_prose_dash" | awk -F'\t' '$1 == "## In-flight"')
assert_eq        "largest entry is the header+separator, not the prose" \
                 "$(cut -f5 <<<"$stat_line")" "20"

echo '=== multi-line bullet + 2400 B continuation → still breaches (#120) ==='
bullet_prose_dash="$WORK/bullet-prose-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\n'
    printf -- '- window w01 · topic · busy\n  %s\n' "$prose_2400"
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$bullet_prose_dash"
run_ng out err rc dashboard validate --body-file "$bullet_prose_dash"
assert_eq        "bullet continuation still charged" "$rc" "1"
assert_contains  "names single-entry byte breach"    "$err" "## In-flight has a single entry of"

# ---- Test 20c: entry budget must not fire on legitimate content --------
#
# Calibration regression guard, BOTH directions. DASH_MAX_ENTRY_BYTES was
# first set to 800 from a healthy-snapshot measurement alone, and fired on a
# NORMAL `## Awaiting operator` item — a decision stated with enough context
# for the operator to act (907 bytes observed live). A budget that fires on
# legitimate content trains the reader to ignore the warning, which is the
# exact failure that let the dashboard reach 213 KB.
#
# It now sits at 1500. There is NO clean gap between the two populations:
# the 213 KB body's 168 entries run continuously from 99 to 9363 (median
# 1058), with 61 of them between 907 and 1500. So the value is set from the
# legitimate side — clear the observed max (907) with margin — and
# sanity-checked from the runaway side, where it still fires on 41 of 168.
# Both edges are pinned below, because the fix for a false positive is to
# raise the number and the next person raising it should see both effects.

echo '=== realistic operator-decision entry (~900 B) → NO breach ==='
realistic_dash="$WORK/realistic-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\nx\n'
    printf '## Awaiting operator\n'
    printf -- '- **Decision needed** — whether to adopt the proposed threshold.\n'
    for _i in $(seq 1 14); do
        printf '  - context line %02d: the tradeoff, the evidence, the ask\n' "$_i"
    done
    printf '## Recent landings\nx\n'
} > "$realistic_dash"
# Sanity-check the fixture really is in the ~900-byte band it claims to model.
realistic_entry=$(awk '/^- \*\*Decision/,/^## Recent/' "$realistic_dash" | grep -vc '^## Recent')
realistic_bytes=$(awk '/^- \*\*Decision/{f=1} /^## Recent/{f=0} f' "$realistic_dash" | wc -c)
if (( realistic_bytes >= 800 && realistic_bytes <= 1100 )); then
    printf '  PASS: fixture entry is %s bytes (models the observed 907)\n' "$realistic_bytes"
    PASS=$(( PASS + 1 ))
else
    printf '  FAIL: fixture entry %s bytes, outside the 800-1100 band it models\n' \
        "$realistic_bytes" >&2
    FAIL=$(( FAIL + 1 ))
fi
run_ng out err rc dashboard validate --body-file "$realistic_dash"
assert_eq        "legitimate entry does NOT breach"  "$rc" "0"
assert_not_contains "no entry-bytes false positive"  "$err" "single entry of"

# The other edge: an entry the size of the largest in `## Recent landings`
# (1710 bytes) must still trip the rule. That figure is the biggest entry in
# that section of the runaway body, NOT a floor over runaway entries — the
# archive's entries go down to 99 bytes. It is pinned here as a
# representative case so a future false-positive fix cannot raise the
# threshold past the range where real bloat lives.
echo '=== bloated entry (~1710 B, `## Recent landings` max) → still breaches ==='
bloated_entry_dash="$WORK/bloated-entry-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\nx\n'
    printf '## Awaiting operator\nx\n'
    printf '## Recent landings\n'
    printf -- '- **PR #123** — landed; what follows is the narrative that should\n'
    for _i in $(seq 1 27); do
        printf '  have gone in a report instead of the dashboard, line %02d pad\n' "$_i"
    done
} > "$bloated_entry_dash"
floor_bytes=$(awk '/^- \*\*PR #123/{f=1} f' "$bloated_entry_dash" | wc -c)
if (( floor_bytes >= 1650 && floor_bytes <= 1900 )); then
    printf '  PASS: fixture entry is %s bytes (models the 1710-byte case)\n' "$floor_bytes"
    PASS=$(( PASS + 1 ))
else
    printf '  FAIL: fixture entry %s bytes, outside the 1650-1900 band it models\n' \
        "$floor_bytes" >&2
    FAIL=$(( FAIL + 1 ))
fi
run_ng out err rc dashboard validate --body-file "$bloated_entry_dash"
assert_eq        "bloated entry still breaches"        "$rc" "1"
assert_contains  "names the entry-bytes rule"        "$err" "single entry of"

# ---- Test 20c2: duplicated heading cannot split a section past the budget

echo '=== two `## In-flight` headings, 20 entries each → exit 1 ==='
split_section_dash="$WORK/split-section-dash.md"
{
    printf '## Identity\nx\n## Infra\nx\n## Services\nx\n'
    printf '## In-flight\n'
    for _i in $(seq 1 20); do printf -- '- window a%02d · topic · busy\n' "$_i"; done
    printf '## In-flight\n'
    for _i in $(seq 1 20); do printf -- '- window b%02d · topic · busy\n' "$_i"; done
    printf '## Awaiting operator\nx\n## Recent landings\nx\n'
} > "$split_section_dash"
run_ng out err rc dashboard validate --body-file "$split_section_dash"
assert_eq        "exit 1 on duplicated heading"      "$rc" "1"
assert_contains  "names the duplicated heading"      "$err" "## In-flight (x2)"
assert_contains  "explains the budget-split risk"    "$err" "measured"
# Each half is 20 entries — under the 24 budget — so WITHOUT the duplicate
# check this body validates clean. That is the evasion being closed.
assert_not_contains "entry-count rule alone stays quiet" "$err" "entries (budget"

echo '=== duplicated heading on put → WARNS, still PATCHes ==='
run_ng out err rc dashboard put --body-file "$split_section_dash"
assert_eq        "exit 0 — warn, never block"        "$rc" "0"
assert_contains  "stderr carries the dupe WARNING"   "$err" "duplicated section heading"
calls=$(<"$CAPTURE")
assert_contains  "PATCH still issued despite warn"   "$calls" "-X PATCH"

echo '=== unique headings → no duplicate warning ==='
run_ng out err rc dashboard validate --body-file "$complete_dash"
assert_eq        "exit 0"                            "$rc" "0"
assert_not_contains "no spurious duplicate report"   "$err" "duplicated section heading"

# ---- Test 20d: put warns on a DUPLICATE marker in the overview body ----
#
# The budget check measures what you authored, not the merged body (which
# also carries prose outside the markers). That leaves one bypass: with a
# duplicate NEXUS_DASHBOARD_START, `_splice_body` emits the middle at every
# marker, so what lands is a multiple of what was measured. `put` must say
# so rather than silently pushing a doubled dashboard.
#
# Detection is by MARKER COUNT, not by comparing input vs spliced bytes.
# The byte comparison was the first implementation and it false-positived
# on a body-file with no trailing newline — see the regression test below.

echo '=== duplicate START marker → put warns before the PATCH ==='
dup_marker_body="$WORK/dup-marker.body"
printf 'prefix line\n<!-- NEXUS_DASHBOARD_START -->\nold middle\n<!-- NEXUS_DASHBOARD_START -->\nold middle again\n<!-- NEXUS_DASHBOARD_END -->\nsuffix line\n' \
    > "$dup_marker_body"
MOCK_BODY_FILE="$dup_marker_body" run_ng out err rc dashboard put --body-file "$complete_dash"
assert_eq        "exit 0 — warn, never block"        "$rc" "0"
assert_contains  "warns about the marker count"      "$err" "2 START and 1 END marker"
assert_contains  "explains the multiplication"       "$err" "MULTIPLIES on every put"
assert_contains  "gives a way to confirm it"         "$err" "grep -n NEXUS_DASHBOARD"
calls=$(<"$CAPTURE")
assert_contains  "PATCH still issued despite warn"   "$calls" "-X PATCH"

echo '=== single marker pair → no duplicate-marker warning ==='
run_ng out err rc dashboard put --body-file "$complete_dash"
assert_eq        "exit 0"                            "$rc" "0"
assert_not_contains "no spurious marker warning"     "$err" "MULTIPLIES on every put"

# Regression: a --body-file whose last line has NO trailing newline.
# `_splice_body`'s `print` re-terminates it, so the spliced middle comes
# out exactly one byte longer than the input. The original size-comparison
# detector fired here (116 in, 117 out) on a single-marker body that
# spliced perfectly — a detector crying wolf on healthy input, which is
# the failure mode this whole change set exists to prevent. Found by the
# round-2 skeptic pass on jacob-greene/nexus#36.
echo '=== body-file with no trailing newline → NO false warning ==='
no_trailing_nl="$WORK/no-trailing-newline.md"
printf '## Identity\nx\n## Infra\nx\n## Services\nx\n## In-flight\nx\n## Awaiting operator\nx\n## Recent landings\nlast line without a newline' \
    > "$no_trailing_nl"
# Confirm the fixture really is unterminated, else it tests nothing.
if [[ $(tail -c1 "$no_trailing_nl" | wc -l) -eq 0 ]]; then
    printf '  PASS: fixture last line is unterminated\n'
    PASS=$(( PASS + 1 ))
else
    printf '  FAIL: fixture ends with a newline — regression not exercised\n' >&2
    FAIL=$(( FAIL + 1 ))
fi
run_ng out err rc dashboard put --body-file "$no_trailing_nl"
assert_eq        "exit 0"                            "$rc" "0"
assert_not_contains "no false duplicate-marker warn" "$err" "MULTIPLIES on every put"
assert_not_contains "no stale size-comparison warn"  "$err" "LARGER than what you passed"
calls=$(<"$CAPTURE")
assert_contains  "PATCH issued normally"             "$calls" "-X PATCH"

# ---- Test 21: validate — in-budget body still passes, reports size -----

echo '=== ng dashboard validate (complete + in budget) → exit 0, states size ==='
run_ng out err rc dashboard validate --body-file "$complete_dash"
assert_eq        "exit 0"                            "$rc" "0"
assert_contains  "OK line still names section count" "$out" "all 6 required sections present"
assert_contains  "OK line also reports the budget"   "$out" "within budget"

echo '=== ng dashboard scaffold | validate → scaffold is within budget too ==='
run_ng out err rc dashboard scaffold
printf '%s\n' "$out" > "$WORK/scaffolded2.md"
run_ng out2 err2 rc2 dashboard validate --body-file "$WORK/scaffolded2.md"
assert_eq        "scaffold passes size budget"       "$rc2" "0"

# ---- Test 22: put — oversize WARNS but never blocks --------------------
#
# The non-negotiable half of the design: `put` must stay loud-but-permissive
# so an operator can push a status update in a hurry. `validate` is the
# hard gate; `put` is not.

echo '=== ng dashboard put (oversize) → exit 0, WARNS, still PATCHes ==='
run_ng out err rc dashboard put --body-file "$many_entries_dash"
assert_eq        "exit 0 — warn, never block"        "$rc" "0"
assert_contains  "stdout still prints the PATCH url" "$out" "https://mock.example/issues/37"
assert_contains  "stderr carries the size WARNING"   "$err" "over size budget"
assert_contains  "warn names the hard gate"          "$err" "ng dashboard validate"
assert_contains  "warn carries the remedy"           "$err" "tmux list-windows"
calls=$(<"$CAPTURE")
assert_contains  "PATCH still issued despite warn"   "$calls" "-X PATCH"
# And the body that landed is the one we handed it — no truncation.
merged=$(jq -r '.body' < "$BODY_CAPTURE")
assert_contains  "oversize body pushed intact"       "$merged" "window w30"

echo '=== ng dashboard put (in budget) → no size warning at all ==='
run_ng out err rc dashboard put --body-file "$complete_dash"
assert_eq        "exit 0"                            "$rc" "0"
assert_not_contains "no spurious size warning"       "$err" "over size budget"

# ---- Test 23: get --stat — breakdown WITHOUT the body -------------------

echo '=== ng dashboard get --stat → stats only, body suppressed ==='
rm -rf "$WORK/state"
run_ng out err rc dashboard get --stat
assert_eq        "exit 0"                            "$rc" "0"
assert_contains  "header reports total bytes"        "$out" "bytes"
assert_contains  "table has an entries column"       "$out" "entries"
assert_contains  "unheaded content shows as preamble" "$out" "(preamble)"
assert_contains  "states the budget"                 "$out" "budget"
# THE POINT: the body must not reach stdout — that is the context blowout
# `--stat` exists to prevent.
assert_not_contains "body line 1 NOT printed"        "$out" "old middle line 1"
assert_not_contains "body line 2 NOT printed"        "$out" "old middle line 2"
# The live body is snapshotted to its OWN file, so an agent can read the
# text deliberately without `--stat` touching the working copy (#67).
assert_contains  "points at the live snapshot"       "$out" "dashboard.live.md"
assert_file_exists "live snapshot written under --stat" "$WORK/state/dashboard.live.md"
cached_middle=$(<"$WORK/state/dashboard.live.md")
assert_contains  "snapshot holds the real body"      "$cached_middle" "old middle line 1"

# #67: `--stat` must not clobber an unpushed edit in the working copy.
# Repro from the issue: `get` seeds .state/dashboard.md, the agent edits
# it in place, then checks the size with `--stat`.
echo '=== ng dashboard get --stat → leaves the working copy untouched (#67) ==='
rm -rf "$WORK/state"
run_ng out err rc dashboard get
printf 'MY UNPUSHED REWRITE\n' >> "$WORK/state/dashboard.md"
before=$(<"$WORK/state/dashboard.md")
run_ng out err rc dashboard get --stat
assert_eq        "exit 0"                            "$rc" "0"
after=$(<"$WORK/state/dashboard.md")
assert_eq        "working copy byte-identical"       "$after" "$before"
assert_contains  "unpushed edit survives --stat"     "$after" "MY UNPUSHED REWRITE"

# #209: the `--stat` snapshot is only as fresh as the last `--stat`. An
# agent that edits it and puts it reverts every publish made since, and
# every schema guard passes on a stale well-formed body. `--stat` must
# name the real edit path, and `put` must refuse the snapshot by path.
echo '=== ng dashboard get --stat → names the edit path, not just the snapshot (#209) ==='
rm -rf "$WORK/state"
run_ng out err rc dashboard get --stat
assert_contains  "snapshot labelled read-only"       "$out" "read-only snapshot"
assert_contains  "names the working copy to edit"    "$out" "$WORK/state/dashboard.md"

echo '=== ng dashboard put --body-file <--stat snapshot> → exit 1, no PATCH (#209) ==='
: > "$CAPTURE"
printf 'STALE SNAPSHOT EDIT\n' >> "$WORK/state/dashboard.live.md"
run_ng out err rc dashboard put --body-file "$WORK/state/dashboard.live.md"
assert_eq        "exit 1"                            "$rc" "1"
assert_contains  "die names the snapshot"            "$err" "read-only \`get --stat\` snapshot"
calls=$(cat "$CAPTURE" 2>/dev/null || true)
assert_not_contains "no PATCH from the snapshot"     "$calls" "-X PATCH"
# Same file through a non-canonical spelling: the guard compares resolved paths.
run_ng out err rc dashboard put --body-file "$WORK/state/../state/dashboard.live.md"
assert_eq        "exit 1 via a ../ alias"            "$rc" "1"
# A copy of the snapshot elsewhere is the operator's deliberate choice.
cp "$WORK/state/dashboard.live.md" "$WORK/copied-snapshot.md"
run_ng out err rc dashboard put --body-file "$WORK/copied-snapshot.md"
assert_eq        "exit 0 for a copy at another path" "$rc" "0"

echo '=== ng dashboard get --bogus → exit 1, unknown flag ==='
run_ng out err rc dashboard get --bogus
assert_eq        "exit 1"                            "$rc" "1"
assert_contains  "die names unknown flag"            "$err" "unknown flag: --bogus"

# ---- Test 24: get (default) — stdout unchanged, warning on stderr -------
#
# Byte-compatibility for existing callers is the constraint: the size
# warning goes to stderr ONLY, and stdout is the body exactly as before.

echo '=== ng dashboard get (oversize body) → body on stdout, warn on stderr ==='
oversize_full="$WORK/oversize-full.body"
{
    printf 'prefix line\n<!-- NEXUS_DASHBOARD_START -->\n'
    cat "$many_entries_dash"
    printf '<!-- NEXUS_DASHBOARD_END -->\nsuffix line\n'
} > "$oversize_full"
rm -rf "$WORK/state"
MOCK_BODY_FILE="$oversize_full" run_ng out err rc dashboard get
assert_eq        "exit 0 — get never blocks"         "$rc" "0"
assert_contains  "stdout carries the body (first entry)" "$out" "window w01"
assert_contains  "stdout carries the body (last entry)"  "$out" "window w30"
assert_contains  "stdout keeps the section headings" "$out" "## In-flight"
assert_not_contains "no prefix leak"                 "$out" "prefix line"
# The warning is stderr-only, so stdout stays byte-compatible.
assert_not_contains "warning NOT on stdout"          "$out" "over size budget"
assert_contains  "warning IS on stderr"              "$err" "over size budget"
assert_contains  "warn points at --stat"             "$err" "--stat"
assert_contains  "warn carries the remedy"           "$err" "tmux list-windows"

echo '=== ng dashboard get (in-budget body) → no warning on stderr ==='
rm -rf "$WORK/state"
run_ng out err rc dashboard get
assert_eq        "exit 0"                            "$rc" "0"
assert_contains  "stdout unchanged for small body"   "$out" "old middle line 1"
assert_not_contains "no spurious size warning"       "$err" "over size budget"

# ---- summary ------------------------------------------------------------

th_summary_and_exit
