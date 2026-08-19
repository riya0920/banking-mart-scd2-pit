-- Two versions of one account valid on the same day. Zero-length rows are
-- excluded here and covered by their own test.
select a.account_id, a.version as v1, b.version as v2
from {{ ref('dim_account_scd2') }} a
join {{ ref('dim_account_scd2') }} b
  on a.account_id = b.account_id
 and a.version < b.version
 and a.valid_from <= b.valid_to
 and b.valid_from <= a.valid_to
where a.valid_from < a.valid_to
  and b.valid_from < b.valid_to
