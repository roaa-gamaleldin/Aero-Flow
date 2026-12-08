select c.complaint_id, c.flight_id, c.passenger_id, c.created_at_utc::date as date_day,
       c.category_name, c.priority, c.status, c.channel, c.sentiment_score, c.hours_to_resolve,
       f.airline_id, f.origin_airport_id
from {{ ref('stg_complaints') }} c
left join {{ ref('fct_flights') }} f using (flight_id)
