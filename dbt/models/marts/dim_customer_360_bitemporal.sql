{{ config(materialized='table') }}

-- grain: one row per (person_key, knowledge instant).
--
-- WHY THIS IS A DIFFERENT PROBLEM FROM THE OTHER TWO BITEMPORAL MODELS, and it
-- took building it to see how different.
--
-- `dim_account_bitemporal` and `fct_daily_balance_bitemporal` both version
-- ATTRIBUTES of an entity whose identity is fixed. Account 4711 is account 4711
-- on every knowledge instant; only its type, status and balance move. So the
-- knowledge axis multiplies rows and nothing else.
--
-- A golden record has no fixed identity. `person_key` is DERIVED from whichever
-- source records were visible when the resolution ran, so a new record arriving
-- does not merely change an attribute -- it can change WHICH PEOPLE EXIST. Two
-- clusters become one. The grain itself moves along the knowledge axis, which
-- is not something an SCD2 pattern models at all.
--
-- WHAT THAT BREAKS DOWNSTREAM, and it is the reason to build this rather than
-- accept a point-in-time table:
--
--   A REPORT DOES NOT REPRODUCE. Last month's customer count was taken over the
--   clusters that existed last month. Two of them have since merged. The old
--   number cannot be recomputed from a point-in-time table and there is nothing
--   recording that it was ever different -- the count simply went down and no
--   row anywhere says why.
--
--   A FOREIGN KEY IS ORPHANED. Downstream systems reference
--   `surviving_customer_id`. `dim_customer_360` picks the OLDEST customer_id in
--   the cluster precisely so existing references keep resolving -- but when two
--   clusters merge, one of the two survivors stops being a survivor. Any system
--   holding that key now points at a record that is no longer the golden one.
--   That is the single most damaging consequence of a merge and a point-in-time
--   model cannot even detect it happened.
--
--   AN UNMERGE IS NOT SYMMETRIC. Splitting a cluster back apart does not
--   restore the previous state, because the surviving key was chosen from the
--   merged membership. Which is why the split has to be recorded rather than
--   inferred.
--
-- KNOWLEDGE TIME COMES FROM `record_created`. A source record first known on
-- date K participates in every resolution from K onward and none before it.
-- That is the only knowledge column this source has, and it is honest: it means
-- "known from the day the record was created", which assumes zero ingestion lag.
-- Real lag would need a `loaded_at` on src_customer, which `src_account_change`
-- has and this table does not -- so the knowledge axis here is a lower bound on
-- how late the truth actually moved.
--
-- COST. Same shape as the other two and the same warning: every knowledge
-- instant re-resolves the ENTIRE population, because a merge is not an append.
-- O(people x load_batches). Production systems restrict this to the entities
-- actually under dispute rather than the whole book.

with instants as (
    select distinct cast(record_created as date) as known_from
    from {{ source('banking_raw', 'src_customer') }}
),

-- Every source record paired with each knowledge instant at which it was
-- visible. Re-resolving from scratch at each instant is deliberate: deriving
-- instant N+1 from instant N would model a merge as an append, and a merge is
-- not an append -- it rewrites the cluster map.
visible as (
    select
        i.known_from,
        c.customer_id,
        lower(trim(c.full_name)) as name_norm,
        lower(trim(c.email))     as email_norm,
        c.date_of_birth,
        c.national_id,
        c.record_created,
        c.is_verified,
        c.full_name
    from instants i
    join {{ source('banking_raw', 'src_customer') }} c
      on cast(c.record_created as date) <= i.known_from
),

-- The same rules as int_customer_resolution, from the SAME macros.
--
-- They were duplicated inline here at first, with a comment defending the
-- duplication: a macro would hide the one thing this model exists to show,
-- namely that the cluster map is a function of the visible set. That argument
-- is about where the rules are EVALUATED and says nothing about where they are
-- WRITTEN, and conflating the two cost a real bug inside one working session --
-- a fix to the resolution rules did not reach this copy, and the two tables
-- disagreed about who exists on eighteen rows.
--
-- The recomputation is untouched: every window still carries `known_from`, so
-- the population is re-resolved at each instant rather than looked up. What is
-- shared is the definition of a match; what stays local is the set it applies
-- to.
keyed as (
    select
        v.*,
        {{ weak_key('v') }} as weak_key
    from visible v
),

-- Contradiction is evaluated WITHIN the instant, not against all of history.
-- An identifier is not contradicted until the contradicting record arrives, and
-- computing it globally would retroactively un-merge a cluster at instants
-- before the evidence for splitting it existed -- exactly the anachronism the
-- knowledge axis is built to prevent.
contradicted as (
    {{ contradicted_ids('keyed', extra_group='known_from') }}
),

strong as (
    select
        k.*,
        c.national_id is not null as id_is_contradicted,
        {{ fallback_key('k') }} as fallback_key
    from keyed k
    left join contradicted c
      on c.national_id = k.national_id and c.known_from = k.known_from
),

resolved as (
    select
        known_from,
        case when id_is_contradicted then fallback_key else weak_key end as person_key,
        customer_id,
        full_name,
        email_norm,
        date_of_birth,
        national_id,
        record_created,
        is_verified
    from strong
),

