{{ config(materialized='table') }}

-- grain: one row per RESOLVED person (the golden record).
--
-- Matching lives in int_customer_resolution so that cluster MEMBERSHIP is a
-- testable table. This model only applies survivorship: which value wins inside
-- a cluster.
--
-- SURVIVORSHIP RULES, documented because "most recent wins" is wrong in finance
-- more often than it is right:
--   national_id    oldest non-null   -- identity is established once, at
--                                       onboarding; a later blank or a typo
--                                       must not overwrite it
--   date_of_birth  oldest non-null   -- same reasoning; DOB does not change
--   full_name      most recent VERIFIED record -- names legitimately change
--                                       (marriage, legal change), but only a
--                                       verified record may rewrite one
--   email          most recent       -- contact details decay, newest is best
--   customer_id    oldest            -- the surviving key must be the one
--                                       downstream systems already reference;
--                                       picking the newest silently orphans
--                                       every existing foreign key
with ranked as (
    select
        r.*,
        c.full_name,
        row_number() over (partition by r.person_key
                           order by r.record_created, r.customer_id) as age_rank,
        row_number() over (partition by r.person_key
                           order by r.is_verified desc, r.record_created desc,
                                    r.customer_id) as verified_rank,
        row_number() over (partition by r.person_key
                           order by r.record_created desc, r.customer_id) as recency_rank,
        row_number() over (partition by r.person_key
                           order by case when r.national_id is null then 1 else 0 end,
                                    r.record_created, r.customer_id) as nid_rank,
        row_number() over (partition by r.person_key
                           order by case when r.date_of_birth is null then 1 else 0 end,
                                    r.record_created, r.customer_id) as dob_rank
    from {{ ref('int_customer_resolution') }} r
    join {{ source('banking_raw', 'src_customer') }} c using (customer_id)
)

select
    person_key,
    max(case when age_rank = 1 then customer_id end)        as surviving_customer_id,
    count(*)                                                 as source_record_count,
    max(case when verified_rank = 1 then full_name end)      as full_name,
    max(case when recency_rank = 1 then email_norm end)      as email,
    max(case when nid_rank = 1 then national_id end)         as national_id,
    max(case when dob_rank = 1 then date_of_birth end)       as date_of_birth,
    min(record_created)                                      as first_seen,
    max(record_created)                                      as last_seen,
    max(case when is_verified = 1 then 1 else 0 end)         as any_verified
from ranked
group by person_key
