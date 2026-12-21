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
| M2 Rules | `lis_library`, `lis_binary`, toolchain, emit wrapper | Built; `tests/rules/run.sh` passes on macOS arm64 (2026-12-20). A body edit in the bottom of a three-library chain re-runs 1 typedef, 1 emit, 4 Go compiles and the link; no downstream emit. Relaxed mode works. Two things differ from the brief: see below |
| M3 Hermetic | Sandboxed, offline actions | The same test runs with `--sandbox_default_allow_network=false` and `--incompatible_strict_action_env`, and a second output base gets all 4 typedef and 7 emit actions from the disk cache. `lis` and the prelude are downloaded by checksum. Not hermetic yet: `lis_typedef` is built by the host's cargo when the toolchain is fetched |
| M4 Third-party Go | Typedefs for external Go modules at fetch time | `lisette.go_module` builds `examples/thirdparty` (a library importing `github.com/google/uuid`) with no network in any action. Limited to modules that import only the standard library |

Each milestone has an acceptance test in the brief that must pass before the
next one starts. If M0 does not reproduce, stop and report.

## The typedef experiment

Needs `lis` 0.13.2 and Go 1.26 or newer on `PATH`:

```bash
cargo install lisette --version 0.13.2 --locked
tests/typedef/geo/run.sh
```

It emits `geo`, lets the stock generator make a typedef for it, swaps in the
hand-written `tests/typedef/geo/geo.d.lis`, and expects `lis run` to print
`6 3 7` and a non-exhaustive match on `geo.Shape` to be rejected. The stock
typedef and its path are kept in `tests/typedef/geo/out/` for comparison.

What the run on macOS settled, of the brief's open questions:

1. It reproduces: `lis emit` exits cleanly, `lis run` prints `6 3 7`, and the
   non-exhaustive match is rejected.
2. The stock generator does not bring `Shape` back as an enum. It writes a
   plain struct with a `Tag` field, `ShapeTag` constants and `MakeShape*`
   functions, and Go-cased names (`X`, `Norm1`), so a consumer loses
   exhaustiveness. See `tests/typedef/geo/reference/geo.stock.d.lis`.
3. The typedef directory's target segment on macOS is `darwin_arm64`.

## The typedef extractor

`tools/lis_typedef` reads the `.lis` files of one package, given as explicit
paths, and writes its typedef:

```bash
cargo build --release --locked --manifest-path tools/lis_typedef/Cargo.toml
tools/lis_typedef/target/release/lis_typedef -o geo.d.lis tests/typedef/geo/geo/src/geo.lis
tests/typedef/run.sh   # needs lis 0.13.2 and Go 1.26+ on PATH
```

It is built on the compiler's own `lisette-syntax` and `lisette-format`
crates at 0.13.2: the parser finds the declarations, their text is cut out of
the source by span, and the formatter lays out the result. Comments and doc
comments are dropped, so editing them does not change the typedef.

The test replaces the hand-written typedef for `geo` with the generated one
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
(`--allow-incompatible` downgrades that to warnings). A library that cannot
live with the restriction is built in relaxed mode (see The rules); the
brief's fallback, the stock generator, rejects such a library outright.

`tests/typedef/lll.sh` runs the extractor in `--check` mode over the 26
packages of `escherize/lll` (commit `55ed743`, 152 non-test files). Every
package parses and every extracted typedef is read back by the compiler's
parser. Two things there are refused by design: 16 packages use another
package of the same project in a public declaration (a typedef covers one
package), and 307 public declarations fall under the calling-convention limit
above (194 return a `Result` whose error is not `error`, 107 use `Option`
outside a whole return type). So the limit is not a corner case in real code.

Two more things the rules had to deal with:

- `lis` deletes a staged typedef for a local-path dependency unless the stamp
  files beside it match a hash of the dependency's Go. `tests/typedef/run.sh`
  lets the stock generator write the stamps first, as M0 did. The rules
  declare dependencies at a version instead, where there is no such stamp
  (`docs/staging.md`).
- `#[display]`, `#[iterate]`, `#[equality]` and `#[default]` are refused in a
  typedef. The extractor drops them and declares the members they generate.

## The rules

```starlark
# MODULE.bazel
bazel_dep(name = "rules_lisette", version = "0.0.0")
```

