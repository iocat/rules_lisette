#!/bin/bash
# Runs lis_typedef in --check mode over every package of escherize/lll, a
# 52,700-line Lisette application on lis 0.13.2, to find syntax the extractor
# does not handle. Needs network (git clone) and cargo.
#
#   tests/typedef/lll.sh [path to an existing checkout]
#
# Passes when no package produces a parse error or an "internal error" (text
# the extractor wrote that the compiler's parser does not read back). Two
# kinds of refusal are expected and only counted: packages whose public
# declarations use another Lisette package of the same project (lll is one
# multi-package project; a typedef covers one package), and declarations a
# consumer could not link against (docs/naming.md).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"

(cd "$root/tools/lis_typedef" && cargo build --release --locked --quiet)
tool="$root/tools/lis_typedef/target/release/lis_typedef"

work="$(mktemp -d "${TMPDIR:-/tmp}/lis_typedef.XXXXXX")"
trap 'rm -rf "$work"' EXIT
repo="${1:-}"
if [ -z "$repo" ]; then
  repo="$work/lll"
  git clone --depth 1 --quiet https://github.com/escherize/lll.git "$repo"
fi
echo "lll at $(git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo unknown)"

report="$work/report.txt"
: >"$report"
packages=0
written=0
cd "$repo"
while read -r dir; do
  files=()
  while read -r file; do files+=("$file"); done < <(find "$dir" -maxdepth 1 -name '*.lis' -not -name '*.test.lis' | sort)
  packages=$((packages + 1))
  if "$tool" --check --allow-incompatible "${files[@]}" >/dev/null 2>"$work/err.txt"; then
    written=$((written + 1))
  fi
  sed "s|^|[$dir] |" "$work/err.txt" >>"$report"
done < <(find . -name '*.lis' -not -name '*.test.lis' -exec dirname {} \; | sort -u)

count() { grep -c "$1" "$report" || true; }
echo "packages: $packages, typedef written for $written"
echo "uses of another Lisette package in a public declaration: $(count 'its own library')"
echo "declarations a consumer could not link against: $(count 'warning:')"
unexpected="$(grep -v 'warning:\|its own library' "$report" || true)"
if [ -n "$unexpected" ]; then
  echo "unsupported syntax or other errors:" >&2
  printf '%s\n' "$unexpected" | cut -c1-400 >&2
  exit 1
fi
echo "no unsupported syntax."
