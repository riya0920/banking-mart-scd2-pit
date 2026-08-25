{{ config(materialized='table') }}

-- grain: one row per (source_customer_id, validity window) -- SCD2 over the
-- SNAPSHOT rather than over the live source.
--
-- WHY THIS MODEL EXISTS. The README said the snapshot "exists and no downstream
-- model reads it yet", and an unread snapshot is the most expensive kind of
-- dead code: it costs a write on every run and answers nothing.
--
-- `dbt build` does sequence `dbt snapshot` before the models -- that half of
-- the item was already true and the README overstated it. What was missing is
-- this: something that actually CONSUMES the history.
--
-- WHAT THE SNAPSHOT KNOWS THAT THE SOURCE CANNOT. `src_customer` holds what a
-- customer record says NOW. It has no memory. So every question of the form
-- "what did we believe about this customer on 3 March" is unanswerable from it,
-- and those questions are the ones that arrive with a subpoena attached:
--
--   Which address did we hold when we ran that sanctions screen?
--   Was this customer verified at the point we approved the loan?
--   When did the national id change, and who changed it?
--
-- `prove_snapshot.py` already demonstrated the failure the snapshot prevents --
-- a value that changes A -> B -> C between runs loses B entirely if you only
-- ever read the source. This model turns that captured history into something
-- queryable.
--
-- THE dbt_valid_to CONVENTION, and it is the one that produces wrong answers.
-- dbt writes NULL for the current row, not a sentinel date. A BETWEEN filter
-- against NULL is false, so the naive as-of query silently excludes every
-- current record -- the report comes back missing exactly the rows that matter
-- most and looks like a real result. Coalesced to 9999-12-31 here, once, so no
-- downstream query has to remember.

with versioned as (
    select
        source_customer_id,
        full_name,
        email,
        national_id,
        date_of_birth,
        verified,
        cast(dbt_valid_from as timestamp)              as valid_from,
        -- See the header: NULL means CURRENT, and a BETWEEN against NULL is
        -- false.
        coalesce(cast(dbt_valid_to as timestamp),
                 cast('9999-12-31' as timestamp))      as valid_to,
        dbt_valid_to is null                           as is_current,
        row_number() over (partition by source_customer_id
                           order by dbt_valid_from)    as version
    from {{ ref('snap_customer_source') }}
),

with_change as (
    select
        v.*,
        lag(full_name)     over w as prev_full_name,
        lag(email)         over w as prev_email,
        lag(national_id)   over w as prev_national_id,
        lag(verified)      over w as prev_verified
    from versioned v
    window w as (partition by source_customer_id order by valid_from)
)

select
    source_customer_id,
    version,
    valid_from,
    valid_to,
    is_current,
    full_name,
    email,
    national_id,
    date_of_birth,
    verified,
    -- WHICH FIELD MOVED, not merely that something did. A history that says
    -- "this row changed" sends a reviewer to diff two rows by eye; one that
    -- says "the national id changed" is an answer.
    --
    -- national_id first: an identity document changing is the one that matters
    -- for a screening question, and burying it behind a name change is how it
    -- gets missed.
    case
        when version = 1 then 'created'
        when national_id is distinct from prev_national_id then 'national_id'
        when verified is distinct from prev_verified
             then case when verified then 'verified' else 'unverified' end
        when full_name is distinct from prev_full_name then 'full_name'
        when email is distinct from prev_email then 'email'
        else 'other'
    end as changed_field
from with_change
