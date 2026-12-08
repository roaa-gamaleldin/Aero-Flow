{#
  SCD Type 2 history of every simulated flight.
  Each time a flight's status, delay, times, aircraft or gate changes, the old row is
  closed (dbt_valid_to is filled) and a new row is opened. Run "dbt snapshot" (or build)
  regularly while the simulation runs to capture the history.
  BTS flights are historical and never change, so they are not tracked.
#}
{% snapshot snap_flights %}
{{ config(unique_key='flight_id', strategy='check',
          check_cols=['status_code', 'dep_delay_min', 'arr_delay_min', 'actual_dep_utc',
                      'actual_arr_utc', 'aircraft_id', 'gate_code'],
          invalidate_hard_deletes=True) }}
select f.flight_id, f.flight_number, f.status_code, f.dep_delay_min, f.arr_delay_min,
       f.actual_dep_utc, f.actual_arr_utc, f.aircraft_id, g.gate_code, g.terminal_code
from {{ ref('stg_flights') }} f
left join {{ ref('stg_flight_current_gate') }} g using (flight_id)
where f.is_simulated
{% endsnapshot %}
