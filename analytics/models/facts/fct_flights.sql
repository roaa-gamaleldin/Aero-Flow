-- batch: one row per historical flight
select flight_id, flight_date, airline, origin, destination,
       dep_delay_min, arr_delay_min, status, is_cancelled
from {{ ref('stg_flights') }}
