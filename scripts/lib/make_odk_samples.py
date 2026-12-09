#!/usr/bin/env python3
"""Write the ODK submission fixture the mock ODK Central serves.

The submissions carry real geography, read from the extension's master-data
database, so the records the connector pushes resolve against whatever country
pack is loaded. Hard-coding Ethiopian or Ugandan place names in a fixture would
make the sample pipeline fail the moment someone loads a different pack.

Geography arrives in the submission as plain names (region / district / ward /
village). The incoming Jinja template in the extension turns those into the
master-data ids by slugging and joining them, byte-identically to
``load_geo_data.py``, so the two sides cannot drift.

If a fixture already exists at the output path and --force is not given, it is
left alone: it is a dev's editable sample, not generated state.

Usage:
    make_odk_samples.py --out FILE --form-id vsss_registration_v1 \
        --md-dsn postgresql://... [--count 3] [--force]
"""

from __future__ import annotations

import argparse
import json
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

try:
    import psycopg2
except ImportError:  # pragma: no cover - resolved by the caller's venv
    psycopg2 = None

# Lowest-to-highest geo level ids as load_geo_data.py creates them.
LEVEL_ORDER = ["l0", "l1", "l2", "l3", "l4"]

FALLBACK_CHAINS = [
    ["Uganda", "Northern", "Apac", "Akokoro", "Abalokweri"],
    ["Uganda", "Central", "Mpigi", "Kammengo", "Bulugga"],
    ["Uganda", "Western", "Hoima", "Buhimba", "Kabaale"],
]


def read_geo_chains(dsn: str, count: int) -> list[list[str]]:
    """Return `count` root-to-leaf chains of geo names from master-data."""
    if psycopg2 is None:
        return []
    chains: list[list[str]] = []
    try:
        with psycopg2.connect(dsn) as conn, conn.cursor() as cur:
            cur.execute(
                """
                SELECT level_value_id
                FROM g2p_geo_level_values
                WHERE level_id = %s
                ORDER BY level_value_id
                LIMIT %s
                """,
                (LEVEL_ORDER[-1], count),
            )
            leaf_ids = [row[0] for row in cur.fetchall()]
            for leaf_id in leaf_ids:
                cur.execute(
                    """
                    SELECT level_id, level_value_mnemonic
                    FROM g2p_geo_level_values
                    WHERE level_value_id = ANY(%s)
                    """,
                    ([_ancestor_id(leaf_id, depth) for depth in range(len(LEVEL_ORDER))],),
                )
                by_level = dict(cur.fetchall())
                chain = [by_level.get(level) for level in LEVEL_ORDER]
                if all(chain):
                    chains.append([str(name) for name in chain])
    except Exception as exc:  # noqa: BLE001 - a missing DB must not be fatal
        print(f"[odk-samples] Could not read geo from master-data: {exc}", file=sys.stderr)
        return []
    return chains


def _ancestor_id(leaf_id: str, depth: int) -> str:
    """The slug-path id of the ancestor `depth` levels below the root."""
    return "/".join(leaf_id.split("/")[: depth + 1])


