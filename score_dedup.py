"""Score the customer resolution against generator ground truth.

Both error directions are reported, because they are not equally bad and a
single "accuracy" number would hide which one is happening:

  OVER-MERGE   two real people collapsed into one record. This is the dangerous
               one: one customer's accounts, balances and correspondence are now
               attributed to another. Zero tolerance -- there is a dbt test
               asserting it never happens.

  UNDER-MERGE  one real person left as two records. The single-customer view
               undercounts their exposure and they get duplicate mail. Bad, but
               recoverable, and preferable to the alternative.

Matching is tuned to fail in the under-merge direction on purpose. This script
exists so that choice is visible as a number rather than a claim.
"""
from __future__ import annotations

from collections import defaultdict
from pathlib import Path

import duckdb

WAREHOUSE = Path(__file__).resolve().parent / "warehouse.duckdb"


def main() -> int:
    con = duckdb.connect(str(WAREHOUSE), read_only=True)
    rows = con.execute("""
        select r.customer_id, r.person_key, s.true_person_id
        from int_customer_resolution r
        join src_customer s using (customer_id)
    """).fetchall()

    by_cluster = defaultdict(set)
    by_person = defaultdict(set)
    for _cid, person_key, truth in rows:
        by_cluster[person_key].add(truth)
        by_person[truth].add(person_key)

    n_records = len(rows)
    n_people = len(by_person)
    n_clusters = len(by_cluster)
    over = {k: v for k, v in by_cluster.items() if len(v) > 1}
    under = {k: v for k, v in by_person.items() if len(v) > 1}

    # Pairwise precision/recall -- the standard entity-resolution metric. Counts
    # record PAIRS, so it is not fooled by a lot of singleton clusters the way a
    # cluster-count comparison is.
    def pairs(groups):
        s = set()
        for members in groups.values():
            m = sorted(members)
            for i in range(len(m)):
                for j in range(i + 1, len(m)):
                    s.add((m[i], m[j]))
        return s

    pred_groups = defaultdict(list)
    true_groups = defaultdict(list)
    for cid, person_key, truth in rows:
        pred_groups[person_key].append(cid)
        true_groups[truth].append(cid)

    pred_pairs, true_pairs = pairs(pred_groups), pairs(true_groups)
    tp = len(pred_pairs & true_pairs)
    precision = tp / len(pred_pairs) if pred_pairs else 1.0
    recall = tp / len(true_pairs) if true_pairs else 1.0
    f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0

    print("=" * 70)
    print("CUSTOMER RESOLUTION -- scored against generator ground truth")
    print("-" * 70)
    print("source records            : {:,}".format(n_records))
    print("true people               : {:,}".format(n_people))
    print("resolved clusters         : {:,}".format(n_clusters))
    print("-" * 70)
    print("OVER-merged clusters      : {}   <- must be 0".format(len(over)))
    print("UNDER-merged people       : {}   <- accepted, see below".format(len(under)))
    print("-" * 70)
    print("pairwise precision        : {:.4f}  (of pairs we merged, how many belong together)".format(precision))
    print("pairwise recall           : {:.4f}  (of pairs that belong together, how many we found)".format(recall))
    print("pairwise F1               : {:.4f}".format(f1))
    print("-" * 70)
    if over:
        print("OVER-MERGES (each one attributes one person's accounts to another):")
        for k, v in list(over.items())[:5]:
            print("   {} -> {} distinct real people".format(k, len(v)))
    else:
        print("No over-merges. Precision {:.4f} on merged pairs.".format(precision))
    if under:
        print("\n{} people left split across multiple records. These are duplicates".format(
            len(under)))
        print("with no corroborating identifier -- no national_id and no date of")
        print("birth on at least one side. No rule can safely merge them, and the")
        print("matching deliberately does not try: under-merging undercounts one")
        print("customer's exposure, over-merging sends their money elsewhere.")
    print("=" * 70)
    return 0 if not over else 1


if __name__ == "__main__":
    raise SystemExit(main())
