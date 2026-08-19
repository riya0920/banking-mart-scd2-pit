{{ config(materialized='table') }}

-- grain: one row per (account_id, calendar day WITH activity).
--
-- Sparse by construction: days with no movement produce no row. A true daily
-- snapshot needs a date spine joined against the account's open window; that is
-- listed in the README as not built, rather than silently approximated here.
select
    account_id,
    posted_on as balance_date,
    sum(amount_minor) as net_movement_minor,
    sum(sum(amount_minor)) over (
        partition by account_id order by posted_on
    ) as closing_balance_minor
from {{ ref('fct_transaction') }}
group by account_id, posted_on
