import logging
import os

from flask import Flask, jsonify, send_from_directory
from werkzeug.exceptions import HTTPException

from . import cache, db
from .routes import api


def _env_bool(name, default):
    return os.environ.get(name, default).strip().lower() in ("1", "true", "yes", "on")


def create_app(config=None):
    """Build the Flask app. All settings come from environment variables."""
    app = Flask(__name__, static_folder=None)
    app.config.update(
        # No default, because the URL contains the password.
        DATABASE_URL=os.environ.get("DATABASE_URL"),
        REDIS_URL=os.environ.get("REDIS_URL", "redis://127.0.0.1:6379/0"),
        CACHE_ENABLED=_env_bool("CACHE_ENABLED", "true"),
        CACHE_TTL_SECONDS=int(os.environ.get("CACHE_TTL_SECONDS", "300")),
        DB_POOL_MAX=int(os.environ.get("DB_POOL_MAX", "5")),
        # Dev only: serve the frontend from Flask. Nginx serves it everywhere else.
        FRONTEND_DIR=os.environ.get("FRONTEND_DIR"),
    )
    if config:
        app.config.update(config)
    if not app.config["DATABASE_URL"]:
        raise RuntimeError("DATABASE_URL is not set (for local runs, copy .env.example to .env)")

    logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO"))

    db.init_app(app)
    cache.init_app(app)
    app.register_blueprint(api, url_prefix="/api")

    @app.errorhandler(HTTPException)
    def http_error(err):
        if err.response is not None:  # abort() was given a ready-made response
            return err.response
        return jsonify(error=err.description), err.code

    if app.config["FRONTEND_DIR"]:
        frontend = os.path.abspath(app.config["FRONTEND_DIR"])

        @app.get("/")
        @app.get("/<path:path>")
        def frontend_files(path="index.html"):
            return send_from_directory(frontend, path)

    return app
