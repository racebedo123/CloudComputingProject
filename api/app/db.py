"""PostgreSQL connection pool.

Each Gunicorn worker creates its own pool on first use, because a pool
shared across forked processes breaks.
"""
import os
import threading

from flask import current_app
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

_lock = threading.Lock()


def init_app(app):
    app.extensions["db_pool"] = None


def get_pool():
    app = current_app._get_current_object()
    entry = app.extensions.get("db_pool")
    if entry is None or entry[0] != os.getpid():
        with _lock:
            entry = app.extensions.get("db_pool")
            if entry is None or entry[0] != os.getpid():
                pool = ConnectionPool(
                    app.config["DATABASE_URL"],
                    min_size=1,
                    max_size=app.config["DB_POOL_MAX"],
                    kwargs={"row_factory": dict_row},
                    open=True,
                )
                entry = (os.getpid(), pool)
                app.extensions["db_pool"] = entry
    return entry[1]


def close_pool(app):
    entry = app.extensions.get("db_pool")
    if entry is not None:
        entry[1].close()
        app.extensions["db_pool"] = None
