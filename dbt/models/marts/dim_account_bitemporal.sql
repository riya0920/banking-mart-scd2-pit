{{ config(materialized='table') }}

-- grain: one row per (account_id, effective window, knowledge window).
--
-- dim_account_scd2 answers "what was true on date E?". It cannot answer "what
-- did we BELIEVE on date K about date E?", and in a regulated context that is
-- the question that matters: a report published on the 5th is not wrong because
-- a correction arrived on the 12th, and reproducing it requires knowing what was
-- on file at the time.
--
-- Two independent axes:
--   EFFECTIVE  valid_from / valid_to   -- when the fact was true in the world
--   KNOWLEDGE  known_from / known_to   -- when WE held that belief
--
-- CONSTRUCTION. The obvious approach -- take each change row and ask "when was
-- this superseded?" -- does not work, and an earlier version of this model did
-- exactly that and produced 216 overlapping windows. The reason is that a late
-- arrival changes the EFFECTIVE timeline too: it can split a window that was
-- previously open-ended, so the old row's effective span is no longer valid at
-- the later knowledge instant either. Both axes have to move together.
--
-- The construction that works is a snapshot per knowledge instant:
--   1. every distinct loaded_at for an account is a KNOWLEDGE INSTANT
--   2. at instant K, the known facts are the changes with loaded_at <= K
--   3. build the whole effective timeline from just those
--   4. that timeline is valid until the next knowledge instant
-- Each (effective x knowledge) rectangle is then disjoint by construction.
--
-- Reproducing a published report:
--     WHERE :as_of        BETWEEN valid_from AND valid_to
--       AND :published_on BETWEEN known_from AND known_to
--
-- COST: rows multiply roughly with (versions x corrections), and every
-- downstream query needs a second predicate that is easy to forget. That is the
-- real reason teams skip bitemporality; it is a trade, not an oversight.
with changes as (
    select account_id, changed_on, seq, loaded_at,
           account_type, status, owner_id
    from {{ ref('stg_account_changes') }}
),

-- 1. knowledge instants: the dates on which our belief about an account changed
instants as (
    select distinct account_id, loaded_at as known_at
    from changes
),

-- 2 + 3. at each instant, rebuild the effective timeline from what was known
snapshots as (
    select
        i.account_id,
        i.known_at,
        c.changed_on,
        c.seq,
        c.account_type,
        c.status,
        c.owner_id,
        lead(c.changed_on) over (
            partition by i.account_id, i.known_at
            order by c.changed_on, c.seq
        ) as next_effective,
        c.loaded_at > c.changed_on as arrived_late
    from instants i
    join changes c
      on c.account_id = i.account_id
     and c.loaded_at <= i.known_at        -- only what we knew at that instant
),

-- 4. the timeline holds until the next knowledge instant for that account
knowledge_windows as (
    select
        *,
        lead(known_at) over (
            partition by account_id, changed_on, seq order by known_at
        ) as next_known
    from snapshots
)

select
    account_id,
    changed_on                                                   as valid_from,
    coalesce(next_effective - interval 1 day, date '9999-12-31')  as valid_to,
    known_at                                                     as known_from,
    coalesce(next_known - interval 1 day, date '9999-12-31')      as known_to,
    account_type,
    status,
    owner_id,
    next_known is null                                           as is_current_belief,
    arrived_late
from knowledge_windows
