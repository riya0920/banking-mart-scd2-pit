-- For every (effective date, knowledge date) pair, at most ONE row may be valid.
-- More than one means the windows overlap and a published report cannot be
-- reproduced: the query would return two contradictory answers for the same
-- as-of pair.
--
-- The DISTINCT below is load-bearing. Without it the pair set contains the same
-- (account, effective, knowledge) tuple once per row that produced it, the join
-- multiplies pair-duplication by row-matches, and the count reports overlaps
-- that do not exist. The first version of this test failed 1,991 times against
-- a model that was correct -- a test that is wrong in the direction of failure
-- is less dangerous than one wrong toward passing, but it still costs a day.
with pairs as (
    select distinct
        a.account_id,
        a.valid_from as effective_date,
        b.known_from as knowledge_date
    from {{ ref('dim_account_bitemporal') }} a
    join {{ ref('dim_account_bitemporal') }} b
      on a.account_id = b.account_id
),
counted as (
    select
        p.account_id, p.effective_date, p.knowledge_date,
        count(*) as matching_rows
    from pairs p
    join {{ ref('dim_account_bitemporal') }} d
      on d.account_id = p.account_id
     and p.effective_date between d.valid_from and d.valid_to
     and p.knowledge_date between d.known_from and d.known_to
    group by p.account_id, p.effective_date, p.knowledge_date
)
select * from counted where matching_rows > 1
