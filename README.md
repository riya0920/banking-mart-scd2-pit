# DATA-2 — Banking Data Mart: SCD2 + Point-in-Time Correctness

**Status: ~95%.** A real dbt project (dbt-core 1.12 on DuckDB): **13 models, 36
tests, 49 nodes all passing**, customer-360 resolution scored against ground
truth, an incremental model whose filter column is a correctness decision, dense
daily balances on a date spine, a **bitemporal dimension** that can reproduce a
report as it was published, and now a **bitemporal FACT** that does the same for
money.

```bash
python load_sources.py                     # generate + land sources in DuckDB
cd dbt && DBT_PROFILES_DIR=. dbt build     # 13 models, 36 tests
cd dbt && DBT_PROFILES_DIR=. dbt snapshot  # capture the feed-less source
python prove_snapshot.py                   # prove it captures AND what it loses
cd dbt && DBT_PROFILES_DIR=. dbt docs generate   # lineage graph + catalog
cd .. && python measure_incremental.py     # incremental vs full refresh
cd .. && python score_dedup.py             # entity resolution vs ground truth
python run_mart.py                         # original SQLite PIT harness
```

## The dbt project

`dbt/` is a real dbt-core 1.12 project on DuckDB — `dbt build` runs 13 models
and 36 tests (49 nodes). Layered staging → intermediate → marts, **grain stated in the
description of every model**, generic tests in `schema.yml`, and six singular
tests carrying the banking controls.

An earlier version of this repo hand-rolled the same SQL in Python because dbt
was not installed. That version is still here (`src/build.py`, `run_mart.py`) as
the SQLite PIT harness — its ground-truth check is engine-independent and worth
keeping.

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

## Customer 360: entity resolution, scored

566 source records, 400 real people. The matching and survivorship rules are
stated in the model headers so a data steward can argue with them, rather than
being reverse-engineered from SQL.

Both error directions are reported, because they are not equally bad:

| | |
|---|---|
| pairwise precision | **1.0000** |
| pairwise recall | 0.5500 |
| over-merged clusters | **0** (enforced by a dbt test) |
| under-merged people | 66 |

**Over-merging attributes one person's accounts to another. Under-merging only
undercounts one customer's exposure.** The matcher is deliberately tuned to fail
in the second direction, and recall 0.55 is the price — published, not hidden
inside an F1.

Two bugs this found, both worth more than the passing tests:

1. **The over-merge test was vacuous.** It inspected only surviving records, and
   there is exactly one survivor per cluster, so "distinct people per cluster"
   was always 1 and it passed regardless. Cluster *membership* had to become a
   first-class model (`int_customer_resolution`) before the control had teeth —
   at which point it immediately caught 5 real over-merges.
2. **`national_id` is not infallible.** Treating a shared issued identifier as
   decisive merged two pairs of different people. In production the cause is a
   mis-keyed digit or an acquired book with its own numbering, not a birthday
   paradox, and the consequence is the same. A national_id match now requires
   corroboration from name or date of birth, and records sharing an id while
   agreeing on nothing else go to `dim_customer_review_queue` for a steward
   instead of being silently merged.

## The bitemporal FACT — the expensive half

`dim_account_bitemporal` could reproduce a published report's *attributes*.
`fct_daily_balance` could not do the same for *money*: it groups on `posted_on`,
so a backdated correction silently restates a closed month. January's balance
changes today, the published January report no longer reproduces, and nothing in
the model records that it ever said anything else.

`fct_daily_balance_bitemporal` closes it, at the grain
`(account_id, balance_date, knowledge instant)`.

**The two dates on a transaction, and why conflating them is the bug:**

| column | axis | meaning |
|---|---|---|
| `posted_on` | EFFECTIVE | the day the money moved |
| `recorded_on` | KNOWLEDGE | the day we learned about it |

A transaction posted 28 January and recorded 3 February is *January money* that
*February* first knew about. Grouping on `posted_on` alone gives the right
January figure and no way to reproduce the one published on 1 February. Grouping
on `recorded_on` alone gives a February figure for January money — **worse, since
that is wrong rather than merely irreproducible.**

**Why this is the expensive half.** A dimension has a handful of versions per
entity, so the knowledge axis multiplies rows by a small factor. A fact table has
a row per account per day, and every knowledge instant re-derives *all* of them:
`O(accounts × days × load_batches)`. That is not an implementation detail — it is
why production systems make only the periods that are actually restated
bitemporal, rather than the whole history.

**Three controls, and what each prevents:**

- `assert_bitemporal_fact_no_overlapping_knowledge` — two beliefs in force at the
  same instant means the model can return two balances for the same day as of the
  same moment, and every "reproduce the published report" query is ambiguous. The
  `DISTINCT` in it is deliberate: the equivalent test on the *dimension* lacked
  one, counted pair multiplicity instead of row overlap, and failed 1,991 times
  against a model that was correct.
- `assert_bitemporal_current_belief_matches_the_plain_fact` — the open-ended
  knowledge row **is** what a non-bitemporal fact table holds. This is the control
  that makes the model safe to introduce: it adds history without changing any
  number anybody is reading today.
- `assert_backdated_transactions_actually_restate_something` — the model is only
  worth its row count if restatements exist in it. A bitemporal fact over data
  that never restates is an expensive copy of a cheap table, and it would pass
  every other test in this directory. This one fails loudly if the fixture stops
  containing backdated rows, which is how a control quietly becomes vacuous.

