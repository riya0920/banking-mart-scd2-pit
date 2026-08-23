-- The open-ended knowledge row IS what a non-bitemporal fact table would hold.
-- If the two disagree, one of them is wrong and every current report is picking
-- a side without knowing it.
--
-- This is the control that makes the bitemporal fact safe to introduce: it can
-- add history without changing any number anybody is reading today.
with current_belief as (
    select account_id, balance_date, closing_balance_minor
    from {{ ref('fct_daily_balance_bitemporal') }}
    where known_to = cast('9999-12-31' as date)
)
select
    p.account_id,
    p.balance_date,
    p.closing_balance_minor as plain_fact,
    c.closing_balance_minor as current_belief
from {{ ref('fct_daily_balance') }} p
full outer join current_belief c
  on p.account_id = c.account_id
 and p.balance_date = c.balance_date
where p.closing_balance_minor is distinct from c.closing_balance_minor