```starlark
load("@rules_lisette//lisette:defs.bzl", "lis_binary", "lis_library")

lis_library(
    name = "shapes",
    srcs = ["helpers.lis", "shapes.lis"],   # any .lis files; no src/, no lisette.toml
    importpath = "example.com/chain/shapes",
)

lis_binary(
    name = "app",
    srcs = ["main.lis"],
    deps = [":shapes"],
)
```

A consumer imports a library as `import "go:example.com/chain/shapes"` and
calls its functions by their Go names (`shapes.Area`): see `docs/naming.md`.
`examples/` is a Bazel module of its own that uses the rules this way.

Per library, three actions:

| Action | Tool | Inputs | Output |
| --- | --- | --- | --- |
| `LisTypedef` | `lis_typedef` | the target's `.lis` files | `<name>.d.lis` |
| `LisEmit` | `lis emit` behind `tools/lis_emit` | the target's `.lis` files, the typedefs of all transitive dependencies | one `.go` per `.lis` |
| `GoCompilePkg` | rules_go | the emitted `.go`, the dependencies' Go archives, the prelude | the Go archive |

An emit never takes a dependency's Go, so the emits of a chain run in
parallel, and an edit that leaves a typedef byte-identical re-runs no emit
downstream. Go compiles downstream do re-run: that is rules_go's business.
How the emit is staged is in [docs/staging.md](docs/staging.md).

`lis_library` targets provide `LisInfo`, and rules_go's `GoInfo` and
`GoArchive`, so a `go_binary` or `go_test` can depend on one directly.
`lis_binary` is a macro: an emit of the main package and a `go_binary`.

### Strict and relaxed libraries

Strict is the default: `lis_typedef` refuses public signatures that cannot
cross a typedef (see `docs/naming.md`), and the library gets its own cached
emit. `relaxed = True` is for a library that cannot follow those rules: it
has no typedef and no actions of its own; each consumer compiles its sources
as a package of the consumer's project. The consumer imports it by its bare
name, `import "loose"`, and uses the source spelling, `loose.or_zero(...)`.
An edit to it re-runs the emit of every consumer. See `examples/relaxed`.

### The toolchain

One lis version for the whole build. The module extension fetches:

| Repository | What | How |
| --- | --- | --- |
| `@lis_<goos>_<goarch>` | the `lis` binary | the release archive from GitHub, by SHA-256 |
| `@lis_prelude` | the prelude Go module, as a `go_library` and as a GOPROXY directory for `go mod tidy` | from proxy.golang.org, by SHA-256 |
| `@lis_typedef_host` | `lis_typedef` | `cargo build --release --locked` with the host's cargo |
| `@lis_toolchains` | one toolchain per platform | registered by this module |

`go` and `gofmt` come from the rules_go SDK, Go 1.26.4.

### Picking the compiler

The checksums of the releases the rules know are in
`lisette/private/versions.bzl`: 0.13.0, 0.13.1 and 0.13.2. Without a pick a
build uses 0.13.2. The root module picks another:

```starlark
lisette = use_extension("@rules_lisette//lisette:extensions.bzl", "lisette")
lisette.toolchain(version = "0.13.1")
```

A new release is added to that table with a script, which fetches the
published checksums and hashes the prelude:

```bash
tools/add_lis_version.py 0.13.3             # print the entry
tools/add_lis_version.py --latest --write   # put the newest release in the table
tools/add_lis_version.py 0.13.3 --write --default   # and make it the default
```

It builds nothing: run `tests/rules/run.sh` before trusting a new default.

A release the rules do not know is declared by the root module, with its own
checksums, and then picked the same way. This is also how a mirror or a
compiler of your own is used:

```starlark
lisette.release(
    version = "0.14.0",
    # platform -> SHA-256 of lisette-<triple>.tar.xz
    archives = {
        "darwin_arm64": "...",
        "linux_amd64": "...",
    },
    # Optional: where the archives are. Default: the GitHub release.
    url = "https://mirror.example.com/lisette/{version}/lisette-{triple}.tar.xz",
    # Or, in place of an archive, a compiler that is a file in the repository
    # or a target it builds:
    #   binaries = {"//third_party/lis:lis_darwin_arm64": "darwin_arm64"},
    prelude_zip_sha256 = "...",
    prelude_mod_sha256 = "...",
    # Optional: the Go module proxy the prelude comes from.
    goproxy = "https://goproxy.example.com",
)
lisette.toolchain(version = "0.14.0")
```

