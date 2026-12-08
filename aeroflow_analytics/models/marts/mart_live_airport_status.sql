-- depends_on: {{ ref('dim_airport') }}
-- Latest real-time windows from Spark (Part 3), last 3 hours.
-- If Part 3 was never set up on this machine, the model is simply empty.
{% set rel = adapter.get_relation(database=target.database, schema='stream', identifier='airport_delay_15m') %}
{% if rel is not none %}
select s.window_start, s.window_end, s.airport_iata, a.airport_name, s.departures, s.delayed,
       s.avg_delay_min, s.cancellations, s.updated_at_utc
from {{ source('stream', 'airport_delay_15m') }} s
left join {{ ref('dim_airport') }} a on a.iata_code = s.airport_iata
where s.window_start >= (select max(window_start) from {{ source('stream', 'airport_delay_15m') }}) - interval '3 hours'
{% else %}
select null::timestamptz as window_start, null::timestamptz as window_end, null::text as airport_iata,
       null::text as airport_name, null::int as departures, null::int as delayed,
       null::numeric as avg_delay_min, null::int as cancellations, null::timestamptz as updated_at_utc
where false
{% endif %}
