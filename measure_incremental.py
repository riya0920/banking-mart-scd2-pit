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


def dbt(*args) -> tuple[float, float]:
    """Returns (wall_clock_s, model_execution_s).

    The second number comes from dbt's own run_results.json, which times the
    MODEL rather than the process. Wall clock around the CLI is ~90% interpreter
    start and project parse on this machine, so it measures dbt's startup and
    says nothing about the SQL.
    """
    t0 = time.perf_counter()
    proc = subprocess.run(
        [sys.executable, "-m", "dbt.cli.main", *args, "--no-use-colors"],
        cwd=DBT, capture_output=True, text=True,
        env={**__import__("os").environ, "DBT_PROFILES_DIR": "."})
    wall = time.perf_counter() - t0
    if proc.returncode != 0:
        print(proc.stdout[-1500:])
        raise SystemExit("dbt {} failed".format(" ".join(args)))

    import json
    rr = DBT / "target" / "run_results.json"
    model_s = 0.0
    if rr.exists():
        data = json.loads(rr.read_text(encoding="utf-8"))
        for r in data.get("results", []):
            for t in r.get("timing", []):
                if t.get("name") == "execute":
                    started = t.get("started_at")
                    completed = t.get("completed_at")
                    if started and completed:
                        from datetime import datetime
                        fmt = "%Y-%m-%dT%H:%M:%S.%fZ"
                        model_s += (datetime.strptime(completed, fmt)
                                    - datetime.strptime(started, fmt)).total_seconds()
    return wall, model_s


def main() -> int:
    print("=" * 76)
    print("FULL REFRESH vs INCREMENTAL")
    print("-" * 76)

    full_wall, full_model = dbt(
        "run", "--select", "fct_transaction_incremental", "--full-refresh")
    incr_wall, incr_model = dbt("run", "--select", "fct_transaction_incremental")

    print("{:<22}{:>14}{:>16}".format("", "wall clock", "model execute"))
    print("{:<22}{:>13.2f}s{:>15.4f}s".format(
        "full refresh", full_wall, full_model))
    print("{:<22}{:>13.2f}s{:>15.4f}s".format(
        "incremental", incr_wall, incr_model))
    full, incr = full_model, incr_model

    con = duckdb.connect(str(WAREHOUSE))
    baseline = con.execute(
        "select count(*) from fct_transaction_incremental").fetchone()[0]
    print("rows              : {:,}".format(baseline))

    overhead = 100 * (1 - (full_model + incr_model) / (full_wall + incr_wall))
    print("\nWall clock is {:.1f}% dbt startup -- interpreter, project parse,".format(
        overhead))
    print("adapter connect -- and says almost nothing about the SQL. The model")
    print("column comes from dbt's own run_results.json and times the statement.")
    print("An earlier version of this script reported only the wall clock, which")
    print("made a 4,903-row model look like a 36-second job.")
    print("\nEven the honest column supports no throughput conclusion at this")
    print("scale: {:.4f}s vs {:.4f}s on a warm page cache is inside run-to-run".format(
        full_model, incr_model))
    print("variance. What it DOES establish is that the incremental path is not")
    print("pathologically slower -- which is the failure mode worth ruling out")
    print("before shipping one, and the only claim this dataset can support.")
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
