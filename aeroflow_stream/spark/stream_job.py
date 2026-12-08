"""
AeroFlow · Part 3 · Spark Structured Streaming job (runs inside the "spark" container)

Reads topic  flight-events  from Kafka and runs 3 streaming queries:

  1) BRONZE   every raw message -> Parquet files in /lake/bronze/flight_events
              (partitioned by event date; input for the Data Lake part)
  2) AIRPORT  per departure airport, per 15-minute event-time window:
              departures, delayed departures (>= 15 min), average delay, cancellations
              -> Kafka topic  agg.airport-delay-15m
  3) EVENTS   number of events per type per minute -> Kafka topic  agg.event-counts-1m

Event time = event_time_utc (when it happened), not when Spark saw it.
Watermark 2 hours: events arriving more than 2 hours late are ignored and old
window state is cleaned up. Aggregates use "update" mode: a window is re-sent
every time new events change it, so the numbers in PostgreSQL grow live.
"""
import os

from pyspark.sql import SparkSession
from pyspark.sql import functions as F
from pyspark.sql.types import (BooleanType, IntegerType, LongType, StringType, StructField,
                               StructType)

BOOTSTRAP = os.environ.get("KAFKA_BOOTSTRAP", "kafka:9092")
LAKE = "/lake"

spark = SparkSession.builder.appName("aeroflow-stream").getOrCreate()
spark.sparkContext.setLogLevel("WARN")

EVENT_SCHEMA = StructType([
    StructField("event_id", StringType()), StructField("flight_id", StringType()),
    StructField("sequence_no", IntegerType()), StructField("event_type", StringType()),
    StructField("event_time_utc", StringType()), StructField("ingested_at_utc", StringType()),
    StructField("source", StringType()), StructField("flight", StringType()),
    StructField("airline", StringType()), StructField("origin", StringType()),
    StructField("destination", StringType()), StructField("status", StringType()),
    StructField("dep_delay_min", IntegerType()), StructField("is_simulated", BooleanType()),
    StructField("old_value", StringType()), StructField("new_value", StringType()),
])

raw = (spark.readStream.format("kafka")
       .option("kafka.bootstrap.servers", BOOTSTRAP)
       .option("subscribe", "flight-events")
       .option("startingOffsets", "earliest")
       .option("failOnDataLoss", "false")
       .load())

events = (raw
          .select(F.col("key").cast("string").alias("kafka_key"),
                  F.col("value").cast("string").alias("json"),
                  F.col("partition").alias("kafka_partition"),
                  F.col("offset").cast(LongType()).alias("kafka_offset"),
                  F.col("timestamp").alias("kafka_timestamp"))
          .withColumn("e", F.from_json("json", EVENT_SCHEMA, {"mode": "PERMISSIVE"}))
          .select("e.*", "json", "kafka_partition", "kafka_offset", "kafka_timestamp")
          .withColumn("event_time", F.to_timestamp("event_time_utc"))
          .withColumn("event_date", F.to_date("event_time")))

# ---------------------------------------------------------------- 1) bronze (raw history)
bronze = (events
          .select("event_id", "flight_id", "sequence_no", "event_type", "event_time", "event_date",
                  "source", "flight", "airline", "origin", "destination", "status",
                  "dep_delay_min", "is_simulated", "json", "kafka_partition", "kafka_offset",
                  "kafka_timestamp")
          .writeStream.format("parquet")
          .option("path", f"{LAKE}/bronze/flight_events")
          .option("checkpointLocation", f"{LAKE}/_checkpoints/bronze")
          .partitionBy("event_date")
          .trigger(processingTime="30 seconds")
          .queryName("bronze")
          .start())

timed = events.where(F.col("event_time").isNotNull()).withWatermark("event_time", "2 hours")


def to_kafka(df, topic, key_cols, name, checkpoint):
    return (df.select(F.concat_ws("|", *key_cols).alias("key"),
                      F.to_json(F.struct(*df.columns)).alias("value"))
            .writeStream.format("kafka")
            .option("kafka.bootstrap.servers", BOOTSTRAP)
            .option("topic", topic)
            .option("checkpointLocation", f"{LAKE}/_checkpoints/{checkpoint}")
            .outputMode("update")
            .trigger(processingTime="10 seconds")
            .queryName(name)
            .start())


# ---------------------------------------------------------------- 2) airport delays, 15-minute windows
is_departure = (F.col("event_type") == "STATUS_CHANGED") & (F.col("status") == "DEPARTED")
is_delayed_departure = is_departure & (F.coalesce(F.col("dep_delay_min"), F.lit(0)) >= 15)
airport = (timed
           .where(is_departure | (F.col("event_type") == "CANCELLED"))
           .groupBy(F.window("event_time", "15 minutes"), F.col("origin").alias("airport_iata"))
           .agg(F.sum(is_departure.cast("int")).alias("departures"),
                F.sum(is_delayed_departure.cast("int")).alias("delayed"),
                F.round(F.avg(F.when(is_departure, F.coalesce(F.col("dep_delay_min"), F.lit(0)))), 1)
                 .alias("avg_delay_min"),
                F.sum((F.col("event_type") == "CANCELLED").cast("int")).alias("cancellations"))
           .select(F.col("window.start").alias("window_start"), F.col("window.end").alias("window_end"),
                   "airport_iata", "departures", "delayed", "avg_delay_min", "cancellations"))
q_airport = to_kafka(airport, "agg.airport-delay-15m", ["airport_iata", "window_start"],
                     "airport_delay_15m", "airport_delay_15m")

# ---------------------------------------------------------------- 3) events per type per minute
counts = (timed
          .groupBy(F.window("event_time", "1 minute"), "event_type")
          .agg(F.count("*").alias("events"))
          .select(F.col("window.start").alias("window_start"), "event_type", "events"))
q_counts = to_kafka(counts, "agg.event-counts-1m", ["event_type", "window_start"],
                    "event_counts_1m", "event_counts_1m")

spark.streams.awaitAnyTermination()
