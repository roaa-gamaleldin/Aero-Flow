@echo off
cd /d "%~dp0"
echo === dbt: analytics models on Hive ===
docker compose run --rm dbt || exit /b 1
echo === Dashboard: http://localhost:8501   Website: http://localhost:8050 ===
docker compose up -d dashboard website
