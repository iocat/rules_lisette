# How a typedef must be spelled: the cases

The evidence behind [docs/naming.md](../../docs/naming.md). Not a test: the
regression test is `tests/typedef/run.sh`.

| Path | What |
| --- | --- |
| `names/` | A library with every naming and calling-convention case, including the ones that do not link |
| `names.hand.d.lis` | The hand-written typedef the cases were run against |
| `cases/*.lis` | One consumer `main.lis` per case |
| `app/` | The consumer project; `cases.sh` copies each case into `app/src/main.lis` |
| `try.sh` | Stages a typedef for `app` and goes as far as `lis run` |
| `cases.sh` | Runs every case (or the named ones) against one typedef |
| `reference/results.txt` | The outcome of every case: 36 pass, 14 fail |
| `reference/names.stock.d.lis` | What the stock generator made for an early version of the library (it is rejected by `lis check`) |

```bash
export PATH="$HOME/.cargo/bin:$PATH" GOTOOLCHAIN=go1.26.0
(cd tests/typedef/compat/names && lis emit)
tests/typedef/compat/cases.sh names.hand.d.lis            # all cases, about three minutes
tests/typedef/compat/cases.sh names.hand.d.lis option_param
```

Logs of each case land in `out/`, which is not committed.

The typedef `lis_typedef --allow-incompatible` writes for `names/src/*.lis`
gives the same 36 passes and 14 failures, line for line.
