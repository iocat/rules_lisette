#!/bin/bash
# Run every case in cases/ (or the ones named) as the consumer's main.lis
# against one typedef, as far as `lis run`. Prints one line per case.
# usage: cases.sh <typedef> [case ...]
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
td="$1"; shift
[ $# -gt 0 ] || set -- $(cd "$here/cases" && ls *.lis | sed 's/\.lis$//')
mkdir -p "$here/out" "$here/app/src"
for c in "$@"; do
  cp "$here/cases/$c.lis" "$here/app/src/main.lis"
  out="$("$here/try.sh" "$td" 2>&1)"; printf '%s\n' "$out" >"$here/out/$c.log"
  if printf '%s' "$out" | grep -q '^== exit 0$'; then
    printf 'PASS %-30s %s\n' "$c" "$(printf '%s\n' "$out" | sed -n '/^== lis run/,/^== exit/p' | sed '1d;$d' | tr '\n' ' ')"
  else
    printf 'FAIL %-30s %s\n' "$c" "$(printf '%s\n' "$out" | grep -m1 -E 'Message:|✕|\.go:[0-9]+|error' )"
  fi
done
