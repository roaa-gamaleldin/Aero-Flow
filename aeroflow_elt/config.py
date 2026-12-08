"""
AeroFlow - Global Airport Data Engineering Platform
Part 1: Real Aviation Data Ingestion (ELT)  -  configuration

Python only Extracts + Loads raw data into PostgreSQL.
All cleaning / validation / modelling is done in SQL (folder sql/).
"""
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
SQL_DIR = BASE_DIR / "sql"
SEEDS_DIR = BASE_DIR / "seeds"
RAW_FILES_DIR = BASE_DIR / "data" / "raw"          # downloaded files are kept here too
for _d in ("ourairports", "reference", "bts", "weather"):
    (RAW_FILES_DIR / _d).mkdir(parents=True, exist_ok=True)

# ---------------------------------------------------------------------------
# Database connection: values come from the .env file (never commit it)
# ---------------------------------------------------------------------------
ENV_FILE = BASE_DIR / ".env"

# ---------------------------------------------------------------------------
# Source 1: OurAirports (airports, countries, regions) - CSV, updated nightly
# ---------------------------------------------------------------------------
OURAIRPORTS_BASE_URL = "https://davidmegginson.github.io/ourairports-data"
OURAIRPORTS_FILES = {               # file name -> raw table
    "airports.csv": "raw.ourairports_airports",
    "countries.csv": "raw.ourairports_countries",
    "regions.csv": "raw.ourairports_regions",
}

# ---------------------------------------------------------------------------
# Source 2: Airlines
# ---------------------------------------------------------------------------
OPENFLIGHTS_AIRLINES_URL = (
    "https://raw.githubusercontent.com/jpatokal/openflights/master/data/airlines.dat")
BTS_CARRIERS_URL = "https://www.transtats.bts.gov/Download_Lookup.asp?Y11x72=Y_haVdhR_PNeeVRef"

# ---------------------------------------------------------------------------
# Source 3: BTS Reporting Carrier On-Time Performance (monthly ZIP, US only)
# ---------------------------------------------------------------------------
BTS_URL_TEMPLATE = ("https://transtats.bts.gov/PREZIP/"
                    "On_Time_Reporting_Carrier_On_Time_Performance_1987_present_{year}_{month}.zip")
BTS_YEAR = None           # None -> latest month published by BTS
BTS_MONTH = None
BTS_LOOKBACK_MONTHS = 18
# source column name  ->  raw table column name
BTS_COLUMNS = {
    "FlightDate": "flight_date", "Reporting_Airline": "reporting_airline",
    "Flight_Number_Reporting_Airline": "flight_number", "Tail_Number": "tail_number",
    "Origin": "origin", "Dest": "dest",
    "CRSDepTime": "crs_dep_time", "DepTime": "dep_time", "DepDelay": "dep_delay",
    "CRSArrTime": "crs_arr_time", "ArrTime": "arr_time", "ArrDelay": "arr_delay",
    "Cancelled": "cancelled", "CancellationCode": "cancellation_code", "Diverted": "diverted",
    "CRSElapsedTime": "crs_elapsed_time", "ActualElapsedTime": "actual_elapsed_time",
    "Distance": "distance",
    "CarrierDelay": "carrier_delay", "WeatherDelay": "weather_delay", "NASDelay": "nas_delay",
    "SecurityDelay": "security_delay", "LateAircraftDelay": "late_aircraft_delay",
}

# ---------------------------------------------------------------------------
# Source 4: Aviation Weather Center Data API (METAR JSON, no key)
# ---------------------------------------------------------------------------
AWC_METAR_URL = "https://aviationweather.gov/api/data/metar"
AWC_METAR_HOURS = 24          # recent hours per run (API keeps only recent data)
AWC_BATCH_SIZE = 10           # airports per request (about 250-350 observations for 24h)
AWC_MAX_RESULTS = 400         # the API never returns more rows than this per request
AWC_MIN_INTERVAL_SEC = 1.0    # stay well under ~100 requests/minute

# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------
HTTP_TIMEOUT = 120
HTTP_RETRIES = 5
HTTP_BACKOFF_SEC = 2.0
USER_AGENT = "AeroFlow-DEPI-GraduationProject/2.0"
