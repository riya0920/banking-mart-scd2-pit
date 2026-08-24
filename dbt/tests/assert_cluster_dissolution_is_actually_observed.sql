-- The guard against a vacuous control.
--
-- `assert_dissolved_clusters_are_not_marked_current` passes trivially if no
-- cluster ever dissolves, and for most of this project's life none did -- the
-- generator produced no colliding identifiers, so the code path that dissolves
-- a cluster was never taken and every test around it passed by not being
-- exercised. That is exactly how the inert corroboration rule in
-- `int_customer_resolution` survived: a rule that never triggers is not a rule,
-- and a test that never sees its case is not a test.
--
-- So this asserts the opposite direction: dissolution must actually HAPPEN in
-- the built mart. If it stops happening, the generator has drifted and the
-- controls above have gone quiet rather than green.

with observed as (
    select count(*) as dissolutions
    from {{ ref('dim_customer_360_bitemporal') }}
    where change_type = 'dissolved'
),

queued as (
    select count(*) as review_rows
    from {{ ref('dim_customer_review_queue') }}
)

select
    o.dissolutions,
    q.review_rows,
    'no cluster ever dissolves, so the dissolution controls are vacuous'
        as failure_reason
from observed o
cross join queued q
where o.dissolutions = 0
   or q.review_rows = 0
