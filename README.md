# rules_lisette

Bazel rules for [Lisette](https://lisette.run), a Rust-like language that
compiles to Go. The aim is one cached action per Lisette library, with no Go
round trip between Lisette targets: a downstream library compiles against an
upstream library's `.d.lis` typedef, not its emitted Go.

The plan, the verified facts behind it and the open questions are in
[docs/brief.md](docs/brief.md).

## Status

The milestones, from the brief:

| Milestone | Deliverable | State |
| --- | --- | --- |
| M0 Reproduce | The typedef experiment, on macOS with Go 1.26+ | Passed 2026-12-20, macOS arm64, lis 0.13.2, Go 1.26 |
| M1 Extractor | `lis_typedef` for single-package libraries | Built; `tests/typedef/run.sh` passes on macOS arm64 (2026-12-20), and the run over `escherize/lll` finds no unsupported syntax. Found a limit the brief did not foresee: see below |
| M2 Rules | `lis_library`, `lis_binary`, toolchain, emit wrapper | Not started |
| M3 Hermetic | Sandboxed, offline actions | Not started |
| M4 Third-party Go | Typedefs for external Go modules at fetch time | Not started |

Each milestone has an acceptance test in the brief that must pass before the
next one starts. If M0 does not reproduce, stop and report.

## M0: reproduce the experiment

Needs `lis` 0.13.2 and Go 1.26 or newer on `PATH`:

```bash
cargo install lisette --version 0.13.2 --locked
experiments/m0/run.sh
```

It emits `geo`, lets the stock generator make a typedef for it, swaps in the
hand-written `experiments/m0/geo.d.lis`, and expects `lis run` to print
`6 3 7` and a non-exhaustive match on `geo.Shape` to be rejected. The stock
typedef and its path are kept in `experiments/m0/out/` for comparison.

What the run on macOS settled, of the brief's open questions:

1. It reproduces: `lis emit` exits cleanly, `lis run` prints `6 3 7`, and the
   non-exhaustive match is rejected.
2. The stock generator does not bring `Shape` back as an enum. It writes a
   plain struct with a `Tag` field, `ShapeTag` constants and `MakeShape*`
   functions, and Go-cased names (`X`, `Norm1`), so a consumer loses
   exhaustiveness. See `experiments/m0/reference/geo.stock.d.lis`.
3. The typedef directory's target segment on macOS is `darwin_arm64`.

## M1: the typedef extractor

`tools/lis_typedef` reads the `.lis` files of one package, given as explicit
paths, and writes its typedef:

```bash
cargo build --release --locked --manifest-path tools/lis_typedef/Cargo.toml
tools/lis_typedef/target/release/lis_typedef -o geo.d.lis experiments/m0/geo/src/geo.lis
tests/typedef/run.sh   # needs lis 0.13.2 and Go 1.26+ on PATH
```

It is built on the compiler's own `lisette-syntax` and `lisette-format`
crates at 0.13.2: the parser finds the declarations, their text is cut out of
the source by span, and the formatter lays out the result. Comments and doc
comments are dropped, so editing them does not change the typedef.

The test replaces M0's hand-written typedef for `geo` with the generated one
(`6 3 7`, non-exhaustive match still rejected), then does the same for a
library covering every naming case, whose consumer uses every public item
through emit, Go compile and run. It also checks that the typedef is the same
bytes across runs, argument orders and body-only edits.

How names must be spelled, and what was run to find out, is in
[docs/naming.md](docs/naming.md). The finding that matters for the design:

**A consumer reads a typedef as a Go package, so values cross in Go's calling
convention.** Some public signatures type-check downstream and then fail in
the Go compiler, or crash the downstream emit: `Option` anywhere but as a
whole return type, a returned `Result` whose error type is not `error`,
callbacks that return `Option` or `Result`, and enum variants with named
fields. `lis_typedef` refuses these, naming the file, line and declaration
(`--allow-incompatible` downgrades that to warnings). Whether a library's
public API may be restricted this way is a decision for M2; the brief's
fallback, the stock generator, rejects such a library outright.

`tests/typedef/lll.sh` runs the extractor in `--check` mode over the 26
packages of `escherize/lll` (commit `55ed743`, 152 non-test files). Every
package parses and every extracted typedef is read back by the compiler's
parser. Two things there are refused by design: 16 packages use another
package of the same project in a public declaration (a typedef covers one
package), and 307 public declarations fall under the calling-convention limit
above (194 return a `Result` whose error is not `error`, 107 use `Option`
outside a whole return type). So the limit is not a corner case in real code.

Two more things M2 has to deal with:

- `lis` deletes a staged typedef for a local-path dependency unless the stamp
  files beside it match a hash of the dependency's Go. The tests let the stock
  generator write the stamps first, as M0 did.
- `#[display]`, `#[iterate]`, `#[equality]` and `#[default]` are refused in a
  typedef. The extractor drops them and declares the members they generate.

## Constraints on the rules

Beyond the brief:

- **Sources need not sit under `src/`.** A `lis_library`'s `srcs` may be any
  `.lis` files anywhere in the repository, with no `src/` folder and no
  `lisette.toml` beside them. The emit wrapper stages them into a scratch
  project's `src/` itself.
- So **one target is one Go package**: `srcs` are staged flat. A library with
  several packages is several targets.
- Two `srcs` with the same file name are an analysis-time error.
- A `lis_binary` has exactly one `main.lis` among its `srcs`.
- **Two modes per library.** Strict is the default, for libraries in the
  repository: `lis_typedef` refuses public signatures that cannot cross a
  typedef (see `docs/naming.md`), and the library gets its own cached emit.
  Relaxed is opt-in per target, for libraries that cannot follow those rules,
  such as imported ones: no typedef is made, and the library's sources are
  compiled together with each consumer as one Lisette project. Slower, and an
  edit to it rebuilds its consumers. Relaxed mode is untested; check it first
  in M2.

## Layout

| Path | What |
| --- | --- |
| `docs/brief.md` | The implementation brief |
| `experiments/m0/` | The two Lisette projects, the hand-written typedef and the script |
| `docs/naming.md` | How a typedef must be spelled, what links and what does not |
| `experiments/m1/` | The cases behind `docs/naming.md` |
| `tools/lis_typedef/` | The extractor (Rust, on `lisette-syntax` and `lisette-format` 0.13.2) |
| `tests/typedef/` | Its acceptance test: `run.sh`, two libraries, golden files |
| `MODULE.bazel` | The Bazel module; rules_go joins it at M2 |

Planned: `lisette/` for the rules and toolchain.
