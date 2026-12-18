import re
from datetime import date
from decimal import Decimal, InvalidOperation

import psycopg
import redis
from flask import Blueprint, abort, jsonify, request

from . import cache
from .db import get_pool

api = Blueprint("api", __name__)

MONTH_RE = re.compile(r"^\d{4}-(0[1-9]|1[0-2])$")
MAX_NOTE_LENGTH = 500
MAX_AMOUNT = Decimal("99999999.99")  # NUMERIC(10, 2)

EXPENSE_SELECT = """
    SELECT e.id, e.amount, e.category_id, c.name AS category, e.spent_on, e.note
    FROM expenses e
    JOIN categories c ON c.id = e.category_id
"""


# ---------- helpers ----------

def _month_range(month):
    """'2026-03' -> (date(2026, 3, 1), date(2026, 4, 1))."""
    if not MONTH_RE.match(month):
        abort(400, description="month must look like YYYY-MM")
    year, mon = (int(p) for p in month.split("-"))
    start = date(year, mon, 1)
    end = date(year + 1, 1, 1) if mon == 12 else date(year, mon + 1, 1)
    return start, end


def _int_arg(name, default=None, minimum=None, maximum=None):
    raw = request.args.get(name)
    if raw in (None, ""):
        return default
    try:
        value = int(raw)
    except ValueError:
        abort(400, description=f"{name} must be an integer")
    if minimum is not None and value < minimum:
        abort(400, description=f"{name} must be at least {minimum}")
    if maximum is not None and value > maximum:
        abort(400, description=f"{name} must be at most {maximum}")
    return value


def _serialize(row):
    return {
        "id": row["id"],
        "amount": float(row["amount"]),
        "category_id": row["category_id"],
        "category": row["category"],
        "spent_on": row["spent_on"].isoformat(),
        "note": row["note"],
    }


def _parse_expense(payload):
    """Validate a create/update body and return clean values, or abort(400)."""
    if not isinstance(payload, dict):
        abort(400, description="request body must be a JSON object")

    errors = {}

    amount = None
    try:
        amount = Decimal(str(payload.get("amount")))
        if not amount.is_finite() or amount <= 0 or amount > MAX_AMOUNT:
            raise InvalidOperation
        if amount.as_tuple().exponent < -2:
            errors["amount"] = "amount can have at most 2 decimal places"
    except (InvalidOperation, ValueError):
        errors["amount"] = "amount must be a positive number"

    category_id = payload.get("category_id")
    if isinstance(category_id, bool) or not isinstance(category_id, int):
        errors["category_id"] = "category_id must be an integer"

    spent_on = None
    try:
        spent_on = date.fromisoformat(str(payload.get("spent_on")))
    except ValueError:
        errors["spent_on"] = "spent_on must be a date like YYYY-MM-DD"

    note = payload.get("note")
    if note is not None:
        if not isinstance(note, str):
            errors["note"] = "note must be a string"
        else:
            note = note.strip() or None
            if note and len(note) > MAX_NOTE_LENGTH:
                errors["note"] = f"note must be at most {MAX_NOTE_LENGTH} characters"

    if errors:
        response = jsonify(error="invalid expense", fields=errors)
        response.status_code = 400
        abort(response)

    return {"amount": amount, "category_id": category_id, "spent_on": spent_on, "note": note}


def _fetch_expense(conn, expense_id):
    return conn.execute(EXPENSE_SELECT + " WHERE e.id = %s", (expense_id,)).fetchone()


# ---------- health ----------

@api.get("/health")
def health():
    """200 when PostgreSQL and Redis are both reachable, otherwise 503."""
    status = {"database": "ok", "cache": "ok" if cache.enabled() else "disabled"}
    healthy = True
    try:
        with get_pool().connection(timeout=2) as conn:
            conn.execute("SELECT 1")
    except Exception:  # pool timeout, connection refused, etc.
        status["database"] = "down"
        healthy = False
    if cache.enabled():
        try:
            cache.client().ping()
        except redis.RedisError:
            status["cache"] = "down"
            healthy = False
    status["status"] = "ok" if healthy else "degraded"
    return jsonify(status), 200 if healthy else 503


# ---------- categories ----------

@api.get("/categories")
def list_categories():
    with get_pool().connection() as conn:
        rows = conn.execute("SELECT id, name FROM categories ORDER BY name").fetchall()
    return jsonify(rows)


# ---------- expenses ----------

