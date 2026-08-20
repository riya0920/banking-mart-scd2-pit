-- Every account must have a row for every day between its first and last
-- activity. A missing row is not a zero balance, but every naive left join
-- downstream turns it into one.
with expected as (
    select account_id, count(*) as n_days
    from {{ ref('dim_date_spine') }}
    cross join (select distinct account_id from {{ ref('fct_transaction') }}) a
    group by account_id
),
actual as (
    select account_id, count(*) as n_rows
    from {{ ref('fct_daily_balance_dense') }}
    group by account_id
)
select e.account_id, e.n_days, a.n_rows
from expected e
join actual a using (account_id)
where e.n_days <> a.n_rows
