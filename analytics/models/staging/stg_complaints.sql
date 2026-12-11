select complaint_id, flight_id, booking_id, passenger_id, airline, category, description, created_at
from {{ source('lake', 'complaints') }}
