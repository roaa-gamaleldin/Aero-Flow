select airline_id, iata_code, icao_code, airline_name, country_name, is_active, in_bts_data
from {{ source('core', 'airlines') }}
