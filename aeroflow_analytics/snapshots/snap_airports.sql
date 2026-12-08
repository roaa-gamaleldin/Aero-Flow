{# SCD Type 2 for airport reference data (name, time zone, hub status). #}
{% snapshot snap_airports %}
{{ config(unique_key='airport_id', strategy='check', check_cols=['airport_name', 'timezone', 'is_hub']) }}
select airport_id, iata_code, airport_name, city, country_name, timezone, is_hub
from {{ ref('stg_airports') }}
{% endsnapshot %}
