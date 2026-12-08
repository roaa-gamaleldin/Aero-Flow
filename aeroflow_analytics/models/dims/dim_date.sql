-- Calendar dimension covering every flight date (+/- a few days).
with bounds as (
    select min(flight_date) - 7 as d0, max(flight_date) + 7 as d1 from {{ ref('stg_flights') }}
)
select d::date                                   as date_day,
       extract(year from d)::int                 as year,
       extract(quarter from d)::int              as quarter,
       extract(month from d)::int                as month,
       to_char(d, 'Mon')                         as month_name,
       extract(isodow from d)::int               as day_of_week,
       to_char(d, 'Dy')                          as day_name,
       extract(isodow from d) in (6, 7)          as is_weekend
from bounds, generate_series(d0, d1, interval '1 day') as d
