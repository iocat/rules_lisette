#!/bin/bash
# Stage a hand-written typedef for the consumer and go as far as `lis run`.
# usage: try.sh <typedef file> [consumer dir, default app] [dep name, default names]
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
td="$1"; app="${2:-app}"; dep="${3:-names}"
dest="$here/$app/target/.lisette/typedefs/lis@v$(lis version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)/$(go env GOOS)_$(go env GOARCH)/replaced/example.com/$dep/local/$dep.d.lis"
cd "$here/$app"
# The stock generator must run first: it writes the stamp files that keep
# lis from deleting a typedef it did not make. Its check may fail.
lis check >/dev/null 2>&1
[ -f "$dest" ] || { echo "no stock typedef at $dest" >&2; exit 2; }
cp "$here/$td" "$dest" 2>/dev/null || cp "$td" "$dest"
echo "== lis check"; lis check || exit 1
echo "== lis run"; lis run
echo "== exit $?"
