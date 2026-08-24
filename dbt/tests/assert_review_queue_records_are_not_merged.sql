-- `dim_customer_review_queue` states that these records are NOT merged. This
-- asserts the other model agrees.
--
-- It did not, and nothing caught it. `int_customer_resolution` computed a
-- corroborated-id key and then did `coalesce(nid_name_key, nid_dob_key,
-- weak_key)` -- which is inert, because `weak_key` already evaluates to
-- 'nid:' || national_id whenever a national_id is present. All three arms
-- returned the same string, so the corroboration never changed a single key:
-- measured at 0 of 566 records.
--
-- Two models therefore contradicted each other in production for as long as
-- both existed. The review queue described a set of records as held back for a
-- steward; the resolution model had already merged them into one person and
-- the golden record was carrying one person's identity for two.
--
-- It survived because the generator produced no colliding identifiers, so the
-- over-merge test passed vacuously on this path. A rule that is never triggered
-- is not a rule, and a test that never sees the case it guards is not a test.
-- `src/build.py` now emits six deliberately collided pairs; replaying the old
-- key logic against that data over-merges 6 clusters joining 12 distinct people.

select
    q.national_id,
    count(distinct r.person_key) as distinct_person_keys
from {{ ref('dim_customer_review_queue') }} q
join {{ ref('int_customer_resolution') }} r using (national_id)
group by q.national_id
having count(distinct r.person_key) = 1
