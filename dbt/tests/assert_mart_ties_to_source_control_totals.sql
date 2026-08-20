-- Completeness: the fact table must tie to the source it was built from, on
-- both count and absolute value. An aggregation that silently drops rows
-- produces a report nobody can reconcile, and row-level tests never catch it
-- because every row that survived is valid.
with src as (
    select count(*) as n, sum(abs(amount_minor)) as abs_total
    from {{ source('banking_raw', 'src_transaction') }}
),
fct as (
    select count(*) as n, sum(abs(amount_minor)) as abs_total
    from {{ ref('fct_transaction') }}
)
select src.n as source_rows, fct.n as fact_rows,
       src.abs_total as source_abs, fct.abs_total as fact_abs
from src, fct
where src.n <> fct.n or src.abs_total <> fct.abs_total
