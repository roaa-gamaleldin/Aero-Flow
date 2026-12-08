-- One row per flight (real + simulated), read from the LAKEHOUSE (Part 4 -> Part 5).
-- Spark writes timestamps in UTC without a time zone, so they are marked as UTC here.
select
    f.flight_id::uuid                                   as flight_id,
    f.flight_number,
    f.flight_date,
    f.airline_id::int                                   as airline_id,
    f.route_id::int                                     as route_id,
    f.aircraft_id::int                                  as aircraft_id,
    f.status_code,
    f.sched_dep_utc  at time zone 'UTC'                 as sched_dep_utc,
    f.sched_arr_utc  at time zone 'UTC'                 as sched_arr_utc,
    f.actual_dep_utc at time zone 'UTC'                 as actual_dep_utc,
    f.actual_arr_utc at time zone 'UTC'                 as actual_arr_utc,
    f.dep_delay_min,
    f.arr_delay_min,
    -- BTS uses letters A-D, the simulator already uses the reason code
    case when f.data_source = 'BTS' then r.reason_code else f.cancellation_code end as cancellation_reason_code,
    f.data_source,
    f.data_source = 'SIMULATOR'                                        as is_simulated,
    f.origin_flight_category,
    f.status_code = 'CANCELLED'                                        as is_cancelled,
    f.status_code = 'DIVERTED'                                         as is_diverted,
    f.status_code not in ('CANCELLED', 'DIVERTED')
        and coalesce(f.arr_delay_min, f.dep_delay_min, 0) >= 15       as is_delayed_15,
    f.status_code in ('ARRIVED', 'LANDED', 'CANCELLED', 'DIVERTED')   as is_completed,
    f.lake_updated_at
from {{ source('lakehouse', 'fact_flights') }} f
left join {{ source('core', 'delay_reasons') }} r
       on f.data_source = 'BTS' and r.bts_cancellation_code = f.cancellation_code
