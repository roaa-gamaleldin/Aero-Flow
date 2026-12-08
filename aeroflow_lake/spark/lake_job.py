"""
AeroFlow - Part 4: Data Lake / Lakehouse job runner (runs inside the Spark container).

All the logic is Spark SQL in /app/sql (00 -> 90). This file only:
  1. starts Spark with Iceberg + the PostgreSQL JDBC driver,
  2. replaces ${VARIABLES} in the SQL files,
  3. runs every statement; a statement that starts with a line
         -- target: <zone>/<table> [partition: <column>]
     is a SELECT whose result is saved as Parquet in the lake, then registered
     as a view named <zone>_<table> so the next files can read it.

Usage (from docker compose):   lake_job.py                -> all files in order
                               lake_job.py 30_curated.sql -> one file
"""
import os
import re
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

from pyspark.sql import SparkSession

SQL_DIR = Path("/app/sql")
LAKE = os.environ.get("LAKE_ROOT", "file:///lake").rstrip("/")
VARS = {
    "LAKE": LAKE,
    "STREAM_BRONZE": os.environ.get("STREAM_BRONZE", "file:///lake/bronze/flight_events"),
    "PG_URL": f"jdbc:postgresql://{os.environ.get('PG_HOST', 'host.docker.internal')}:"
              f"{os.environ.get('PGPORT', '5432')}/{os.environ.get('PGDATABASE', 'aeroflow')}",
    "PG_USER": os.environ.get("PGUSER", "postgres"),
    "PG_PASSWORD": os.environ.get("PGPASSWORD", ""),
    "RUN_DATE": datetime.now(timezone.utc).strftime("%Y-%m-%d"),
    "RUN_TS": datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S"),
}
TARGET = re.compile(r"^--\s*target:\s*(\w+)/([\w.]+)(?:\s+partition:\s*(\w+))?", re.M)
# Streaming events written by Part 3. If Part 3 never ran on this computer, an empty
# table with the same columns is used instead, so the lake can still be built.
EMPTY_EVENTS = """CREATE OR REPLACE TEMPORARY VIEW stream_bronze_events AS
SELECT CAST(NULL AS STRING) AS event_id, CAST(NULL AS STRING) AS flight_id, CAST(NULL AS INT) AS sequence_no,
       CAST(NULL AS STRING) AS event_type, CAST(NULL AS STRING) AS event_time_utc,
       CAST(NULL AS STRING) AS ingested_at_utc, CAST(NULL AS STRING) AS source, CAST(NULL AS STRING) AS flight,
       CAST(NULL AS STRING) AS airline, CAST(NULL AS STRING) AS origin, CAST(NULL AS STRING) AS destination,
       CAST(NULL AS STRING) AS status, CAST(NULL AS INT) AS dep_delay_min, CAST(NULL AS BOOLEAN) AS is_simulated,
       CAST(NULL AS STRING) AS old_value, CAST(NULL AS STRING) AS new_value, CAST(NULL AS STRING) AS json,
       CAST(NULL AS INT) AS kafka_partition, CAST(NULL AS BIGINT) AS kafka_offset,
       CAST(NULL AS TIMESTAMP) AS kafka_timestamp, CAST(NULL AS TIMESTAMP) AS event_time,
       CAST(NULL AS DATE) AS event_date
WHERE false"""


def pg_execute(sql):
    """Run one statement in PostgreSQL through Spark's own JDBC connection
    (sessionInitStatement runs right after the connection opens, in autocommit)."""
    try:
        (spark.read.format("jdbc").option("url", VARS["PG_URL"]).option("driver", "org.postgresql.Driver")
              .option("user", VARS["PG_USER"]).option("password", VARS["PG_PASSWORD"])
              .option("sessionInitStatement", sql).option("query", "SELECT 1 AS ok").load().collect())
    except Exception as err:
        print(f"   note  could not run '{sql}' ({str(err)[:120]}) - continuing", flush=True)

spark = (SparkSession.builder.appName("aeroflow-lake")
         .config("spark.sql.extensions", "org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions")
         .config("spark.sql.catalog.lake", "org.apache.iceberg.spark.SparkCatalog")
         .config("spark.sql.catalog.lake.type", "hadoop")
         .config("spark.sql.catalog.lake.warehouse", f"{LAKE}/curated")
         .config("spark.sql.iceberg.vectorization.enabled", "false")   # plain Parquet reader (stable everywhere)
        .config("spark.sql.sources.partitionOverwriteMode", "dynamic")
         .config("spark.sql.session.timeZone", "UTC")
         .config("spark.hadoop.dfs.replication", "1")                 # single-node HDFS
         .config("spark.sql.shuffle.partitions", "8")
         .getOrCreate())
