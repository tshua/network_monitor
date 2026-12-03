"""Local HTTP API + static dashboard. Listens on 127.0.0.1 only.

GET /                        dashboard (web/index.html)
GET /api/live                server-sent events, one snapshot per second
GET /api/live.json           latest snapshot (used by the menu bar plugin)
GET /api/recent?seconds=300  per-second totals and per-app series from memory
GET /api/summary             today / this month totals
GET /api/top?range=today     per-app totals for a range (or from=&to= epoch seconds)
GET /api/usage?range=7d&top=8[&app=ID][&bucket=1h]   time series for charts
GET /api/apps                all known apps
GET /api/icon?id=ID          app icon as PNG (converted from .icns with sips)
GET /api/export.csv?range=30d[&bucket=1d]            CSV export
"""
import csv
import io
import json
import os
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from . import config
from .store import TABLES, bucket_start, connect

_local = threading.local()


def _db():
    conn = getattr(_local, "conn", None)
    if conn is None:
        conn = connect(config.DB_PATH)
        _local.conn = conn
    return conn


def _day_start(ts):
    return bucket_start(ts, "1d")


def _month_start(ts):
    lt = time.localtime(ts)
    return int(time.mktime((lt.tm_year, lt.tm_mon, 1, 0, 0, 0, 0, 0, -1)))


def parse_range(q):
    now = time.time()
    if "from" in q:
        frm = int(float(q["from"]))
        to = int(float(q.get("to", now)))
        return frm, to
    r = q.get("range", "today")
    if r == "today":
        return _day_start(now), int(now) + 1
    if r == "yesterday":
        t = _day_start(now)
        return _day_start(t - 3600), t
    if r == "month":
        return _month_start(now), int(now) + 1
    if r == "lastmonth":
        t = _month_start(now)
        return _month_start(t - 86400), t
    units = {"m": 60, "h": 3600, "d": 86400}
    if r and r[-1] in units and r[:-1].isdigit():
        return int(now - int(r[:-1]) * units[r[-1]]), int(now) + 1
    return _day_start(now), int(now) + 1


def pick_bucket(frm, to, retention):
    span = to - frm
    now = time.time()

    def covers(g):
        keep = retention.get(g)
        return keep is None or frm >= now - keep - 60

    if span <= 3 * 3600 and covers("10s"):
        return "10s"
    if span <= 2 * 86400 and covers("1m"):
        return "1m"
    if span <= 62 * 86400 and covers("1h"):
        return "1h"
    return "1d"


def finest_covering(frm, retention):
    now = time.time()
    for g in ("1m", "1h", "1d"):
        keep = retention.get(g)
        if keep is None or frm >= now - keep - 60:
            return g
    return "1d"


def bucket_series(frm, to, gran):
    out, t = [], bucket_start(frm, gran)
    while t < to:
        out.append(t)
        if gran in ("10s", "1m"):
            t += TABLES[gran]
        elif gran == "1h":
            nt = bucket_start(t + 3600, "1h")
            t = nt if nt > t else t + 3600
        else:
            t = bucket_start(t + 86400 + 7200, "1d")
    return out


