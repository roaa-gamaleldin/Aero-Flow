-- streaming + batch: live departures and delays per airport (last hour of events)
select
    a.airport_iata,
    a.airport_name,
    count(*)                                                      as departures,
    sum(case when e.dep_delay_min >= 15 then 1 else 0 end)         as delayed,
    round(avg(e.dep_delay_min), 1)                                 as avg_delay_min
from {{ ref('fct_flight_events') }} e
join {{ ref('stg_airports') }} a on a.airport_iata = e.origin
where e.event_type = 'DEPARTED'
  and e.event_time >= (select max(event_time) from {{ ref('fct_flight_events') }}) - interval '1' hour
group by a.airport_iata, a.airport_name
