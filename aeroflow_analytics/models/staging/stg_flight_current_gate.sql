-- The gate a flight is assigned to right now (used by the SCD2 snapshot).
select ga.flight_id, g.gate_code, t.terminal_code, ga.start_utc as gate_start_utc
from {{ source('core', 'gate_assignments') }} ga
join {{ source('core', 'gates') }} g using (gate_id)
join {{ source('core', 'terminals') }} t using (terminal_id)
where ga.is_active
