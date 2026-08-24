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
N_PEOPLE = 400   # customer population is independent of the account count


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

    _generate_customers(con, rng)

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
                # 8% are backdated corrections: recorded later than posted.
                #
                # The lag is BIMODAL on purpose, and it was not before. Capping
                # backdating at 5 days while the accounting close lag is also 5
                # days made a post-close arrival impossible by construction: the
                # latest an item could arrive was exactly closed_on, never after
                # it. fct_period_movement then reported zero disagreement
                # between restating and adjusting forward -- not because the
                # policies agree, but because nothing ever tested them. A model
                # whose interesting branch is unreachable is not a passing
                # model, it is an unexercised one.
                #
                # Real late arrivals are bimodal. Most settle within days. A
                # minority surface much later: a correction found during audit,
                # an acquisition's file arriving on its own schedule, a
                # reconciliation break resolved after the quarter. Those are the
                # ones that land on a closed period, and they are the entire
                # reason the restatement policy exists.
                roll = rng.random()
                if roll < 0.075:
                    backdate = rng.randint(1, 5)         # routine late settle
                elif roll < 0.09:
                    backdate = rng.randint(20, 75)       # found weeks later
                else:
                    backdate = 0
                con.execute(
                    "INSERT INTO src_transaction VALUES (?,?,?,?,?)",
                    (txn_id, acct, posted.isoformat(),
                     (posted + timedelta(days=backdate)).isoformat(),
                     rng.randint(-250_000, 400_000)))
    con.commit()


FIRST = ["ana", "ben", "cara", "dev", "elena", "farid", "gita", "hugo", "ines",
         "jonas", "kira", "liam", "maya", "nico", "omar", "priya", "quinn",
         "rosa", "sami", "tara"]
LAST = ["rossi", "okafor", "nakamura", "silva", "haddad", "novak", "iyer",
        "berger", "costa", "dubois", "eriksen", "fontaine", "green", "hansen",
        "ibarra", "jensen", "kowalski", "lindqvist"]


def _generate_customers(con: sqlite3.Connection, rng: random.Random) -> None:
    """Customer records with genuine duplicates, plus ground truth.

    Finance cannot MAX(updated_at) its way through identity. The same person
    arrives twice because they opened an account in a branch in 2019 and online
    in 2024, and the two records disagree about their surname spelling, their
    email, and whether the middle initial is there. Merging them wrong means
    sending one person's balance to another; not merging them means the
    single-customer view undercounts exposure. Both are reportable problems.

    `true_person_id` is generator-only ground truth. No model may reference it --
    it exists so the dedup can be SCORED instead of admired.
    """
    con.executescript("""
        DROP TABLE IF EXISTS src_customer;
        CREATE TABLE src_customer (
            customer_id    TEXT PRIMARY KEY,
            true_person_id TEXT NOT NULL,   -- ground truth, never used by a model
            full_name      TEXT NOT NULL,
            email          TEXT,
            date_of_birth  TEXT,
            national_id    TEXT,
            source_system  TEXT NOT NULL,
            record_created TEXT NOT NULL,
            is_verified    INTEGER NOT NULL
        );
    """)
    cid = 0
    for person in range(N_PEOPLE):
        pid = "PERSON{:03d}".format(person)
        first, last = rng.choice(FIRST), rng.choice(LAST)
        dob = "19{:02d}-{:02d}-{:02d}".format(rng.randint(55, 99), rng.randint(1, 12),
                                              rng.randint(1, 28))
        nid = "N{:07d}".format(rng.randint(0, 9_999_999))
        n_records = 1 if rng.random() < 0.62 else (2 if rng.random() < 0.85 else 3)

        for k in range(n_records):
            cid += 1
            name = "{} {}".format(first, last)
            email = "{}.{}@example.com".format(first, last)
            this_nid, this_dob = nid, dob
            if k > 0:
                # The duplicate is not identical -- that is the whole difficulty.
                if rng.random() < 0.5:
                    name = "{} {}".format(first.capitalize(), last.capitalize())
                if rng.random() < 0.4:
                    email = "{}{}@example.com".format(first[0], last)
                # Identity data is sparse in reality: digital onboarding often
                # captures neither a national id nor a date of birth. These rates
                # are set high on purpose so that genuinely un-resolvable
                # duplicates EXIST -- a generator where every duplicate carries a
                # corroborating identifier makes the matcher look perfect and
                # proves nothing.
                if rng.random() < 0.45:
                    this_dob = None
                if rng.random() < 0.40:
                    this_nid = None
            con.execute(
                "INSERT INTO src_customer VALUES (?,?,?,?,?,?,?,?,?)",
                ("CUST{:03d}".format(cid), pid, name, email, this_dob, this_nid,
                 rng.choice(["branch", "online", "acquisition"]),
                 (START + timedelta(days=rng.randint(0, DAYS))).isoformat(),
                 int(rng.random() < 0.8)))

    # ---------------------------------------------------- collided identifiers
    #
    # Two DIFFERENT people sharing a national_id and agreeing on nothing else.
    # In production the cause is a mis-keyed digit at a branch, a household
    # record, or an acquisition arriving with its own numbering scheme, and the
    # consequence is the worst one this dataset has: one person's accounts
    # attributed to another.
    #
    # These did not exist before, and their absence is why a real defect went
    # unnoticed. `dim_customer_review_queue` documents these records as "NOT
    # merged" while `int_customer_resolution` assigned them the same person_key
    # -- the two models contradicted each other, and no row in the generated
    # data exercised the path, so every test passed. A rule that is never
    # triggered is not a rule.
    for j in range(6):
        collided = "N9{:06d}".format(j)
        for half in range(2):
            cid += 1
            first, last = rng.choice(FIRST), rng.choice(LAST)
            con.execute(
                "INSERT INTO src_customer VALUES (?,?,?,?,?,?,?,?,?)",
                ("CUST{:03d}".format(cid), "COLLIDE{:03d}{}".format(j, half),
                 "{} {}".format(first, last),
                 "{}.{}@example.com".format(first, last),
                 "19{:02d}-{:02d}-{:02d}".format(60 + j + half * 11,
                                                 1 + j, 5 + half * 3),
                 collided,
                 rng.choice(["branch", "acquisition"]),
                 (START + timedelta(days=rng.randint(0, DAYS))).isoformat(),
                 1))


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
