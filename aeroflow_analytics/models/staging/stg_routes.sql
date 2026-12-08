select route_id, origin_airport_id, dest_airport_id, distance_km, typical_duration_min
from {{ source('core', 'routes') }}
