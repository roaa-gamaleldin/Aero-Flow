select c.complaint_id, c.passenger_id, c.flight_id, c.booking_id, c.category_id,
       cc.category_name, c.sentiment_score, c.priority, c.status, c.channel,
       c.created_at_utc, c.resolved_at_utc,
       extract(epoch from (c.resolved_at_utc - c.created_at_utc)) / 3600.0 as hours_to_resolve
from {{ source('core', 'complaints') }} c
left join {{ source('core', 'complaint_categories') }} cc using (category_id)