- Only the root module's `toolchain` and `release` count. A dependency cannot
  change the compiler of your build.
- A declared release replaces a built-in one of the same version.
- `version` must be what `lis version` reports for that compiler: it is part
  of the path typedefs are staged at, and it is the version of the prelude
  module the emitted Go imports.
- A wrong checksum fails the fetch; a version with no checksums fails with
  the list of known ones.
- Toolchains exist only for the platforms the release names.

### The compiler and the typedef tool move together

`lis_typedef` is built on the compiler's own parser crates, at one version:
`LIS_TYPEDEF_PARSER_VERSION` in `versions.bzl`, the pins in
`tools/lis_typedef/Cargo.toml`. That version and the default compiler are kept
equal, and are moved in one step:

```bash
tools/add_lis_version.py 0.13.3 --write --default   # table, default, parser pin, Cargo.lock
tests/typedef/run.sh && tests/rules/run.sh
tools/add_lis_version.py 0.13.3 --tested            # record that the pair passed
tools/add_lis_version.py --check                    # do they agree? (run.sh starts with this)
```

A build that picks another compiler still works as far as that compiler
agrees with the parser, and is warned at analysis:

- a version in `TESTED_WITH_PARSER` (0.13.0 and 0.13.1 today): the pair passed
  the rules' test, and syntax the parser does not have is refused;
- any other version, and every release a repository declares: the pair is
  untested.

0.12.5, declared as a release, also builds and runs `examples/` on macOS
arm64. A release with new syntax or a different typedef cache will need
changes to `lis_typedef` and `tools/lis_emit`; both fail the action, they do
not write something wrong.

### Go libraries as dependencies

`deps` take Go libraries beside Lisette ones: a `go_library` of the
repository, or the package of a Go module that Gazelle's `go_deps` declares
from `go.mod`.

```starlark
lis_library(
    name = "track",
    srcs = ["track.lis"],
    importpath = "example.com/gomix/track",
    deps = [
        "//gomix/geom",                      # a go_library here
        "@com_github_google_uuid//:uuid",    # from go.mod, by go_deps
    ],
)
```

The source imports them as `import "go:example.com/gomix/geom"` and uses the
Go names. The Go standard library needs no dep.

An aspect on `deps` gives each such library one action, `LisGoTypedef`:
`tools/lis_gotypedef` runs Lisette's own typedef generator (the `bindgen`
module of the compiler's version, built for the host when the toolchain is
fetched) over the library's Go and the Go it reaches, with no network. The
generator wants Go modules and a go_library has none, so every package is
staged as a module of its own in a GOPROXY directory. The output is a
directory: the typedef of the package and of each package its API names, so
only the packages a source imports are listed in `deps`. A Lisette library
whose typedef names a Go type passes those directories on to its consumers.

A body edit in the Go re-runs the action; with the same typedefs out, no
Lisette is emitted again. See `examples/gomix` and `examples/godeps`.

### Gazelle

`//gazelle` is a Gazelle language: it writes one `lis_library` or `lis_binary`
per directory (a `main.lis` makes a binary) and fills `deps` from the imports,
which it reads with the compiler's parser, `lis_typedef --imports`.

```starlark
load("@gazelle//:def.bzl", "DEFAULT_LANGUAGES", "gazelle", "gazelle_binary")

# gazelle:prefix example.com
# gazelle:lis_prefix example.com

gazelle_binary(
    name = "gazelle_bin",
    languages = DEFAULT_LANGUAGES + ["@rules_lisette//gazelle"],
)

gazelle(
    name = "gazelle",
    gazelle = ":gazelle_bin",
)
```

| Import | Dep |
| --- | --- |
| `go:fmt`, the Go standard library | none |
| `go:<importpath of a lis_library>` | that library |
| `go:<importpath of a go_library of the repository>` | that library |
| `go:<a package of a module go.mod requires>` | `@com_github_google_uuid//:uuid`, as go_deps names it |
| a bare name, `loose` | the relaxed `lis_library` whose importpath ends in it |

`# gazelle:lis_prefix <path>` gives new libraries their importpath;
`# gazelle:resolve lisette <import as written> <label>` overrides one import.
A rule that is there keeps its name, importpath, visibility and `relaxed`.
A directory with a file that does not parse is left alone. A target whose
srcs sit in another directory is hand-written: mark it `# keep` and exclude
the directory, as `examples/chain/scene` does.

