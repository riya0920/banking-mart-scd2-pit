-- Scored against generator ground truth via CLUSTER MEMBERSHIP, not survivors.
--
-- Over-merging is the asymmetric failure: under-merging undercounts a customer's
-- exposure, but over-merging attributes one person's accounts to another. Zero
-- tolerance, and the test must be able to see every member of the cluster to
-- mean anything.
select r.person_key,
       count(distinct s.true_person_id) as distinct_real_people,
       count(*)                         as records_merged
from {{ ref('int_customer_resolution') }} r
join {{ source('banking_raw', 'src_customer') }} s using (customer_id)
group by r.person_key
having count(distinct s.true_person_id) > 1
