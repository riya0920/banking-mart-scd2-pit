-- A day on which an account has no valid version. Detects a silently dropped
-- version and a rewritten effective date.
with nxt as (
    select account_id, valid_from, valid_to,
           lead(valid_from) over (partition by account_id order by version) as next_from
    from {{ ref('dim_account_scd2') }}
)
select * from nxt
where next_from is not null
  and valid_to + interval 1 day <> next_from
  and valid_to >= valid_from
