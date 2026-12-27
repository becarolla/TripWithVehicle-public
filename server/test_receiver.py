"""Offline tests for the v1 receiver. No real submissions or production database required."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import csv
from datetime import timedelta
import hashlib
import io
import json
import os
from pathlib import Path
import secrets
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
import urllib.request
import uuid

from werkzeug.serving import make_server

if __package__:
    from . import receiver as api
else:
    import receiver as api


HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
TESTS = ROOT / ".local/v114/receiver"

# Independent tiny fixture for the four storage families; a separate test exercises the actual dictionary.
PAIRS = (("app_open", "cold"), ("steps", "finish"), ("time", "le3"), ("error", "quota"))


class ReceiverTests(unittest.TestCase):
    def setUp(self):
        TESTS.mkdir(exist_ok=True, parents=True)
        folder = tempfile.TemporaryDirectory(dir=TESTS)
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.db = self.base / "demo.sqlite"
        self.tracking = self.base / "tracking.json"
        self.tracking.write_text(json.dumps({
            "schema": api.SCHEMA,
            "metrics": [dict(name=name, buckets=[bucket], table=table)
                        for (name, bucket), table in zip(PAIRS, api.TABLES)]}), encoding="utf-8")
        self.token = secrets.token_urlsafe(32)
        self.headers = {"Authorization": f"Bearer {self.token}"}
        self.config = dict(database=self.db, token=self.token, tracking=self.tracking)
        self.app = api.create_app(**self.config)
        self.client = self.app.test_client()
        self.store = api.Store(self.db)
        self.report = dict(schema=api.SCHEMA, reportId=str(uuid.uuid4()), day=api.today().isoformat(),
                           revision=1, buildCode=1000014,
                           counts=[dict(name=a, bucket=b, count=i+1) for i, (a, b) in enumerate(PAIRS)])

    def post(self, report, client=None):
        return (client or self.client).post("/v1/metrics", json=report, headers=self.headers)

    def rows(self, **filters):
        output = io.StringIO()
        self.store.export(output, "json", **filters)
        return json.loads(output.getvalue())

    def test_auth_loopback_health_and_no_web_exports(self):
        with self.assertRaises(ValueError):
            api.create_app(database=self.db, token="", tracking=self.tracking)
        self.assertEqual(self.client.get("/health").json, {"ok": True})
        self.assertEqual(self.client.get("/v1/metrics").status_code, 405)
        self.assertEqual(self.client.get("/export").status_code, 404)
        for headers in [{}, {"Authorization": "Bearer demo"}, {"Authorization": self.token}]:
            response = self.client.post("/v1/metrics", headers=headers, json=self.report)
            self.assertEqual(response.status_code, 401)
            self.assertNotIn(self.token.encode(), response.data)
        self.assertEqual(self.rows(), [])

    def test_digest_only_deployment(self):
        verifier = hashlib.sha256(self.token.encode("ascii")).hexdigest()
        with patch.dict(os.environ, {"TWV_METRICS_TOKEN_SHA256": verifier}, clear=True):
            deployed = api.create_app(database=self.db, tracking=self.tracking).test_client()
            for auth in ["Bearer " + verifier, self.token, "Bearer " + self.token + " "]:
                self.assertEqual(deployed.post("/v1/metrics", json=self.report,
                                               headers={"Authorization": auth}).status_code, 401)
            self.assertEqual(self.post(self.report, deployed).json["status"], "created")
            os.environ["TWV_METRICS_TOKEN"] = self.token
            with self.assertRaises(ValueError):
                api.create_app(database=self.db, tracking=self.tracking)
            os.environ["TWV_METRICS_TOKEN_SHA256"] = "bad"
            os.environ["TWV_METRICS_TOKEN"] = ""
            with self.assertRaises(ValueError):
                api.create_app(database=self.db, tracking=self.tracking)

    def test_reject_unexpected_private_fields_and_malformed_numbers(self):
        e = self.report["counts"][0]
        changes = [
            dict(phone="do not echo"), dict(tripId="do not echo"), dict(schema="twv.local.v1"),
            dict(day="2026-02-30"), dict(day="2026-2-2"), dict(revision=True), dict(revision=-1),
            dict(reportId=self.report["reportId"].upper()), dict(reportId=str(uuid.UUID(int=1))),
            dict(buildCode=0), dict(buildCode=1.5), dict(counts=[]),
            dict(counts=[e, dict(e,count=7)]), dict(counts=[dict(e,lat=0)]),
            dict(counts=[dict(e,name="not_allowed")]), dict(counts=[dict(e,bucket="quota")]),
            dict(counts=[dict(e,name=["bad"])]), dict(counts=[e]*2049)
        ]
        changes += [dict(counts=[dict(e,count=n)]) for n in [False, 0, 1.0, -1, None, 2**31, "2"]]
        for change in changes:
            with self.subTest(change=list(change)):
                result = self.post(dict(self.report, **change))
                self.assertEqual(result.status_code, 400)
                self.assertNotIn(b"do not echo", result.data)
        self.assertEqual(self.rows(), [])

    def test_json_transport_constraints(self):
        repeated_key = b'{"revision":1,' + json.dumps(self.report).encode()[1:]
        for data in [b"", b"\xff", b"not JSON", repeated_key, b"["*1100+b"]"*1100]:
            result = self.client.post("/v1/metrics", data=data, headers=self.headers, content_type="application/json")
            self.assertEqual(result.status_code, 400)
        self.assertEqual(self.client.post("/v1/metrics", headers=self.headers,
                                          data="plain").status_code, 415)
        self.assertEqual(self.client.post("/v1/metrics?trace=x", headers=self.headers,
                                          json=self.report).status_code, 400)
        self.assertEqual(self.client.post("/v1/metrics", headers=self.headers, content_type="application/json",
                                          data=b"a"*(api.MAX_BYTES+1)).status_code, 413)
        self.assertEqual(self.rows(), [])

    def test_atomic_replace_duplicate_stale_and_conflict(self):
        self.assertEqual(self.post(self.report).json, {"ok": True, "revision": 1, "status": "created"})
        initial = self.rows()
        self.assertEqual({row["table"] for row in initial},set(api.TABLES))
        same = dict(self.report,counts=self.report["counts"][::-1])
        self.assertEqual(self.post(same).json["status"],"duplicate")
        update = dict(self.report,revision=3,counts=[dict(self.report["counts"][0],count=6)])
        for conflicting in [dict(update,revision=1),dict(update,buildCode=1000015),
                            dict(update,day=(api.today()-timedelta(days=1)).isoformat())]:
            self.assertEqual(self.post(conflicting).status_code,409)
        self.assertEqual(self.rows(),initial)
        self.assertEqual(self.post(update).json["status"],"updated")
        self.assertEqual(self.post(dict(self.report,revision=2)).json,{"ok":True,"revision":3,"status":"stale"})
        self.assertEqual(self.rows(), [dict(update["counts"][0],reportId=update["reportId"],day=update["day"],
                                           table="event_counts",buildCode=1000014,revision=3)])

    def test_failed_replacement_keeps_entire_old_report(self):
        self.post(self.report)
        original = self.rows()
        with self.store.transaction() as db:
            db.execute("CREATE TRIGGER fail_test BEFORE INSERT ON error_counts BEGIN SELECT RAISE(ABORT,'TEST'); END")
        response = self.post(dict(self.report,revision=2))
        self.assertEqual(response.status_code,503)
        self.assertEqual(self.rows(),original)
        self.assertNotIn(b"TEST",response.data)

    def test_concurrent_updates_keep_highest_revision(self):
        def upload(revision):
            request = dict(self.report, revision=revision,
                           counts=[dict(self.report["counts"][0],count=revision)])
            return self.post(request,self.app.test_client()).status_code
        with ThreadPoolExecutor(max_workers=5) as pool:
            codes = list(pool.map(upload,[1,2,3,7,8,5,1,22,12,6,21,22,4,16]))
        self.assertEqual(set(codes),{200})
        self.assertEqual([(r["count"],r["revision"]) for r in self.rows()],[(22,22)])

    def test_retention_calendar_boundary_and_physical_cleanup(self):
        now=api.today()
        for days_old in (0, 89, 90, -1, -2):
            result=self.post(dict(self.report,reportId=str(uuid.uuid4()),day=(now-timedelta(days=days_old)).isoformat()))
            self.assertEqual(result.status_code,200 if -1<=days_old<90 else 400)
        self.assertEqual(len(self.rows()),12)
        with patch.object(api,"today",return_value=now+timedelta(days=1)):
            self.assertEqual(len(self.rows()),8)
            self.assertEqual(self.store.purge(api.today()),1)
        self.assertEqual(self.store.purge(now+timedelta(days=90)),2)
        with self.store.transaction(read=True) as db:
            for table in (*api.TABLES,"daily_reports"):
                self.assertEqual(db.execute(f"SELECT count(*) FROM {table}").fetchone()[0],0)

    def test_export_date_build_and_files(self):
        self.post(self.report)
        other_day=(api.today()-timedelta(days=1))
        self.post(dict(self.report,reportId=str(uuid.uuid4()),day=other_day.isoformat(),buildCode=2))
        self.assertEqual(len(self.rows(end=other_day)),4)
        self.assertEqual(len(self.rows(start=api.today(),build=2)),0)
        self.assertEqual(len(self.rows(build=2)),4)
        env = {**os.environ, "TWV_METRICS_DB":str(self.db)}
        env.pop("TWV_METRICS_TOKEN", None)
        for fmt in ["csv", "json"]:
            target=self.base/("period."+fmt)
            command=[sys.executable,'-B',str(HERE/'receiver.py'),'export','--format',fmt,
                     '--from-day',other_day.isoformat(),'--to-day',api.today().isoformat(),'--build-code','2',
                     '--output',str(target)]
            subprocess.run(command,env=env,capture_output=True,check=True)
            data=target.read_text(encoding="utf-8")
            self.assertNotIn(self.token,data)
            if fmt=="json":
                self.assertEqual(json.loads(data),self.rows(build=2))
            else:
                rows=list(csv.DictReader(io.StringIO(data)))
                self.assertEqual([r["buildCode"] for r in rows],["2"]*4)
            self.assertNotEqual(subprocess.run(command,env=env,capture_output=True).returncode,0)

    def test_limit_recovers_and_ignores_unauthorized_requests(self):
        client=api.create_app(**self.config,per_minute=1).test_client()
        with patch.object(api.time,"monotonic",return_value=10):
            self.assertEqual(client.post("/v1/metrics").status_code,401)
            self.assertEqual(self.post(self.report,client).status_code,200)
            retry=self.post(self.report,client)
            self.assertEqual(retry.status_code,429)
            self.assertEqual(retry.headers["Retry-After"],"60")
        with patch.object(api.time,"monotonic",return_value=70):
            self.assertEqual(self.post(self.report,client).status_code,200)

    @contextmanager
    def loopback(self, app):
        server=make_server("127.0.0.1",0,app,request_handler=api.NoAccessLog)
        worker=threading.Thread(target=server.serve_forever,kwargs={"poll_interval":0.05},daemon=True)
        worker.start()
        try:
            local=urllib.request.build_opener(urllib.request.ProxyHandler({}))
            base=f"http://127.0.0.1:{server.server_port}"
            yield local, base
        finally:
            server.shutdown()
            worker.join(2)
            server.server_close()

    def test_real_http_loopback(self):
        with self.loopback(self.app) as (local, base):
            with local.open(base+"/health",timeout=3) as response:
                self.assertEqual(json.load(response),{"ok":True})
            request=urllib.request.Request(base+"/v1/metrics",json.dumps(self.report).encode(),
                headers={**self.headers,"Content-Type":"application/json; charset=utf-8"})
            with local.open(request,timeout=3) as response:
                self.assertEqual(json.load(response)["status"],"created")

    def test_project_dictionary(self):
        allowed=api.read_dictionary(api.DEFAULT_TRACKING)
        self.assertIn("cold",allowed["app_open"][1])
        self.assertNotIn("metrics_upload_failed",allowed)
        sample=[dict(name=k,bucket=b,count=1) for k,v in allowed.items() for b in sorted(v[1])]
        app=api.create_app(**{**self.config,"tracking":api.DEFAULT_TRACKING})
        with self.loopback(app) as (local, base):
            data=json.dumps(dict(self.report,counts=sample)).encode()
            self.assertLessEqual(len(data),api.MAX_BYTES)
            request=urllib.request.Request(base+"/v1/metrics",data,
                headers={**self.headers,"Content-Type":"application/json; charset=utf-8"})
            for status in ("created","duplicate"):
                with local.open(request,timeout=3) as response:
                    self.assertEqual(json.load(response),{"ok":True,"revision":1,"status":status})
        actual={(r['name'],r['bucket'],r['table'],r['count']) for r in self.rows()}
        self.assertEqual(actual,{(r["name"],r["bucket"],allowed[r["name"]][0],1) for r in sample})


if __name__ == "__main__":
    unittest.main()
