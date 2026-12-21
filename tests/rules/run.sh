#!/bin/bash
# Acceptance test for the rules. One command, from anywhere:
#
#   tests/rules/run.sh
#
# It copies examples/ into a scratch Bazel workspace that uses rules_lisette as
# another repository would, and builds with a fixed action environment and no
# network inside actions (examples/.bazelrc). Which actions ran is read from
# Bazel's execution log, never from timings.
#
#  1. The three-library chain builds and its binary prints the expected text.
#  2. A second build runs nothing.
#  3. Editing a function body in the bottom library re-runs that library's
#     typedef, emit and Go compile, and no other emit; the new body is linked.
#  4. Editing its public API re-runs the emit of everything above it.
#  5. A binary with a relaxed library builds and runs; an edit to the relaxed
#     library re-runs its consumer's emit.
#  6. Sources the rules must refuse are refused with the expected message.
#  7. A library that imports a third-party Go module builds and runs. Its
#     typedef was generated when the module was fetched; the actions have no
#     network.
#  8. From a second output base, every Lisette action is a disk-cache hit.
#  9. The root module picks the compiler: an older version the rules have
#     checksums for, then the same compiler as a file in the repository,
#     declared with lisette.release. The emits run that compiler. A version
#     nobody has checksums for is refused.
#
# Needs bazel (the version in .bazelversion), cargo and python3 on PATH, and
# network for the first fetch of the toolchains. Takes a few minutes: each
# output base builds the Go standard library and lis_typedef once.
# Set LIS_RULES_WORK=<dir> to keep the scratch workspace and reuse it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
jobs="${JOBS:-8}"

fail() { echo "FAILED: $*" >&2; exit 1; }
for tool in bazel cargo python3; do
  command -v "$tool" >/dev/null || fail "$tool is not on PATH"
done

if [ -n "${LIS_RULES_WORK:-}" ]; then
  work="$LIS_RULES_WORK"; mkdir -p "$work"
  echo "work: $work (kept)"
else
  work="$(mktemp -d "${TMPDIR:-/tmp}/lis_rules.XXXXXX")"
fi
work="$(cd "$work" && pwd -P)"
ws="$work/ws"
cleanup() {
  for base in "$work/base1" "$work/base2"; do
    [ -d "$base" ] && (cd "$ws" && bazel --output_base="$base" shutdown >/dev/null 2>&1) || true
  done
  if [ -z "${LIS_RULES_WORK:-}" ]; then
    chmod -R u+w "$work" 2>/dev/null || true
    rm -rf "$work"
  fi
}
trap cleanup EXIT

# The workspace: examples/ as it is in the repository, plus the bad targets.
rm -rf "$ws"
mkdir -p "$ws"
cp -R "$root/examples/." "$ws/"
rm -f "$ws"/bazel-*
cp -R "$here/bad" "$ws/bad"
sed -i.orig "s|path = \"\\.\\.\"|path = \"$root\"|" "$ws/MODULE.bazel" && rm "$ws/MODULE.bazel.orig"
grep -q "path = \"$root\"" "$ws/MODULE.bazel" || fail "could not point the workspace at $root"
cd "$ws"

log="$work/exec.json"
# build <output base> <target>...: builds, leaving the execution log in $log.
build() {
  local base="$1"; shift
  rm -f "$log"
  bazel --output_base="$base" build --jobs="$jobs" --disk_cache="$work/disk_cache" \
    --execution_log_json_file="$log" "$@" >"$work/build.log" 2>&1 \
    || { cat "$work/build.log" >&2; fail "bazel build $*"; }
}
ran() { python3 "$here/spawns.py" "$log" ran "$1"; }
cached() { python3 "$here/spawns.py" "$log" cached "$1"; }
summary() { python3 "$here/spawns.py" "$log" summary; }
expect() { # expect <what> <got> <want>
  [ "$2" = "$3" ] || fail "$1: got \"$2\", want \"$3\""
}
bin() { bazel --output_base="$1" info bazel-bin 2>/dev/null; }

echo "1. the chain builds and runs"
build "$work/base1" //chain/...
summary
expect "typedefs made" "$(ran LisTypedef)" "//chain/report:report //chain/scene:scene //chain/shapes:shapes"
expect "emits run" "$(ran LisEmit)" "//chain/app:app_lis //chain/report:report //chain/scene:scene //chain/shapes:shapes"
app="$(bin "$work/base1")/chain/app/app_/app"
expect "the program's output" "$("$app")" "demo: area 9.1, first is a rectangle
point 3 -4 norm 7"

echo "2. a second build runs nothing"
build "$work/base1" //chain/...
expect "spawns in a rebuild" "$(summary)" ""

echo "3. a body edit in the bottom library stops at its typedef"
sed -i.orig 's|Shape.Rect(w, h) => w \* h,|Shape.Rect(w, h) => w * h * 2.0,|' chain/shapes/shapes.lis
cmp -s chain/shapes/shapes.lis chain/shapes/shapes.lis.orig && fail "the body edit did not apply"
rm chain/shapes/shapes.lis.orig
build "$work/base1" //chain/...
summary
expect "typedefs remade" "$(ran LisTypedef)" "//chain/shapes:shapes"
expect "emits re-run after a body edit" "$(ran LisEmit)" "//chain/shapes:shapes"
case " $(ran GoCompilePkg) " in *" //chain/shapes:shapes "*) ;; *) fail "the bottom library's Go was not recompiled" ;; esac
expect "the program's output after the edit" "$("$app")" "demo: area 15.1, first is a rectangle
point 3 -4 norm 7"

