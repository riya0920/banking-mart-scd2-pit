-- The current knowledge instant of the bitemporal golden record must agree with
-- the plain one.
--
-- This is the load-bearing test for any bitemporal model and the easiest one to
-- skip, because both tables are built from the same sources and "obviously"
-- agree. They do not agree by construction: the bitemporal model re-resolves
-- the whole population at every knowledge instant, while the plain model
-- resolves once over everything. If the two disagree at the latest instant, one
-- of them is wrong about who exists -- and the bitemporal table's whole claim is
-- that its last row is today's truth.
--
-- Compared on the SURVIVING KEY rather than only on the person_key, because
-- that is the field downstream systems hold. Two models can agree on which
-- clusters exist and still disagree on which record inside a cluster is the one
-- to reference, and only the second failure orphans a foreign key.

with latest as (
    select *
    from {{ ref('dim_customer_360_bitemporal') }}
    where is_current
),

plain as (
    select person_key, surviving_customer_id, source_record_count
    from {{ ref('dim_customer_360') }}
)

select
    coalesce(l.person_key, p.person_key)   as person_key,
    l.surviving_customer_id                as bitemporal_surviving,
    p.surviving_customer_id                as plain_surviving,
    l.source_record_count                  as bitemporal_members,
    p.source_record_count                  as plain_members
from latest l
full outer join plain p using (person_key)
where l.person_key is null
   or p.person_key is null
   or l.surviving_customer_id is distinct from p.surviving_customer_id
   or l.source_record_count is distinct from p.source_record_count
