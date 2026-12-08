-- The marts must add up to the fact table (no flight lost or counted twice).
select 'airport_daily' as mart, (select sum(departures) from {{ ref('mart_airport_daily') }}) as mart_total,
       (select count(*) from {{ ref('fct_flights') }}) as fact_total
where (select sum(departures) from {{ ref('mart_airport_daily') }}) <> (select count(*) from {{ ref('fct_flights') }})
union all
select 'daily_trend', (select sum(flights) from {{ ref('mart_daily_trend') }}), (select count(*) from {{ ref('fct_flights') }})
where (select sum(flights) from {{ ref('mart_daily_trend') }}) <> (select count(*) from {{ ref('fct_flights') }})
