select
    origin,
    destination,
    count(*)                      as bookings,
    round(sum(price_usd), 2)      as revenue_usd,
    round(avg(price_usd), 2)      as avg_ticket_usd
from {{ ref('fct_bookings') }}
group by origin, destination
