-- batch: daily flights and delays
select
    d.date_day,
    d.weekday,
    count(*)                                                   as flights,
    sum(case when f.status = 'DELAYED' then 1 else 0 end)       as delayed,
    sum(case when f.is_cancelled then 1 else 0 end)             as cancelled
from {{ ref('fct_flights') }} f
join {{ ref('dim_date') }} d on d.date_day = f.flight_date
group by d.date_day, d.weekday
