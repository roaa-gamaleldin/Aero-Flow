select airport_iata, airport_name, city, country
from {{ source('lake', 'airports') }}
