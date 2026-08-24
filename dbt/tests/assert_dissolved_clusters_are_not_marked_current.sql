-- A person_key that stopped existing must not be reported as today's truth.
--
-- This is the bug the model nearly shipped with. `is_current` was defined as
-- "the last row emitted for this person_key", which marks a cluster as current
-- when its final appearance was months ago. A dissolved cluster was being
-- reported as a live golden record.
--
-- The case is real and reachable, not hypothetical. Contradiction is evaluated
-- within the knowledge instant, so before a contradicting record arrives an
-- identifier is NOT contradicted and its holder sits in cluster `nid:X`. When
-- the second record lands, `nid:X` is contradicted, both records fall back to
-- weaker keys, and `nid:X` dissolves. Six clusters do exactly that.
--
-- Which is the ORPHANED FOREIGN KEY, in the flesh: any downstream system
-- holding the surviving_customer_id of a dissolved cluster now points at a
-- record that is no longer a golden record anywhere. A point-in-time table
-- cannot detect this, because the row is simply absent and absence is not an
-- event.

select
    person_key,
    known_from,
    change_type,
    is_current
from {{ ref('dim_customer_360_bitemporal') }}
where is_current
  and (change_type = 'dissolved' or not exists_now)
