"""linkflare: a small URL shortener used as the workload for the platform.

Postgres is the source of truth, Redis is a read-through cache. All configuration comes from
environment variables. Graceful shutdown: the pod has a preStop sleep so Service endpoints are updated before SIGTERM,
then uvicorn finishes in-flight requests. The app exposes liveness and readiness separately: liveness only says
"the process is up", readiness says "Postgres is reachable", so a database outage removes
pods from the Service instead of restarting them.
"""
from __future__ import annotations

import logging
import os
import secrets
import string
import time
from contextlib import asynccontextmanager

import psycopg
import redis
from fastapi import FastAPI, HTTPException, Response
from fastapi.responses import RedirectResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from pydantic import BaseModel, HttpUrl
from psycopg_pool import ConnectionPool

log = logging.getLogger("linkflare")
logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO"), format='{"level":"%(levelname)s","msg":"%(message)s"}')

DATABASE_URL = os.getenv("DATABASE_URL", "postgresql://linkflare:linkflare@localhost:5432/linkflare")
REDIS_URL = os.getenv("REDIS_URL", "redis://localhost:6379/0")
CACHE_TTL = int(os.getenv("CACHE_TTL_SECONDS", "300"))
ALPHABET = string.ascii_letters + string.digits

REQUESTS = Counter("linkflare_http_requests_total", "HTTP requests", ["route", "status"])
LATENCY = Histogram("linkflare_http_request_duration_seconds", "HTTP latency", ["route"],
                    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5))
CACHE = Counter("linkflare_cache_total", "Cache lookups", ["result"])

SCHEMA = """
CREATE TABLE IF NOT EXISTS links (
  code TEXT PRIMARY KEY,
  url TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  hits BIGINT NOT NULL DEFAULT 0
)
"""

state: dict = {"pool": None, "cache": None, "schema_ready": False}


def ensure_schema() -> None:
    """Create the table once the database answers. Safe to call from several replicas at once."""
    if state["schema_ready"]:
        return
    with state["pool"].connection(timeout=2) as conn:
        conn.execute("SELECT pg_advisory_xact_lock(727001)")  # serialise concurrent first starts
        conn.execute(SCHEMA)
    state["schema_ready"] = True


@asynccontextmanager
async def lifespan(_: FastAPI):
    # open(wait=False): the pool keeps retrying in the background. (open(wait=True) closes the pool when the
    # wait times out, which would leave a pod that started before its database permanently broken.)
    state["pool"] = ConnectionPool(DATABASE_URL, min_size=1, max_size=int(os.getenv("DB_POOL_MAX", "5")),
                                   open=False, timeout=3)
    state["pool"].open(wait=False)
    try:
        ensure_schema()
    except Exception as exc:  # the pod still starts; /readyz keeps trying and reports the problem
        log.warning("database not ready at startup, will retry from /readyz: %s", type(exc).__name__)
    state["cache"] = redis.Redis.from_url(REDIS_URL, socket_timeout=0.5, socket_connect_timeout=0.5)
    yield
    state["pool"].close()


app = FastAPI(title="linkflare", lifespan=lifespan)


class NewLink(BaseModel):
    url: HttpUrl


@app.middleware("http")
async def metrics_mw(request, call_next):
    start = time.perf_counter()
    response = await call_next(request)
    route = request.scope.get("route")
    path = route.path if route else "unmatched"
    LATENCY.labels(path).observe(time.perf_counter() - start)
    REQUESTS.labels(path, str(response.status_code)).inc()
    return response


@app.get("/healthz")
def healthz():
    return {"status": "alive"}


@app.get("/readyz")
def readyz():
    try:
        ensure_schema()
        with state["pool"].connection(timeout=2) as conn:
            conn.execute("SELECT 1")
    except Exception as exc:
        raise HTTPException(503, f"database unavailable: {type(exc).__name__}")
    return {"status": "ready"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.post("/api/links", status_code=201)
def create(link: NewLink):
    url = str(link.url)
    for _ in range(5):
        code = "".join(secrets.choice(ALPHABET) for _ in range(7))
        with state["pool"].connection() as conn:
            row = conn.execute("INSERT INTO links(code, url) VALUES (%s, %s) ON CONFLICT DO NOTHING RETURNING code",
                               (code, url)).fetchone()
        if row:
            return {"code": code, "url": url}
    raise HTTPException(500, "could not allocate a code")


@app.get("/{code}", name="redirect")
def follow(code: str):
    cache = state["cache"]
    try:
        cached = cache.get(f"link:{code}")
    except redis.RedisError:
        cached = None  # the cache is optional: a Redis outage must not take redirects down
    if cached:
        CACHE.labels("hit").inc()
        return RedirectResponse(cached.decode(), status_code=302)
    CACHE.labels("miss").inc()
    with state["pool"].connection() as conn:
        row = conn.execute("UPDATE links SET hits = hits + 1 WHERE code = %s RETURNING url", (code,)).fetchone()
    if not row:
        raise HTTPException(404, "unknown code")
    try:
        cache.setex(f"link:{code}", CACHE_TTL, row[0])
    except redis.RedisError:
        pass
    return RedirectResponse(row[0], status_code=302)
