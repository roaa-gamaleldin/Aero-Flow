select r.route_code, r.origin_iata, r.dest_iata, r.haul_type, r.is_international, f.data_source,
       count(*) as flights,
       round(100.0 * count(*) filter (where f.is_delayed_15) / count(*), 2) as delayed_pct,
       round(avg(f.arr_delay_min) filter (where not f.is_cancelled), 1) as avg_arr_delay_min
from {{ ref('fct_flights') }} f
join {{ ref('dim_route') }} r using (route_id)
group by 1, 2, 3, 4, 5, 6
