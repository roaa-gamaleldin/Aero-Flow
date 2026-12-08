select r.route_id, r.origin_airport_id, o.iata_code as origin_iata, r.dest_airport_id,
       d.iata_code as dest_iata, o.iata_code || '-' || d.iata_code as route_code,
       r.distance_km,
       case when r.distance_km < 1500 then 'SHORT' when r.distance_km < 4000 then 'MEDIUM'
            else 'LONG' end as haul_type,
       o.country_code <> d.country_code as is_international
from {{ ref('stg_routes') }} r
join {{ ref('stg_airports') }} o on o.airport_id = r.origin_airport_id
join {{ ref('stg_airports') }} d on d.airport_id = r.dest_airport_id
