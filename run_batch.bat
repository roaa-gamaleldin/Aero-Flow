@echo off
cd /d "%~dp0"
echo === BATCH 1/2: Python ingest - Data Lake raw layer (HDFS) ===
docker compose up -d namenode datanode || exit /b 1
docker compose run --rm ingest || exit /b 1
echo === BATCH 2/2: Spark batch - Data Lake processed layer ===
docker compose run --rm spark-batch || exit /b 1
echo === Data quality checks ===
docker compose run --rm checks || exit /b 1
echo Batch pipeline finished.
