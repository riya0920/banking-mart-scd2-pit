-- A (account, effective date) must have exactly one belief in force at any
-- knowledge instant. Two overlapping knowledge windows mean the model can
-- return two different balances for the same day as of the same moment, and
-- every "reproduce the published report" query becomes ambiguous.
--
-- DISTINCT matters here. An earlier version of the equivalent test on the
-- DIMENSION lacked it, counted pair multiplicity instead of row overlap, and
-- failed 1,991 times against a model that was correct. A test wrong toward
-- failure costs a day; wrong toward passing costs more.
select distinct
    a.account_id,
    a.balance_date,
    a.known_from,
    b.known_from as overlapping_known_from
from {{ ref('fct_daily_balance_bitemporal') }} a
join {{ ref('fct_daily_balance_bitemporal') }} b
  on a.account_id = b.account_id
 and a.balance_date = b.balance_date
 and a.known_from < b.known_from
 and b.known_from < a.known_to
