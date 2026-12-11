"""Data quality checks on the Data Lake processed layer (batch + streaming)."""
from datetime import datetime, timezone

from pyspark.sql import SparkSession
from pyspark.sql import functions as F

LAKE = "hdfs://namenode:8020/datalake"

spark = SparkSession.builder.appName("aeroflow-checks").getOrCreate()
spark.sparkContext.setLogLevel("WARN")


def table(name):
    return spark.read.parquet(f"{LAKE}/processed/{name}")


raw_flights = spark.read.option("header", True).csv(f"{LAKE}/raw/flights")
flights = table("flights")
airports = table("airports")
weather = table("weather")
events = table("flight_events")
bookings = table("bookings")
complaints = table("complaints")
latest_complaint = complaints.agg(F.max("created_at")).first()[0]

checks = [
    ("batch", "raw and processed flights are not empty", raw_flights.count() > 0 and flights.count() > 0),
    ("batch", "flight_id is unique", flights.count() == flights.select("flight_id").distinct().count()),
    ("batch", "no flight without origin or destination",
     flights.where(F.col("origin").isNull() | F.col("destination").isNull()).count() == 0),
    ("batch", "status is a known value",
     flights.where(~F.col("status").isin("ON_TIME", "DELAYED", "CANCELLED", "DIVERTED")).count() == 0),
    ("batch", "airport codes are unique", airports.count() == airports.select("airport_iata").distinct().count()),
    ("batch", "flight origins found in airports (at least 99.9%)",
     flights.join(airports, flights.origin == airports.airport_iata, "left_anti").count()
     <= 0.001 * flights.count()),
    ("batch", "weather temperature in a valid range (-90..60 C)",
     weather.where((F.col("temp_c") < -90) | (F.col("temp_c") > 60)).count() == 0),
    ("streaming", "event_id is unique", events.count() == events.select("event_id").distinct().count()),
    ("streaming", "no event without flight_id or event_time",
     events.where(F.col("flight_id").isNull() | F.col("event_time").isNull()).count() == 0),
    ("streaming", "event_type is a known value",
     events.where(~F.col("event_type").isin("SCHEDULED", "BOARDING", "DEPARTED", "ARRIVED", "CANCELLED"))
           .count() == 0),
    ("streaming", "no departure delay is negative", events.where(F.col("dep_delay_min") < 0).count() == 0),

    ("batch", "airport coordinates are valid",
     airports.where((F.abs("latitude") > 90) | (F.abs("longitude") > 180)).count() == 0),
    ("batch", "cancelled flights have status CANCELLED",
     flights.where(F.col("is_cancelled") & (F.col("status") != "CANCELLED")).count() == 0),
    ("batch", "weather has one reading per airport and time",
     weather.count() == weather.select("airport_icao", "observed_at").distinct().count()),

    ("streaming", "booking_id is unique", bookings.count() == bookings.select("booking_id").distinct().count()),
    ("streaming", "booking price is positive", bookings.where(F.col("price_usd") <= 0).count() == 0),
    ("streaming", "cabin is a known value",
     bookings.where(~F.col("cabin").isin("ECONOMY", "PREMIUM", "BUSINESS")).count() == 0),
    ("streaming", "complaint_id is unique",
     complaints.count() == complaints.select("complaint_id").distinct().count()),
    ("streaming", "every complaint belongs to a booking (complaints older than 10 minutes)",
     complaints.where(F.col("created_at") < F.lit(latest_complaint) - F.expr("INTERVAL 10 MINUTES"))
               .join(bookings, "booking_id", "left_anti").count() == 0),
    ("streaming", "complaint category is a known value",
     complaints.where(~F.col("category").isin("DELAY", "CANCELLATION", "BAGGAGE", "SERVICE")).count() == 0),

    ("batch + streaming", "every live airport exists in the batch airports table",
     events.select("origin").distinct()
           .join(airports, F.col("origin") == F.col("airport_iata"), "left_anti").count() == 0),
]

run_at = datetime.now(timezone.utc).replace(tzinfo=None)
results = spark.createDataFrame(
    [(run_at, pipeline, name, bool(passed)) for pipeline, name, passed in checks],
    "run_at timestamp, pipeline string, check_name string, passed boolean")

results.write.mode("append").parquet(f"{LAKE}/processed/quality_checks")
results.coalesce(1).write.mode("overwrite").option("header", True).csv("/exports/quality_checks")

for _, pipeline, name, passed in [(None, *c) for c in checks]:
    print(f"{'PASS' if passed else 'FAIL'}  [{pipeline}] {name}")
print(f"{sum(bool(c[2]) for c in checks)}/{len(checks)} checks passed")

spark.stop()
