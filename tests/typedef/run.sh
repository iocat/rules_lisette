#!/bin/bash
# M1 acceptance test for lis_typedef. One command, from anywhere:
#
#   tests/typedef/run.sh
#
# 1. geo: the typedef lis_typedef writes replaces the hand-written one of M0;
#    the program must print "6 3 7" and still reject a non-exhaustive match.
# 2. names: a library that covers every naming case in docs/naming.md, whose
#    sources sit in two folders with no lisette.toml. A consumer uses every
#    public item through the generated typedef; both are emitted, compiled
#    together by Go and run, and the output is compared.
# 3. The typedef is byte-identical across runs, argument orders and a
#    body-only edit, and matches the checked-in golden file.
# 4. The sources under rejects/ are refused with the checked-in messages.
#
# Needs lis 0.13.2, Go 1.26 or newer and cargo on PATH. `lis emit` resolves
# the prelude module, so the first run needs network or a warm Go module cache.
# Works on scratch copies; writes nothing into the repository.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"

fail() { echo "FAILED: $*" >&2; exit 1; }
command -v lis >/dev/null || fail "lis is not on PATH (cargo install lisette --version 0.13.2 --locked)"
command -v go >/dev/null || fail "go is not on PATH"
lis version | grep -q '0\.13\.2' || fail "lis is $(lis version), want 0.13.2"
go_minor="$(go env GOVERSION | sed -E 's/^go1\.([0-9]+).*/\1/')"
[ "$go_minor" -ge 26 ] || fail "Go is $(go env GOVERSION), want 1.26 or newer"

echo "build lis_typedef"
(cd "$root/tools/lis_typedef" && cargo build --release --locked --quiet)
typedef_tool="$root/tools/lis_typedef/target/release/lis_typedef"

work="$(mktemp -d "${TMPDIR:-/tmp}/lis_typedef.XXXXXX")"
[ -n "${KEEP_WORK:-}" ] && echo "work: $work" || trap 'rm -rf "$work"' EXIT

# differential <case> <module path> <consumer main.lis> <library file>...
# Leaves the consumer project in $work/<case>/app with the typedef staged.
differential() {
  local case="$1" module="$2" main="$3"; shift 3
  local dir="$work/$case" name="${module##*/}"
  mkdir -p "$dir/lib/src" "$dir/app/src"

  # The library's files come from wherever they are; emit wants them in src/.
  local file
  for file in "$@"; do
    case "$file" in *.test.lis) continue ;; esac
    cp "$file" "$dir/lib/src/"
  done
  printf '[project]\nname = "%s"\nversion = "0.1.0"\n' "$module" >"$dir/lib/lisette.toml"
  (cd "$dir/lib" && lis emit >"$dir/lib.emit.log" 2>&1) || { cat "$dir/lib.emit.log" >&2; fail "$case: lis emit of the library"; }

  "$typedef_tool" -o "$dir/$name.d.lis" "$@" || fail "$case: lis_typedef"

  cp "$main" "$dir/app/src/main.lis"
  printf '[project]\nname = "app"\nversion = "0.1.0"\n\n[dependencies.go]\n"%s" = { path = "../lib/target" }\n' "$module" >"$dir/app/lisette.toml"
  # The stock generator runs first, and may fail: it leaves the stamp files
  # without which lis deletes a typedef it did not write.
  (cd "$dir/app" && lis check) >"$dir/stock.log" 2>&1 || true
  local staged
  staged="$(find "$dir/app/target/.lisette/typedefs" -name "$name.d.lis" | head -1)"
  [ -n "$staged" ] || { cat "$dir/stock.log" >&2; fail "$case: no stock typedef to replace"; }
  cp "$dir/$name.d.lis" "$staged"

  (cd "$dir/app" && lis check >"$dir/check.log" 2>&1) || { cat "$dir/check.log" >&2; fail "$case: lis check against the generated typedef"; }
  grep -q 'Generating typedefs' "$dir/check.log" && fail "$case: lis regenerated the typedef instead of using the staged one"
  (cd "$dir/app" && lis run >"$dir/got.txt" 2>"$dir/run.log") || { cat "$dir/run.log" >&2; fail "$case: lis run (a Go compile error here names the mismatched identifier)"; }
  cmp -s "$staged" "$dir/$name.d.lis" || fail "$case: lis replaced the staged typedef during the run"
}

