{{ config(materialized='table') }}

-- grain: one row per accounting period (calendar month).
--
-- The mart had no notion of a closed period, which is why every backdated
-- transaction in it silently restates history. 391 of 4,901 transactions arrive
-- after the day they claim to have posted on; without a close date there is
-- nothing to say which of those are corrections to an OPEN period (routine) and
-- which land on a period the business has already reported (not routine).
--
-- THE CLOSE LAG IS A POLICY, NOT A FACT. Books close some days after month end
-- while late items settle. Five working days is a common figure and it is
-- declared here rather than assumed, because every downstream number depends on
-- it: a shorter lag reclassifies routine late arrivals as restatements, and a
-- longer one hides real restatements inside the close window.
--
-- Two dates that are easy to conflate and must not be:
--   period_end    the last day whose activity belongs to this period
--   closed_on     the day the period stopped accepting entries
-- A transaction posted 31 January and recorded 3 February belongs to January
-- and arrived before January closed. The same transaction recorded 20 February
-- belongs to January and arrived after. Those are different events with
-- different handling, and only `closed_on` separates them.

{% set close_lag_days = 5 %}

with bounds as (
    select
        min(cast(posted_on as date)) as first_day,
        max(cast(posted_on as date)) as last_day
    from {{ ref('fct_transaction') }}
),

months as (
    select
        date_trunc('month', d) as period_start
    from bounds,
         unnest(generate_series(first_day, last_day, interval 1 day)) as t(d)
    group by 1
)

select
    strftime(period_start, '%Y-%m')                       as period_id,
    cast(period_start as date)                            as period_start,
    cast(period_start + interval 1 month - interval 1 day as date)
                                                          as period_end,
    -- The close date. Calendar days rather than working days, stated plainly:
    -- a working-day calculation needs a holiday calendar this project does not
    -- have, and inventing one would make the number look more precise than the
    -- input supports.
    cast(period_start + interval 1 month - interval 1 day
         + interval {{ close_lag_days }} day as date)     as closed_on,
    {{ close_lag_days }}                                  as close_lag_days
from months
order by period_start
