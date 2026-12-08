-- Dashboard: KPIs per departure airport per day.
select f.date_day, a.iata_code as airport_iata, a.airport_name, a.country_name, f.data_source,
       count(*)                                                        as departures,
       count(*) filter (where f.is_cancelled)                          as cancelled,
       count(*) filter (where f.is_delayed_15)                         as delayed_15,
       round(avg(f.dep_delay_min) filter (where not f.is_cancelled), 1) as avg_dep_delay_min,
       round(100.0 * count(*) filter (where not f.is_cancelled and not f.is_delayed_15) / count(*), 2) as on_time_pct,
       round(100.0 * count(*) filter (where f.is_cancelled) / count(*), 2) as cancel_pct,
       sum(f.passengers_booked)                                        as passengers
from {{ ref('fct_flights') }} f
join {{ ref('dim_airport') }} a on a.airport_id = f.origin_airport_id
group by 1, 2, 3, 4, 5
