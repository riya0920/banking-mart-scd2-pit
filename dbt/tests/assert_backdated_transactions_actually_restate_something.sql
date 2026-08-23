-- The model is only worth its row count if restatements EXIST in it. A
-- bitemporal fact over data that never restates is an expensive copy of a
-- cheap table, and it would pass every other test in this directory.
--
-- The generator produces backdated transactions on purpose; this asserts the
-- model surfaces them. Fails loudly if the fixture ever stops containing them,
-- which is how a control quietly becomes vacuous.
select 'no restatements found' as failure
from (select 1) as _
where (
    select count(*)
    from {{ ref('fct_daily_balance_bitemporal') }}
    where is_restatement
) = 0
