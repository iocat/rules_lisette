#!/bin/bash
# M0: reproduces the brief's experiment. A hand-written typedef lets app
# consume geo with no binding generator; the program must print "6 3 7", and
# a match on geo.Shape that leaves an arm out must be rejected.
# Needs lis 0.13.2 and Go 1.26 or newer on PATH. Works on a scratch copy.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"

fail() { echo "M0 FAILED: $*" >&2; exit 1; }
command -v lis >/dev/null || fail "lis is not on PATH (cargo install lisette --version 0.13.2 --locked)"
command -v go >/dev/null || fail "go is not on PATH"
lis version | grep -q '0\.13\.2' || fail "lis is $(lis version), want 0.13.2"
go_minor="$(go env GOVERSION | sed -E 's/^go1\.([0-9]+).*/\1/')"
[ "$go_minor" -ge 26 ] || fail "Go is $(go env GOVERSION), want 1.26 or newer"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp -R "$here/geo" "$here/app" "$work/"
rm -rf "$work/geo/target" "$work/app/target"

echo "1. emit geo"
(cd "$work/geo" && lis emit)
[ -f "$work/geo/target/geo.go" ] || fail "geo/target/geo.go was not written"

echo "2. check app with the stock generator, and keep what it made"
# main.lis is written against the hand-written typedef, so this check may
# fail on the stock one; the step is only here to make and keep that typedef.
(cd "$work/app" && lis check) >"$work/stock_check.log" 2>&1 || echo "   (check against the stock typedef failed, as expected)"
stock="$(find "$work/app/target/.lisette/typedefs" -name geo.d.lis | head -1)"
[ -n "$stock" ] || fail "the stock generator left no geo.d.lis under app/target/.lisette/typedefs"
echo "   typedef path: ${stock#"$work"/}"
mkdir -p "$here/out"
cp "$stock" "$here/out/geo.stock.d.lis"
printf '%s\n' "${stock#"$work"/}" >"$here/out/typedef_path.txt"
cp "$work/stock_check.log" "$here/out/stock_check.log"

echo "3. replace it with the hand-written typedef, then check and run"
cp "$here/geo.d.lis" "$stock"
(cd "$work/app" && lis check)
got="$(cd "$work/app" && lis run)"
[ "$got" = "6 3 7" ] || fail "lis run printed \"$got\", want \"6 3 7\""

echo "4. a match without the Rect arm must be rejected"
grep -v 'geo.Shape.Rect(w, h) =>' "$work/app/src/main.lis" >"$work/main.lis"
cp "$work/main.lis" "$work/app/src/main.lis"
if (cd "$work/app" && lis check) >"$work/check.log" 2>&1; then
  fail "lis check accepted a non-exhaustive match on geo.Shape"
fi
grep -qi 'exhaust' "$work/check.log" || fail "lis check failed, but not for exhaustiveness: $(cat "$work/check.log")"

echo "M0 passed: 6 3 7, and the non-exhaustive match is rejected."
echo "Kept: experiments/m0/out/geo.stock.d.lis and typedef_path.txt"
