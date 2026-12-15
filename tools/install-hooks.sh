#!/bin/bash
set -eu
cd "$(git rev-parse --show-toplevel)"
hook=$(git rev-parse --git-path hooks/pre-commit)
mkdir -p "$(dirname "$hook")"
tmp=$(mktemp "$(dirname "$hook")/.pre-commit.XXXXXX")
trap 'rm -f "$tmp"' EXIT
cat > "$tmp" <<'HOOK'
#!/bin/sh
exec ./tools/scrub-check.sh --staged
HOOK
chmod +x "$tmp"
if ! ln "$tmp" "$hook" 2>/dev/null && ! cmp -s "$tmp" "$hook"; then
    echo "Existing hook at $hook; add ./tools/scrub-check.sh --staged to it." >&2
    exit 1
fi
test -x "$hook"
