{#
  The identity-resolution rules, in ONE place.

  WHY THIS MACRO EXISTS, AND WHY THE ARGUMENT AGAINST IT WAS WRONG.

  `dim_customer_360_bitemporal` originally duplicated these rules inline, with a
  comment defending the duplication: a macro would hide the one thing the model
  exists to show, namely that the cluster map is a FUNCTION of the visible set
  and must be recomputed against each visible set rather than looked up.

  That argument is about WHERE the rules are evaluated. It says nothing about
  where they are WRITTEN, and conflating the two cost a real bug inside a single
  working session. When `int_customer_resolution` was fixed to stop merging
  records with contradicted identifiers, the copy inside the bitemporal model
  kept the old behaviour -- so the two tables disagreed about who exists, on
  eighteen rows, with the bitemporal one still carrying one person's identity
  for two.

  The recomputation is preserved exactly: `partition_prefix` lets the caller add
  a knowledge-instant column to every window, so the bitemporal model still
  re-resolves the whole population at each instant. What is shared is the
  definition of a match; what stays per-model is the set it is applied to.
#}

{% macro weak_key(alias='') %}
    {%- set p = alias ~ '.' if alias else '' -%}
    coalesce(
        case when {{ p }}national_id is not null
             then 'nid:' || {{ p }}national_id end,
        case when {{ p }}email_norm is not null and {{ p }}name_norm is not null
                  and {{ p }}date_of_birth is not null
             then 'end:' || {{ p }}email_norm || '|' || {{ p }}name_norm
                  || '|' || {{ p }}date_of_birth end,
        case when {{ p }}date_of_birth is not null and {{ p }}name_norm is not null
             then 'nmd:' || {{ p }}name_norm || '|' || {{ p }}date_of_birth end,
        'own:' || {{ p }}customer_id
    )
{% endmacro %}


{#
  The fallback used when a shared identifier is CONTRADICTED. Identical to
  weak_key with the id arm removed -- the veto has to remove the id key rather
  than offer an alternative one, which is precisely the bug this replaced: the
  original computed a corroborated-id key and coalesced it in front of weak_key,
  where weak_key already returned the same string. Measured inert on 566 of 566
  records.
#}
{% macro fallback_key(alias='') %}
    {%- set p = alias ~ '.' if alias else '' -%}
    case when {{ p }}email_norm is not null and {{ p }}name_norm is not null
              and {{ p }}date_of_birth is not null
         then 'end:' || {{ p }}email_norm || '|' || {{ p }}name_norm
              || '|' || {{ p }}date_of_birth
         when {{ p }}date_of_birth is not null and {{ p }}name_norm is not null
         then 'nmd:' || {{ p }}name_norm || '|' || {{ p }}date_of_birth
         else 'own:' || {{ p }}customer_id
    end
{% endmacro %}


{#
  Identifiers shared by records that agree on NEITHER name nor date of birth.
  A mis-keyed digit at a branch, a household record, an acquisition with its own
  numbering -- and the consequence is one person's accounts attributed to
  another, which is the worst outcome available in this dataset.

  `extra_group` adds the knowledge-instant column for the bitemporal caller, so
  contradiction is evaluated against the records visible at that instant rather
  than against all of history. That distinction matters: an identifier is not
  contradicted until the contradicting record arrives.
#}
{% macro contradicted_ids(relation, extra_group='') %}
    select
        {% if extra_group %}{{ extra_group }},{% endif %}
        national_id
    from {{ relation }}
    where national_id is not null
    group by {% if extra_group %}{{ extra_group }},{% endif %} national_id
    having count(distinct name_norm) > 1
       and count(distinct coalesce(date_of_birth, date '1900-01-01')) > 1
{% endmacro %}
