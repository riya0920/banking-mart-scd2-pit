{{ config(materialized='table') }}

-- grain: one row per (account_id, version) -- a validity window over attributes.
--
-- Same-day changes: ordered by seq. Every version except the last on a given day
-- gets valid_to = the day BEFORE its own valid_from, i.e. a zero-length window.
-- At date grain that is the honest encoding -- a version superseded at 09:15
-- owned no whole day -- and tests/assert_zero_length_rows_have_successor.sql
-- proves every such row is genuinely superseded rather than lost.
with ordered as (
    select
        *,
        row_number() over (partition by account_id order by changed_on, seq) as version,
        lead(changed_on) over (partition by account_id order by changed_on, seq) as next_change
    from {{ ref('stg_account_changes') }}
)
select
    account_id,
    version,
    account_type,
    status,
    owner_id,
    changed_on as valid_from,
    coalesce(next_change - interval 1 day, date '9999-12-31') as valid_to,
    case when next_change is null then true else false end as is_current,
    loaded_at,
    arrived_late
from ordered
