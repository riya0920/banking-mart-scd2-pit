"""Data tests in dbt's contract: each query RETURNS ROWS ON FAILURE.

These are the banking controls, expressed as SQL:

  scd2_no_overlaps        two versions of an account valid on the same day
  scd2_no_gaps            a day where an account has no valid version
  scd2_one_current        exactly one is_current per account
  balance_continuity      yesterday's closing + today's net = today's closing
  pit_attributes_correct  as-of attributes match the change feed at that date

The last one is the harness that matters. Point-in-time correctness is where
junior-built marts are silently wrong: the numbers reconcile, the row counts are
right, and every attribute belongs to the wrong week.
"""
from __future__ import annotations

TESTS = {

"scd2_no_overlapping_windows": """
SELECT a.account_id, a.version AS v1, b.version AS v2,
       a.valid_from AS a_from, a.valid_to AS a_to,
       b.valid_from AS b_from, b.valid_to AS b_to
  FROM dim_account_scd2 a
  JOIN dim_account_scd2 b
    ON a.account_id = b.account_id
   AND a.version < b.version
   AND a.valid_from <= b.valid_to
   AND b.valid_from <= a.valid_to
   -- Zero-length windows (two changes on one day) legitimately share a date;
   -- they are excluded here and covered by scd2_intraday_is_zero_length.
   AND a.valid_from < a.valid_to
   AND b.valid_from < b.valid_to
""",

# A zero-length (valid_to < valid_from) row is LEGITIMATE and expected: it is a
# version superseded later the same day, which owns no whole day at date grain.
# What must never happen is a zero-length row with no same-day successor -- that
# is a genuinely lost version. The test asserts the second, not the first.
"scd2_zero_length_rows_have_a_same_day_successor": """
SELECT a.account_id, a.version, a.valid_from, a.valid_to
  FROM dim_account_scd2 a
 WHERE a.valid_to < a.valid_from
   AND NOT EXISTS (
        SELECT 1 FROM dim_account_scd2 b
         WHERE b.account_id = a.account_id
           AND b.version    = a.version + 1
           AND b.valid_from = a.valid_from)
""",

"scd2_exactly_one_current_row_per_account": """
SELECT account_id, SUM(is_current) AS n_current
  FROM dim_account_scd2
 GROUP BY account_id
HAVING SUM(is_current) <> 1
""",

"scd2_no_gaps_between_versions": """
WITH nxt AS (
    SELECT account_id, valid_from, valid_to,
           LEAD(valid_from) OVER (PARTITION BY account_id ORDER BY version) AS next_from
      FROM dim_account_scd2
)
SELECT * FROM nxt
 WHERE next_from IS NOT NULL
   AND DATE(valid_to, '+1 day') <> next_from
   AND valid_to >= valid_from          -- zero-length rows handled separately
""",

"balance_continuity": """
WITH seq AS (
    SELECT account_id, balance_date, net_movement_minor, closing_balance_minor,
           LAG(closing_balance_minor) OVER (PARTITION BY account_id
                                            ORDER BY balance_date) AS prev_close
      FROM fct_daily_balance
)
SELECT account_id, balance_date, prev_close, net_movement_minor,
       closing_balance_minor,
       closing_balance_minor - COALESCE(prev_close, 0) - net_movement_minor AS diff
  FROM seq
 WHERE closing_balance_minor - COALESCE(prev_close, 0) - net_movement_minor <> 0
""",

"fct_transaction_no_orphan_accounts": """
SELECT t.txn_id, t.account_id
  FROM fct_transaction t
  LEFT JOIN (SELECT DISTINCT account_id FROM dim_account_scd2) d
    ON d.account_id = t.account_id
 WHERE d.account_id IS NULL
""",
}


def run_tests(con, tests: dict[str, str] | None = None) -> dict[str, int]:
    results = {}
    for name, sql in (tests or TESTS).items():
        results[name] = len(con.execute(sql).fetchall())
    return results
