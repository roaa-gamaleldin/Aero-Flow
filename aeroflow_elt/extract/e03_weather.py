"""
E03 · Extract + Load METAR weather for every network airport into raw.metar_records
  - airport list comes from core.airports (is_network = true) -> run SQL 10 first
  - each observation is stored as its original JSON object (jsonb)
  - the API only keeps recent data, so run this regularly (e.g. hourly) to build history.
    Every run ADDS rows; duplicates are removed later in SQL.
"""
import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import config  # noqa: E402
from db import connect, http_get, log, pipeline_step  # noqa: E402


def main():
    with pipeline_step("ingestion", "e03_weather") as run, connect() as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT icao_code FROM core.airports WHERE is_network ORDER BY icao_code")
            ids = [r[0] for r in cur.fetchall()]
        if not ids:
            raise RuntimeError("core.airports has no network airports - run sql/10 first")

        fetched_at = datetime.now(timezone.utc)
        stamp = fetched_at.strftime("%Y%m%dT%H%M%SZ")
        batches = [ids[i:i + config.AWC_BATCH_SIZE] for i in range(0, len(ids), config.AWC_BATCH_SIZE)]
        records, failed, requests_made = [], [], 0

        def fetch(batch):
            """The API returns at most AWC_MAX_RESULTS rows per request and silently drops
            the rest. If a response hits that cap, split the batch in two and fetch again."""
            nonlocal requests_made
            time.sleep(config.AWC_MIN_INTERVAL_SEC)
            requests_made += 1
            r = http_get(config.AWC_METAR_URL, params={
                "ids": ",".join(batch), "format": "json", "hours": config.AWC_METAR_HOURS})
            data = r.json() if r.status_code != 204 and r.text.strip() else []
            if len(data) >= config.AWC_MAX_RESULTS and len(batch) > 1:
                half = len(batch) // 2
                return fetch(batch[:half]) + fetch(batch[half:])
            if len(data) >= config.AWC_MAX_RESULTS:
                log.warning("Station %s alone hit the %d-row cap", batch[0], config.AWC_MAX_RESULTS)
            return data

        for i, batch in enumerate(batches, 1):
            try:                                 # one bad batch must not stop the others
                data = fetch(batch)
                records.extend(data)
                log.info("Weather batch %d/%d: %d observations", i, len(batches), len(data))
            except Exception as err:
                failed.append(batch)
                log.error("Weather batch %d failed: %s", i, err)
        log.info("Weather API requests made: %d", requests_made)

        raw_file = config.RAW_FILES_DIR / "weather" / f"metar_{stamp}.json"
        raw_file.write_text(json.dumps({"fetched_at_utc": fetched_at.isoformat(),
                                        "airports_requested": len(ids),
                                        "failed_batches": failed, "records": records}),
                            encoding="utf-8")
        with conn.cursor() as cur, cur.copy(
                "COPY raw.metar_records (fetched_at_utc, source_file, payload) FROM STDIN") as cp:
            for rec in records:
                cp.write_row((fetched_at, raw_file.name, json.dumps(rec)))
        conn.commit()

        run["rows_in"] = run["rows_out"] = len(records)
        if not records:
            raise RuntimeError("No weather observations returned")
        log.info("Loaded %s observations for %d airports (%d failed batches)",
                 f"{len(records):,}", len(ids), len(failed))


if __name__ == "__main__":
    main()
