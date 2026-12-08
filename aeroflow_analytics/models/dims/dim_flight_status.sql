select status_code, description, sort_order, is_final from {{ source('core', 'flight_statuses') }}
