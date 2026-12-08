-- Grain: one row per flight (real BTS + simulated).  Star-schema center.
with bk as (
    select flight_id,
           count(*) filter (where status <> 'CANCELLED')        as passengers_booked,
           sum(fare_usd) filter (where status <> 'CANCELLED')   as revenue_usd
    from {{ ref('stg_bookings') }} group by flight_id
), cp as (
    select flight_id, count(*) as complaints from {{ ref('stg_complaints') }} group by flight_id
)
select f.flight_id,
       f.flight_date                       as date_day,
       f.airline_id,
       f.route_id,
       r.origin_airport_id,
       r.dest_airport_id,
       f.aircraft_id,
       f.status_code,
       f.data_source,
       f.flight_number,
       f.sched_dep_utc, f.sched_arr_utc, f.actual_dep_utc, f.actual_arr_utc,
       f.dep_delay_min, f.arr_delay_min,
       f.cancellation_reason_code,
       f.is_cancelled, f.is_diverted, f.is_delayed_15, f.is_completed,
       r.distance_km,
       coalesce(bk.passengers_booked, 0)    as passengers_booked,
       coalesce(bk.revenue_usd, 0)          as revenue_usd,
       coalesce(cp.complaints, 0)           as complaints
from {{ ref('stg_flights') }} f
join {{ ref('dim_route') }} r using (route_id)
left join bk using (flight_id)
left join cp using (flight_id)
