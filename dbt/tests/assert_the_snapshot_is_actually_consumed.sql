-- The snapshot must be READ by something, not merely written.
--
-- An unread snapshot is the most expensive kind of dead code: it costs a write
-- on every run and answers nothing. The README recorded it as "the customer
-- history exists and no downstream model reads it yet", and a snapshot in that
-- state passes every test about snapshots while providing nothing.
--
-- This asserts the consumption rather than the existence: every row in
-- dim_customer_history must trace to a snapshot row, and the model must cover
-- every customer the snapshot holds. A history that quietly dropped customers
-- would be worse than none, because it would be queried.

with snap as (
    select distinct source_customer_id from {{ ref('snap_customer_source') }}
),

hist as (
    select distinct source_customer_id from {{ ref('dim_customer_history') }}
)

select
    coalesce(s.source_customer_id, h.source_customer_id) as source_customer_id,
    s.source_customer_id is null as missing_from_snapshot,
    h.source_customer_id is null as missing_from_history
from snap s
full outer join hist h using (source_customer_id)
where s.source_customer_id is null
   or h.source_customer_id is null
