-- PII is masked here: analytics never needs real names, e-mails or phones.
select p.passenger_id, p.passenger_no,
       left(p.first_name, 1) || '***'                         as first_name_masked,
       p.gender, p.nationality,
       extract(year from age(current_date, p.birth_date))::int as age_years,
       p.tier_id, t.tier_name, p.loyalty_points, p.is_synthetic, p.created_at_utc
from {{ source('core', 'passengers') }} p
left join {{ source('core', 'loyalty_tiers') }} t using (tier_id)
