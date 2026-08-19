{{ config(materialized='table') }}

-- grain: one row per transaction.
select txn_id, account_id, posted_on, recorded_on, amount_minor, is_backdated
from {{ ref('stg_transaction') }}
