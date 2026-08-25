-- The dbt_valid_to convention, and the wrong answer it produces.
--
-- dbt writes NULL to dbt_valid_to for the CURRENT row, not a sentinel date. A
-- BETWEEN filter against NULL is false, so the obvious as-of query --
--
--     where '2026-06-01' between dbt_valid_from and dbt_valid_to
--
-- silently excludes every current record. The report comes back missing exactly
-- the rows that matter most, and it looks like a real result rather than an
-- error, which is what makes it dangerous.
--
-- dim_customer_history coalesces to 9999-12-31 once so no downstream query has
-- to remember. This asserts that it worked: an as-of query for a date after
-- every change must return one row per customer, and never zero.

with as_of as (
    select
        source_customer_id,
        count(*) as rows_returned
    from {{ ref('dim_customer_history') }}
    where cast('2099-01-01' as timestamp) >= valid_from
      and cast('2099-01-01' as timestamp) <  valid_to
    group by source_customer_id
),

everyone as (
    select distinct source_customer_id from {{ ref('dim_customer_history') }}
)

select
    e.source_customer_id,
    coalesce(a.rows_returned, 0) as rows_returned
from everyone e
left join as_of a using (source_customer_id)
-- Exactly one row per customer at any instant. Zero means the NULL swallowed
-- the current row; more than one means overlapping validity windows.
where coalesce(a.rows_returned, 0) <> 1
