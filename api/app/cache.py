"""Redis cache for the dashboard summary.

If Redis fails, requests still work: reads fall back to PostgreSQL.
With CACHE_ENABLED=false, every function here does nothing.
"""
import json
import logging

import redis
from flask import current_app

log = logging.getLogger(__name__)

SUMMARY_PREFIX = "summary:"


def init_app(app):
    app.extensions["redis"] = redis.Redis.from_url(
        app.config["REDIS_URL"], socket_timeout=1, socket_connect_timeout=1
    )


def client():
    return current_app.extensions["redis"]


def enabled():
    return current_app.config["CACHE_ENABLED"]


def get_json(key):
    if not enabled():
        return None
    try:
        raw = client().get(key)
    except redis.RedisError as exc:
        log.warning("cache read failed for %s: %s", key, exc)
        return None
    return json.loads(raw) if raw is not None else None


def set_json(key, value):
    if not enabled():
        return
    try:
        client().setex(key, current_app.config["CACHE_TTL_SECONDS"], json.dumps(value))
    except redis.RedisError as exc:
        log.warning("cache write failed for %s: %s", key, exc)


def invalidate_summaries():
    """Delete all cached summaries. Called after every add, edit or delete."""
    if not enabled():
        return
    try:
        keys = list(client().scan_iter(match=SUMMARY_PREFIX + "*", count=100))
        if keys:
            client().delete(*keys)
    except redis.RedisError as exc:
        log.warning("cache invalidation failed: %s", exc)
