-- Both policies must also tie to the source, not merely to each other.
--
-- Conservation between the two policies is necessary and not sufficient: an
-- allocation bug that assigns every transaction to the wrong period conserves
-- money perfectly while being entirely wrong. This anchors both against
-- fct_transaction, which is the only figure neither policy can influence.

with source_total as (
    select sum(amount_minor) as total from {{ ref('fct_transaction') }}
),

mart_totals as (
    select
        sum(movement_restated_minor) as restated,
        sum(movement_adjusted_minor) as adjusted,
        sum(txn_count_restated)      as n_restated,
        sum(txn_count_adjusted)      as n_adjusted
    from {{ ref('fct_period_movement') }}
),

source_count as (
    select count(*) as n from {{ ref('fct_transaction') }}
)

select
    s.total       as source_amount,
    m.restated,
    m.adjusted,
    c.n           as source_rows,
    m.n_restated,
    m.n_adjusted
from source_total s
cross join mart_totals m
cross join source_count c
where m.restated <> s.total
   or m.adjusted <> s.total
   or m.n_restated <> c.n
   or m.n_adjusted <> c.n
