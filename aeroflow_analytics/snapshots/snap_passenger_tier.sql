{# SCD Type 2: a passenger's loyalty tier over time (e.g. SILVER -> GOLD). #}
{% snapshot snap_passenger_tier %}
{{ config(unique_key='passenger_id', strategy='check', check_cols=['tier_id']) }}
select passenger_id, tier_id, tier_name, loyalty_points
from {{ ref('stg_passengers') }}
{% endsnapshot %}
