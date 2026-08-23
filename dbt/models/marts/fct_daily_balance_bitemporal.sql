{{ config(materialized='table') }}

-- grain: one row per (account_id, balance_date, knowledge instant).
--
-- WHY THIS EXISTS. `dim_account_bitemporal` answers "what did we believe on
-- date K about the account's attributes on date E?". `fct_daily_balance` cannot
-- answer the same question about MONEY: it groups on `posted_on`, so a backdated
-- correction silently restates a closed month. The balance for 31 January
-- changes today, the published January report no longer reproduces, and nothing
-- in the model records that it ever said anything else.
--
-- That is the harder half of bitemporality and the README called it out as not
-- built. It is harder for a specific reason: a dimension has a handful of
-- versions per entity, so the knowledge axis multiplies rows by a small factor.
-- A fact table has a row per account per day, and every knowledge instant
-- re-derives ALL of them. The row count is O(accounts x days x load_batches),
-- and that is not an implementation detail -- it is the reason production
-- systems restrict bitemporal facts to the periods that are actually restated
-- rather than the whole history.
--
-- THE TWO DATES ON A TRANSACTION, and why conflating them is the bug:
--   posted_on   the day the money moved      (EFFECTIVE)
--   recorded_on the day we learned about it  (KNOWLEDGE)
-- A transaction posted on 28 January and loaded on 3 February is *January
-- money* that *February* first knew about. Grouping on posted_on alone gives
-- the right January figure and no way to reproduce the one published on 1
-- February. Grouping on recorded_on alone gives a February figure for January
-- money, which is worse -- it is wrong rather than merely irreproducible.
--
-- CONSTRUCTION. Same shape as the bitemporal dimension: one snapshot per
-- knowledge instant, each recomputing the entire effective timeline from the
-- transactions known at that instant. Deriving each instant incrementally from
-- the previous one is the natural optimisation and it is wrong for the same
-- reason it was wrong there -- a late arrival does not append to the effective
-- timeline, it rewrites part of it.

with knowledge_instants as (
    select distinct
        account_id,
        cast(recorded_on as date) as known_from
    from {{ ref('fct_transaction') }}
),

-- Every (account, knowledge instant) paired with the transactions visible at
-- that instant. This is the cross join that makes the model expensive, and it
-- is stated rather than hidden: at instant K we may only see rows loaded on or
-- before K.
visible as (
    select
        k.account_id,
        k.known_from,
        t.posted_on,
        t.amount_minor
    from knowledge_instants k
    join {{ ref('fct_transaction') }} t
      on t.account_id = k.account_id
     and cast(t.recorded_on as date) <= k.known_from
),

daily as (
    select
        account_id,
        known_from,
        posted_on as balance_date,
        sum(amount_minor) as net_movement_minor
    from visible
    group by account_id, known_from, posted_on
),

running as (
    select
        account_id,
        known_from,
        balance_date,
        net_movement_minor,
        sum(net_movement_minor) over (
            partition by account_id, known_from
            order by balance_date
            rows between unbounded preceding and current row
        ) as closing_balance_minor
    from daily
)

select
    account_id,
    balance_date,
    known_from,
    -- known_to closes when the next knowledge instant for this account opens.
    -- Open-ended (9999-12-31) means "this is what we believe now", which is the
    -- row a current report reads and the only row a non-bitemporal fact table
    -- would have kept.
    coalesce(
        lead(known_from) over (
            partition by account_id, balance_date order by known_from
        ),
        cast('9999-12-31' as date)
    ) as known_to,
    net_movement_minor,
    closing_balance_minor,
    -- Did this knowledge instant CHANGE the figure for this effective date? A
    -- restatement is the row worth alerting on, and without this flag it is
    -- indistinguishable from an unchanged carry-forward.
    case
        when lag(closing_balance_minor) over (
                partition by account_id, balance_date order by known_from
             ) is null then false
        when lag(closing_balance_minor) over (
                partition by account_id, balance_date order by known_from
             ) <> closing_balance_minor then true
        else false
    end as is_restatement
from running
