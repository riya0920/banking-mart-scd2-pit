-- A zero-length window is LEGITIMATE: a version superseded later the same day
-- owns no whole day at date grain. What must never happen is a zero-length row
-- with no same-day successor -- that is a genuinely lost version.
select a.account_id, a.version, a.valid_from, a.valid_to
from {{ ref('dim_account_scd2') }} a
where a.valid_to < a.valid_from
  and not exists (
      select 1 from {{ ref('dim_account_scd2') }} b
      where b.account_id = a.account_id
        and b.version = a.version + 1
        and b.valid_from = a.valid_from
  )
