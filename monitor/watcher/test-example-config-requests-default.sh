#!/usr/bin/env bash
# Regression: config/nexus.example.yml must not shadow the code default
# of `monitor.requests.enabled` (jacob-greene/nexus#13).
#
# Every operator seeds config/nexus.yml from the example template. An
# explicit value in the template therefore overrides the code default in
# monitor/watcher/_config.sh on every seeded nexus. The code default
# flipped to `true` (your-org/nexus-code#545) but the template kept
# `enabled: false`, so `ng wrap-up`'s `spawn-skeptic` request was filed
# but never surfaced, and the worker parked awaiting a skeptic nobody
# was told to spawn.
#
# Asserts:
#   1. The code default is read from _config.sh (not hard-coded here),
#      and is `true`.
#   2. The example template's explicit value equals that code default.
#   3. A nexus.yml seeded by copying the example resolves the key to the
#      code default through the real config/load.sh.
#   4. The template comment no longer calls the inbox "default OFF".
#
# Run: bash monitor/watcher/test-example-config-requests-default.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_src_root=$(cd "$_test_dir/../.." && pwd)
LOAD="$_src_root/config/load.sh"
EXAMPLE="$_src_root/config/nexus.example.yml"
CONFIG_SH="$_src_root/monitor/watcher/_config.sh"
KEY=monitor.requests.enabled

# shellcheck source=_test_helpers.sh
. "$_test_dir/_test_helpers.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "== 1. code default (parsed from _config.sh) =="
code_default=$(sed -nE 's/.*"\$_cfg" monitor\.requests\.enabled ([^)]*)\).*/\1/p' "$CONFIG_SH")
assert_eq "_config.sh code default for $KEY" "$code_default" "true"

echo "== 2. example template value matches the code default =="
rc=0; tmpl=$(NEXUS_CONFIG="$EXAMPLE" "$LOAD" "$KEY" __UNSET__ 2>&1) || rc=$?
assert_eq "load.sh read of the example → exit 0" "$rc" "0"
assert_eq "example $KEY equals code default" "$tmpl" "$code_default"

echo "== 3. a nexus.yml seeded from the example resolves to the code default =="
mkdir -p "$WORK/config"
cp "$EXAMPLE" "$WORK/config/nexus.example.yml"
cp "$EXAMPLE" "$WORK/config/nexus.yml"
rc=0; got=$(env -u NEXUS_CONFIG NEXUS_ROOT="$WORK" "$LOAD" "$KEY" "$code_default" 2>&1) || rc=$?
assert_eq "seeded config read → exit 0" "$rc" "0"
assert_eq "seeded config $KEY resolves to code default" "$got" "$code_default"

echo "== 4. template comment does not describe the inbox as default OFF =="
block=$(sed -n '/^  requests:/,/^    enabled:/p' "$EXAMPLE")
assert_contains     "requests block comment says default ON" "$block" "default ON"
assert_not_contains "requests block comment drops 'default OFF'" "$block" "default OFF"

th_summary_and_exit
