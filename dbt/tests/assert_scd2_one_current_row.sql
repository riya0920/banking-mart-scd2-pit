select account_id, sum(case when is_current then 1 else 0 end) as n_current
from {{ ref('dim_account_scd2') }}
group by account_id
having sum(case when is_current then 1 else 0 end) <> 1
