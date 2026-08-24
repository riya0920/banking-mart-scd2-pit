{{ config(materialized='table') }}

-- grain: one row per source customer RECORD, with the person it resolved to.
--
-- This model exists because the golden-record table alone cannot be tested. A
-- test that inspects only surviving records can never see an over-merge -- there
-- is exactly one survivor per cluster, so "distinct people per cluster" is
-- always 1 and the test passes vacuously. Cluster MEMBERSHIP has to be a
-- first-class table for the control to have teeth.
--
-- Matching rules, strongest first:
--   1. national_id exact AND corroborated    -- see below: an issued
--                                               identifier is NOT infallible
--   2. name + date_of_birth + email agree    -- three-way corroboration
--   3. name + date_of_birth agree            -- both must be present
--   4. no match -> the record is its own person
--
-- Two rules were removed after the over-merge test caught them:
--
--   email alone        -- name-derived addresses collide between distinct
--                         people, so this merged unrelated customers
--   email + name       -- same failure. Two different people genuinely called
--                         the same thing produce the same address, and NO rule
--                         can separate them without a corroborating identifier
--
-- The consequence is deliberate: records with no corroborator (no national_id,
-- no DOB) do not merge, even when they probably should. That is UNDER-merging,
-- and it is the correct failure direction -- under-merging undercounts one
-- customer's exposure, over-merging attributes one person's accounts to another.
-- The under-merge rate is reported by score_dedup.py rather than hidden.
--
-- WHY RULE 1 NEEDS CORROBORATION. The first version of this model treated
-- national_id as decisive on its own. The over-merge test then caught two
-- clusters containing different real people: the identifiers collided. In
-- production the cause is not a birthday paradox, it is a mis-keyed digit at a
-- branch, a shared identifier in a household record, or a merged acquisition
-- with its own numbering scheme -- and the consequence is identical. So an
-- national_id match now also requires that the name or the date of birth does
-- not actively CONTRADICT. Two records sharing an id but agreeing on nothing
-- else are not a match; they are a data-quality exception, and they go to
-- dim_customer_review_queue for a steward instead of being silently merged.
with normalised as (
    select
        customer_id,
        lower(trim(full_name))  as name_norm,
        lower(trim(email))      as email_norm,
        date_of_birth,
        national_id,
        record_created,
        is_verified
    from {{ source('banking_raw', 'src_customer') }}
),

keyed as (
    select
        *,
        {{ weak_key() }} as weak_key
    from normalised
),

-- Transitive collapse: a record matched on a weak rule should join the cluster
-- of a record matched on a strong one, where the evidence connects them.
-- WHY THE CORROBORATION IS EXPRESSED AS A VETO RATHER THAN AS A KEY.
--
-- The first version computed `nid_name_key` / `nid_dob_key` and then did
-- `coalesce(nid_name_key, nid_dob_key, weak_key)`. That is INERT and it took a
-- bitemporal rebuild to notice: `weak_key` already evaluates to
-- 'nid:' || national_id whenever a national_id is present, so all three arms of
-- the coalesce return the same string and the corroboration never changed a
-- single key. Measured on the generated population: 0 of 566 records had their
-- key altered by the branch that exists to alter keys.
--
-- The consequence was two models flatly contradicting each other.
-- `dim_customer_review_queue` describes records sharing an id and agreeing on
-- nothing else as "NOT merged"; this model merged them, and every test passed
-- because the generator produced no such records to catch it with. The
-- generator now produces them deliberately.
--
-- Corroboration has to REMOVE the id key, not offer an alternative one. A
-- shared identifier contradicted on both name and date of birth is a
-- data-quality exception, so the record falls through to the weaker rules and,
-- failing those, becomes its own person -- and is surfaced for a steward.
-- The rules themselves live in macros/person_key.sql, in ONE place. They were
-- duplicated inline in the bitemporal model with a comment defending the
-- duplication, and that duplication produced a bug within a single working
-- session: this fix did not reach the copy, and the two tables disagreed about
-- who exists on eighteen rows.
contradicted as (
    {{ contradicted_ids('keyed') }}
),

strong as (
    select
        k.*,
        c.national_id is not null as id_is_contradicted,
        {{ fallback_key('k') }} as fallback_key
    from keyed k
    left join contradicted c using (national_id)
)

select
    customer_id,
    case when id_is_contradicted then fallback_key else weak_key end as person_key,
    id_is_contradicted,
    name_norm,
    email_norm,
    date_of_birth,
    national_id,
    record_created,
    is_verified
from strong
