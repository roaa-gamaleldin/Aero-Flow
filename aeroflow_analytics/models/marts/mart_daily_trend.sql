-- Network-wide trend per day (line chart on the dashboard).
select f.date_day, d.day_name, d.is_weekend, f.data_source,
       count(*) as flights,
       count(*) filter (where f.is_delayed_15) as delayed_15,
       count(*) filter (where f.is_cancelled)  as cancelled,
       round(100.0 * count(*) filter (where not f.is_cancelled and not f.is_delayed_15) / count(*), 2) as on_time_pct,
       round(avg(f.dep_delay_min) filter (where not f.is_cancelled), 1) as avg_dep_delay_min
from {{ ref('fct_flights') }} f
join {{ ref('dim_date') }} d using (date_day)
group by 1, 2, 3, 4
