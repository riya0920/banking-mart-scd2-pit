{{ config(materialized='table') }}

-- grain: one row per (account_id, period_id), carrying BOTH policies.
--
-- When a transaction arrives for a period that has already closed, there are
-- exactly two defensible things to do with it, and the mart has to choose:
--
--   RESTATE          recompute the closed period to include it. January's
--                    figure changes. Anyone holding the old January number now
--                    holds a number the system will not reproduce.
--
--   ADJUST FORWARD   leave the closed period alone and book the item into the
--                    earliest OPEN period, flagged as belonging to an earlier
--                    one. January's published figure stands. February contains
--                    money that is not February's.
--
-- NEITHER IS CORRECT IN GENERAL, and picking one globally is the mistake. They
-- answer different questions and real institutions run both:
--
--   Management reporting wants RESTATEMENT. The question is "what did January
--   actually do", and an answer contaminated by February's arrivals is useless
--   for judging January.
--
--   Statutory and regulatory reporting usually cannot restate. Once a return is
--   filed, the filed number is the number; corrections go through a formal
--   amendment process with its own timetable, or they are adjusted forward.
--   Silently republishing a different figure for a filed period is not a data
--   decision, it is a compliance event.
--
--   Anything with an external commitment attached -- interest paid to a
--   customer, a covenant tested on a month-end balance, a bonus accrual --
--   ADJUSTS FORWARD, because the commitment was discharged against the number
--   as published. You cannot un-pay interest because a late fee arrived.
--
-- THE INVARIANT THAT MAKES THIS TESTABLE, and it is the reason to compute both
-- in one model rather than write a policy document: the two policies must
-- differ ONLY in allocation. Summed across all periods, an account's total
-- movement is identical under both -- the same transactions, assigned to
-- different periods. If the totals differ, one of the policies is losing or
-- duplicating money, and that is a bug rather than a policy difference.
-- `assert_both_restatement_policies_conserve_money` asserts exactly that.

with periods as (
    select * from {{ ref('dim_accounting_period') }}
),

txn as (
    select
        t.account_id,
        cast(t.posted_on as date)   as posted_on,
        cast(t.recorded_on as date) as recorded_on,
        t.amount_minor
    from {{ ref('fct_transaction') }} t
),

-- Each transaction against the period its MONEY belongs to (effective) and the
-- period it was KNOWN in time to be booked into (the earliest period still open
-- when it arrived). For an on-time item these are the same period, which is why
-- a mart without a close date sees no problem.
classified as (
    select
        t.*,
        e.period_id                as effective_period,
        e.closed_on                as effective_closed_on,
        t.recorded_on > e.closed_on as arrived_after_close,
        (
            select min(p.period_id)
            from periods p
            where p.closed_on >= t.recorded_on
        )                          as first_open_period
    from txn t
    join periods e
      on t.posted_on between e.period_start and e.period_end
),

-- Under adjust-forward an item that missed its period lands in the first period
-- still open when it arrived. If it arrived after EVERY period closed there is
-- no open period to take it, and the honest answer is the last period rather
-- than dropping it -- dropping it would break the conservation invariant, which
-- is exactly the failure the invariant exists to catch.
allocated as (
    select
        c.*,
        case
            when not c.arrived_after_close then c.effective_period
            else coalesce(c.first_open_period,
                          (select max(period_id) from periods))
        end as adjusted_period
    from classified c
),

restated as (
    select
        account_id,
        effective_period as period_id,
        sum(amount_minor) as movement_minor,
        count(*)          as txn_count,
        sum(case when arrived_after_close then amount_minor else 0 end)
                          as late_arrival_minor,
        sum(case when arrived_after_close then 1 else 0 end)
                          as late_arrival_count
    from allocated
    group by 1, 2
),

adjusted as (
    select
        account_id,
        adjusted_period as period_id,
        sum(amount_minor) as movement_minor,
        count(*)          as txn_count,
        -- Money sitting in this period that belongs to an earlier one. A
        -- period's figure is not comparable to its own prior year without this
        -- column, and a mart that adjusts forward without publishing it has
        -- made the period incomparable without saying so.
        sum(case when arrived_after_close then amount_minor else 0 end)
                          as carried_in_minor,
        sum(case when arrived_after_close then 1 else 0 end)
                          as carried_in_count
    from allocated
    group by 1, 2
)

select
    coalesce(r.account_id, a.account_id)          as account_id,
    coalesce(r.period_id, a.period_id)            as period_id,
    coalesce(r.movement_minor, 0)                 as movement_restated_minor,
    coalesce(a.movement_minor, 0)                 as movement_adjusted_minor,
    coalesce(r.movement_minor, 0)
        - coalesce(a.movement_minor, 0)           as policy_difference_minor,
    coalesce(r.txn_count, 0)                      as txn_count_restated,
    coalesce(a.txn_count, 0)                      as txn_count_adjusted,
    coalesce(r.late_arrival_minor, 0)             as late_arrival_minor,
    coalesce(r.late_arrival_count, 0)             as late_arrival_count,
    coalesce(a.carried_in_minor, 0)               as carried_in_minor,
    coalesce(a.carried_in_count, 0)               as carried_in_count,
    coalesce(r.movement_minor, 0)
        <> coalesce(a.movement_minor, 0)          as policies_disagree
from restated r
full outer join adjusted a
  on r.account_id = a.account_id and r.period_id = a.period_id
