"""Unit tests with the database and cache faked out; the real stack is exercised by `make test-e2e`."""
import fakeredis
import pytest
from fastapi.testclient import TestClient

from linkflare import main


class FakeCursor:
    def __init__(self, row):
        self._row = row

    def fetchone(self):
        return self._row


class FakeConn:
    def __init__(self, store):
        self.store = store

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def execute(self, sql, params=()):
        if sql.startswith("INSERT"):
            code, url = params
            if code in self.store:
                return FakeCursor(None)
            self.store[code] = url
            return FakeCursor((code,))
        if sql.startswith("UPDATE"):
            url = self.store.get(params[0])
            return FakeCursor((url,) if url else None)
        return FakeCursor((1,))


class FakePool:
    def __init__(self):
        self.store = {}
        self.down = False

    def connection(self, timeout=None):
        if self.down:
            raise RuntimeError("db down")
        return FakeConn(self.store)

    def close(self):
        pass


@pytest.fixture
def client(monkeypatch):
    pool = FakePool()
    monkeypatch.setattr(main, "ConnectionPool", lambda *a, **k: type("P", (FakePool,), {"open": lambda s, **kw: None,
                                                                                         "connection": pool.connection,
                                                                                         "close": lambda s: None,
                                                                                         "store": pool.store})())
    monkeypatch.setattr(main.redis.Redis, "from_url", staticmethod(lambda *a, **k: fakeredis.FakeRedis()))
    with TestClient(main.app, follow_redirects=False) as c:
        c.pool = pool
        yield c


def test_liveness_is_independent_of_database(client):
    client.pool.down = True
    assert client.get("/healthz").status_code == 200


def test_readiness_follows_database(client):
    assert client.get("/readyz").status_code == 200
    client.pool.down = True
    assert client.get("/readyz").status_code == 503


def test_create_and_redirect(client):
    r = client.post("/api/links", json={"url": "https://example.org/a"})
    assert r.status_code == 201
    code = r.json()["code"]
    assert len(code) == 7
    first = client.get(f"/{code}")
    assert first.status_code == 302 and first.headers["location"] == "https://example.org/a"
    second = client.get(f"/{code}")  # served from the cache
    assert second.headers["location"] == "https://example.org/a"


def test_pod_started_before_database_recovers(client):
    """The pool must survive a database that was down at startup; readiness flips to 200 once it answers."""
    main.state["schema_ready"] = False
    client.pool.down = True
    assert client.get("/readyz").status_code == 503
    client.pool.down = False
    assert client.get("/readyz").status_code == 200
    assert main.state["schema_ready"] is True


def test_unknown_code_is_404(client):
    assert client.get("/nope123").status_code == 404


def test_rejects_invalid_url(client):
    assert client.post("/api/links", json={"url": "not a url"}).status_code == 422


def test_metrics_exposed(client):
    client.get("/healthz")
    body = client.get("/metrics").text
    assert "linkflare_http_requests_total" in body
