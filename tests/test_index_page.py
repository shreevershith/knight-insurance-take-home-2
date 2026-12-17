"""The index page shows one page of submissions and looks up company names only for them."""
import math

from fastapi.testclient import TestClient

from app.db import Field, SessionLocal, Submission, init_db
from app.web.main import INDEX_PAGE_SIZE, app


def _seed(n):
    init_db()
    with SessionLocal() as db:
        subs = [Submission(subject=f"s{i}", sender="a@b.test") for i in range(n)]
        db.add_all(subs)
        db.flush()
        db.add_all(Field(submission_id=s.id, entity_type="applicant", entity_key="applicant", name="business_name",
                         value=f"Company {s.id}", method="llm_text", status="OK") for s in subs)
        # a superseded name must not be shown
        db.add(Field(submission_id=subs[-1].id, entity_type="applicant", entity_key="applicant", name="business_name",
                     value="Old name", method="llm_text", status="SUPERSEDED"))
        db.commit()
        return [s.id for s in subs]


def test_index_is_paginated_and_names_only_for_the_page():
    ids = _seed(INDEX_PAGE_SIZE * 2 + 20)
    with SessionLocal() as db:
        total = db.query(Submission).count()
    pages = math.ceil(total / INDEX_PAGE_SIZE)
    client = TestClient(app)

    first = client.get("/").text
    assert first.count('class="nm"') == INDEX_PAGE_SIZE
    assert f"{total} received" in first and f"page 1 of {pages}" in first
    assert f">Company {max(ids)}<" in first and "Old name" not in first
    assert f">Company {min(ids)}<" not in first         # an older submission is on a later page
    assert "/?page=2" in first and "Newer" not in first

    last = client.get(f"/?page={pages}").text
    assert last.count('class="nm"') == total - (pages - 1) * INDEX_PAGE_SIZE
    assert "Older" not in last and "Newer" in last
    # out-of-range page numbers land on the nearest real page
    assert client.get("/?page=0").text.count('class="nm"') == INDEX_PAGE_SIZE
    assert client.get("/?page=99999").text.count('class="nm"') == last.count('class="nm"')


def test_walking_every_page_shows_each_submission_exactly_once():
    """Submissions with identical sort-relevant values (same received_at, sender, subject, status): the order must still
    be deterministic, so no submission repeats across pages and none is skipped. The page query orders by the primary
    key (unique), which is the tie-breaker."""
    import re
    from datetime import datetime, timezone
    init_db()
    same = datetime(2026, 1, 1, tzinfo=timezone.utc)
    with SessionLocal() as db:
        subs = [Submission(subject="same", sender="same@b.test", status="DONE", received_at=same)
                for _ in range(INDEX_PAGE_SIZE * 3 + 17)]
        db.add_all(subs)
        db.commit()
        everyone = [i for (i,) in db.query(Submission.id)]
    client = TestClient(app)
    pages = math.ceil(len(everyone) / INDEX_PAGE_SIZE)
    seen = []
    for p in range(1, pages + 1):
        seen += [int(i) for i in re.findall(r'class="nm" href="/submissions/(\d+)"', client.get(f"/?page={p}").text)]
    assert len(seen) == len(set(seen)), "a submission appeared on two pages"
    assert sorted(seen) == sorted(everyone), "a submission was missing from every page"
    assert seen == sorted(everyone, reverse=True)