Every row carries `is_restatement`, because a knowledge instant that *changed* a
figure is the row worth alerting on and is otherwise indistinguishable from an
unchanged carry-forward.

## dbt snapshots, and the limit demonstrated rather than described

`dim_account_scd2` is built from a **change feed**, so history reconstructs
exactly and a snapshot would be strictly worse — it would only know what changed
between the times dbt happened to look. That is why this project had no
snapshots, and it was the right call for that table.

The **customer** source has no feed. It is a current-state table overwritten in
place, which is the ordinary situation and the one snapshots exist for. Without
one, a customer's previous name is simply gone — and `dim_customer_360`'s rule
*"most recent VERIFIED record wins for a name"* has no history to apply itself
to.

`prove_snapshot.py` mutates the source the way a real system does and shows both
halves:

```
1. OVERWRITE THE SOURCE
   tara costa      valid_from 18:44:48  valid_to 18:46:11
   CHANGED ONCE    valid_from 18:46:11  valid_to current

2. THE LIMIT: A -> B -> C with one run in the middle
   versions now: ['tara costa', 'CHANGED ONCE', 'FINAL C']
   `INTERMEDIATE B` never existed as far as this table is concerned.
```

**A snapshot polls**, so anything changing between two runs is lost. That is
inherent to reading a current-state table and it is exactly why the account
dimension uses its change feed instead — the two techniques are not
interchangeable, and the choice between them is about what the source gives you.

Two configuration decisions worth the lines they take:

- **`strategy=check`, not `timestamp`.** A timestamp strategy needs a
  trustworthy `updated_at`, and a source system that forgets to bump it makes
  the snapshot silently miss the change. Comparing the columns themselves cannot
  be fooled by a stale timestamp.
- **`invalidate_hard_deletes=True`.** A customer disappearing from the source is
  information. Without it the deleted row stays open forever and the dimension
  asserts the customer is still current.

## What is NOT built

1. ~~**A restate-vs-adjust-forward POLICY.**~~ **DONE** — `dim_accounting_period`
   and `fct_period_movement` compute BOTH policies side by side rather than
   picking one, with a conservation invariant asserted at account level. 73 of
   180 account-periods disagree; January differs by $8,314.85. The model was
   *vacuous* when first built (backdating capped at exactly the close lag) and
   `assert_the_restatement_policies_actually_diverge` now prevents that
   recurring. See `docs/RESTATEMENT_POLICY.md`. Superseded note: Both the
   dimension and the fact can
   now reproduce a report as published, which is the mechanism. What belief a
   correction should change, and who decides whether a closed month is restated
   or adjusted forward, is a controllership decision this repo does not make and
   should not.
2. ~~**The snapshot is not in `dbt build`.**~~ **DONE, and half of it was already
   wrong.** `dbt build` DOES sequence snapshots before models — the build output
   has always said "1 snapshot". What was genuinely missing is the second half:
   nothing READ it. An unread snapshot is the most expensive kind of dead code,
   costing a write on every run and answering nothing.

   `dim_customer_history` consumes it, turning captured history into SCD2 that
   can answer *what did we believe about this customer on 3 March*. It also
   handles the convention that produces wrong answers quietly: dbt writes NULL
   to `dbt_valid_to` for the current row, and a `BETWEEN` against NULL is false
   — so the obvious as-of query silently excludes **every current record** and
   the report looks like a real result. Coalesced once, and asserted.
3. **A throughput conclusion from the incremental timing.** The measurement is
   honest — `measure_incremental.py` reads dbt's `run_results.json` so the model
   column times the SQL rather than the CLI — but at 4,903 rows both paths
   execute in under a second and the difference is inside run-to-run variance. It
   establishes only that incremental is not pathologically slower.
4. ~~**A published docs site.**~~ **DONE** — `dbt docs generate` produces a
   self-contained 1.8 MB `target/index.html` (no external requests) covering all
   18 catalogued nodes. It needed more than running the command: only **6 of 17
   models had a description**, and a docs site whose models are blank is a shell
   with a lineage graph attached. All 17 are documented now, each saying what the
   model is FOR rather than restating its columns. Superseded note: `dbt docs
   generate` runs and writes `catalog.json`
   and `manifest.json`, so the lineage graph exists as an artefact; `dbt docs
   serve` needs somewhere to serve it and nothing hosts it here.
5. **Scale.** 566 customers and ~4,900 transactions. Every model here would need
   re-examining at a scale where a full table scan stops being free — and the
   bitemporal fact would need it first, since it is the one whose row count
   multiplies.
6. ~~**Bitemporal customer 360.**~~ **DONE** — `dim_customer_360_bitemporal`
   versions the golden record across knowledge time, which is a harder problem
   than the other two: `person_key` is DERIVED, so a new record can change *which
   people exist*. It emits explicit `dissolved` rows with the orphaned surviving
   key — the orphaned-foreign-key case a point-in-time table cannot detect,
   because the row is simply absent and absence is not an event. Superseded
   note: The account dimension and the balance fact are
   bitemporal; entity resolution is not, so a merge decision cannot be replayed
   as it stood on a past date. That matters because merges are exactly the
   decisions that get revisited.
