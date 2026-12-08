"""
E02 · Extract + Load one month of BTS On-Time Performance into raw.bts_ontime
  - finds the latest published month automatically (or uses config.BTS_YEAR/MONTH)
  - downloads the monthly ZIP (cached if already downloaded and valid)
  - loads ALL flights of the month, only the needed columns, as text.
    Selecting the network airports happens later in SQL.
"""
import io
import sys
import zipfile
from datetime import date
from pathlib import Path

import pandas as pd
import requests

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import config  # noqa: E402
from db import connect, download, log, pipeline_step  # noqa: E402


def bts_url(y, m):
    return config.BTS_URL_TEMPLATE.format(year=y, month=m)


def is_published(y, m):
    """BTS may answer 200 with an HTML page for months not yet published -> check type."""
    try:
        r = requests.head(bts_url(y, m), timeout=30, allow_redirects=True,
                          headers={"User-Agent": config.USER_AGENT})
        return r.status_code == 200 and "zip" in r.headers.get("Content-Type", "").lower()
    except requests.RequestException:
        return False


def pick_month():
    if config.BTS_YEAR and config.BTS_MONTH:
        return config.BTS_YEAR, config.BTS_MONTH
    y, m = date.today().year, date.today().month
    for _ in range(config.BTS_LOOKBACK_MONTHS):
        if is_published(y, m):
            return y, m
        y, m = (y - 1, 12) if m == 1 else (y, m - 1)
    raise RuntimeError("No BTS month found")


def zip_ok(path):
    try:
        with zipfile.ZipFile(path) as z:
            return z.testzip() is None
    except (zipfile.BadZipFile, FileNotFoundError):
        return False


def main():
    with pipeline_step("ingestion", "e02_bts") as run:
        y, m = pick_month()
        log.info("BTS month: %d-%02d", y, m)
        zpath = config.RAW_FILES_DIR / "bts" / f"bts_ontime_{y}_{m:02d}.zip"
        if not zip_ok(zpath):
            download(bts_url(y, m), zpath)
            if not zip_ok(zpath):
                raise RuntimeError("Downloaded BTS file is not a valid ZIP")
        else:
            log.info("Using cached %s", zpath.name)

        src_cols = list(config.BTS_COLUMNS)
        raw_cols = list(config.BTS_COLUMNS.values()) + ["source_file"]
        total = 0
        with zipfile.ZipFile(zpath) as z, connect() as conn, conn.cursor() as cur:
            csv_name = next(n for n in z.namelist() if n.lower().endswith(".csv"))
            header = pd.read_csv(z.open(csv_name), nrows=0).columns
            missing = sorted(set(src_cols) - set(header))
            if missing:
                raise ValueError(f"BTS file is missing columns: {missing}")

            cur.execute("DELETE FROM raw.bts_ontime WHERE source_file = %s", (zpath.name,))
            copy_sql = f"COPY raw.bts_ontime ({', '.join(raw_cols)}) FROM STDIN WITH (FORMAT csv, NULL '')"
            with cur.copy(copy_sql) as cp:
                for chunk in pd.read_csv(z.open(csv_name), usecols=src_cols, dtype=str,
                                         keep_default_na=False, chunksize=200_000):
                    chunk = chunk[src_cols].assign(source_file=zpath.name)
                    buf = io.StringIO()
                    chunk.to_csv(buf, index=False, header=False)
                    cp.write(buf.getvalue())
                    total += len(chunk)
            conn.commit()
        run["rows_in"] = run["rows_out"] = total
        log.info("Loaded %s BTS flights into raw.bts_ontime", f"{total:,}")


if __name__ == "__main__":
    main()
