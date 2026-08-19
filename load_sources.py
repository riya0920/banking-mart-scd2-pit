"""Land the generated source tables into DuckDB for dbt to build on.

The generator still owns the data (src/build.py); this only moves it into the
warehouse dbt points at. Keeping generation and loading separate means the same
fixtures can be replayed into a different engine without touching the generator.
"""
from __future__ import annotations

import sqlite3
import sys
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))

from src.build import DB, generate

WAREHOUSE = ROOT / "warehouse.duckdb"
TABLES = ["src_account_change", "src_transaction", "src_customer"]


def main() -> int:
    if DB.exists():
        DB.unlink()
    src = sqlite3.connect(DB)
    src.row_factory = sqlite3.Row
    generate(src)

    if WAREHOUSE.exists():
        WAREHOUSE.unlink()
    duck = duckdb.connect(str(WAREHOUSE))

    for table in TABLES:
        rows = src.execute("SELECT * FROM " + table).fetchall()
        cols = [d[0] for d in src.execute("SELECT * FROM " + table).description]
        import pandas as pd
        df = pd.DataFrame([dict(r) for r in rows], columns=cols)
        # Dates as real DATEs, not strings: the SCD2 model does interval
        # arithmetic on them, and doing that on text silently returns nothing.
        for c in ("changed_on", "loaded_at", "posted_on", "recorded_on",
                  "record_created", "date_of_birth"):
            if c in df.columns:
                df[c] = pd.to_datetime(df[c], errors="coerce").dt.date
        duck.register("df_tmp", df)
        duck.execute("CREATE OR REPLACE TABLE {} AS SELECT * FROM df_tmp".format(table))
        duck.unregister("df_tmp")
        print("loaded {:<22} {:>7,} rows".format(table, len(df)))

    duck.close()
    print("warehouse: {}".format(WAREHOUSE))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
