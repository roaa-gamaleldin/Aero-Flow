-- Grain: one operational event. Incremental: each run only adds the new events.
{{ config(materialized='incremental', unique_key='event_id') }}
select event_id, flight_id, sequence_no, event_type, event_time_utc,
       event_time_utc::date as date_day, source, ingested_at_utc
from {{ ref('stg_flight_events') }}
{% if is_incremental() %}
where ingested_at_utc > (select coalesce(max(ingested_at_utc), '1900-01-01') from {{ this }})
{% endif %}
