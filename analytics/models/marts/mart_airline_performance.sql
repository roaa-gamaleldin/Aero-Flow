-- batch: on-time performance per airline
select
    airline,
    count(*)                                                    as flights,
    sum(case when status = 'DELAYED' then 1 else 0 end)          as delayed,
    sum(case when is_cancelled then 1 else 0 end)                as cancelled,
    round(100 * avg(case when status = 'ON_TIME' then 1 else 0 end), 1) as on_time_pct,
    round(avg(arr_delay_min), 1)                                 as avg_arr_delay_min
from {{ ref('stg_flights') }}
group by airline
