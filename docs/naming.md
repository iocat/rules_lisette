# How a typedef must be written

What a `.d.lis` typedef for a Lisette library has to look like so that a
consumer both type-checks against it and links against the library's emitted
Go. Settled by experiment with lis 0.13.2 and Go 1.26 on macOS arm64,
20 December 2026. `lis_typedef` writes typedefs this way.

Every row marked "run" was taken as far as `lis run`: the library and the
consumer were emitted, compiled together by Go and executed. `lis check` alone
proves nothing about names: it never compares a typedef with the Go.

- Exploration: `tests/typedef/compat/` (a library with every case, one consumer per
  case in `cases/`, the hand-written typedef `names.hand.d.lis`, and the
  results in `reference/results.txt`). Rerun with `tests/typedef/compat/cases.sh names.hand.d.lis`.
- Regression test: `tests/typedef/run.sh`, which uses the typedef that
  `lis_typedef` generates.

## Why the rules look like this

A library reaches its consumer as a `go:` import, so the consumer's compiler
treats it as a Go package, not as Lisette:

- **Package-level names are used verbatim as Go identifiers.** The typedef
  must spell them in their emitted form.
- **Members of a type are converted.** A lowercase field or method name is
  turned into its Go name by the same function the library's emit used
  (`snake_to_camel`), so the typedef keeps the source spelling.
- **Values cross the boundary in Go's calling convention, not Lisette's.**
  This is the part the brief did not foresee. Where the two conventions
  disagree, the program type-checks and then fails in the Go compiler, or the
  consumer's emit crashes. See [What does not link](#what-does-not-link).

The relevant compiler code is `lookup/facts/member_names.rs` and
`target/names/go_name.rs` (names) and `lookup/facts/catalog.rs` with
`syntax/src/program/go_interop.rs` (calling convention), all keyed on
`is_go_import`.

## Names

| Source | In the typedef | Consumer writes | Go | Status |
| --- | --- | --- | --- | --- |
| `pub fn find_person` | `pub fn FindPerson` | `names.FindPerson(1)` | `FindPerson` | run |
| `pub const MAX_SIZE: int = 3` | `pub const MaxSize: int = 3` | `names.MaxSize` | `MaxSize` | run |
| `pub struct UserRow`, `pub enum`, `pub interface`, `pub type` | unchanged | `names.UserRow` | `UserRow` | run |
| field `pub first_name` | `pub first_name` | `u.first_name` | `FirstName` | run |
| private field `last_name` | `last_name`, listed as written | not reachable | `lastName` | run |
| method `pub fn full_name(self)` | `pub fn full_name(self)` in an `impl` | `u.full_name()` | `FullName` | run |
| method on `self: mut Ref<T>` | unchanged | `w.grow_older(4)` | pointer receiver | run |
| associated `pub fn new(...)` in `impl UserRow` | unchanged | `names.UserRow.new(...)` | `NewUserRow` | run |
| interface method `fn display_name()` | unchanged | `n.display_name()` | `DisplayName` | run |
| enum variant `Done(string)` | unchanged | `names.LoadState.Done("x")` | `LoadStateDone`, field `Done` | run |
| generic `pub fn make_pair<A, B>` | `pub fn MakePair<A, B>` | `names.MakePair(1, "one")` | `MakePair[A, B]` | run |
| generic bound `<T: Named>` | unchanged | `names.LastNameOf([u])` | `[T Named]` | run |
| parameter `xs: mut Slice<int>` | unchanged | `names.BumpAll(xs, 10)` | `[]int` | run |

What fails when a name is spelled wrong:

| Typedef says | Result |
| --- | --- |
| `pub const MAX_SIZE` | Go: `undefined: names.MAX_SIZE` |
| `pub fn find_person` | Go: undefined (M0) |
| `pub const TIMEOUT: time.Duration = time.Second * 3` | `lis check`: "Unsupported const value in typedef ... expected a literal" |

The conversions are the compiler's own, imported from `lisette-syntax`:
`snake_to_camel` for functions (`parse_url` becomes `ParseUrl`) and
`screaming_snake_to_camel` for constants (`HTTP_TIMEOUT` becomes
`HttpTimeout`).

### Constants

A typedef constant takes a literal value or none. `lis_typedef` keeps a
literal (number, negative number, string, char, bool) and otherwise writes
`pub const Timeout: time.Duration` with no value. Both forms ran. This is why
the explicit type is required: without it and without a literal there is
nothing left to say.

### Private fields

They can be listed as written, and the consumer still compares the struct with
`==` correctly (run: `p == p.with_age(1)` is `false`). No `#[go(...)]`
attribute is needed. This answers open question 6.

### Attributes

