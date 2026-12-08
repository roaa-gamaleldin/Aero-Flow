-- Current airport attributes (history is in snapshots.snap_airports).
select airport_id, iata_code, icao_code, airport_name, city, country_code, country_name,
       continent, latitude, longitude, timezone, is_hub, hub_region
from {{ ref('stg_airports') }}
