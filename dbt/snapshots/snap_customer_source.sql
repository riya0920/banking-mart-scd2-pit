{% snapshot snap_customer_source %}
{{
    config(
      target_schema='main',
      unique_key='source_customer_id',
      strategy='check',
      check_cols=['full_name', 'email', 'national_id', 'date_of_birth'],
      invalidate_hard_deletes=True
    )
}}

-- WHY A SNAPSHOT HERE AND NOT FOR THE ACCOUNT DIMENSION.
--
-- `dim_account_scd2` is built from a CHANGE FEED: the source tells us when each
-- attribute changed, so history can be reconstructed exactly and a snapshot
-- would be strictly worse -- it would only know what changed between the times
-- dbt happened to look.
--
-- The customer source has no such feed. It is a current-state table that gets
-- overwritten in place, which is the ordinary situation and the one dbt
-- snapshots exist for. Without this, a customer's name changes and the old
-- value is simply gone: `dim_customer_360`'s survivorship rules say "most
-- recent VERIFIED record wins" for a name, and that rule cannot be applied to
-- history nobody kept.
--
-- STRATEGY = CHECK, NOT TIMESTAMP, and the reason matters. `timestamp` needs a
-- trustworthy updated_at column; where one exists it is cheaper and it is also
-- a single point of failure -- a source system that forgets to bump it makes
-- the snapshot silently miss the change. `check` compares the columns
-- themselves, so it cannot be fooled by a stale timestamp. It costs a
-- column-by-column comparison per run, which at this scale is nothing.
--
-- invalidate_hard_deletes=True because a customer disappearing from the source
-- is information. Without it a deleted row stays open forever and the
-- dimension asserts the customer is still current.
--
-- WHAT A SNAPSHOT CANNOT RECOVER. Anything that changed between two runs. If
-- the name goes A -> B -> C and dbt only ran before A and after C, B never
-- existed as far as this table is concerned. That is the inherent limit of
-- polling a current-state table, and it is exactly why the account dimension
-- uses its change feed instead.

select
    customer_id as source_customer_id,
    full_name,
    email,
    national_id,
    date_of_birth,
    is_verified as verified
from {{ source('banking_raw', 'src_customer') }}

{% endsnapshot %}
