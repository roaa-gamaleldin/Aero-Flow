select complaint_id, flight_id, booking_id, passenger_id, airline, category, created_at
from {{ ref('stg_complaints') }}
