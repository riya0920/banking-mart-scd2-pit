{{ config(materialized='table') }}

-- grain: one row per calendar day across the transaction history.
--
-- Exists so daily balances can be DENSE. fct_daily_balance is sparse -- a day
-- with no movement produces no row -- which is fine until someone asks "what
-- was the balance on the 15th?" for an account that was quiet that day and gets
-- nothing back. A missing row is not a zero balance, but every naive left join
-- turns it into one.
with bounds as (
    select min(posted_on) as start_date, max(posted_on) as end_date
    from {{ ref('fct_transaction') }}
)
select
    cast(d as date)                                  as calendar_date,
    extract(dow from d) in (0, 6)                    as is_weekend,
    extract(year from d)                             as year,
    extract(month from d)                            as month
from bounds,
     unnest(generate_series(bounds.start_date, bounds.end_date, interval 1 day)) as t(d)
