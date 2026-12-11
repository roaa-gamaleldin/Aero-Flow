select distinct
    flight_date                          as date_day,
    year(flight_date)                    as year,
    month(flight_date)                   as month,
    day(flight_date)                     as day,
    date_format(flight_date, 'EEEE')     as weekday
from {{ ref('stg_flights') }}
