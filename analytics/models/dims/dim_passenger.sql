-- one row per passenger, with the latest loyalty tier
-- built from fct_bookings so both always describe the same bookings
select passenger_id, loyalty_tier, bookings
from (
    select passenger_id, loyalty_tier,
           count(*) over (partition by passenger_id)                          as bookings,
           row_number() over (partition by passenger_id order by booked_at desc) as rn
    from {{ ref('fct_bookings') }}
) p
where rn = 1
