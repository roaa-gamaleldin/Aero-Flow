"""Python ingestion: source files -> Data Lake raw layer (HDFS)."""
import shutil
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from datetime import date
from pathlib import Path

SOURCE = Path("/source_files")
WEBHDFS = "http://namenode:9870/webhdfs/v1"
RAW = "/datalake/raw"


def hdfs_put(local_file, hdfs_path):
    url = f"{WEBHDFS}{hdfs_path}?op=CREATE&overwrite=true&user.name=root"
    try:
        urllib.request.urlopen(urllib.request.Request(url, method="PUT"))
        location = url
    except urllib.error.HTTPError as redirect:
        location = redirect.headers["Location"]

    with open(local_file, "rb") as f:
        size = Path(local_file).stat().st_size
        req = urllib.request.Request(location, data=f, method="PUT",
                                     headers={"Content-Length": str(size)})
        urllib.request.urlopen(req)


def wait_for_hdfs():
    for _ in range(30):
        try:
            urllib.request.urlopen(f"{WEBHDFS}/?op=LISTSTATUS&user.name=root")
            return
        except Exception:
            print("Waiting for HDFS ...")
            time.sleep(5)
    raise SystemExit("HDFS is not reachable")


def land(local_file, dataset, name=None):
    target = f"{RAW}/{dataset}/ingest_date={date.today()}/{name or local_file.name}"
    hdfs_put(local_file, target)
    print(f"{local_file.name}  ->  hdfs://{target}")


def main():
    wait_for_hdfs()
    with tempfile.TemporaryDirectory() as tmp:
        for z in SOURCE.glob("bts_ontime_*.zip"):
            with zipfile.ZipFile(z) as archive:
                csv_name = next(n for n in archive.namelist() if n.lower().endswith(".csv"))
                extracted = Path(tmp) / f"{z.stem}.csv"
                with archive.open(csv_name) as src, open(extracted, "wb") as dst:
                    shutil.copyfileobj(src, dst)
            land(extracted, "flights")

    land(SOURCE / "airports.csv", "airports")
    for f in SOURCE.glob("metar_*.json"):
        land(f, "weather")


if __name__ == "__main__":
    main()
