@echo off
cd /d "%~dp0"
echo === SERVING: Hive on top of the Data Lake ===
docker compose up -d hive || exit /b 1
timeout /t 60
docker compose exec hive beeline -u jdbc:hive2://localhost:10000 -f /hive/create_tables.sql || exit /b 1
docker compose exec hive beeline -u jdbc:hive2://localhost:10000 -f /hive/queries.sql
