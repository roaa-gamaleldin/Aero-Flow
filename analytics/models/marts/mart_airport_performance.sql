-- batch: performance per airport, with airport names
select
    a.airport_iata,
    a.airport_name,
    a.city,
    count(*)                                                   as flights,
    sum(case when f.status = 'DELAYED' then 1 else 0 end)       as delayed,
    round(100 * avg(case when f.status = 'DELAYED' then 1 else 0 end), 1) as delayed_pct
from {{ ref('stg_flights') }} f
join {{ ref('stg_airports') }} a on a.airport_iata = f.origin
group by a.airport_iata, a.airport_name, a.city
