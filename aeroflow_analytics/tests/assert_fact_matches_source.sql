-- Reconciliation across systems: the real BTS flights in the analytics layer
-- (which came through the Lakehouse) must equal the BTS flights in the operational database.
select (select count(*) from {{ source('core', 'flights') }} where data_source = 'BTS') as core_bts,
       (select count(*) from {{ ref('fct_flights') }} where data_source = 'BTS')        as fact_bts
where (select count(*) from {{ source('core', 'flights') }} where data_source = 'BTS')
   <> (select count(*) from {{ ref('fct_flights') }} where data_source = 'BTS')
