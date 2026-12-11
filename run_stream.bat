@echo off
cd /d "%~dp0"
echo === STREAMING: App/Producer - Kafka - Spark Streaming - Data Lake ===
docker compose up -d namenode datanode kafka kafka-ui spark-streaming producer || exit /b 1
echo Streaming pipeline is running.
echo Kafka UI : http://localhost:8080
echo Spark UI : http://localhost:4040
echo HDFS UI  : http://localhost:9870
