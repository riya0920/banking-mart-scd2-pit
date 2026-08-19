-- The banking control: yesterday's closing + today's net movement = today's
-- closing. Catches a restated balance that no schema test would notice.
with seq as (
    select account_id, balance_date, net_movement_minor, closing_balance_minor,
           lag(closing_balance_minor) over (
               partition by account_id order by balance_date) as prev_close
    from {{ ref('fct_daily_balance') }}
)
select account_id, balance_date, prev_close, net_movement_minor,
       closing_balance_minor,
       closing_balance_minor - coalesce(prev_close, 0) - net_movement_minor as diff
from seq
where closing_balance_minor - coalesce(prev_close, 0) - net_movement_minor <> 0