-- Survivorship, applied within each knowledge instant. The ranks partition on
-- (known_from, person_key) rather than person_key alone: the winner of a
-- survivorship rule is a property of the membership, and the membership is a
-- property of the instant.
ranked as (
    select
        r.*,
        row_number() over (partition by r.known_from, r.person_key
                           order by r.record_created, r.customer_id) as age_rank,
        row_number() over (partition by r.known_from, r.person_key
                           order by r.is_verified desc, r.record_created desc,
                                    r.customer_id) as verified_rank,
        row_number() over (partition by r.known_from, r.person_key
                           order by r.record_created desc, r.customer_id) as recency_rank,
        row_number() over (partition by r.known_from, r.person_key
                           order by case when r.national_id is null then 1 else 0 end,
                                    r.record_created, r.customer_id) as nid_rank,
        row_number() over (partition by r.known_from, r.person_key
                           order by case when r.date_of_birth is null then 1 else 0 end,
                                    r.record_created, r.customer_id) as dob_rank
    from resolved r
),

golden as (
    select
        known_from,
        person_key,
        max(case when age_rank = 1 then customer_id end)   as surviving_customer_id,
        count(*)                                            as source_record_count,
        max(case when verified_rank = 1 then full_name end) as full_name,
        max(case when recency_rank = 1 then email_norm end) as email,
        max(case when nid_rank = 1 then national_id end)    as national_id,
        max(case when dob_rank = 1 then date_of_birth end)  as date_of_birth,
        -- The membership itself, so a merge is visible as a change in the list
        -- rather than only as a change in the count. Two records leaving one
        -- cluster and two arriving in another keeps the count identical.
        string_agg(cast(customer_id as varchar), ',' order by customer_id)
            as member_customer_ids
    from ranked
    group by known_from, person_key
),

-- A PERSON CAN CEASE TO EXIST, and the first version of this model could not
-- say so. That is the whole point of the table and it very nearly shipped
-- without it.
--
-- `is_current` was defined as "the last row for this person_key", which is
-- wrong: it marks a cluster as current when the cluster's final appearance is
-- an old instant. A key that stopped existing was reported as today's truth.
--
-- It shows up here for a concrete reason. Contradiction is evaluated within the
-- instant, so before the contradicting record arrives an identifier is NOT
-- contradicted and its holder sits in cluster `nid:X`. When the second record
-- lands, `nid:X` is contradicted, both records fall back to weaker keys, and
-- `nid:X` DISSOLVES. Six clusters do exactly that in the generated data.
--
-- THIS IS THE ORPHANED-FOREIGN-KEY CASE, in the flesh. Any downstream system
-- holding the surviving_customer_id of a dissolved cluster is now pointing at a
-- record that is no longer a golden record anywhere. A point-in-time table
-- cannot detect it: the row is simply absent, and absence is not an event.
all_instants as (
    select distinct known_from from golden
),

people as (
    select distinct person_key from golden
),

-- Every person against every instant, so a gap becomes a row rather than a
-- silence. This is the cross join that makes the model expensive and it is not
-- avoidable: the fact being recorded is a NON-appearance.
grid as (
    select
        p.person_key,
        i.known_from,
        g.surviving_customer_id,
        g.source_record_count,
        g.member_customer_ids,
        g.full_name,
        g.email,
        g.national_id,
        g.date_of_birth,
        g.person_key is not null as exists_now
    from people p
    cross join all_instants i
    left join golden g
      on g.person_key = p.person_key and g.known_from = i.known_from
),

versioned as (
    select
        grid.*,
        lag(exists_now)             over w as prev_exists,
        lag(surviving_customer_id)  over w as prev_surviving,
        lag(member_customer_ids)    over w as prev_members,
        lag(full_name)              over w as prev_full_name,
        lag(email)                  over w as prev_email
    from grid
    window w as (partition by person_key order by known_from)
),

changed as (
    select
        *,
        case
            when not exists_now and prev_exists then 'dissolved'
            when not exists_now then 'absent'
            when prev_exists is null or not prev_exists then 'created'
            when prev_members <> member_customer_ids
                 and prev_surviving <> surviving_customer_id then 'merged_key_changed'
            when prev_members <> member_customer_ids then 'membership_changed'
            when prev_full_name is distinct from full_name
                 or prev_email is distinct from email then 'attribute_changed'
            else 'unchanged'
        end as change_type
    from versioned
),

-- `is_current` now means "this cluster STILL EXISTS at the latest instant, and
-- this is its latest version", not merely "this is the last row I emitted for
-- it". The two differ exactly for dissolved clusters, which is the case worth
-- getting right -- and both conditions are needed: a person who has not changed
-- for months still has a current row, and a person whose last row is their
-- dissolution does not.
still_alive as (
    select person_key
    from grid
    where exists_now
      and known_from = (select max(known_from) from all_instants)
)

select
    c.person_key,
    c.known_from,
    lead(c.known_from) over (partition by c.person_key order by c.known_from)
        as known_to,
    (c.person_key in (select person_key from still_alive)
     and lead(c.known_from) over (partition by c.person_key
                                  order by c.known_from) is null) as is_current,
    c.exists_now,
    c.surviving_customer_id,
    c.prev_surviving                                     as previous_surviving_customer_id,
    c.source_record_count,
    c.member_customer_ids,
    c.full_name,
    c.email,
    c.national_id,
    c.date_of_birth,
    c.change_type
from changed c
where c.change_type not in ('unchanged', 'absent')
