{{ config(materialized='view') }}

-- grain: one row per transaction.
--
-- posted_on   = the effective date (when it hit the account economically)
-- recorded_on = when our system learned about it
-- A backdated correction has recorded_on > posted_on, which is what makes
-- "what did the balance look like on the 31st?" ambiguous -- see
-- fct_daily_balance_bitemporal.
select
    txn_id,
    account_id,
    posted_on,
    recorded_on,
    amount_minor,
    case when recorded_on > posted_on then 1 else 0 end as is_backdated
from {{ source('banking_raw', 'src_transaction') }}
