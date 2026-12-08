-- SCD Type 2 passenger dimension: one row per passenger per tier period.
-- is_current marks the row valid today. Facts join on passenger_id + booking time.
select s.dbt_scd_id                       as passenger_sk,
       s.passenger_id,
       p.passenger_no, p.first_name_masked, p.gender, p.nationality, p.age_years,
       s.tier_id, s.tier_name,
       s.dbt_valid_from                   as valid_from,
       s.dbt_valid_to                     as valid_to,
       s.dbt_valid_to is null             as is_current
from {{ ref('snap_passenger_tier') }} s
join {{ ref('stg_passengers') }} p using (passenger_id)
