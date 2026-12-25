"""Deterministic SYNTHETIC commercial-auto submissions.

No real client submissions, ever. The corpus is generated from fixed tables
with no randomness, so chunk ids, gold passages, and expected facts in the
frozen eval set stay stable across runs and machines. That stability is what
makes the eval set usable as a regression gate.

Each submission has three pages, mirroring the pipeline's page-level evidence
model (app/db.py: Page.text with document and page number, Field rows with
evidence excerpts, RuleResult rows with string rule ids):

  page 1  applicant   business, garaging address, years in business
  page 2  vehicle     vehicle, VIN, coverage requested, radius of operation
  page 3  rules       decision rules applied, outcomes, human review note
"""
from __future__ import annotations

import argparse
import json

BUSINESSES = [
    ("Acme Delivery LLC", "Dallas, TX", 6),
    ("Bluebonnet Freight Co", "Fort Worth, TX", 11),
    ("Lone Star Courier Inc", "Plano, TX", 4),
    ("Trinity Logistics Group", "Irving, TX", 9),
    ("Mesquite Transport LLC", "Arlington, TX", 3),
    ("Pecan Valley Hauling", "Denton, TX", 14),
    ("Red River Moving Co", "Sherman, TX", 8),
    ("Caprock Courier Services", "Lubbock, TX", 5),
    ("Alamo City Delivery", "San Antonio, TX", 12),
    ("Bayou Freight Partners", "Houston, TX", 7),
]
VEHICLES = [
    ("2021 Ford Transit", "1FTBW2XM5MKA12345"),
    ("2022 Ram ProMaster", "3C6TRVJG2NE456789"),
    ("2020 Chevrolet Express", "1GCWGAFP5L1123456"),
    ("2023 Ford E-Transit", "1FTBW9CK5PKA98765"),
    ("2019 Nissan NV200", "3N6CM0KN8KK765432"),
    ("2024 Mercedes Sprinter", "W1Y4EBHY8RT135790"),
    ("2018 Ford Transit Connect", "NM0LS7E78J1246801"),
    ("2022 Chevrolet Silverado", "3GCUYDED8NG246813"),
]
COVERAGES = [
    "liability $1M",
    "collision $1,000 deductible",
    "comprehensive $500 deductible",
    "uninsured motorist",
    "cargo $100,000 limit",
]
RADIUS = ["local 50 miles", "regional 200 miles", "long haul 500 miles"]
# (rule id, title, outcome cycle) - string ids, matching RuleResult.rule_id
RULES = [
    ("G-07", "garaging state", ["PASS", "PASS", "REFER"]),
    ("G-17", "vehicle age", ["PASS", "REFER", "PASS"]),
    ("G-23", "coverage limit", ["PASS", "PASS", "DECLINE"]),
    ("G-31", "radius of operation", ["REFER", "PASS", "PASS"]),
]
CORPUS_SIZE = 40


def make_submission(i: int) -> dict:
    """Submission i, 1-based. Deterministic rotation over the fixed tables."""
    business, garaging, years = BUSINESSES[(i - 1) % len(BUSINESSES)]
    vehicle, vin = VEHICLES[(i * 3 - 1) % len(VEHICLES)]
    coverage = COVERAGES[(i * 2 - 1) % len(COVERAGES)]
    radius = RADIUS[(i - 1) % len(RADIUS)]
    sid = f"SYN-{i:04d}"
    rule_lines = []
    rule_ids = []
    for j, (rule_id, title, outcomes) in enumerate(RULES):
        outcome = outcomes[(i + j) % len(outcomes)]
        rule_ids.append(rule_id)
        rule_lines.append(f"Rule {rule_id} ({title}): {outcome}.")
    return {
        "submission_id": sid,
        "business": business,
        "garaging_address": garaging,
        "years_in_business": years,
        "vehicle": vehicle,
        "vin": vin,
        "coverage": coverage,
        "radius": radius,
        "rule_ids": rule_ids,
        "pages": [
            {
                "page": 1,
                "section": "applicant",
                "text": (
                    f"Submission {sid} for {business}. "
                    f"Garaging address: {garaging}. "
                    f"Years in business: {years}."
                ),
            },
            {
                "page": 2,
                "section": "vehicle",
                "text": (
                    f"Vehicle: {vehicle}, VIN {vin}. "
                    f"Coverage requested: {coverage}. "
                    f"Radius of operation: {radius}."
                ),
            },
            {
                "page": 3,
                "section": "rules",
                "text": (
                    "Decision rules applied. " + " ".join(rule_lines)
                    + " Human review checkpointed before any decision is sent."
                ),
            },
        ],
    }


def make_corpus(count: int = CORPUS_SIZE) -> list[dict]:
    return [make_submission(i) for i in range(1, count + 1)]


def chunk_id(submission_id: str, page: int, section: str) -> str:
    return f"{submission_id}:p{page}:{section}"


def make_chunks(count: int = CORPUS_SIZE) -> list[dict]:
    """One chunk per page. Page-level evidence is carried through at chunk
    time, because the pipeline already keeps page-level evidence and losing
    the page reference would make citations unverifiable."""
    chunks = []
    for sub in make_corpus(count):
        for page in sub["pages"]:
            chunks.append(
                {
                    "id": chunk_id(sub["submission_id"], page["page"], page["section"]),
                    "submission_id": sub["submission_id"],
                    "page": page["page"],
                    "section": page["section"],
                    "rule_ids": sub["rule_ids"] if page["section"] == "rules" else [],
                    "chunk_text": page["text"],
                    # Metadata-aware indexing: vehicle and rules page text
                    # does not repeat the submission id, so indexing page
                    # text alone makes id questions retrieve the applicant
                    # page. Search text carries the metadata; chunk_text
                    # stays the exact cited passage.
                    "search_text": (
                        f"Submission {sub['submission_id']} "
                        f"{page['section']} page {page['page']}. "
                        + page["text"]
                    ),
                }
            )
    return chunks


def main() -> None:
    parser = argparse.ArgumentParser(description="Print the synthetic corpus")
    parser.add_argument("--count", type=int, default=CORPUS_SIZE)
    parser.add_argument("--chunks", action="store_true", help="print chunks as JSON")
    args = parser.parse_args()
    if args.chunks:
        print(json.dumps(make_chunks(args.count), indent=2))
        return
    for sub in make_corpus(args.count):
        print(f"{sub['submission_id']}: {sub['business']} - {sub['vehicle']}")


if __name__ == "__main__":
    main()
