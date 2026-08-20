{{ config(materialized='table') }}

-- grain: one row per (account_id, calendar day) for every day the account has
-- existed -- INCLUDING days with no activity.
--
-- The balance on a quiet day is the last known balance carried forward, which
-- is what "balance as of" means to everyone who asks the question. Producing it
-- requires the date spine plus a forward fill; a group-by alone cannot express
-- "the balance did not change" because there is no row to group.
with spine as (
    select a.account_id, s.calendar_date
    from (select distinct account_id from {{ ref('fct_transaction') }}) a
    cross join {{ ref('dim_date_spine') }} s
),

joined as (
    select
        sp.account_id,
        sp.calendar_date,
        b.net_movement_minor,
        b.closing_balance_minor
    from spine sp
    left join {{ ref('fct_daily_balance') }} b
      on b.account_id = sp.account_id
     and b.balance_date = sp.calendar_date
)

select
    account_id,
    calendar_date,
    coalesce(net_movement_minor, 0) as net_movement_minor,
    -- Forward fill: last non-null closing balance at or before this date.
    last_value(closing_balance_minor ignore nulls) over (
        partition by account_id
        order by calendar_date
        rows between unbounded preceding and current row
    ) as closing_balance_minor,
    closing_balance_minor is null   as is_carried_forward
from joined