class Api:
    def __init__(self, engine, cfg):
        self.engine = engine
        self.cfg = cfg

    def _meta(self):
        return {r["id"]: dict(r) for r in _db().execute(
            "SELECT id, key, name, category, path, bundle_id, icon_file FROM apps")}

    def _pending_in(self, frm, to):
        now = time.time()
        if to < now - 20:
            return {}
        return self.engine.pending_snapshot()

    def top(self, q):
        frm, to = parse_range(q)
        gran = finest_covering(frm, self.cfg["retention"])
        frm_b = bucket_start(frm, gran)
        rows = _db().execute(
            f"SELECT app_id, SUM(rx) rx, SUM(tx) tx, SUM(prx) prx, SUM(ptx) ptx "
            f"FROM traffic_{gran} WHERE ts >= ? AND ts < ? GROUP BY app_id", (frm_b, to)).fetchall()
        sums = {r["app_id"]: [r["rx"], r["tx"], r["prx"], r["ptx"]] for r in rows}
        for aid, v in self._pending_in(frm, to).items():
            s = sums.setdefault(aid, [0, 0, 0, 0])
            for i in range(4):
                s[i] += v[i]
        meta = self._meta()
        apps = []
        for aid, (rx, tx, prx, ptx) in sums.items():
            m = meta.get(aid, {"name": f"#{aid}", "category": "cli", "path": ""})
            apps.append({"id": aid, "name": m["name"], "category": m["category"],
                         "path": m.get("path") or "", "rx": rx, "tx": tx, "prx": prx, "ptx": ptx})
        apps.sort(key=lambda a: a["rx"] + a["tx"], reverse=True)
        return {"from": frm, "to": to, "apps": apps}

    def usage(self, q):
        frm, to = parse_range(q)
        gran = q.get("bucket") or pick_bucket(frm, to, self.cfg["retention"])
        if gran not in TABLES:
            gran = pick_bucket(frm, to, self.cfg["retention"])
        top_n = int(q.get("top", 8))
        app = int(q["app"]) if q.get("app") else None
        meta = self._meta()
        frm_b = bucket_start(frm, gran)
        sql = (f"SELECT ts, app_id, rx, tx, prx, ptx FROM traffic_{gran} "
               f"WHERE ts >= ? AND ts < ?")
        args = [frm_b, to]
        if app is not None:
            sql += " AND app_id = ?"
            args.append(app)
        rows = _db().execute(sql, args).fetchall()
        times = bucket_series(frm, to, gran)
        index = {t: i for i, t in enumerate(times)}
        n = len(times)
        per = {}
        for r in rows:
            i = index.get(r["ts"])
            if i is None:
                continue
            s = per.setdefault(r["app_id"], [[0] * n, [0] * n, [0] * n, [0] * n])
            s[0][i] += r["rx"]; s[1][i] += r["tx"]; s[2][i] += r["prx"]; s[3][i] += r["ptx"]
        # unflushed bytes go into the last bucket
        if times and to >= time.time() - 20:
            for aid, v in self.engine.pending_snapshot().items():
                if app is not None and aid != app:
                    continue
                s = per.setdefault(aid, [[0] * n, [0] * n, [0] * n, [0] * n])
                for k in range(4):
                    s[k][-1] += v[k]
        proxy_ids = {aid for aid in per if meta.get(aid, {}).get("category") == "proxy"}
        ranked = sorted((aid for aid in per if aid not in proxy_ids or app is not None),
                        key=lambda a: sum(per[a][0]) + sum(per[a][1]), reverse=True)
        series = []
        for aid in ranked[:top_n]:
            m = meta.get(aid, {"name": f"#{aid}", "category": "cli"})
            series.append({"id": aid, "name": m["name"], "category": m["category"],
                           "rx": per[aid][0], "tx": per[aid][1],
                           "prx": per[aid][2], "ptx": per[aid][3]})
        rest = ranked[top_n:]
        if rest:
            series.append({"id": None, "name": f"其他 ({len(rest)})", "category": "other",
                           "rx": [sum(per[a][0][i] for a in rest) for i in range(n)],
                           "tx": [sum(per[a][1][i] for a in rest) for i in range(n)],
                           "prx": [0] * n, "ptx": [0] * n})
        proxy = None
        if proxy_ids and app is None:
            proxy = {"rx": [sum(per[a][0][i] for a in proxy_ids) for i in range(n)],
                     "tx": [sum(per[a][1][i] for a in proxy_ids) for i in range(n)]}
        return {"from": frm, "to": to, "bucket": gran, "ts": times, "series": series,
                "proxy": proxy}

    def summary(self):
        now = time.time()
        out = {}
        for key, frm in (("today", _day_start(now)), ("month", _month_start(now))):
            t = self.top({"from": frm, "to": now + 1})
            agg = {"rx": 0, "tx": 0, "prx": 0, "ptx": 0}
            proxy = {"rx": 0, "tx": 0}
            for a in t["apps"]:
                if a["category"] == "proxy":
                    proxy["rx"] += a["rx"]; proxy["tx"] += a["tx"]
                else:
                    for k in agg:
                        agg[k] += a[k]
            out[key] = {**agg, "proxy": proxy, "apps": sum(1 for a in t["apps"] if a["category"] != "proxy")}
        out["started"] = int(self.engine.started)
        out["proxy_ports"] = sorted(self.engine.proxy_ports | set(self.engine._relay_ports))
        return out

    def apps(self):
        return [dict(r) for r in _db().execute(
            "SELECT id, name, category, path, bundle_id, first_seen, last_seen FROM apps ORDER BY name")]

    def icon(self, aid):
        row = _db().execute("SELECT icon_file FROM apps WHERE id = ?", (aid,)).fetchone()
        if not row or not row["icon_file"] or not os.path.exists(row["icon_file"]):
            return None
        out = os.path.join(config.ICON_DIR, f"{aid}.png")
        if not os.path.exists(out) or os.path.getmtime(out) < os.path.getmtime(row["icon_file"]):
            try:
                subprocess.run(["sips", "-s", "format", "png", "-Z", "64", row["icon_file"],
                                "--out", out], capture_output=True, timeout=10, check=True)
            except (OSError, subprocess.SubprocessError):
                return None
        try:
            with open(out, "rb") as f:
                return f.read()
        except OSError:
            return None

    def export_csv(self, q):
        u = self.usage({**q, "top": "100000"})
        buf = io.StringIO()
        w = csv.writer(buf)
        w.writerow(["time", "app", "category", "rx_bytes", "tx_bytes", "proxied_rx_bytes",
                    "proxied_tx_bytes"])
        for s in u["series"]:
            for i, t in enumerate(u["ts"]):
                if s["rx"][i] or s["tx"][i]:
                    w.writerow([time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t)),
                                s["name"], s["category"], s["rx"][i], s["tx"][i],
                                s["prx"][i], s["ptx"][i]])
        return buf.getvalue()