| Attribute | In a typedef | What `lis_typedef` does | Status |
| --- | --- | --- | --- |
| `#[json]` and the other tag attributes | accepted | kept | run |
| `#[display]` | refused: "`#[display]` in a typedef" | dropped; declares `pub fn to_string(self) -> string` | run |
| `#[iterate]` | refused | dropped; declares `pub fn variants() -> Slice<T>` | run |
| `#[equality]` | refused | dropped; declares `pub fn equals(self, other: T) -> bool` | run |
| `#[default]` on a variant | refused (per the compiler's diagnostics; not tried) | dropped | typedef accepted; the consumer cannot ask for the enum's zero value |

The brief's "attributes on kept types: kept" holds only for the tag
attributes.

No attribute maps a Lisette name to a different Go name (open question 5):
the hints the compiler reads are the ones in `GoHint::parse`, and none renames.
Consumers call `names.FindPerson`, not `names.find_person`.

## What links

All run, through a typedef written by `lis_typedef`:

- `Option<T>` as the whole return type, for a value type (`(T, bool)` in Go)
  and for a `Ref`, slice or other nilable type (a nil-able value in Go).
- `Result<T, error>` and `Result<(), error>` as the whole return type.
- Both of the above on methods and on interface methods, with the interface
  implemented in the library or by a consumer type.
- Tuples as return types, parameters and fields. Slices, maps, `Ref`,
  function-typed parameters with plain returns, `VarArgs`.
- Enums with unit and tuple variants, generic enums, an `Option` inside an
  enum payload, methods on enums. Exhaustiveness is still checked.
- Generic structs and functions, including a consumer that instantiates a
  type parameter with `Option<int>`.
- A `Result<int, string>` as a parameter.
- Embedded structs (`embed Logger`): promoted fields and methods.
- Tuple structs: construction and `as` casts.
- Type aliases.

## What does not link

Each of these type-checks in the consumer. `lis_typedef` refuses them with a
message naming the file, line and declaration; `--allow-incompatible` turns
the refusals into warnings.

| Public declaration | What happens | Why |
| --- | --- | --- |
| `Option<T>` as a parameter | Go: `cannot use &ptr (value of type *int) as lisette.Option[int]` | The library takes `lisette.Option[T]`; the consumer passes a pointer |
| `Option<T>` as a public field, read or written | Go: `cannot use raw (variable of struct type lisette.Option[string]) as *string` | Same |
| `Option<Ref<T>>` as a field | Go: `cannot use nil as lisette.Option[*names.Node]` | Same |
| `Slice<Option<T>>` returned | Go: `invalid operation: v != nil (mismatched types lisette.Option[int] and untyped nil)` | Same |
| `(Option<T>, int)` returned | Go: `cannot use ret (... lisette.Option[int]) as *int` | Same |
| `Result<Option<T>, error>` returned | same message | Same |
| `Result<T, E>` returned, `E` not `error` (a string, an enum) | Go: `assignment mismatch: 2 variables but names.ParseAge returns 1 value` | The library returns one `lisette.Result[T, E]`; the consumer expects `(T, error)` |
| Parameter of type `fn(int) -> Option<int>` | Go: `cannot use func(x int) (int, bool) {…} as func(int) lisette.Option[int]` | Function values are not adapted |
| Parameter of type `fn(int) -> Result<int, error>` | Go: `cannot use func(x int) (int, error) {…} as func(int) lisette.Result[int, error]` | Same |
| Enum variant with named fields, when the consumer binds or sets them | Consumer emit crashes: `internal error: ... LoadState.bytes_done has no Go slot` | The emitter registers Go slots for struct fields only |

Not refused, but limited:

- A tuple struct's `.0` crashes the consumer's emit ("a Go field is read by
  name"). Constructing it and casting it with `as` work.
- A variant with named fields is harmless as long as the consumer matches it
  with `{ .. }` and never constructs it. `lis_typedef` refuses it anyway,
  because the failure is a compiler crash.

The refusals are syntactic: `lis_typedef` has no type checker. An alias that
hides an `Option` behind another name, or an error type that is an alias of
`error`, is judged by its spelling. `pub type X = Option<...>` is refused for
that reason.

The stock path is no better here: the bindgen-generated typedef for the same
library is rejected outright with "uses Lisette's `Option` and `Result` types
in its Go API, and Lisette cannot use such an API yet"
(`tests/typedef/compat/reference/names.stock.d.lis`).

## Staging a typedef

`lis` does not simply reuse a typedef that is on disk for a dependency
declared with a local path. Beside `<name>.d.lis` it keeps `<name>.stamp`, and
in the target directory `.warm-stamp`; both hold a hash of the declared
dependencies and of the local module's `go.mod` and `.go` files
(`lisette-deps`, `local_source.rs`). On a mismatch the typedef is deleted and
the stock generator runs. A typedef staged into a fresh project is therefore
thrown away (seen: "Generating typedefs for 1 Go import(s)").

`tests/typedef/run.sh` works around it the way M0 did: run `lis check` once
so the stock generator writes the stamps, then overwrite the typedef. The
rules do not use local paths: a dependency declared at a version is not
stamped. See [staging.md](staging.md).

## Not tested

- `Partial<T, E>`, channels, `Array<T, N>`, and function-typed fields.
- Functions returning function types.
- Methods declared in one file on a type declared in a `go:` dependency.
- Go reserved words as names. `snake_to_camel` cannot produce one for a
  package-level name; members are escaped by the consumer the same way as by
  the library.
- Whether one `.go` per `.lis` holds for larger projects (open question 7).
  It held for the three-file library here.
