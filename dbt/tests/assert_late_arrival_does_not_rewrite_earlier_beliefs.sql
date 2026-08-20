-- The property bitemporality exists for: a change that ARRIVED late must not
-- appear inside a knowledge window that closed before it landed.
--
-- In the uni-temporal dimension a late correction silently rewrites history and
-- yesterday's report cannot be reproduced today. Here, a row whose knowledge
-- window ends before the change was even loaded is a leak of the future into
-- the past.
select account_id, valid_from, known_from, known_to
from {{ ref('dim_account_bitemporal') }} d
where arrived_late
  and known_to < known_from
