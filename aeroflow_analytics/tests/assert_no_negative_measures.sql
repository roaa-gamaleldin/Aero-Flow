select flight_id from {{ ref('fct_flights') }}
where passengers_booked < 0 or revenue_usd < 0 or distance_km <= 0
