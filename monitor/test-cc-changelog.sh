#!/usr/bin/env bash
# Tests for monitor/cc-changelog.sh — the cc-update changelog fetch that must
# fail loud on empty output (jacob-greene/nexus#238).
#
# Run: bash monitor/test-cc-changelog.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.
#
# A stub `gh` (CC_CHANGELOG_GH) stands in for the network. Each stub mimics
# one real response: the >1 MB contents-API body (empty), a gh failure, a JSON
# metadata body (raw media type ignored), and a real raw changelog.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FETCH="$HERE/cc-changelog.sh"
GUIDE="$HERE/../skills/nexus.cc-update/GUIDE.md"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }

stub() {  # stub <name> <body-of-script>
  printf '#!/usr/bin/env bash\n%s\n' "$2" > "$TMP/$1"
  chmod +x "$TMP/$1"
}

stub empty   'exit 0'
stub gherr   'echo "HTTP 502" >&2; exit 1'
stub json    'echo "{\"size\":1559665,\"encoding\":\"none\",\"content\":\"\"}"'
stub good    'printf "# Changelog\n\n## 2.1.337\n\n- Added a thing\n\n## 2.1.336\n\n- Fixed a thing\n"'
# The real request must ask for the raw media type, which has no 1 MB limit.
stub argrec  'printf "%s\n" "$@" > "'"$TMP"'/args"; printf "## 2.1.1\n"'

run() {  # run <stub> -> sets rc, out, err
  CC_CHANGELOG_GH="$TMP/$1" bash "$FETCH" >"$TMP/out" 2>"$TMP/err"
  rc=$?
}

echo "-- failure modes: the fetch MUST exit 1 with a stderr message --"
for s in empty gherr json; do
  run "$s"
  if [ "$rc" -eq 1 ] && [ -s "$TMP/err" ] && [ ! -s "$TMP/out" ]; then
    ok "$s body -> exit 1, stderr set, stdout empty"
  else
    bad "$s body -> want exit 1 + stderr + empty stdout; got rc=$rc out=$(wc -c <"$TMP/out")B err=$(wc -c <"$TMP/err")B"
  fi
done

echo "-- control: a real changelog passes through unchanged --"
run good
if [ "$rc" -eq 0 ] && cmp -s "$TMP/out" <("$TMP/good"); then
  ok "good body -> exit 0, stdout is the changelog"
else
  bad "good body -> want exit 0 + changelog; got rc=$rc"
fi

echo "-- the request asks for the raw media type --"
run argrec
if command grep -qx 'Accept: application/vnd.github.raw' "$TMP/args"; then
  ok "gh api called with Accept: application/vnd.github.raw"
else
  bad "gh api not called with the raw Accept header; args: $(tr '\n' ' ' <"$TMP/args")"
fi

echo "-- the guide uses the fail-loud fetch, not the silent base64 pipeline --"
if command grep -q 'monitor/cc-changelog.sh' "$GUIDE"; then
  ok "GUIDE.md Step 1 calls monitor/cc-changelog.sh"
else
  bad "GUIDE.md does not call monitor/cc-changelog.sh"
fi
if command grep -q "\.content' | base64 -d" "$GUIDE"; then
  bad "GUIDE.md still carries the silent '.content | base64 -d' pipeline"
else
  ok "GUIDE.md no longer carries the '.content | base64 -d' pipeline"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "ALL TESTS PASSED ($pass)"
  exit 0
fi
echo "$fail FAILED, $pass passed"
exit 1
