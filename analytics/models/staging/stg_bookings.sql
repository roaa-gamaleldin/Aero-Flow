select booking_id, flight_id, passenger_id, loyalty_tier, airline, origin, destination,
       cabin, price_usd, booked_at
from {{ source('lake', 'bookings') }}
