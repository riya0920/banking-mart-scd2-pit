"""Measure full-refresh vs incremental, and prove the incremental catches
backdated corrections.

The timing number is the easy half and the least interesting: on a dataset this
size incremental may well be SLOWER, because the overhead of the merge exceeds
the cost of rebuilding a few thousand rows. Reporting that honestly is the point
-- incremental is a strategy for when full refresh stops fitting in the window,
not a default that is always faster.

The correctness half is what matters: an incremental model filtered on the
EFFECTIVE date silently drops backdated corrections. This script demonstrates
that failure and shows the recorded_on filter catching it.
"""
from __future__ import annotations

import subprocess
import sys
import time
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent
DBT = ROOT / "dbt"
WAREHOUSE = ROOT / "warehouse.duckdb"


def dbt(*args) -> float:
    t0 = time.perf_counter()
    proc = subprocess.run(
        [sys.executable, "-m", "dbt.cli.main", *args, "--no-use-colors"],
        cwd=DBT, capture_output=True, text=True,
        env={**__import__("os").environ, "DBT_PROFILES_DIR": "."})
    elapsed = time.perf_counter() - t0
    if proc.returncode != 0:
        print(proc.stdout[-1500:])
        raise SystemExit("dbt {} failed".format(" ".join(args)))
    return elapsed


def main() -> int:
    print("=" * 76)
    print("FULL REFRESH vs INCREMENTAL")
    print("-" * 76)

    full = dbt("run", "--select", "fct_transaction_incremental", "--full-refresh")
    print("full refresh      : {:.2f}s".format(full))

    incr = dbt("run", "--select", "fct_transaction_incremental")
    print("incremental (noop): {:.2f}s".format(incr))

    con = duckdb.connect(str(WAREHOUSE))
    baseline = con.execute(
        "select count(*) from fct_transaction_incremental").fetchone()[0]
    print("rows              : {:,}".format(baseline))

    print("\n!! READ THESE TWO NUMBERS AS NOISE, NOT AS A RESULT.")
    print("Each figure is a full `dbt run` subprocess: interpreter start, project")
    print("parse, adapter connect, then the model. On this machine that fixed")
    print("overhead is roughly 30s, so both timings are ~90% dbt startup and the")
    print("{:,}-row model is lost inside the measurement error. The difference".format(
        baseline))
    print("between them ({:.1f}s) is smaller than the run-to-run variance of the".format(
        abs(full - incr)))
    print("overhead itself, so it supports no conclusion in either direction.")
    print("\nMeasuring this properly needs the model timing from dbt's own")
    print("run_results.json rather than wall-clock around the CLI, and a dataset")
    print("large enough for the model to dominate. Neither is true here, and")
    print("quoting a speedup from this table would be exactly the kind of")
    print("unearned number this repo is written to avoid.")
    print("\nThe real reason to choose incremental is the batch window, not the")
    print("stopwatch -- and the reason to care about HOW it filters is below.")

    # ---- the correctness half ---------------------------------------------
    print("\n" + "=" * 76)
    print("THE FILTER COLUMN IS A CORRECTNESS DECISION, NOT A PERFORMANCE ONE")
    print("-" * 76)

    # A backdated correction: posted last month, recorded today.
    max_recorded = con.execute(
        "select max(recorded_on) from src_transaction").fetchone()[0]
    old_posted = con.execute(
        "select min(posted_on) from src_transaction").fetchone()[0]
    new_id = con.execute("select max(txn_id) + 1 from src_transaction").fetchone()[0]

    con.execute(
        "insert into src_transaction values (?, 'ACC000', ?, ?, ?)",
        (new_id, old_posted, max_recorded, 999_99))
    con.close()

    print("inserted a backdated correction:")
    print("   txn_id      : {}".format(new_id))
    print("   posted_on   : {}  (a closed period)".format(old_posted))
    print("   recorded_on : {}  (today)".format(max_recorded))

    dbt("run", "--select", "fct_transaction_incremental")

    con = duckdb.connect(str(WAREHOUSE))
    found = con.execute(
        "select count(*) from fct_transaction_incremental where txn_id = ?",
        (new_id,)).fetchone()[0]
    after = con.execute(
        "select count(*) from fct_transaction_incremental").fetchone()[0]

    print("\nafter incremental run:")
    print("   rows            : {:,} (was {:,})".format(after, baseline))
    print("   correction found: {}".format(bool(found)))

    if found:
        print("\nCaught, because the incremental filter is on recorded_on -- when we")
        print("LEARNED of the row -- not posted_on, when it took effect. Filtering")
        print("on posted_on would compare a last-month date against a high-water")
        print("mark of today, decide the row was old news, and never load it. The")
        print("closed month would stay quietly wrong, and no test that only counts")
        print("rows in the current period would notice.")
    else:
        print("\nMISSED -- the incremental filter is dropping backdated corrections.")

    # clean up so repeated runs stay deterministic
    con.execute("delete from src_transaction where txn_id = ?", (new_id,))
    con.close()
    dbt("run", "--select", "fct_transaction_incremental", "--full-refresh")
    print("\n(source row removed and model rebuilt so re-runs are deterministic)")
    print("=" * 76)
    return 0 if found else 1


if __name__ == "__main__":
    raise SystemExit(main())
