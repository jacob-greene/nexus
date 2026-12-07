#!/usr/bin/env bash
# Fetch the upstream Claude Code CHANGELOG.md for the cc-update evaluation
# (skills/nexus.cc-update/GUIDE.md Step 1) and print it on stdout.
#
# Fails LOUD (exit 1, message on stderr) when the fetch yields no changelog.
# The old guide command, `gh api .../contents/CHANGELOG.md --jq .content |
# base64 -d`, printed nothing and exited 0 once the file passed 1 MB: the
# contents API then returns `encoding: "none"` and an empty `content` field
# (jacob-greene/nexus#238). An empty changelog read as "no changes" lets a
# risky release through review. This script asks for the raw media type,
# which has no 1 MB limit, and refuses any body that is not a changelog.
#
# Usage: monitor/cc-changelog.sh            # full changelog on stdout
#        monitor/cc-changelog.sh | sed -n '1,120p'
#
# Env: GH_TOKEN as usual (a public read; the token only lifts rate limits).
#      CC_CHANGELOG_GH overrides the `gh` binary (tests only).
set -uo pipefail

GH="${CC_CHANGELOG_GH:-gh}"
REPO_PATH="repos/anthropics/claude-code/contents/CHANGELOG.md"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

if ! "$GH" api -H 'Accept: application/vnd.github.raw' "$REPO_PATH" >"$tmp"; then
    echo "cc-changelog: fetch FAILED (gh api exit non-zero) — do NOT treat as 'no changes'" >&2
    exit 1
fi
if [ ! -s "$tmp" ]; then
    echo "cc-changelog: fetch returned EMPTY output — do NOT treat as 'no changes'" >&2
    exit 1
fi
# A real changelog has version headings (`## 2.1.337`). A JSON metadata body
# (raw media type ignored) or an error page has none.
if ! command grep -qE '^## [0-9]+\.[0-9]+' "$tmp"; then
    echo "cc-changelog: fetched $(wc -c <"$tmp") bytes but found no '## <version>' heading — not a changelog; do NOT treat as 'no changes'" >&2
    exit 1
fi
cat "$tmp"
