{{ config(materialized='table') }}

-- grain: one row per (national_id) that is shared by records agreeing on nothing else.
--
-- These are NOT merged. A shared issued identifier with a contradicting name and
-- date of birth is a data-quality exception -- a mis-keyed digit, a household
-- record, an acquisition with its own numbering -- and the correct handling is a
-- steward looking at it, not a silent merge that moves one person's accounts to
-- another. Surfacing them as a queue is the difference between a matching
-- algorithm and a matching PROCESS.
with shared_ids as (
    select national_id
    from {{ ref('int_customer_resolution') }}
    where national_id is not null
    group by national_id
    having count(distinct name_norm) > 1
       and count(distinct coalesce(date_of_birth, date '1900-01-01')) > 1
)
select
    r.national_id,
    count(*)                             as record_count,
    count(distinct r.name_norm)          as distinct_names,
    count(distinct r.date_of_birth)      as distinct_dobs,
    min(r.record_created)                as first_seen,
    'shared national_id, contradicting name and date of birth' as exception_reason
from {{ ref('int_customer_resolution') }} r
join shared_ids s using (national_id)
group by r.national_id
