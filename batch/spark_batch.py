"""Spark batch: Data Lake raw layer -> Data Lake processed layer."""
from pyspark.sql import SparkSession
from pyspark.sql import functions as F

LAKE = "hdfs://namenode:8020/datalake"

spark = SparkSession.builder.appName("aeroflow-batch").getOrCreate()
spark.sparkContext.setLogLevel("WARN")

# ---------- airports
airports = (spark.read.option("header", True).csv(f"{LAKE}/raw/airports")
            .where(F.col("iata_code").isNotNull())
            .select(F.col("iata_code").alias("airport_iata"),
                    F.col("icao_code").alias("airport_icao"),
                    F.col("name").alias("airport_name"),
                    F.col("municipality").alias("city"),
                    F.col("iso_country").alias("country"),
                    F.col("latitude_deg").cast("double").alias("latitude"),
                    F.col("longitude_deg").cast("double").alias("longitude"))
            .dropDuplicates(["airport_iata"]))
airports.write.mode("overwrite").parquet(f"{LAKE}/processed/airports")


# ---------- flights
def hhmm(col):
    padded = F.lpad(F.col(col), 4, "0")
    return F.when(padded == "2400", "0000").otherwise(padded)


flights = (spark.read.option("header", True).csv(f"{LAKE}/raw/flights")
           .select(F.to_date("FlightDate").alias("flight_date"),
                   F.col("Reporting_Airline").alias("airline"),
                   F.col("Flight_Number_Reporting_Airline").alias("flight_number"),
                   F.col("Origin").alias("origin"),
                   F.col("Dest").alias("destination"),
                   F.to_timestamp(F.concat_ws(" ", "FlightDate", hhmm("CRSDepTime")), "yyyy-MM-dd HHmm")
                    .alias("scheduled_departure"),
                   F.col("DepDelay").cast("double").cast("int").alias("dep_delay_min"),
                   F.col("ArrDelay").cast("double").cast("int").alias("arr_delay_min"),
                   F.col("Distance").cast("double").alias("distance_miles"),
                   (F.col("Cancelled").cast("double") == 1).alias("is_cancelled"),
                   (F.col("Diverted").cast("double") == 1).alias("is_diverted"))
           .where(F.col("flight_date").isNotNull() & F.col("origin").isNotNull())
           .withColumn("status",
                       F.when(F.col("is_cancelled"), "CANCELLED")
                        .when(F.col("is_diverted"), "DIVERTED")
                        .when(F.col("arr_delay_min") >= 15, "DELAYED")
                        .otherwise("ON_TIME"))
           .withColumn("flight_id", F.concat_ws("-", "airline", "flight_number", "flight_date", "origin"))
           .dropDuplicates(["flight_id"]))
flights.write.mode("overwrite").partitionBy("flight_date").parquet(f"{LAKE}/processed/flights")

# ---------- weather
weather = (spark.read.option("multiLine", True).json(f"{LAKE}/raw/weather")
           .select(F.explode("records").alias("r"))
           .select(F.col("r.icaoId").alias("airport_icao"),
                   F.timestamp_seconds(F.col("r.obsTime")).alias("observed_at"),
                   F.col("r.temp").cast("double").alias("temp_c"),
                   F.col("r.wspd").cast("int").alias("wind_kt"),
                   F.col("r.fltCat").alias("flight_category"),
                   F.col("r.wdir").cast("int").alias("wind_dir_deg"),
                   F.regexp_replace(F.col("r.visib").cast("string"), "[^0-9.]", "").cast("double").alias("visibility_sm"),
                   F.col("r.altim").cast("double").alias("pressure_hpa"),
                   F.col("r.cover").alias("cloud_cover"),
                   F.col("r.rawOb").alias("raw_metar"))
           .where(F.col("airport_icao").isNotNull())
           .dropDuplicates(["airport_icao", "observed_at"]))
weather.write.mode("overwrite").parquet(f"{LAKE}/processed/weather")

# ---------- daily airport performance
flights = spark.read.parquet(f"{LAKE}/processed/flights")
daily = (flights.groupBy("flight_date", F.col("origin").alias("airport_iata"))
                .agg(F.count("*").alias("flights"),
                     F.sum((F.col("status") == "DELAYED").cast("int")).alias("delayed"),
                     F.sum(F.col("is_cancelled").cast("int")).alias("cancelled"),
                     F.round(F.avg("dep_delay_min"), 1).alias("avg_dep_delay_min")))
daily.write.mode("overwrite").parquet(f"{LAKE}/processed/airport_daily")

# ---------- files for the end user
daily.coalesce(1).write.mode("overwrite").option("header", True).csv("/exports/airport_daily")

for table in ["airports", "flights", "weather", "airport_daily"]:
    print(f"processed/{table}: {spark.read.parquet(f'{LAKE}/processed/{table}').count():,} rows")

spark.stop()
