"""Prove the snapshot captures a change it could not otherwise see.

    python prove_snapshot.py

A snapshot that has never seen a change is untested machinery. This mutates the
source the way a real system does -- **in place, with no change feed** -- runs
`dbt snapshot` again, and shows the old value is still recoverable.

WHY THIS IS THE INTERESTING CASE. `dim_account_scd2` is built from a change feed
and can reconstruct history exactly. The customer source has no feed: it is a
current-state table that gets overwritten. Before the snapshot, a customer's
previous name was simply gone -- and `dim_customer_360`'s survivorship rule
("most recent VERIFIED record wins for a name") cannot be applied to history
nobody kept.

AND THE LIMIT, demonstrated rather than described. A snapshot polls. Anything
that changes between two runs never existed as far as it is concerned, so the
script also does A -> B -> C with a single run in the middle and shows B is
lost. That is inherent to polling a current-state table, and it is exactly why
the account dimension uses its change feed instead.
"""
from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent
DB = ROOT / "warehouse.duckdb"


def dbt(*args: str) -> int:
    return subprocess.run(
        [sys.executable, "-m", "dbt.cli.main", *args],
        cwd=ROOT / "dbt", env={**__import__("os").environ,
                               "DBT_PROFILES_DIR": "."},
        capture_output=True, text=True).returncode


def rows(con, cid: str):
    return con.execute(
        "SELECT full_name, dbt_valid_from, dbt_valid_to FROM"
        " snap_customer_source WHERE source_customer_id = ?"
        " ORDER BY dbt_valid_from", [cid]).fetchall()


def main() -> int:
    if not DB.exists():
        print("run load_sources.py and `dbt snapshot` first")
        return 1

    con = duckdb.connect(str(DB))
    cid = con.execute(
        "SELECT source_customer_id FROM snap_customer_source LIMIT 1").fetchone()
    if cid is None:
        print("snapshot table is empty -- run `dbt snapshot`")
        return 1
    cid = cid[0]

    print("=" * 78)
    print("DOES THE SNAPSHOT ACTUALLY CAPTURE A CHANGE?")
    print("=" * 78)
    original = rows(con, cid)[-1][0]
    print("customer            : {}".format(cid))
    print("name in source now  : {}".format(original))
    print("versions held       : {}".format(len(rows(con, cid))))

    # ---------------------------------------------- change it IN PLACE
    print("\n" + "-" * 78)
    print("1. OVERWRITE THE SOURCE, THE WAY A REAL SYSTEM DOES")
    print("-" * 78)
    con.execute("UPDATE src_customer SET full_name = ? WHERE customer_id = ?",
                ["CHANGED ONCE", cid])
    con.close()
    print("source updated in place; no change feed, no history left behind")

    dbt("snapshot")
    con = duckdb.connect(str(DB))
    after = rows(con, cid)
    print("\nversions held after the snapshot run: {}".format(len(after)))
    for name, vfrom, vto in after:
        print("   {:<20} valid_from {}  valid_to {}".format(
            str(name)[:19], str(vfrom)[:19], "current" if vto is None else str(vto)[:19]))

    recovered = [r[0] for r in after]
    if original in recovered and "CHANGED ONCE" in recovered:
        print("\nThe OLD value is still there. Before the snapshot it was gone --")
        print("the source is overwritten in place and keeps no history, so")
        print("dim_customer_360's rule 'most recent VERIFIED record wins for a")
        print("name' had nothing to apply itself to.")

    # ------------------------------------------------- the polling limit
    print("\n" + "-" * 78)
    print("2. THE LIMIT: WHAT A SNAPSHOT CANNOT SEE")
    print("-" * 78)
    print("A -> B -> C with only ONE snapshot run in the middle of it.")
    con.execute("UPDATE src_customer SET full_name = ? WHERE customer_id = ?",
                ["INTERMEDIATE B", cid])
    con.close()
    # No dbt run here -- that is the point.
    con = duckdb.connect(str(DB))
    con.execute("UPDATE src_customer SET full_name = ? WHERE customer_id = ?",
                ["FINAL C", cid])
    con.close()

    dbt("snapshot")
    con = duckdb.connect(str(DB))
    final = [r[0] for r in rows(con, cid)]
    print("\nversions now: {}".format(final))
    if "INTERMEDIATE B" not in final:
        print()
        print("`INTERMEDIATE B` never existed as far as this table is concerned.")
        print("A snapshot POLLS, so anything that changes between two runs is")
        print("lost -- inherent to reading a current-state table, and precisely")
        print("why dim_account_scd2 uses its change feed instead of this.")
    else:
        print("\nB survived, which would mean a run happened between the two")
        print("updates -- the demonstration did not do what it claims.")

    # -------------------------------------------------------- restore
    con.execute("UPDATE src_customer SET full_name = ? WHERE customer_id = ?",
                [original, cid])
    con.close()
    dbt("snapshot")
    print("\nsource restored to {!r}".format(original))
    print("=" * 78)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
