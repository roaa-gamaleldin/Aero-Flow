-- Built from the SCD2 snapshot: every version of every simulated flight and WHAT changed.
select s.flight_id, s.flight_number,
       row_number() over (partition by s.flight_id order by s.dbt_valid_from) as version_no,
       s.dbt_valid_from as valid_from, s.dbt_valid_to as valid_to,
       s.dbt_valid_to is null as is_current,
       s.status_code, s.dep_delay_min, s.gate_code,
       lag(s.status_code) over w   as prev_status_code,
       lag(s.gate_code) over w     as prev_gate_code,
       lag(s.dep_delay_min) over w as prev_dep_delay_min,
       coalesce(s.status_code <> lag(s.status_code) over w, false)                  as status_changed,
       coalesce(s.gate_code is distinct from lag(s.gate_code) over w, false)
           and lag(s.dbt_valid_from) over w is not null                             as gate_changed,
       coalesce(s.dep_delay_min is distinct from lag(s.dep_delay_min) over w, false)
           and lag(s.dbt_valid_from) over w is not null                             as delay_changed
from {{ ref('snap_flights') }} s
window w as (partition by s.flight_id order by s.dbt_valid_from)
