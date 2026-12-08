-- Grain: one booking. passenger_sk points to the passenger's tier AT BOOKING TIME (SCD2 lookup).
select b.booking_id, b.flight_id, b.passenger_id,
       coalesce(dp.passenger_sk, cur.passenger_sk) as passenger_sk,
       coalesce(dp.tier_name, cur.tier_name)       as tier_at_booking,
       b.booked_at_utc::date as date_day, b.cabin_class, b.booking_channel, b.status, b.fare_usd
from {{ ref('stg_bookings') }} b
left join {{ ref('dim_passenger') }} dp
       on dp.passenger_id = b.passenger_id
      and b.booked_at_utc >= dp.valid_from
      and (dp.valid_to is null or b.booked_at_utc < dp.valid_to)
left join {{ ref('dim_passenger') }} cur
       on cur.passenger_id = b.passenger_id and cur.is_current
