-- Historical changes per flight (from SCD2): how many versions, gate and delay changes.
select c.flight_id, c.flight_number,
       count(*)                                  as versions,
       count(*) filter (where c.status_changed) as status_changes,
       count(*) filter (where c.gate_changed)   as gate_changes,
       count(*) filter (where c.delay_changed)  as delay_changes,
       min(c.valid_from)                         as first_seen,
       max(c.status_code) filter (where c.is_current) as current_status,
       string_agg(c.status_code, ' > ' order by c.version_no) as status_path
from {{ ref('fct_flight_changes') }} c
group by 1, 2
