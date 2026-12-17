#!/usr/bin/env bash
# Raw Lean declarations belong to the binding repository.
set -euo pipefail

payload=$(cat)

f=$(printf '%s' "$payload" | jq -r '.tool_input.file_path // empty')

# Only Rust files are in scope.
case "$f" in
*.rs) ;;
*) exit 0 ;;
esac

# The text the edit would introduce (Write -> content, Edit -> new_string,
# MultiEdit -> every edit's new_string).
body=$(printf '%s' "$payload" | jq -r '.tool_input | (.content // .new_string // ([.edits[]?.new_string] | join("\n")) // "")')

if { printf '%s' "$body" | grep -Eq 'extern[[:space:]]+"C"' && printf '%s' "$body" | grep -q 'lean_'; } ||
	printf '%s' "$body" | grep -Eq 'allow\(\s*unsafe_code\s*\)'; then
	echo "lean-rs-host charter (AGENTS.md): raw lean_* externs and the unsafe_code opt-out belong in lean-rs-sys in the binding repository." >&2
	exit 2
fi

exit 0
