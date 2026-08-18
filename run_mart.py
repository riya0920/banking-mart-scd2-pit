"""Build the mart, run the data tests, prove PIT correctness, then plant
violations and prove the tests catch them.

A test suite that has never failed is a suite you cannot trust. The planted
violations at the end are what make the green run above them mean something.
"""
from __future__ import annotations

import sys
from datetime import date, timedelta
from pathlib import Path

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))

from src.build import PIT_CORRECT, PIT_NAIVE, START, open_db
from src.tests_sql import TESTS, run_tests


def ground_truth_attributes(con, account_id: str, as_of: str):
    """Straight from the change feed: the last change at or before as_of. This
    is deliberately NOT computed from dim_account_scd2 -- a harness that checks
    the dimension against itself proves nothing."""
    return con.execute(
        "SELECT account_type, status FROM src_account_change"
        " WHERE account_id = ? AND changed_on <= ?"
        " ORDER BY changed_on DESC, seq DESC LIMIT 1",
        (account_id, as_of)).fetchone()


def main() -> int:
    con = open_db(fresh=True)
    print("=" * 74)
    print("BUILD")
    print("-" * 74)
    for name, n in [("src_account_change", "src_account_change"),
                    ("src_transaction", "src_transaction"),
                    ("dim_account_scd2", "dim_account_scd2"),
                    ("fct_daily_balance", "fct_daily_balance")]:
        c = con.execute("SELECT COUNT(*) FROM " + n).fetchone()[0]
        print("{:<24}{:>10,} rows".format(name, c))

    # ---- data tests --------------------------------------------------------
    print("\n" + "=" * 74)
    print("DATA TESTS (rows returned = failures)")
    print("-" * 74)
    results = run_tests(con)
    for name, n in results.items():
        print("{:<46}{:>8}  {}".format(name, n, "PASS" if n == 0 else "FAIL"))
    passed = sum(1 for n in results.values() if n == 0)
    print("-" * 74)
    print("{}/{} passed".format(passed, len(results)))

    # ---- PIT correctness ---------------------------------------------------
    print("\n" + "=" * 74)
    print("POINT-IN-TIME CORRECTNESS vs the change feed")
    print("-" * 74)
    print("{:<14}{:>10}{:>12}{:>14}{:>14}".format(
        "as-of date", "accounts", "PIT correct", "PIT wrong", "naive wrong"))
    total_c = total_n = total_rows = 0
    for offset in (10, 30, 45, 60, 89):
        as_of = (START + timedelta(days=offset)).isoformat()
        good = bad = naive_bad = 0
        rows = con.execute(PIT_CORRECT, {"as_of": as_of}).fetchall()
        naive = {r["account_id"]: r for r in
                 con.execute(PIT_NAIVE, {"as_of": as_of}).fetchall()}
        for r in rows:
            truth = ground_truth_attributes(con, r["account_id"], as_of)
            if truth and (r["account_type"], r["status"]) == tuple(truth):
                good += 1
            else:
                bad += 1
            nr = naive.get(r["account_id"])
            if truth and nr and (nr["account_type"], nr["status"]) != tuple(truth):
                naive_bad += 1
        total_c += good; total_n += naive_bad; total_rows += len(rows)
        print("{:<14}{:>10}{:>12}{:>14}{:>14}".format(
            as_of, len(rows), good, bad, naive_bad))

    print("-" * 74)
    print("PIT accuracy      : {}/{} = {:.2%}".format(total_c, total_rows,
                                                      total_c / total_rows))
    print("naive-join errors : {}/{} = {:.2%} of rows carry attributes from the".format(
        total_n, total_rows, total_n / total_rows))
    print("                    wrong period -- the classic mart bug, reproduced")
    print("                    here on purpose so the correct join has something")
    print("                    to be correct against.")

    # ---- planted violations ------------------------------------------------
    print("\n" + "=" * 74)
    print("PLANTED VIOLATIONS (the tests must catch these)")
    print("-" * 74)
    # Each mutation names the ONE test that is supposed to catch it. Running the
    # whole suite against every mutation and calling the unrelated passes
    # "MISSED" would be theatre -- a gap test is not meant to catch an overlap.
    plants = [
        ("overlapping validity windows",
         "UPDATE broken SET valid_to = '9999-12-31'"
         " WHERE account_id = 'ACC000' AND version = 1",
         "scd2_no_overlapping_windows", "dim_account_scd2"),
        ("two rows flagged current",
         "UPDATE broken SET is_current = 1"
         " WHERE account_id = 'ACC001' AND version = 1",
         "scd2_exactly_one_current_row_per_account", "dim_account_scd2"),
        ("a version silently dropped (gap opens)",
         "DELETE FROM broken WHERE account_id = 'ACC002' AND version = 2",
         "scd2_no_gaps_between_versions", "dim_account_scd2"),
        ("history rewritten: a change moved a day later",
         "UPDATE broken SET valid_from = DATE(valid_from, '+1 day')"
         " WHERE account_id = 'ACC003' AND version = 2",
         "scd2_no_gaps_between_versions", "dim_account_scd2"),
        ("balance restated by $12.40",
         "UPDATE broken SET closing_balance_minor = closing_balance_minor + 1240"
         " WHERE rowid = (SELECT MIN(rowid) + 5 FROM broken)",
         "balance_continuity", "fct_daily_balance"),
    ]
    print("{:<44}{:<44}{:>8}".format("planted violation", "expected test", "rows"))
    all_caught = True
    for label, mutation, test_name, base in plants:
        con.execute("DROP TABLE IF EXISTS broken")
        con.execute("CREATE TABLE broken AS SELECT * FROM " + base)
        con.execute(mutation)
        sql = TESTS[test_name].replace(base, "broken")
        n = len(con.execute(sql).fetchall())
        all_caught &= n > 0
        print("{:<44}{:<44}{:>8}  {}".format(
            label, test_name, n, "CAUGHT" if n else "MISSED"))
    con.execute("DROP TABLE IF EXISTS broken")
    print("-" * 74)
    print("planted-violation catch rate: {}/{}".format(
        sum(1 for _ in plants) if all_caught else "<", len(plants)))
    print("=" * 74)
    return 0 if all_caught and passed == len(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