def make_handler(api):
    engine = api.engine

    class Handler(BaseHTTPRequestHandler):
        server_version = "network_monitor/1.0"

        def log_message(self, fmt, *args):
            pass

        def _send(self, code, body, ctype="application/json; charset=utf-8", extra=None):
            if isinstance(body, str):
                body = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def _json(self, obj):
            self._send(200, json.dumps(obj, ensure_ascii=False))

        def do_GET(self):
            url = urlparse(self.path)
            q = {k: v[-1] for k, v in parse_qs(url.query).items()}
            p = url.path
            try:
                if p in ("/", "/index.html"):
                    with open(os.path.join(config.WEB_DIR, "index.html"), "rb") as f:
                        return self._send(200, f.read(), "text/html; charset=utf-8")
                if p == "/api/live":
                    return self._sse()
                if p == "/api/live.json":
                    return self._json(engine.snapshot())
                if p == "/api/recent":
                    return self._json({"items": engine.recent(int(q.get("seconds", 300))),
                                       "apps": {aid: engine.app_meta(aid) for aid in list(engine.apps)}})
                if p == "/api/summary":
                    return self._json(api.summary())
                if p == "/api/top":
                    return self._json(api.top(q))
                if p == "/api/usage":
                    return self._json(api.usage(q))
                if p == "/api/apps":
                    return self._json(api.apps())
                if p == "/api/icon":
                    data = api.icon(int(q.get("id", 0)))
                    if data is None:
                        return self._send(404, b"", "image/png")
                    return self._send(200, data, "image/png",
                                      {"Cache-Control": "max-age=86400"})
                if p == "/api/export.csv":
                    frm, to = parse_range(q)
                    name = time.strftime("traffic_%Y%m%d", time.localtime(frm)) + ".csv"
                    return self._send(200, "﻿" + api.export_csv(q), "text/csv; charset=utf-8",
                                      {"Content-Disposition": f'attachment; filename="{name}"'})
                self._send(404, json.dumps({"error": "not found"}))
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception as e:
                import traceback
                traceback.print_exc()
                try:
                    self._send(500, json.dumps({"error": str(e)}))
                except OSError:
                    pass

        def _sse(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            q = engine.subscribe()
            try:
                self.wfile.write(f"data: {json.dumps(engine.snapshot(), ensure_ascii=False)}\n\n".encode())
                self.wfile.flush()
                while True:
                    try:
                        msg = q.get(timeout=15)
                        self.wfile.write(f"data: {msg}\n\n".encode())
                    except Exception:
                        self.wfile.write(b": ping\n\n")
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                engine.unsubscribe(q)

    return Handler


def serve(engine, cfg):
    api = Api(engine, cfg)
    httpd = ThreadingHTTPServer((cfg["host"], cfg["port"]), make_handler(api))
    httpd.daemon_threads = True
    return httpd
