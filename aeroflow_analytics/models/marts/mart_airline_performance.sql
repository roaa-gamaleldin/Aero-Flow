select al.iata_code as airline_iata, al.airline_name, f.data_source,
       count(*) as flights,
       round(100.0 * count(*) filter (where not f.is_cancelled and not f.is_delayed_15) / count(*), 2) as on_time_pct,
       round(100.0 * count(*) filter (where f.is_cancelled) / count(*), 2) as cancel_pct,
       round(avg(f.arr_delay_min) filter (where not f.is_cancelled), 1) as avg_arr_delay_min,
       sum(f.revenue_usd) as revenue_usd, sum(f.complaints) as complaints
from {{ ref('fct_flights') }} f
join {{ ref('dim_airline') }} al using (airline_id)
group by 1, 2, 3