echo "4. an API edit re-runs every emit above it"
printf '\npub fn unit_square() -> Shape {\n  Shape.Rect(1.0, 1.0)\n}\n' >>chain/shapes/shapes.lis
build "$work/base1" //chain/...
summary
expect "emits re-run after an API edit" "$(ran LisEmit)" "//chain/app:app_lis //chain/report:report //chain/scene:scene //chain/shapes:shapes"

echo "5. a relaxed library is compiled with its consumer"
build "$work/base1" //relaxed/...
summary
expect "typedefs for a relaxed library" "$(ran LisTypedef)" ""
expect "emits with a relaxed library" "$(ran LisEmit)" "//relaxed/app:app_lis"
relaxed="$(bin "$work/base1")/relaxed/app/app_/app"
# The area is doubled: step 3 edited the strict library this one depends on.
expect "the relaxed program's output" "$("$relaxed")" "41
area 2
unknown shape: blob"
sed -i.orig 's|Err("unknown shape: " + text)|Err("no such shape: " + text)|' relaxed/loose/loose.lis && rm relaxed/loose/loose.lis.orig
build "$work/base1" //relaxed/...
expect "emits after editing the relaxed library" "$(ran LisEmit)" "//relaxed/app:app_lis"
expect "the relaxed program's output after the edit" "$("$relaxed" | tail -1)" "no such shape: blob"

echo "6. what the rules refuse"
refused() { # refused <target> <message>
  if bazel --output_base="$work/base1" build --jobs="$jobs" "$1" >"$work/refused.log" 2>&1; then
    fail "$1 built"
  fi
  grep -q "$2" "$work/refused.log" || { cat "$work/refused.log" >&2; fail "$1 failed, but not with \"$2\""; }
}
refused //bad:duplicate_names "holds two files named same.lis"
refused //bad:no_main "needs exactly one main.lis"
refused //bad:no_dot "needs a dot"
refused //bad:incompatible "or_zero"

echo "7. a library that imports a third-party Go module"
build "$work/base1" //thirdparty/...
summary
expect "emits with a third-party module" "$(ran LisEmit)" "//thirdparty/app:app_lis //thirdparty/ids:ids"
expect "the third-party program's output" "$("$(bin "$work/base1")/thirdparty/app/app_/app")" "cfbff0d1-9375-5685-968c-48ce8b15ae17 true false"

echo "8. a second output base gets every Lisette action from the disk cache"
build "$work/base2" //...
summary
expect "typedefs made in the second output base" "$(ran LisTypedef)" ""
expect "emits run in the second output base" "$(ran LisEmit)" ""
expect "typedefs from the cache" "$(cached LisTypedef)" "//chain/report:report //chain/scene:scene //chain/shapes:shapes //thirdparty/ids:ids"
expect "emits from the cache" "$(cached LisEmit)" "//chain/app:app_lis //chain/report:report //chain/scene:scene //chain/shapes:shapes //relaxed/app:app_lis //thirdparty/app:app_lis //thirdparty/ids:ids"

echo "9. the root module picks the compiler"
case "$(uname -s)_$(uname -m)" in
  Darwin_arm64) platform=darwin_arm64 ;; Darwin_x86_64) platform=darwin_amd64 ;;
  Linux_aarch64) platform=linux_arm64 ;; Linux_x86_64) platform=linux_amd64 ;;
  *) fail "no lis release for $(uname -s) $(uname -m)" ;;
esac
cp MODULE.bazel "$work/MODULE.base"
# pick <lines>...: the workspace's MODULE.bazel with these lines added.
pick() { cp "$work/MODULE.base" MODULE.bazel; echo >>MODULE.bazel; printf '%s\n' "$@" >>MODULE.bazel; }
execroot="$(bazel --output_base="$work/base1" info execution_root 2>/dev/null)"
# The compiler the emit of the bottom library runs, as a path under the execroot.
emit_lis() {
  bazel --output_base="$work/base1" aquery 'mnemonic("LisEmit", //chain/shapes:shapes)' 2>/dev/null \
    | tr -d '\\\n' | grep -oE -- '--lis +[^ ]+' | head -1 | awk '{print $2}'
}
older=0.13.1
pick "lisette.toolchain(version = \"$older\")"
build "$work/base1" //chain/...
summary
expect "emits re-run with another compiler" "$(ran LisEmit)" "//chain/app:app_lis //chain/report:report //chain/scene:scene //chain/shapes:shapes"
lis_path="$(emit_lis)"
case "$("$execroot/$lis_path" version)" in "lis $older "*) ;; *) fail "the emit runs $lis_path, which is not lis $older" ;; esac
"$app" >/dev/null || fail "the chain built with lis $older does not run"

mkdir -p compiler
cp "$execroot/$lis_path" compiler/lis
echo 'exports_files(["lis"])' >compiler/BUILD.bazel
pick "lisette.release(" \
  "    version = \"$older\"," \
  "    binaries = {\"//compiler:lis\": \"$platform\"}," \
  '    prelude_mod_sha256 = "3e282be41f0bd29e5f94353ef21604695b40b799819bad90a9492d962f78f0a8",' \
  '    prelude_zip_sha256 = "d3ed7cd3dabea0f26314a6b59a41fb233f9b15f3b22200e2aa78042473941ae0",' \
  ")" \
  "lisette.toolchain(version = \"$older\")"
build "$work/base1" //chain/...
expect "the compiler of an emit, from a file in the repository" "$(emit_lis)" "compiler/lis"
"$app" >/dev/null || fail "the chain built with the compiler in the repository does not run"

pick 'lisette.toolchain(version = "0.0.1")'
refused //chain/... "the rules have no checksums for lis 0.0.1"
cp "$work/MODULE.base" MODULE.bazel

echo "Rules test passed."
