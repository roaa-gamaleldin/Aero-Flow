select booking_id, passenger_id, flight_id, cabin_class, seat_no, fare_usd, booking_channel,
       status, booked_at_utc, updated_at_utc
from {{ source('core', 'bookings') }}
