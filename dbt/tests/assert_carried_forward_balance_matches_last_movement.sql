-- On a carried-forward day the balance must equal the previous day's balance,
-- and the net movement must be zero. If either drifts, the forward fill is
-- inventing money on days when nothing happened.
with seq as (
    select account_id, calendar_date, closing_balance_minor,
           net_movement_minor, is_carried_forward,
           lag(closing_balance_minor) over (
               partition by account_id order by calendar_date) as prev_balance
    from {{ ref('fct_daily_balance_dense') }}
)
select *
from seq
where is_carried_forward
  and prev_balance is not null
  and (closing_balance_minor <> prev_balance or net_movement_minor <> 0)