### Third-party Go modules, without go.mod

```starlark
lisette = use_extension("@rules_lisette//lisette:extensions.bzl", "lisette")
lisette.go_module(
    path = "github.com/google/uuid",
    version = "v1.6.0",
    mod_sha256 = "...",
    zip_sha256 = "...",
)
use_repo(lisette, "lis_go_github_com_google_uuid")
```

Then `deps = ["@lis_go_github_com_google_uuid//:uuid"]` and
`import "go:github.com/google/uuid"`. When the repository is fetched, the
module is downloaded by checksum and lis writes its typedef with the stock
generator; that step uses the network (the generator and its dependencies are
fetched with `go run`, checked against Go's checksum database). The build
uses only the result.

### The test

```bash
tests/rules/run.sh    # needs bazel, cargo, python3; a few minutes
```

It copies `examples/` to a scratch workspace and reads Bazel's execution log
to see which actions ran.

### What is different from the brief

- **Dependencies are declared at a version, not by local path.** lis refuses
  a local-path dependency in a library ("Replaced dependency in a library").
  Each dependency is declared as `"<module>" = "v0.0.0"`, with a stub module
  in a GOPROXY directory for `go mod tidy`. As a result the typedef stamps
  that M1 ran into do not apply; only the `.warm-stamp` has to be written.
- **An API edit re-runs every emit above it, not only the direct
  consumers'.** A typedef may name types of the libraries below, so an emit
  takes the typedefs of all transitive dependencies.

### What is left

- `lis_typedef` is built with the host's cargo at fetch time, for the host
  only. It was the same binary in two output bases here, which is all the
  disk-cache test shows. A released binary or rules_rust would make it
  hermetic and would make the toolchain usable for another exec platform.
- The emit action's inputs include the Go SDK's sources, because
  `go mod tidy` reads them. A flag for `lis emit` that skips `go mod tidy`
  would remove the SDK, the prelude directory and the stub modules from the
  action.
- `lisette.go_module` handles modules that import only the standard library,
  and generates typedefs for the host platform. `go_deps` targets as deps
  have neither limit and are the way to prefer.
- Lisette's typedef generator for Go is built for the host, like
  `lis_typedef`. Go libraries with cgo or `go:embed` were not tried as deps;
  only `.go` sources are staged.
- The Gazelle language reads `go.mod` at the repository root itself and
  applies Gazelle's naming of module repositories; a `go_deps` override of a
  repository name needs a `resolve` directive.
- No `lis_test`; `*.test.lis` files in `srcs` are left out. No
  cross-compilation of the emit (`lis emit --target`).
- Linux was not run.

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
  edit to it rebuilds its consumers.

## Layout

| Path | What |
| --- | --- |
| `docs/brief.md` | The implementation brief |
| `docs/naming.md` | How a typedef must be spelled, what links and what does not |
| `tools/lis_typedef/` | The extractor (Rust, on `lisette-syntax` and `lisette-format` 0.13.2) |
| `tests/typedef/` | Its acceptance test: `run.sh`, two libraries, golden files |
| `tests/typedef/geo/` | The first library and its consumer, a hand-written typedef, and `run.sh`, which compares it with the stock generator's |
| `tests/typedef/compat/` | 50 one-case consumers behind `docs/naming.md`; `cases.sh` runs them |
| `lisette/defs.bzl` | `lis_library`, `lis_binary`, `LisInfo` |
| `lisette/extensions.bzl` | The module extension: the toolchain repositories and `lisette.go_module` |
| `lisette/toolchain.bzl` | `lis_toolchain` |
| `lisette/private/` | The rule implementations, the repository rules and the pinned checksums |
| `tools/lis_emit/` | The emit wrapper (Go, standard library only) |
| `tools/lis_gotypedef/` | Typedefs of a go_library, by Lisette's generator in a scratch module |
| `tools/add_lis_version.py` | Adds a lis release to the version table |
| `gazelle/` | The Gazelle language |
| `docs/staging.md` | How the wrapper stages an emit, and why |
| `examples/` | A Bazel module that uses the rules: `chain/`, `relaxed/`, `thirdparty/` |
| `tests/rules/` | The rules' acceptance test: `run.sh`, targets that must fail, the execution-log reader |
| `MODULE.bazel` | The Bazel module: rules_go 0.66.0, Go SDK 1.26.4 |

