"""带车出行 · v1 daily counter receiver. No individual trip or raw event storage."""

import argparse
from collections import deque
from contextlib import closing, contextmanager
import csv
from datetime import date, datetime, timedelta, timezone
import hashlib
import hmac
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import sys
from threading import Event, Lock, Thread
import time

from flask import Flask, jsonify, request
from werkzeug.exceptions import HTTPException
from werkzeug.serving import WSGIRequestHandler

SCHEMA = "twv.report.v1"
TABLES = ("event_counts", "funnel_counts", "performance_counts", "error_counts")
MAX_BYTES = 256 * 1024
RETENTION = timedelta(days=90)
ZONE = timezone(timedelta(hours=8))
DEFAULT_TRACKING = Path(__file__).resolve().parents[1] / "releases/pilot/spec/tracking.json"
UUID4 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")


def today():
    return datetime.now(ZONE).date()


def require(ok):
    if not ok:
        raise ValueError("Invalid report")


def unique_object(entries):
    obj = {}
    for key, value in entries:
        require(key not in obj)
        obj[key] = value
    return obj


def day_value(text):
    require(isinstance(text, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", text))
    return date.fromisoformat(text)


def positive(value):
    return type(value) is int and 0 < value <= 2147483647


def read_dictionary(path):
    """Only the installed, operator-controlled dictionary can choose a table or bucket."""
    doc = json.loads(path.read_text(encoding="utf-8-sig"), object_pairs_hook=unique_object)
    require(doc["schema"] == SCHEMA and isinstance(doc["metrics"], list) and doc["metrics"])
    allowed = {}
    for metric in doc["metrics"]:
        name, table, options = metric["name"], metric["table"], metric["buckets"]
        require(isinstance(name, str) and re.fullmatch(r"[a-z][a-z0-9_]{0,95}", name))
        require(name not in allowed and table in TABLES)
        require(isinstance(options, list) and options)
        for value in options:
            require(isinstance(value, str) and 0 < len(value) <= 128 and value.isprintable()
                    and value[0] not in "=+@-" and not re.search(r"\s", value))
        require(len(set(options)) == len(options))
        allowed[name] = (table, frozenset(options))
    return allowed


def parse_report(body, allowed, now):
    obj = json.loads(body.decode("utf-8"), object_pairs_hook=unique_object)
    require(type(obj) is dict and set(obj) == {"schema", "reportId", "revision", "day", "buildCode", "counts"})
    require(obj["schema"] == SCHEMA and isinstance(obj["reportId"], str) and UUID4.fullmatch(obj["reportId"]))
    require(positive(obj["revision"]) and positive(obj["buildCode"]))
    day = day_value(obj["day"])
    # Device civil time can be one day ahead. Never prolong retention with a future date.
    require(now - RETENTION < day <= now + timedelta(days=1))
    counts = obj["counts"]
    require(type(counts) is list and 1 <= len(counts) <= 2048)
    rows = {table: [] for table in TABLES}
    seen = set()
    for entry in counts:
        require(type(entry) is dict and set(entry) == {"name", "bucket", "count"})
        name, bucket, count = entry["name"], entry["bucket"], entry["count"]
        require(isinstance(name, str) and name in allowed and isinstance(bucket, str))
        table, options = allowed[name]
        require(bucket in options and positive(count) and (name, bucket) not in seen)
        rows[table].append((name, bucket, count))
        seen.add((name, bucket))
    return obj["reportId"], obj["revision"], day, obj["buildCode"], rows


class Conflict(Exception):
    """A report ID is bound to one day and build. Same revision means same counts."""


class Store:
    def __init__(self, path):
        self.path = Path(path).resolve()

    @contextmanager
    def transaction(self, *, create=False, read=False):
        mode = "rwc" if create else "ro" if read else "rw"
        uri = f"{self.path.as_uri()}?mode={mode}"
        with closing(sqlite3.connect(uri, uri=True, timeout=3, isolation_level=None)) as db:
            db.execute("PRAGMA foreign_keys=ON")
            if not read:
                db.execute("PRAGMA secure_delete=ON")
            with db:
                db.execute("BEGIN" if read else "BEGIN IMMEDIATE")
                yield db

    def initialize(self, now):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with self.transaction(create=True) as db:
            db.execute("""CREATE TABLE IF NOT EXISTS daily_reports (
                report_id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL CHECK(revision>0),
                day TEXT NOT NULL, build_code INTEGER NOT NULL CHECK(build_code>0),
                expires_on TEXT NOT NULL
            )""")
            db.execute("CREATE INDEX IF NOT EXISTS expiry ON daily_reports(expires_on)")
            for table in TABLES:
                db.execute(f"""CREATE TABLE IF NOT EXISTS {table} (
                    report_id TEXT NOT NULL REFERENCES daily_reports(report_id) ON DELETE CASCADE,
                    name TEXT NOT NULL, bucket TEXT NOT NULL, count INTEGER NOT NULL CHECK(count>0),
                    PRIMARY KEY (report_id, name, bucket)
                ) WITHOUT ROWID""")
            db.execute("DELETE FROM daily_reports WHERE expires_on <= ?", (now.isoformat(),))

    def purge(self, now):
        with self.transaction() as db:
            return db.execute("DELETE FROM daily_reports WHERE expires_on <= ?", (now.isoformat(),)).rowcount

    def healthy(self):
        with self.transaction(read=True) as db:
            for table in ("daily_reports", *TABLES):
                db.execute(f"SELECT report_id FROM {table} LIMIT 1").fetchone()

    def save(self, report, now):
        rid, revision, day, build, rows = report
        day_text = day.isoformat()
        expires = (min(day, now) + RETENTION).isoformat()
        with self.transaction() as db:
            db.execute("DELETE FROM daily_reports WHERE expires_on <= ?", (now.isoformat(),))
            old = db.execute("SELECT revision,day,build_code,expires_on FROM daily_reports WHERE report_id=?",
                             (rid,)).fetchone()
            if old:
                old_revision, old_day, old_build, expires = old
                if (day_text, build) != (old_day, old_build):
                    raise Conflict
                if revision < old_revision:
                    return "stale", old_revision
                if revision == old_revision:
                    for table in TABLES:
                        previous = db.execute(f"SELECT name,bucket,count FROM {table} WHERE report_id=?", (rid,))
                        if set(previous) != set(rows[table]):
                            raise Conflict
                    return "duplicate", revision
                # Full snapshot replacement. Cascade removes even counts omitted in the new revision.
                db.execute("DELETE FROM daily_reports WHERE report_id=?", (rid,))
            db.execute("INSERT INTO daily_reports(report_id,revision,day,build_code,expires_on) VALUES (?,?,?,?,?)",
                       (rid, revision, day_text, build, expires))
            for table in TABLES:
                db.executemany(f"INSERT INTO {table}(report_id,name,bucket,count) VALUES (?,?,?,?)",
                               ((rid, *entry) for entry in rows[table]))
            return ("updated" if old else "created"), revision

    def export(self, out, fmt, start=None, end=None, build=None):
        columns = ("day", "buildCode", "reportId", "revision", "table", "name", "bucket", "count")
        start = start or date.min
        end = end or date.max
        if end < start or (build is not None and not positive(build)):
            raise ValueError("Invalid export filter")
        # One consistent read snapshot across all counter families. Retention also applies if cron is late.
        with self.transaction(read=True) as db:
            union = " UNION ALL ".join(
                f"SELECT report_id, '{table}', name,bucket,count FROM {table}" for table in TABLES)
            query = f"""WITH c(report_id,family,name,bucket,count) AS ({union})
                SELECT r.day,r.build_code,r.report_id,r.revision,c.family,c.name,c.bucket,c.count
                FROM daily_reports r JOIN c ON r.report_id=c.report_id
                WHERE r.day BETWEEN ? AND ? AND (? IS NULL OR r.build_code=?) AND r.expires_on>?
                ORDER BY 1,2,3,5,6,7"""
            rows = db.execute(query, (start.isoformat(), end.isoformat(), build, build, today().isoformat()))
            if fmt == "csv":
                writer = csv.writer(out, lineterminator="\n")
                writer.writerow(columns)
                writer.writerows(rows)
            elif fmt == "json":
                out.write("[")
                for i, row in enumerate(rows):
                    if i:
                        out.write(",")
                    out.write("\n" + json.dumps(dict(zip(columns, row)), ensure_ascii=False))
                out.write("\n]\n")
            else:
                raise ValueError("Invalid export format")


class RateLimit:
    """Single process global rolling window; does not associate requests with client IPs."""
    def __init__(self, maximum):
        self.maximum = maximum
        self.window = deque()
        self.lock = Lock()

    def retry_after(self):
        with self.lock:
            now = time.monotonic()
            while self.window and self.window[0] <= now - 60:
                self.window.popleft()
            if len(self.window) >= self.maximum:
                return max(1, math.ceil(60 + self.window[0] - now))
            self.window.append(now)
            return 0


def configured_db():
    path = os.environ.get("TWV_METRICS_DB")
    if not path:
        raise ValueError("Set TWV_METRICS_DB to a dedicated database file")
    return path


def create_app(*, database=None, token=None, tracking=None, per_minute=240):
    """WSGI entry. Credentials and the database path must be provided outside the source tree."""
    # A deployment can provision only a digest, keeping the bearer out of the cloud command history.
    digest = os.environ.get("TWV_METRICS_TOKEN_SHA256") if token is None else None
    if digest is not None:
        if os.environ.get("TWV_METRICS_TOKEN") or not re.fullmatch(r"[a-f0-9]{64}", digest):
            raise ValueError("Configure one unambiguous SHA-256 verifier")
        auth = bytes.fromhex(digest)
    else:
        token = token if token is not None else os.environ.get("TWV_METRICS_TOKEN", "")
        if not re.fullmatch(r"[A-Za-z0-9._~-]{32,256}", token):
            raise ValueError("Set TWV_METRICS_TOKEN to a 32-256 character URL-safe credential")
        auth = hashlib.sha256(token.encode("ascii")).digest()
    allowed = read_dictionary(Path(tracking or os.environ.get("TWV_METRICS_TRACKING") or DEFAULT_TRACKING))
    store = Store(database or configured_db())
    store.initialize(today())
    app = Flask(__name__, static_folder=None)
    app.config["MAX_CONTENT_LENGTH"] = MAX_BYTES
    accepted = RateLimit(per_minute)
    denied = RateLimit(60)

    @app.after_request
    def no_cache(response):
        response.headers["Cache-Control"] = "no-store"
        return response

    @app.errorhandler(HTTPException)
    def http_error(error):
        return jsonify(ok=False, error="too_large" if error.code == 413 else "invalid_request"), error.code

    @app.errorhandler(sqlite3.Error)
    def unavailable(_error):
        return jsonify(ok=False, error="unavailable"), 503

    @app.errorhandler(Exception)
    def unexpected(_error):
        # Never echo payloads, exception text or database paths into a client response or access log.
        return jsonify(ok=False, error="internal"), 500

    @app.get("/health")
    def health():
        store.healthy()
        return jsonify(ok=True)

    @app.post("/v1/metrics")
    def post():
        bearer = re.fullmatch(r"Bearer ([A-Za-z0-9._~-]{32,256})", request.headers.get("Authorization", ""))
        valid = bearer is not None and hmac.compare_digest(
            auth, hashlib.sha256(bearer.group(1).encode("ascii")).digest())
        retry_after = (accepted if valid else denied).retry_after()
        if retry_after:
            return jsonify(ok=False, error="limited"), 429, {"Retry-After": str(retry_after)}
        if not valid:
            return jsonify(ok=False, error="unauthorized"), 401, {"WWW-Authenticate": "Bearer"}
        if request.mimetype != "application/json" or request.headers.get("Content-Encoding", "identity") != "identity":
            return jsonify(ok=False, error="json_required"), 415
        if request.query_string:
            return jsonify(ok=False, error="invalid_request"), 400
        now = today()
        try:
            report = parse_report(request.get_data(cache=False), allowed, now)
        except (ValueError, RecursionError, OverflowError):
            return jsonify(ok=False, error="invalid_report"), 400
        try:
            status, revision = store.save(report, now)
        except Conflict:
            return jsonify(ok=False, error="conflict"), 409
        return jsonify(ok=True, status=status, revision=revision)

    return app


class NoAccessLog(WSGIRequestHandler):
    def log(self, _kind, _message, *args):
        pass


def maintain(store, stop):
    # Local long-running development mode. WSGI deployments schedule the purge command separately.
    cleaned = today()
    while not stop.wait(60):
        now = today()
        if now != cleaned:
            try:
                store.purge(now)
                cleaned = now
            except sqlite3.Error:
                print("Retention cleanup failed; will retry.", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    serve = commands.add_parser("serve", help="local test server, loopback only")
    serve.add_argument("--port", type=int, default=8765)
    commands.add_parser("purge", help="purge expired snapshots and associated rows")
    export = commands.add_parser("export", help="export current snapshots in UTF-8")
    export.add_argument("--format", choices=("json", "csv"), default="json")
    export.add_argument("--from-day", type=day_value)
    export.add_argument("--to-day", type=day_value)
    export.add_argument("--build-code", type=int)
    export.add_argument("--output", type=Path, help="new file, cannot overwrite; stdout by default")
    args = parser.parse_args()
    store = Store(configured_db())
    if args.action == "serve":
        app = create_app(database=store.path)
        stop = Event()
        cleaner = Thread(target=maintain, args=(store, stop), daemon=True)
        cleaner.start()
        try:
            app.run(host="127.0.0.1", port=args.port, debug=False, use_reloader=False, request_handler=NoAccessLog)
        finally:
            stop.set()
    elif args.action == "purge":
        print(f"Expired snapshots removed: {store.purge(today())}")
    elif args.action == "export":
        filters = (args.format, args.from_day, args.to_day, args.build_code)
        if args.output:
            with args.output.open("x", encoding="utf-8", newline="") as out:
                store.export(out, *filters)
        else:
            store.export(sys.stdout, *filters)


if __name__ == "__main__":
    # Piped CLI output must have the same encoding as --output files on Windows.
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    try:
        main()
    except (ValueError, OSError, KeyError, sqlite3.Error) as exc:
        print(f"Receiver failed ({type(exc).__name__}). Check environment, dictionary, filters and file paths.",
              file=sys.stderr)
        sys.exit(1)