spark.sparkContext.setLogLevel("WARN")


def register(zone, table):
    """Make a written Parquet folder readable as a view, e.g. raw_bts_ontime."""
    path = f"{LAKE}/{zone}/{table}"
    try:
        spark.read.parquet(path).createOrReplaceTempView(f"{zone}_{table}")
    except Exception:
        pass   # folder does not exist yet


def run_file(path):
    text = path.read_text(encoding="utf-8")
    for key, value in VARS.items():
        text = text.replace("${" + key + "}", value)
    for stmt in [s.strip() for s in text.split(";")]:
        if not re.sub(r"--[^\n]*", "", stmt).strip():
            continue
        t0 = time.time()
        if "VIEW stream_bronze_events" in stmt:
            try:
                spark.sql(stmt).collect()
                print("   ok    streaming events from Part 3 found", flush=True)
            except Exception:
                spark.sql(EMPTY_EVENTS).collect()
                print("   note  no streaming events from Part 3 yet - using an empty table", flush=True)
            continue
        target = TARGET.search(stmt)
        if target:
            zone, table, part = target.groups()
            df = spark.sql(stmt)
            if zone == "pg":
                # pg/<table>          -> append to ops.<table>      (check results, run log)
                # pg/<schema>.<table> -> publish: replace the table's rows (serving layer for dbt)
                publish = "." in table
                target_table = table if publish else f"ops.{table}"
                if publish:
                    pg_execute(f"CREATE SCHEMA IF NOT EXISTS {table.split('.')[0]}")
                writer = (df.write.format("jdbc").option("url", VARS["PG_URL"])
                          .option("driver", "org.postgresql.Driver").option("dbtable", target_table)
                          .option("user", VARS["PG_USER"]).option("password", VARS["PG_PASSWORD"]))
                if publish:   # truncate keeps the table (and dbt views on it), only the rows are replaced
                    writer = writer.mode("overwrite").option("truncate", "true").option("batchsize", "10000")
                else:
                    writer = writer.mode("append")
                writer.save()
                print(f"   wrote PostgreSQL {target_table:<30} {df.count():>9,} rows", flush=True)
                continue
            writer = df.write.mode("overwrite")
            if part:
                writer = writer.partitionBy(part)          # dynamic: only partitions in df are replaced
            writer.parquet(f"{LAKE}/{zone}/{table}")
            register(zone, table)
            n = spark.read.parquet(f"{LAKE}/{zone}/{table}").count()
            print(f"   wrote {zone}/{table:<28} {n:>9,} rows  ({time.time() - t0:.1f}s)", flush=True)
        else:
            first = next(line for line in stmt.splitlines() if line.strip() and not line.strip().startswith("--"))
            df = spark.sql(stmt)
            rows = df.collect()
            if re.sub(r"--[^\n]*", "", stmt).strip().upper().startswith("SELECT"):   # show query results
                print("      " + " | ".join(df.columns), flush=True)
                for r in rows[:50]:
                    print("      " + " | ".join(str(v) for v in r), flush=True)
            print(f"   ok    {first.strip()[:70]}  ({time.time() - t0:.1f}s)", flush=True)


def main():
    jvm = spark._jvm                                       # list existing lake folders (local or HDFS)
    for zone in ("raw", "processed"):
        root = jvm.org.apache.hadoop.fs.Path(f"{LAKE}/{zone}")
        fs = root.getFileSystem(spark._jsc.hadoopConfiguration())
        if fs.exists(root):
            for st in fs.listStatus(root):
                if st.isDirectory():
                    register(zone, st.getPath().getName())
    files = sys.argv[1:] or sorted(p.name for p in SQL_DIR.glob("[0-9][0-9]_*.sql") if p.name < "95")
    if files[0] != "00_sources.sql":
        files = ["00_sources.sql"] + files                     # sources are needed by every file
    print(f"Lake root: {LAKE}", flush=True)
    for name in files:
        print(f"== {name}", flush=True)
        try:
            run_file(SQL_DIR / name)
        except Exception as err:                               # short message, password hidden
            msg = (getattr(err, "desc", None) or str(err)).replace(VARS["PG_PASSWORD"] or "\0", "***")
            msg = msg.split("\n== SQL ==")[0]
            print(f"\nFAILED in {name}:\n{msg[:1500]}", flush=True)
            sys.exit(1)
    print("DONE", flush=True)


if __name__ == "__main__":
    main()
