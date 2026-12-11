select distinct airline
from {{ ref('stg_flights') }}