echo "1. geo: generated typedef in place of the hand-written one"
differential geo example.com/geo "$root/tests/typedef/geo/app/src/main.lis" "$root/tests/typedef/geo/geo/src/geo.lis"
[ "$(cat "$work/geo/got.txt")" = "6 3 7" ] || fail "geo: printed \"$(cat "$work/geo/got.txt")\", want \"6 3 7\""
grep -v 'geo.Shape.Rect(w, h) =>' "$work/geo/app/src/main.lis" >"$work/geo/main.lis"
cp "$work/geo/main.lis" "$work/geo/app/src/main.lis"
if (cd "$work/geo/app" && lis check) >"$work/geo/exhaust.log" 2>&1; then
  fail "geo: a non-exhaustive match on geo.Shape was accepted"
fi
grep -qi 'exhaust' "$work/geo/exhaust.log" || fail "geo: check failed, but not for exhaustiveness: $(cat "$work/geo/exhaust.log")"

echo "2. names: every naming case, through emit, Go compile and run"
names=("$here/names/users.lis" "$here/names/nested/shapes.lis" "$here/names/users.test.lis")
differential names example.com/names "$here/names_app/main.lis" "${names[@]}"
diff -u "$here/names_app/expected.txt" "$work/names/got.txt" || fail "names: the program's output differs"

echo "3. determinism, golden file, early cutoff"
diff -u "$here/names.golden.d.lis" "$work/names/names.d.lis" || fail "names: the typedef differs from tests/typedef/names.golden.d.lis"
"$typedef_tool" -o "$work/reordered.d.lis" "${names[2]}" "${names[1]}" "${names[0]}"
cmp -s "$work/names/names.d.lis" "$work/reordered.d.lis" || fail "the typedef depends on argument order"
grep -q 'OnlyInTests\|only_in_tests' "$work/names/names.d.lis" && fail "a declaration from a .test.lis file reached the typedef"
grep -q 'Hidden\|secret_code\|HiddenLimit\|HelperFn' "$work/names/names.d.lis" && fail "a private declaration reached the typedef"
mkdir -p "$work/edit/nested"
# A body edit, a comment edit and a private helper edit: same typedef.
sed -e 's/self.first_name + " " + self.last_name/self.last_name + ", " + self.first_name/' \
    -e 's|// private, and still listed in the typedef|// reworded|' \
    -e 's/^  HIDDEN_LIMIT$/  HIDDEN_LIMIT + 1/' "${names[0]}" >"$work/edit/users.lis"
cmp -s "${names[0]}" "$work/edit/users.lis" && fail "the body edit did not apply"
"$typedef_tool" -o "$work/edit/body.d.lis" "$work/edit/users.lis" "${names[1]}"
cmp -s "$work/names/names.d.lis" "$work/edit/body.d.lis" || fail "a body-only edit changed the typedef"
# A signature edit: different typedef.
sed -e 's/pub fn same_user(a: UserRow, b: UserRow)/pub fn same_user(a: UserRow, c: UserRow)/' "${names[0]}" >"$work/edit/users.lis"
"$typedef_tool" -o "$work/edit/sig.d.lis" "$work/edit/users.lis" "${names[1]}" 2>/dev/null || true
cmp -s "$work/names/names.d.lis" "$work/edit/sig.d.lis" && fail "a signature edit left the typedef unchanged"

echo "4. sources the extractor must refuse"
cd "$root"
for source in tests/typedef/rejects/*.lis; do
  want="${source%.lis}.stderr"
  if "$typedef_tool" "$source" >"$work/reject.out" 2>"$work/reject.err"; then
    fail "$source was accepted"
  fi
  [ -s "$work/reject.out" ] && fail "$source: a typedef was printed despite the errors"
  diff -u "$want" "$work/reject.err" || fail "$source: the messages differ from $want"
done
"$typedef_tool" --allow-incompatible tests/typedef/rejects/incompatible.lis >"$work/allowed.d.lis" 2>"$work/allowed.err" \
  || fail "--allow-incompatible still refused rejects/incompatible.lis"
grep -q 'warning:' "$work/allowed.err" || fail "--allow-incompatible printed no warnings"
grep -q 'pub fn OptionParameter' "$work/allowed.d.lis" || fail "--allow-incompatible wrote no typedef"

echo "Typedef test passed."
