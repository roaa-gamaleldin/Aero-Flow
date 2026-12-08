-- Operational events that went through Kafka -> Spark -> Lakehouse (Parts 3 and 4).
select event_id::uuid           as event_id,
       flight_id::uuid          as flight_id,
       sequence_no,
       event_type,
       event_time at time zone 'UTC' as event_time_utc,
       source,
       loaded_at  at time zone 'UTC' as ingested_at_utc
from {{ source('lakehouse', 'fact_flight_events') }}