@api.get("/expenses")
def list_expenses():
    clauses, params = [], []
    month = request.args.get("month")
    if month:
        start, end = _month_range(month)
        clauses.append("e.spent_on >= %s AND e.spent_on < %s")
        params += [start, end]
    category_id = _int_arg("category_id")
    if category_id is not None:
        clauses.append("e.category_id = %s")
        params.append(category_id)
    limit = _int_arg("limit", default=200, minimum=1, maximum=1000)
    offset = _int_arg("offset", default=0, minimum=0)

    where = (" WHERE " + " AND ".join(clauses)) if clauses else ""
    sql = EXPENSE_SELECT + where + " ORDER BY e.spent_on DESC, e.id DESC LIMIT %s OFFSET %s"
    with get_pool().connection() as conn:
        rows = conn.execute(sql, params + [limit, offset]).fetchall()
    return jsonify([_serialize(r) for r in rows])


@api.get("/expenses/<int:expense_id>")
def get_expense(expense_id):
    with get_pool().connection() as conn:
        row = _fetch_expense(conn, expense_id)
    if row is None:
        abort(404, description="expense not found")
    return jsonify(_serialize(row))


@api.post("/expenses")
def create_expense():
    data = _parse_expense(request.get_json(silent=True))
    try:
        with get_pool().connection() as conn:
            new_id = conn.execute(
                """INSERT INTO expenses (amount, category_id, spent_on, note)
                   VALUES (%(amount)s, %(category_id)s, %(spent_on)s, %(note)s)
                   RETURNING id""",
                data,
            ).fetchone()["id"]
            row = _fetch_expense(conn, new_id)
    except psycopg.errors.ForeignKeyViolation:
        abort(400, description="category_id does not exist")
    cache.invalidate_summaries()
    return jsonify(_serialize(row)), 201


@api.put("/expenses/<int:expense_id>")
def update_expense(expense_id):
    data = _parse_expense(request.get_json(silent=True))
    try:
        with get_pool().connection() as conn:
            updated = conn.execute(
                """UPDATE expenses
                   SET amount = %(amount)s, category_id = %(category_id)s,
                       spent_on = %(spent_on)s, note = %(note)s, updated_at = now()
                   WHERE id = %(id)s""",
                {**data, "id": expense_id},
            ).rowcount
            row = _fetch_expense(conn, expense_id) if updated else None
    except psycopg.errors.ForeignKeyViolation:
        abort(400, description="category_id does not exist")
    if row is None:
        abort(404, description="expense not found")
    cache.invalidate_summaries()
    return jsonify(_serialize(row))


@api.delete("/expenses/<int:expense_id>")
def delete_expense(expense_id):
    with get_pool().connection() as conn:
        deleted = conn.execute("DELETE FROM expenses WHERE id = %s", (expense_id,)).rowcount
    if not deleted:
        abort(404, description="expense not found")
    cache.invalidate_summaries()
    return "", 204


# ---------- dashboard summary (cached) ----------

def _build_summary(month):
    """Totals by category (for one month, or all time) and by month (last 12 months)."""
    if month:
        start, end = _month_range(month)
        join_filter, params = "AND e.spent_on >= %s AND e.spent_on < %s", [start, end]
    else:
        join_filter, params = "", []

    with get_pool().connection() as conn:
        by_category = conn.execute(
            f"""SELECT c.id, c.name, COALESCE(SUM(e.amount), 0) AS total, COUNT(e.id) AS count
                FROM categories c
                LEFT JOIN expenses e ON e.category_id = c.id {join_filter}
                GROUP BY c.id, c.name
                ORDER BY total DESC, c.name""",
            params,
        ).fetchall()
        by_month = conn.execute(
            """SELECT to_char(m, 'YYYY-MM') AS month,
                      COALESCE(SUM(e.amount), 0) AS total, COUNT(e.id) AS count
               FROM generate_series(
                        date_trunc('month', CURRENT_DATE) - interval '11 months',
                        date_trunc('month', CURRENT_DATE),
                        interval '1 month') AS m
               LEFT JOIN expenses e
                      ON e.spent_on >= m::date AND e.spent_on < (m + interval '1 month')::date
               GROUP BY m
               ORDER BY m"""
        ).fetchall()

    return {
        "month": month,
        "total": float(sum(r["total"] for r in by_category)),
        "by_category": [
            {"id": r["id"], "name": r["name"], "total": float(r["total"]), "count": r["count"]}
            for r in by_category
        ],
        "by_month": [
            {"month": r["month"], "total": float(r["total"]), "count": r["count"]}
            for r in by_month
        ],
    }


@api.get("/summary")
def summary():
    month = request.args.get("month") or None
    if month:
        _month_range(month)  # validate before touching the cache
    key = f"{cache.SUMMARY_PREFIX}{month or 'all'}"

    data = cache.get_json(key)
    if data is not None:
        state = "HIT"
    else:
        data = _build_summary(month)
        cache.set_json(key, data)
        state = "MISS" if cache.enabled() else "BYPASS"

    response = jsonify(data)
    response.headers["X-Cache"] = state
    return response
