-- Network airports from the LAKEHOUSE (Part 4), with continent and hub region added.
select a.airport_id, a.iata_code, a.icao_code, a.airport_name, a.city, a.country_code,
       a.country_name, c.continent, a.latitude, a.longitude, a.timezone, a.is_hub, ca.hub_region
from {{ source('lakehouse', 'dim_airport') }} a
left join {{ source('core', 'countries') }} c using (country_code)
left join {{ source('core', 'airports') }} ca using (airport_id)
