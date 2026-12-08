select category_name, status, priority, count(*) as complaints,
       round(avg(sentiment_score)::numeric, 3) as avg_sentiment,
       round(avg(hours_to_resolve)::numeric, 1) as avg_hours_to_resolve
from {{ ref('fct_complaints') }}
group by 1, 2, 3
