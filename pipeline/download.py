"""Bronze: download raw source files exactly as served and record their provenance.

Every file is written byte-for-byte as received. manifest.json records the source URL,
SHA-256, size and retrieval time of each one, so a later run can prove which inputs
produced which numbers.
"""
import hashlib
import json
import re
import time
from datetime import datetime, timezone
from urllib.parse import urlencode

import requests

from pipeline import config

SESSION = requests.Session()
SESSION.headers["User-Agent"] = "council-data-quality-postgis (portfolio project)"

# Bounding box (WGS84) around Telford & Wrekin and its neighbours. Boundaries for every
# district touching this box are downloaded, so a misplaced point can be attributed to
# the authority it actually falls in, not just flagged as "outside".
STUDY_BBOX = (-3.6, 52.2, -1.5, 53.2)


def _get(url, params=None, headers=None, retries=4):
    for attempt in range(retries + 1):
        try:
            r = SESSION.get(url, params=params, headers=headers, timeout=120)
            r.raise_for_status()
            return r
        except requests.RequestException:
            if attempt == retries:
                raise
            time.sleep(2 ** (attempt + 1))


def _save(entries, rel_path, response, kind, **extra):
    path = config.BRONZE_DIR / rel_path
    path.parent.mkdir(parents=True, exist_ok=True)
    body = response.content
    path.write_bytes(body)
    entries.append({
        "path": rel_path,
        "kind": kind,
        "source_url": response.url,
        "sha256": hashlib.sha256(body).hexdigest(),
        "bytes": len(body),
        "retrieved_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        **extra,
    })
    return body


def download_fsa(entries):
    r = _get(config.FSA_AUTHORITIES_API,
             headers={"x-api-version": "2", "Accept": "application/json"})
    _save(entries, "fsa/authorities.json", r, "fsa_authorities")
    postcodes = set()
    for code in config.AUTHORITIES:
        r = _get(config.FSA_FILE_URL.format(code=code))
        body = _save(entries, f"fsa/FHRS{code}en-GB.xml", r, "fsa_establishments", la_code=code)
        postcodes.update(re.findall(rb"<PostCode>([^<]*)</PostCode>", body))
    return postcodes


def normalised_postcodes(raw_postcodes):
    """Postcodes from the FSA files in ONSPD's PCDS form ("TF1 5AB"). Only used to
    decide which ONSPD rows to download; the real validation happens in SQL."""
    out = set()
    for raw in raw_postcodes:
        pc = re.sub(r"\s+", "", raw.decode("utf-8", "replace")).upper()
        m = re.fullmatch(r"([A-Z]{1,2}[0-9][A-Z0-9]?)([0-9][A-Z]{2})", pc)
        if m:
            out.add(f"{m.group(1)} {m.group(2)}")
    return sorted(out)


def download_boundaries(entries):
    xmin, ymin, xmax, ymax = STUDY_BBOX
    params = {
        "where": "1=1",
        "geometry": f"{xmin},{ymin},{xmax},{ymax}",
        "geometryType": "esriGeometryEnvelope",
        "inSR": 4326,
        "spatialRel": "esriSpatialRelIntersects",
        "outFields": "LAD24CD,LAD24NM",
        "outSR": 4326,
        "f": "geojson",
    }
    r = _get(config.ONS_LAD_URL, params=params)
    _save(entries, "ons/lad_dec2024_bfc.geojson", r, "ons_lad_boundaries")


def download_onspd(entries, postcodes, batch_size=500):
    """The ONSPD service takes ~30 s per request whatever the filter, so ask for exact
    postcodes in large batches (POST, to keep the IN list out of the URL)."""
    for i in range(0, len(postcodes), batch_size):
        batch = postcodes[i:i + batch_size]
        in_list = ",".join(f"'{pc}'" for pc in batch)
        params = {
            "where": f"PCDS IN ({in_list})",
            "outFields": config.ONSPD_FIELDS,
            "returnGeometry": "false",
            "resultRecordCount": 2000,
            "f": "json",
        }
        for attempt in range(5):
            try:
                r = SESSION.post(config.ONSPD_URL, data=params, timeout=300)
                r.raise_for_status()
                data = r.json()
                if "error" in data:
                    raise RuntimeError(f"ONSPD query failed: {data['error']}")
                break
            except (requests.RequestException, RuntimeError):
                if attempt == 4:
                    raise
                time.sleep(2 ** (attempt + 1))
        if data.get("exceededTransferLimit"):
            raise RuntimeError("ONSPD batch truncated; lower batch_size")
        n = i // batch_size
        _save(entries, f"ons/onspd/batch_{n:03d}.json", r, "onspd_batch",
              requested_postcodes=len(batch), returned_rows=len(data["features"]),
              request_where=f"PCDS IN (<{len(batch)} postcodes from the FSA files>)")
        print(f"  ONSPD batch {n}: {len(batch)} requested, {len(data['features'])} returned")


def main():
    config.BRONZE_DIR.mkdir(parents=True, exist_ok=True)
    entries = []
    raw_postcodes = download_fsa(entries)
    download_boundaries(entries)
    postcodes = normalised_postcodes(raw_postcodes)
    print(f"Downloading ONSPD rows for {len(postcodes)} distinct postcodes")
    download_onspd(entries, postcodes)
    manifest = {
        "created_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "files": entries,
    }
    config.MANIFEST.write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Wrote {len(entries)} files; manifest at {config.MANIFEST.relative_to(config.ROOT)}")


if __name__ == "__main__":
    main()
