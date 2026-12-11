"""Spark Streaming: Kafka -> Data Lake processed layer."""
from pyspark.sql import SparkSession
from pyspark.sql import functions as F
from pyspark.sql.types import DoubleType, IntegerType, StringType, StructField, StructType

LAKE = "hdfs://namenode:8020/datalake"

spark = SparkSession.builder.appName("aeroflow-streaming").getOrCreate()
spark.sparkContext.setLogLevel("WARN")

schema = StructType([
    StructField("event_id", StringType()),
    StructField("flight_id", StringType()),
    StructField("event_type", StringType()),
    StructField("event_time", StringType()),
    StructField("airline", StringType()),
    StructField("origin", StringType()),
    StructField("destination", StringType()),
    StructField("status", StringType()),
    StructField("dep_delay_min", IntegerType()),
    StructField("gate", StringType()),
])

events = (spark.readStream.format("kafka")
          .option("kafka.bootstrap.servers", "kafka:9092")
          .option("subscribe", "flight-events")
          .option("startingOffsets", "earliest")
          .load()
          .select(F.from_json(F.col("value").cast("string"), schema).alias("e"))
          .select("e.*")
          .withColumn("event_time", F.to_timestamp("event_time"))
          .withColumn("event_date", F.to_date("event_time"))
          .withWatermark("event_time", "2 minutes")
          .dropDuplicates(["event_id"]))

# every event, as it arrives
(events.writeStream.format("parquet")
       .option("path", f"{LAKE}/processed/flight_events")
       .option("checkpointLocation", f"{LAKE}/_checkpoints/flight_events")
       .partitionBy("event_date")
       .trigger(processingTime="2 minutes")
       .start())

# departures and delays per airport, every 15 minutes
departures = events.where(F.col("event_type") == "DEPARTED")
(departures.groupBy(F.window("event_time", "15 minutes"), F.col("origin").alias("airport_iata"))
           .agg(F.count("*").alias("departures"),
                F.sum((F.col("dep_delay_min") >= 15).cast("int")).alias("delayed"),
                F.round(F.avg("dep_delay_min"), 1).alias("avg_delay_min"))
           .select(F.col("window.start").alias("window_start"),
                   F.col("window.end").alias("window_end"),
                   "airport_iata", "departures", "delayed", "avg_delay_min")
           .writeStream.format("parquet")
           .outputMode("append")
           .option("path", f"{LAKE}/processed/airport_delay_15m")
           .option("checkpointLocation", f"{LAKE}/_checkpoints/airport_delay_15m")
           .trigger(processingTime="2 minutes")
           .start())


# bookings and complaints from the same app
def read_topic(topic, fields, time_col, key):
    topic_schema = StructType([StructField(name, kind) for name, kind in fields])
    return (spark.readStream.format("kafka")
            .option("kafka.bootstrap.servers", "kafka:9092")
            .option("subscribe", topic)
            .option("startingOffsets", "earliest")
            .load()
            .select(F.from_json(F.col("value").cast("string"), topic_schema).alias("m"))
            .select("m.*")
            .withColumn(time_col, F.to_timestamp(time_col))
            .withColumn("event_date", F.to_date(time_col))
            .withWatermark(time_col, "2 minutes")
            .dropDuplicates([key]))


def to_lake(df, name):
    return (df.writeStream.format("parquet")
              .option("path", f"{LAKE}/processed/{name}")
              .option("checkpointLocation", f"{LAKE}/_checkpoints/{name}")
              .partitionBy("event_date")
              .trigger(processingTime="2 minutes")
              .start())


bookings = read_topic("bookings", [
    ("booking_id", StringType()), ("flight_id", StringType()), ("passenger_id", StringType()),
    ("loyalty_tier", StringType()), ("airline", StringType()), ("origin", StringType()),
    ("destination", StringType()), ("cabin", StringType()), ("price_usd", DoubleType()),
    ("booked_at", StringType())], "booked_at", "booking_id")

complaints = read_topic("complaints", [
    ("complaint_id", StringType()), ("flight_id", StringType()), ("booking_id", StringType()),
    ("passenger_id", StringType()), ("airline", StringType()), ("category", StringType()),
    ("description", StringType()), ("created_at", StringType())], "created_at", "complaint_id")

to_lake(bookings, "bookings")
to_lake(complaints, "complaints")

spark.streams.awaitAnyTermination()
