select f.data_source, coalesce(r.category, 'UNKNOWN') as cause, count(*) as cancellations,
       round(100.0 * count(*) / sum(count(*)) over (partition by f.data_source), 2) as share_pct
from {{ ref('fct_flights') }} f
left join {{ source('core', 'delay_reasons') }} r on r.reason_code = f.cancellation_reason_code
where f.is_cancelled
group by 1, 2
