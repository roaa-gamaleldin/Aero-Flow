select alert_id, alert_type, severity, flight_id, airport_id, message, created_at_utc,
       acknowledged_at_utc, acknowledged_at_utc is not null as is_acknowledged
from {{ source('core', 'alerts') }}
