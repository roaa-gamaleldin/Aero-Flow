-- Every percentage KPI must be between 0 and 100.
select 'airport_daily' as mart, airport_iata as id from {{ ref('mart_airport_daily') }}
where on_time_pct not between 0 and 100 or cancel_pct not between 0 and 100
union all
select 'airline', airline_iata from {{ ref('mart_airline_performance') }}
where on_time_pct not between 0 and 100 or cancel_pct not between 0 and 100
