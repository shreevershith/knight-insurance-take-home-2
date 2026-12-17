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


def test_open_conflict_counts_are_per_submission_and_only_for_the_page():
    """Conflicts on submissions inside one page and outside it: the page shows each of its submissions' OPEN count
    (RESOLVED ones don't count) and nothing for submissions that are on other pages."""
    import re
    from app.db import Conflict
    ids = _seed(INDEX_PAGE_SIZE + 10)            # the newest 50 are page 1, the 10 older ones start page 2 (or later)
    newest, older = ids[::-1][:INDEX_PAGE_SIZE], ids[::-1][INDEX_PAGE_SIZE:]
    a, b, c, d = newest[0], newest[5], newest[10], newest[20]
    e = older[0]

    def conflict(sub_id, status):
        return Conflict(submission_id=sub_id, kind="CONFLICT", entity_key="applicant", field_name="phone", status=status)
    with SessionLocal() as db:
        db.add_all([conflict(a, "OPEN"), conflict(a, "OPEN"), conflict(a, "RESOLVED"),   # a: 2 open (+1 resolved)
                    conflict(b, "OPEN"),                                                  # b: 1 open
                    conflict(c, "RESOLVED"),                                              # c: none open
                    conflict(e, "OPEN"), conflict(e, "OPEN"), conflict(e, "OPEN")])       # e: 3 open, on another page
        db.commit()

    def counts(html):
        out = {}
        for item in html.split("<li")[1:]:
            m = re.search(r'href="/submissions/(\d+)"', item)
            if m:
                n = re.search(r"(\d+) open conflict", item)
                out[int(m.group(1))] = int(n.group(1)) if n else 0
        return out

    client = TestClient(app)
    page1 = counts(client.get("/").text)
    assert set(newest) <= set(page1) and e not in page1
    assert {i: n for i, n in page1.items() if n} == {a: 2, b: 1}
    assert page1[c] == 0 and page1[d] == 0
    page2 = counts(client.get("/?page=2").text)
    assert page2[e] == 3 and {i: n for i, n in page2.items() if n} == {e: 3}
    assert "1 open conflict</span>" in client.get("/").text and "2 open conflicts</span>" in client.get("/").text
    assert "3 open conflicts</span>" in client.get("/?page=2").text


def test_conflict_query_is_limited_to_the_ids_on_the_page():
    """Conflicts exist off the page with different counts than on it. Checks what the route shows AND what it asks the
    database: the conflict statement must carry exactly the page's ids. (The shown counts alone cannot tell a query that
    ignores the page's ids from one that uses them, so the executed statement is inspected too.)"""
    import re
    from sqlalchemy import event
    from app.db import Conflict, engine
    ids = _seed(INDEX_PAGE_SIZE + 10)
    newest, older = ids[::-1][:INDEX_PAGE_SIZE], ids[::-1][INDEX_PAGE_SIZE:]
    on_page, off_page = newest[3], older[2]
    with SessionLocal() as db:
        db.add_all([Conflict(submission_id=on_page, kind="CONFLICT", entity_key="applicant", field_name="phone", status="OPEN")
                    for _ in range(2)]
                   + [Conflict(submission_id=off_page, kind="CONFLICT", entity_key="applicant", field_name="phone", status="OPEN")
                      for _ in range(5)])
        db.commit()
        page_ids = sorted(i for (i,) in db.query(Submission.id).order_by(Submission.id.desc()).limit(INDEX_PAGE_SIZE))

    seen = []

    def spy(conn, cursor, statement, parameters, context, executemany):
        if re.search(r'FROM "?conflict"?\b', statement):   # the dialect may quote the table name
            seen.append((statement, parameters))
    event.listen(engine, "before_cursor_execute", spy)
    try:
        html = TestClient(app).get("/").text
    finally:
        event.remove(engine, "before_cursor_execute", spy)

    li = {int(m.group(1)): chunk for chunk in html.split("<li")[1:]
          if (m := re.search(r'href="/submissions/(\d+)"', chunk))}
    assert "2 open conflicts" in li[on_page] and off_page not in li
    assert "5 open conflicts" not in html
    assert len(seen) == 1, "expected exactly one conflict statement"
    statement, parameters = seen[0]
    assert " IN (" in statement, "the conflict query is not filtered by submission ids"
    assert sorted(p for p in parameters if isinstance(p, int)) == page_ids
