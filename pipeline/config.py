"""Scope and source settings. Everything the pipeline downloads is defined here."""
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BRONZE_DIR = ROOT / "data" / "bronze"
MANIFEST = BRONZE_DIR / "manifest.json"
SQL_DIR = ROOT / "sql"
REPORTS_DIR = ROOT / "reports"

# Connection string; override with the standard libpq variables or DATABASE_URL.
DATABASE_URL = os.environ.get("DATABASE_URL", "dbname=council_dq")

# FSA local authority code (as used in the FHRS open data file names) mapped to the
# ONS local authority district code. The ONS codes are hand-mapped by name; the
# pipeline checks that each name matches the ONS boundary file (see sql/21_silver_geo.sql).
AUTHORITIES = {
    "900": {"name": "Telford and Wrekin", "lad_code": "E06000020"},
    "708": {"name": "Shropshire", "lad_code": "E06000051"},
    "436": {"name": "Wolverhampton", "lad_code": "E08000031"},
    "291": {"name": "South Staffordshire", "lad_code": "E07000196"},
    "292": {"name": "Stafford", "lad_code": "E07000197"},
}

FSA_AUTHORITIES_API = "https://api.ratings.food.gov.uk/Authorities"
FSA_FILE_URL = "https://ratings.food.gov.uk/OpenDataFiles/FHRS{code}en-GB.xml"

ONS_BASE = "https://services1.arcgis.com/ESMARspQHYMw9BZ9/arcgis/rest/services"
# ONS Open Geography: Local Authority Districts (December 2024), full resolution, clipped to coastline.
ONS_LAD_URL = f"{ONS_BASE}/Local_Authority_Districts_December_2024_Boundaries_UK_BFC/FeatureServer/0/query"
# ONS Postcode Directory (latest), centroids. Queried one postcode district at a time.
ONSPD_URL = f"{ONS_BASE}/ONSPD_Online_latest_Postcode_Centroids/FeatureServer/0/query"
ONSPD_FIELDS = "PCDS,DOINTR,DOTERM,LAD26CD,USRTYPIND,EAST1M,NORTH1M,LAT,LONG"
