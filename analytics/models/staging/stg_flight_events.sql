select event_id, flight_id, event_type, event_time, airline, origin, destination, dep_delay_min, gate
from {{ source('lake', 'flight_events') }}
