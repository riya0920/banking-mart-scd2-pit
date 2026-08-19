{{ config(materialized='view') }}

-- grain: one row per (account_id, changed_on, seq) -- one raw change event.
--
-- `loaded_at` is carried through deliberately. It is when we RECEIVED the
-- change, which differs from `changed_on` for late arrivals, and the
-- bitemporal question downstream cannot be asked if this column is dropped here.
select
    account_id,
    changed_on,
    seq,
    account_type,
    status,
    owner_id,
    loaded_at,
    case when loaded_at > changed_on then 1 else 0 end as arrived_late
from {{ source('banking_raw', 'src_account_change') }}
