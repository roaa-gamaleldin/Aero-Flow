-- Hive tables on top of the Data Lake processed layer (HDFS)

CREATE DATABASE IF NOT EXISTS aeroflow;
USE aeroflow;

-- batch
CREATE EXTERNAL TABLE IF NOT EXISTS airports (
    airport_iata STRING, airport_icao STRING, airport_name STRING, city STRING,
    country STRING, latitude DOUBLE, longitude DOUBLE)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/airports';

CREATE EXTERNAL TABLE IF NOT EXISTS flights (
    airline STRING, flight_number STRING, origin STRING, destination STRING,
    scheduled_departure TIMESTAMP, dep_delay_min INT, arr_delay_min INT,
    distance_miles DOUBLE, is_cancelled BOOLEAN, is_diverted BOOLEAN,
    status STRING, flight_id STRING)
PARTITIONED BY (flight_date DATE)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/flights';

DROP TABLE IF EXISTS weather;
CREATE EXTERNAL TABLE weather (
    airport_icao STRING, observed_at TIMESTAMP, temp_c DOUBLE, wind_kt INT, flight_category STRING,
    wind_dir_deg INT, visibility_sm DOUBLE, pressure_hpa DOUBLE, cloud_cover STRING, raw_metar STRING)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/weather';

CREATE EXTERNAL TABLE IF NOT EXISTS airport_daily (
    flight_date DATE, airport_iata STRING, flights BIGINT, delayed BIGINT,
    cancelled BIGINT, avg_dep_delay_min DOUBLE)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/airport_daily';

-- streaming
DROP TABLE IF EXISTS flight_events;
CREATE EXTERNAL TABLE flight_events (
    event_id STRING, flight_id STRING, event_type STRING, event_time TIMESTAMP,
    airline STRING, origin STRING, destination STRING, status STRING, dep_delay_min INT, gate STRING)
PARTITIONED BY (event_date DATE)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/flight_events';

CREATE EXTERNAL TABLE IF NOT EXISTS airport_delay_15m (
    window_start TIMESTAMP, window_end TIMESTAMP, airport_iata STRING,
    departures BIGINT, delayed BIGINT, avg_delay_min DOUBLE)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/airport_delay_15m';

MSCK REPAIR TABLE flights;
MSCK REPAIR TABLE flight_events;

-- data quality results
CREATE EXTERNAL TABLE IF NOT EXISTS quality_checks (
    run_at TIMESTAMP, pipeline STRING, check_name STRING, passed BOOLEAN)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/quality_checks';

-- streaming: bookings and complaints
CREATE EXTERNAL TABLE IF NOT EXISTS bookings (
    booking_id STRING, flight_id STRING, passenger_id STRING, loyalty_tier STRING,
    airline STRING, origin STRING, destination STRING, cabin STRING,
    price_usd DOUBLE, booked_at TIMESTAMP)
PARTITIONED BY (event_date DATE)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/bookings';

CREATE EXTERNAL TABLE IF NOT EXISTS complaints (
    complaint_id STRING, flight_id STRING, booking_id STRING, passenger_id STRING,
    airline STRING, category STRING, description STRING, created_at TIMESTAMP)
PARTITIONED BY (event_date DATE)
STORED AS PARQUET
LOCATION 'hdfs://namenode:8020/datalake/processed/complaints';

MSCK REPAIR TABLE bookings;
MSCK REPAIR TABLE complaints;
