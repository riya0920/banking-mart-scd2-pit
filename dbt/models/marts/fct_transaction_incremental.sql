{{ config(
    materialized='incremental',
    unique_key='txn_id',
    incremental_strategy='delete+insert'
) }}

-- grain: one row per transaction. Incremental twin of fct_transaction.
--
-- STRATEGY: delete+insert on txn_id, filtered by recorded_on -- NOT posted_on.
--
-- That choice is the whole point of this model. Filtering an incremental load on
-- the EFFECTIVE date (posted_on) silently drops every backdated correction: a
-- transaction posted on the 28th but recorded on the 3rd of the next month is
-- older than the high-water mark on every subsequent run, so it never loads and
-- the closed month is quietly wrong.
--
-- Filtering on recorded_on -- when our system learned of it -- catches those,
-- and delete+insert (rather than append) means a restated row replaces its
-- earlier version instead of duplicating it.
--
-- The lookback window exists because recorded_on is not monotonic across a
-- distributed loader: two writers can land rows out of order around the
-- boundary. Re-reading a few days is cheap; missing a row is not.
select
    txn_id,
    account_id,
    posted_on,
    recorded_on,
    amount_minor,
    is_backdated
from {{ ref('stg_transaction') }}

{% if is_incremental() %}
where recorded_on >= (
    select coalesce(max(recorded_on), date '1900-01-01') - interval 3 day
    from {{ this }}
)
{% endif %}
