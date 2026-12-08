-- SCD2 rule: for one flight, two versions must never be valid at the same time,
-- and exactly one version is current.  Returns the bad rows (0 rows = pass).
select a.flight_id
from {{ ref('snap_flights') }} a
join {{ ref('snap_flights') }} b
  on a.flight_id = b.flight_id and a.dbt_scd_id <> b.dbt_scd_id
 and a.dbt_valid_from < coalesce(b.dbt_valid_to, 'infinity')
 and b.dbt_valid_from < coalesce(a.dbt_valid_to, 'infinity')
union all
select flight_id from {{ ref('snap_flights') }}
group by flight_id having count(*) filter (where dbt_valid_to is null) <> 1
