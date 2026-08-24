-- The invariant that makes restate-vs-adjust-forward a POLICY choice rather
-- than a correctness one.
--
-- The two policies must differ only in ALLOCATION. Summed across every period,
-- an account's total movement is identical under both -- the same transactions,
-- assigned to different periods. If the totals differ, one policy is losing or
-- duplicating money, and that is a bug wearing a policy's clothes.
--
-- This is the test that catches the tempting shortcut in adjust-forward:
-- dropping an item that arrived after every period had closed, because there is
-- no open period to put it in. Dropping it makes the model run clean and
-- silently deletes money.
--
-- Compared at account level rather than in total, because two accounts with
-- offsetting errors sum to zero and a total-only check would pass.

with by_policy as (
    select
        account_id,
        sum(movement_restated_minor) as total_restated,
        sum(movement_adjusted_minor) as total_adjusted
    from {{ ref('fct_period_movement') }}
    group by account_id
)

select
    account_id,
    total_restated,
    total_adjusted,
    total_restated - total_adjusted as difference_minor
from by_policy
where total_restated <> total_adjusted
