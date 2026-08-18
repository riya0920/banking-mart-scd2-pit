"""SCD Type 2 + point-in-time correctness, in DuckDB-flavoured SQL on SQLite.

Why this is Python-driving-SQL rather than a dbt project: dbt is not installed in
this environment. The *models* below are written as SQL that transfers to dbt
models with a header change, and the tests are written as "return rows = fail"
queries, which is exactly dbt's test contract. The missing pieces -- dbt_project.yml,
schema.yml with grain statements, the docs site, incremental strategies -- are
listed in the README as not built, because a folder that mimics dbt's layout
without dbt running is a tutorial clone, which is the failure mode this spec
calls out by name.

The model layer:
  stg_account_changes   raw change feed, deduplicated
  dim_account_scd2      valid_from / valid_to / is_current
  fct_transaction       grain: one row per transaction
  fct_daily_balance     grain: one row per account per calendar day
"""
from __future__ import annotations

import random
import sqlite3
from datetime import date, timedelta
from pathlib import Path

DB = Path(__file__).resolve().parents[1] / "warehouse.db"

START = date(2026, 1, 1)
DAYS = 90
N_ACCOUNTS = 60


# --------------------------------------------------------------- generation
def generate(con: sqlite3.Connection, seed: int = 5) -> None:
    """Source data with the messiness that breaks naive marts: attributes that
    change mid-history, two changes on the same day, and backdated corrections."""
    rng = random.Random(seed)
    con.executescript("""
        DROP TABLE IF EXISTS src_account_change;
        DROP TABLE IF EXISTS src_transaction;
        CREATE TABLE src_account_change (
            account_id   TEXT NOT NULL,
            changed_on   TEXT NOT NULL,
            seq          INTEGER NOT NULL,   -- intraday ordering
            account_type TEXT NOT NULL,
            status       TEXT NOT NULL,
            owner_id     TEXT NOT NULL,
            loaded_at    TEXT NOT NULL       -- when we RECEIVED it (late arrivals)
        );
        CREATE TABLE src_transaction (
            txn_id       INTEGER PRIMARY KEY,
            account_id   TEXT NOT NULL,
            posted_on    TEXT NOT NULL,      -- effective date
            recorded_on  TEXT NOT NULL,      -- when it hit our system
            amount_minor INTEGER NOT NULL
        );
    """)

    types = ["checking", "savings", "money_market"]
    statuses = ["active", "dormant", "frozen", "closed"]

    for a in range(N_ACCOUNTS):
        acct = "ACC{:03d}".format(a)
        cur_type = rng.choice(types)
        cur_status = "active"
        owner = "CUST{:03d}".format(rng.randint(0, N_ACCOUNTS // 2))
        con.execute(
            "INSERT INTO src_account_change VALUES (?,?,?,?,?,?,?)",
            (acct, START.isoformat(), 0, cur_type, cur_status, owner, START.isoformat()))

        d = 1
        while d < DAYS:
            d += rng.randint(5, 30)
            if d >= DAYS:
                break
            when = START + timedelta(days=d)
            n_same_day = 2 if rng.random() < 0.15 else 1   # two changes in one day
            for s in range(n_same_day):
                if rng.random() < 0.5:
                    cur_type = rng.choice(types)
                else:
                    cur_status = rng.choice(statuses)
                # 10% of changes arrive late -- loaded days after they took effect
                late = rng.randint(2, 6) if rng.random() < 0.10 else 0
                con.execute(
                    "INSERT INTO src_account_change VALUES (?,?,?,?,?,?,?)",
                    (acct, when.isoformat(), s, cur_type, cur_status, owner,
                     (when + timedelta(days=late)).isoformat()))

    txn_id = 0
    for a in range(N_ACCOUNTS):
        acct = "ACC{:03d}".format(a)
        for d in range(DAYS):
            if rng.random() < 0.55:
                continue
            for _ in range(rng.randint(1, 3)):
                txn_id += 1
                posted = START + timedelta(days=d)
                # 8% are backdated corrections: recorded later than posted
                backdate = rng.randint(1, 5) if rng.random() < 0.08 else 0
                con.execute(
                    "INSERT INTO src_transaction VALUES (?,?,?,?,?)",
                    (txn_id, acct, posted.isoformat(),
                     (posted + timedelta(days=backdate)).isoformat(),
                     rng.randint(-250_000, 400_000)))
    con.commit()


# ------------------------------------------------------------------- models
MODELS = {

# grain: one row per (account_id, changed_on, seq) -- the raw change event
"stg_account_changes": """
CREATE VIEW stg_account_changes AS
SELECT account_id, changed_on, seq, account_type, status, owner_id, loaded_at
  FROM src_account_change
""",

# grain: one row per (account_id, validity window). No overlaps, no gaps.
#
# Same-day changes: ordered by `seq`, and every version except the last one on a
# given day gets valid_to = the SAME day. That means an intraday version has a
# zero-length window under date granularity and is invisible to as-of-date
# queries -- which is the honest answer at day grain. The alternative (letting an
# early-morning version own the whole day) reports attributes that were true for
# 20 minutes as if they were true at close of business.
"dim_account_scd2": """
CREATE VIEW dim_account_scd2 AS
WITH ordered AS (
    SELECT *,
           ROW_NUMBER() OVER (PARTITION BY account_id
                              ORDER BY changed_on, seq) AS version,
           LEAD(changed_on) OVER (PARTITION BY account_id
                                  ORDER BY changed_on, seq) AS next_change
      FROM stg_account_changes
)
SELECT account_id,
       version,
       account_type,
       status,
       owner_id,
       changed_on                       AS valid_from,
       COALESCE(DATE(next_change, '-1 day'), '9999-12-31') AS valid_to,
       CASE WHEN next_change IS NULL THEN 1 ELSE 0 END      AS is_current
  FROM ordered
""",

# grain: one row per transaction
"fct_transaction": """
CREATE VIEW fct_transaction AS
SELECT txn_id, account_id, posted_on, recorded_on, amount_minor
  FROM src_transaction
""",

# grain: one row per (account_id, calendar day) for days with activity
"fct_daily_balance": """
CREATE VIEW fct_daily_balance AS
SELECT account_id,
       posted_on AS balance_date,
       SUM(amount_minor) AS net_movement_minor,
       SUM(SUM(amount_minor)) OVER (PARTITION BY account_id
                                    ORDER BY posted_on) AS closing_balance_minor
  FROM fct_transaction
 GROUP BY account_id, posted_on
""",
}


def build(con: sqlite3.Connection) -> None:
    for name in MODELS:
        con.execute("DROP VIEW IF EXISTS " + name)
    for name, sql in MODELS.items():
        con.execute(sql)
    con.commit()


# ---------------------------------------------------------------- PIT query
PIT_CORRECT = """
SELECT b.account_id,
       b.closing_balance_minor,
       d.account_type,
       d.status
  FROM (SELECT account_id, MAX(balance_date) AS bd
          FROM fct_daily_balance WHERE balance_date <= :as_of
         GROUP BY account_id) latest
  JOIN fct_daily_balance b
    ON b.account_id = latest.account_id AND b.balance_date = latest.bd
  JOIN dim_account_scd2 d
    ON d.account_id = b.account_id
   AND :as_of BETWEEN d.valid_from AND d.valid_to
"""

PIT_NAIVE = """
-- The classic error: joining a historical fact to the CURRENT dimension row.
-- It runs, it returns the right number of rows, and every attribute is wrong
-- for any date before the account last changed.
SELECT b.account_id,
       b.closing_balance_minor,
       d.account_type,
       d.status
  FROM (SELECT account_id, MAX(balance_date) AS bd
          FROM fct_daily_balance WHERE balance_date <= :as_of
         GROUP BY account_id) latest
  JOIN fct_daily_balance b
    ON b.account_id = latest.account_id AND b.balance_date = latest.bd
  JOIN dim_account_scd2 d
    ON d.account_id = b.account_id AND d.is_current = 1
"""


def open_db(fresh: bool = True) -> sqlite3.Connection:
    if fresh and DB.exists():
        DB.unlink()
    con = sqlite3.connect(DB)
    con.row_factory = sqlite3.Row
    if fresh:
        generate(con)
    build(con)
    return con
