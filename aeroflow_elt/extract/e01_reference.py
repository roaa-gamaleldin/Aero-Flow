"""
E01 · Extract + Load reference data into the raw schema
  OurAirports (airports, countries, regions), OpenFlights airlines,
  BTS carrier names, and the two seed files (hub airports, airport time zones).
No cleaning here: values go into raw.* exactly as in the source files.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import config  # noqa: E402
from db import connect, copy_csv, download, log, pipeline_step  # noqa: E402

RAW = config.RAW_FILES_DIR


def main():
    with pipeline_step("ingestion", "e01_reference") as run, connect() as conn:
        total = 0
        # 1) OurAirports - files have a header row and quote every value
        for fname, table in config.OURAIRPORTS_FILES.items():
            dest = RAW / "ourairports" / fname
            download(f"{config.OURAIRPORTS_BASE_URL}/{fname}", dest)
            total += copy_csv(conn, table, dest)

        # 2) OpenFlights airlines - no header, missing values written as \N
        dest = RAW / "reference" / "openflights_airlines.dat"
        download(config.OPENFLIGHTS_AIRLINES_URL, dest)
        total += copy_csv(conn, "raw.openflights_airlines", dest, header=False, null="\\N")

        # 3) BTS carrier lookup (official airline names for BTS codes)
        dest = RAW / "reference" / "bts_carriers.csv"
        download(config.BTS_CARRIERS_URL, dest)
        total += copy_csv(conn, "raw.bts_carriers", dest, columns=["code", "description"])

        # 4) Seeds shipped with the project
        total += copy_csv(conn, "raw.hub_airports", config.SEEDS_DIR / "hub_airports.csv")
        total += copy_csv(conn, "raw.airport_timezones", config.SEEDS_DIR / "airport_timezones.csv")

        run["rows_in"] = run["rows_out"] = total
        log.info("Reference data loaded: %s rows", f"{total:,}")


if __name__ == "__main__":
    main()