def build_submissions(form_id: str, chains: list[list[str]]) -> list[dict]:
    """One individual submission per geo chain, in ODK Central's OData shape.

    The group names (individual_demographics, location_contact, ...) are the
    ODK form's groups; the extension's incoming template is what maps them onto
    register sections, so renaming a group here means editing that template too.
    """
    now = datetime.now(timezone.utc)
    people = [
        {
            "full_name": "Akello Grace",
            "gender": "female",
            "birth_date": "1986-04-12",
            "marital_status": "married",
            "phone": "+256700000101",
            "is_head": "yes",
            "relationship": "self",
            "livelihood": "crop_farming",
            "education": "primary",
            "disability": [{"disability_domains": "seeing", "disability_severity": "some"}],
        },
        {
            "full_name": "Okello Samuel",
            "gender": "male",
            "birth_date": "1979-11-02",
            "marital_status": "married",
            "phone": "+256700000102",
            "is_head": "yes",
            "relationship": "self",
            "livelihood": "livestock",
            "education": "secondary",
            "disability": [],
        },
        {
            "full_name": "Nabirye Esther",
            "gender": "female",
            "birth_date": "1994-07-21",
            "marital_status": "single",
            "phone": "+256700000103",
            "is_head": "no",
            "relationship": "daughter",
            "livelihood": "petty_trade",
            "education": "tertiary",
            "disability": [],
        },
    ]

    submissions: list[dict] = []
    for index, chain in enumerate(chains):
        person = people[index % len(people)]
        country, region, district, ward, village = chain
        stamp = (now - timedelta(minutes=5 * (len(chains) - index))).isoformat()
        submissions.append(
            {
                "__id": f"uuid:{form_id}-{index + 1:04d}",
                "__system": {
                    "submissionDate": stamp,
                    "updatedAt": stamp,
                    "submitterId": "1",
                    "reviewState": None,
                },
                "registration_type": "individual",
                "individual_demographics": {
                    "individual_full_name": person["full_name"],
                    "individual_gender": person["gender"],
                    "individual_date_of_birth": person["birth_date"],
                    "individual_marital_status": person["marital_status"],
                    "individual_citizenship": "citizen",
                },
                "contact_details": {
                    "primary_phone": person["phone"],
                    "preferred_contact_method": "call",
                },
                "location_contact": {
                    "country_name": country,
                    "region_name": region,
                    "district_name": district,
                    "ward_name": ward,
                    "village_name": village,
                    "gps_location": {
                        "type": "Point",
                        "coordinates": [32.58 + index * 0.01, 0.34 + index * 0.01],
                        "properties": {"accuracy": 8},
                    },
                },
                "household_relationship": {
                    "is_individual_head": person["is_head"],
                    "relationship_to_head": person["relationship"],
                    "residency_status": "usual",
                    "dependency_indicator": "no",
                },
                "vulnerability_inclusion": {
                    "orphanhood_flag": "no",
                    "chronic_illness_flag": "no",
                    "plw_status": "no",
                },
                "livelihoods_income": {
                    "primary_livelihood": person["livelihood"],
                    "employment_status": "self_employed",
                    "educational_status": person["education"],
                    "mobile_phone_type": "basic",
                },
                "disability_details": {"disability_repeat": person["disability"]},
            }
        )

    # One household submission, on the first geo chain. The same form feeds
    # both registers: the semantic patterns and the connector both split on
    # registration_type, so this record lands on the Household Intake Form via
    # vsss_odk_household.json.j2 while the ones above go to the Individual one.
    if chains:
        country, region, district, ward, village = chains[0]
        stamp = now.isoformat()
        submissions.append(
            {
                "__id": f"uuid:{form_id}-hh01",
                "__system": {
                    "submissionDate": stamp,
                    "updatedAt": stamp,
                    "submitterId": "1",
                    "reviewState": None,
                },
                "registration_type": "household",
                "household_details": {
                    "household_head_name": people[0]["full_name"],
                    "headship_type": "female_headed",
                    "household_size_total": 6,
                    "household_size_adults": 2,
                    "household_size_children_u5": 1,
                    "household_size_school_age": 2,
                    "household_size_elderly": 1,
                    "elderly_member_present": "yes",
                },
                "contact_details": {"primary_phone": people[0]["phone"]},
                "location_contact": {
                    "country_name": country,
                    "region_name": region,
                    "district_name": district,
                    "ward_name": ward,
                    "village_name": village,
                    "gps_location": {
                        "type": "Point",
                        "coordinates": [32.58, 0.34],
                        "properties": {"accuracy": 8},
                    },
                },
                "housing_services": {
                    "dwelling_type": "semi_permanent",
                    "roof_material": "iron_sheets",
                    "wall_material": "mud_and_poles",
                    "floor_material": "earth",
                    "tenure_status": "owned",
                    "water_source_type": "borehole",
                    "water_distance_minutes": 25,
                    "sanitation_type": "pit_latrine",
                    "lighting_source": "solar",
                    "cooking_fuel_type": "firewood",
                    "rooms_count": 2,
                    # ODK sends select_multiple as one space-separated string.
                    "household_assets_list": "radio bicycle",
                },
                "shocks": {
                    "shock_details": [
                        {"shock_type": "drought", "shock_date": "2026-03-01", "shock_severity": "moderate"}
                    ]
                },
            }
        )
    return submissions


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--form-id", required=True)
    parser.add_argument("--md-dsn", default="")
    parser.add_argument("--count", type=int, default=3)
    parser.add_argument("--force", action="store_true")
    args = parser.parse_args()

    if args.out.is_file() and not args.force:
        print(f"[odk-samples] Keeping the existing fixture at {args.out}")
        return

    chains = read_geo_chains(args.md_dsn, args.count) if args.md_dsn else []
    if not chains:
        print(
            "[odk-samples] No geo rows in master-data — falling back to placeholder "
            "names. Load geo data for the records to resolve to real places.",
            file=sys.stderr,
        )
        chains = FALLBACK_CHAINS[: args.count]

    submissions = build_submissions(args.form_id, chains)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(
        json.dumps(
            {
                "_comment": (
                    "Sample ODK Central submissions served by "
                    "scripts/lib/odk_mock_central.py. Edit freely; regenerate "
                    "with --force. Geography is carried as names and resolved "
                    "to master-data ids by the extension's incoming template."
                ),
                "form_id": args.form_id,
                "submissions": submissions,
            },
            indent=2,
        )
        + "\n"
    )
    print(f"[odk-samples] Wrote {len(submissions)} submission(s) to {args.out}")
    for chain in chains:
        print(f"[odk-samples]   geo: {' / '.join(chain)}")


if __name__ == "__main__":
    main()
