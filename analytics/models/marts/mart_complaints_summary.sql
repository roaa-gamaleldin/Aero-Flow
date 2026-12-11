select
    c.airline,
    c.category,
    count(*)                                        as complaints,
    count(distinct c.passenger_id)                  as passengers
from {{ ref('fct_complaints') }} c
group by c.airline, c.category
