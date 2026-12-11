select airport_iata, airport_name, city, country
from {{ ref('stg_airports') }}
