-- streaming: one row per live flight event
select event_id, flight_id, event_type, event_time, airline, origin, destination, dep_delay_min, gate
from {{ ref('stg_flight_events') }}
