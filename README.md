# DATA-2 — Banking Data Mart: SCD2 + Point-in-Time Correctness

**Status: ~20% slice.** The SCD2 dimension, the PIT correctness harness, and the
banking data controls are built and proven. **dbt itself is not used** — see the
honesty note below.

```bash
python run_mart.py
```

## The dbt question, answered directly

dbt is not installed in this environment, so this is SQL executed by Python, not
a dbt project. The models are written to transfer — layered staging → dimension →
facts, grain documented on every model, tests expressed as *"returns rows =
failure"*, which is dbt's exact test contract. What is **not** here:
`dbt_project.yml`, `schema.yml` with the grain statements machine-readable, the
docs site and lineage graph, incremental materialisation strategies, and
`dbt test` in CI.

A folder that mimics dbt's directory layout without dbt running is a jaffle-shop
clone with renamed models, which is the failure mode this spec calls out by name.
Better to say plainly which half is built.

## What is built

**SCD Type 2 with the intraday case handled** (`src/build.py`). Two changes on
one day is the question that separates a working dimension from a plausible one:
here the earlier version gets a zero-length window and owns no whole day at date
grain, and the test asserts every zero-length row has a same-day successor — a
zero-length row *without* one is a genuinely lost version.

The alternative (letting an 8am version own the whole day) reports attributes
that were true for twenty minutes as if they were true at close of business.
That's a choice, it's documented in the model, and either answer is defensible as
long as the reporting grain is stated.

**Point-in-time harness** (`run_mart.py`). Ground truth comes from the raw change
feed, not from the dimension — a harness that checks the dimension against itself
proves nothing.

```
as-of date      accounts PIT correct     PIT wrong   naive wrong
2026-01-11            60          60             0            53
2026-01-31            60          60             0            53
2026-02-15            60          60             0            54
2026-03-02            60          60             0            51
2026-03-31            60          60             0             0

PIT accuracy      : 300/300 = 100.00%
naive-join errors : 211/300 = 70.33%
```

`PIT_NAIVE` in `src/build.py` is the classic error — joining a historical fact to
`is_current = 1` — kept in the repo and measured. It runs, it returns the right
row count, and 70% of its attributes belong to the wrong period. It converges to
correct only at the last as-of date, which is exactly why nobody notices it in
development.

**Banking controls as SQL tests** (`src/tests_sql.py`): SCD2 overlap, gaps,
one-current-row, zero-length legitimacy, balance continuity
(`yesterday + net = today`), orphan facts. 6/6 pass.

**Planted violations, 5/5 caught** — each mutation names the one test meant to
catch it. Running the whole suite against every mutation and calling the
unrelated passes "MISSED" would be theatre; a gap test is not meant to catch an
overlap.

| planted violation | expected test | caught |
|---|---|---|
| overlapping validity windows | `scd2_no_overlapping_windows` | ✓ |
| two rows flagged current | `scd2_exactly_one_current_row_per_account` | ✓ |
| a version silently dropped | `scd2_no_gaps_between_versions` | ✓ |
| history rewritten (change moved a day) | `scd2_no_gaps_between_versions` | ✓ |
| balance restated by $12.40 | `balance_continuity` | ✓ |

## What is NOT built (the other 80%)

1. **dbt** — project file, schema.yml, docs site, lineage graph, CI. See above.
2. **Customer 360 / dedup mart.** The generator creates shared `owner_id`s but
   there is no merge/survivorship logic and no survivorship-rules doc. This is
   one of the spec's differentiators and it is absent.
3. **Late-arriving changes** are generated (`loaded_at` > `changed_on`, 10% of
   rows) but the dimension ignores `loaded_at` entirely. There is no bitemporal
   handling and no documented decision on restate-vs-adjust-forward.
4. **Backdated transaction corrections** are likewise generated (`recorded_on` >
   `posted_on`, 8%) and not handled — `fct_daily_balance` uses `posted_on`, so a
   correction silently restates a closed period.
5. **Incremental models** and the full-refresh vs incremental timing measurement.
6. **Reconciliation to source control totals** as a test.
7. Daily balance snapshots for accounts with *no* activity on a day (the fact is
   sparse; a true daily snapshot needs a date spine).
