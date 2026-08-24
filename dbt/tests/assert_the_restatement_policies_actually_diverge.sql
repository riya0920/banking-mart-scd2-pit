-- The anti-vacuity guard on the whole restatement model.
--
-- `assert_both_restatement_policies_conserve_money` and
-- `assert_period_totals_tie_to_the_transaction_table` both pass trivially when
-- no transaction ever arrives after its period closed -- the two policies then
-- produce byte-identical output and every invariant holds for the least
-- interesting reason available.
--
-- That was the actual state of this project. The generator capped backdating at
-- 5 days while the accounting close lag is also 5 days, so the latest an item
-- could arrive was exactly `closed_on` and never after it. The model reported
-- zero disagreement between restating and adjusting forward -- not because the
-- policies agree, but because nothing had ever tested them. A model whose
-- interesting branch is unreachable is not a passing model, it is an
-- unexercised one, and this project has now been bitten by that twice.
--
-- The generator's late-arrival lag is bimodal on purpose: most items settle
-- within days, a minority surface weeks later (a correction found during audit,
-- an acquisition's file on its own schedule, a reconciliation break resolved
-- after the quarter). Those are the ones that land on a closed period.

with divergence as (
    select
        count(*) filter (where policies_disagree) as disagreeing,
        count(*)                                  as account_periods,
        sum(late_arrival_count)                   as arrived_after_close,
        sum(carried_in_count)                     as carried_into_later_period
    from {{ ref('fct_period_movement') }}
)

select
    disagreeing,
    account_periods,
    arrived_after_close,
    carried_into_later_period,
    'the two restatement policies produce identical output, so every '
    || 'invariant asserted about them is vacuous' as failure_reason
from divergence
where disagreeing = 0
   or arrived_after_close = 0
   or carried_into_later_period = 0
