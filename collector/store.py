"""SQLite storage with one table per granularity.

Every 10 s the engine hands over a bucket of per-app byte counts. The same
counts are added to the 10s, 1m, 1h and 1d tables at once (upsert), so no
separate roll-up job is needed; a periodic cleanup only enforces retention.

Columns: rx/tx = all bytes received/sent by the app;
         prx/ptx = the part of rx/tx that went through a local proxy.
"""
import sqlite3
import threading
import time

TABLES = {"10s": 10, "1m": 60, "1h": 3600, "1d": 86400}


def bucket_start(ts, gran):
    """Start of the bucket holding `ts`. Hour/day buckets follow local time."""
    if gran in ("10s", "1m"):
        step = TABLES[gran]
        return int(ts // step * step)
    lt = time.localtime(ts)
    if gran == "1h":
        return int(time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, lt.tm_hour, 0, 0, 0, 0, -1)))
    return int(time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, 0, 0, 0, 0, 0, -1)))


SCHEMA = """
CREATE TABLE IF NOT EXISTS apps (
  id INTEGER PRIMARY KEY,
  key TEXT UNIQUE NOT NULL,
  name TEXT NOT NULL,
  category TEXT NOT NULL,
  path TEXT,
  bundle_id TEXT,
  icon_file TEXT,
  first_seen INTEGER,
  last_seen INTEGER
);
""" + "".join(
    f"""
CREATE TABLE IF NOT EXISTS traffic_{g} (
  ts INTEGER NOT NULL, app_id INTEGER NOT NULL,
  rx INTEGER NOT NULL DEFAULT 0, tx INTEGER NOT NULL DEFAULT 0,
  prx INTEGER NOT NULL DEFAULT 0, ptx INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (ts, app_id)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_{g}_app ON traffic_{g}(app_id, ts);
""" for g in TABLES)


def connect(path, readonly=False):
    uri = f"file:{path}?mode=ro" if readonly else f"file:{path}"
    conn = sqlite3.connect(uri, uri=True, timeout=10, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    if not readonly:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
    return conn


class Store:
    def __init__(self, path, retention):
        self.path = path
        self.retention = retention
        self.conn = connect(path)
        self.conn.executescript(SCHEMA)
        self.conn.commit()
        self._app_ids = {r["key"]: r["id"] for r in self.conn.execute("SELECT id, key FROM apps")}
        self._lock = threading.Lock()

    def app_id(self, info):
        """Return the id for an AppInfo, inserting or refreshing it as needed."""
        aid = self._app_ids.get(info.key)
        now = int(time.time())
        with self._lock:
            if aid is None:
                cur = self.conn.execute(
                    "INSERT INTO apps(key,name,category,path,bundle_id,icon_file,first_seen,last_seen)"
                    " VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(key) DO UPDATE SET last_seen=excluded.last_seen"
                    " RETURNING id",
                    (info.key, info.name, info.category, info.path, info.bundle_id,
                     info.icon_file, now, now))
                aid = cur.fetchone()[0]
                self.conn.commit()
                self._app_ids[info.key] = aid
        return aid

    def write_bucket(self, ts, counts):
        """counts: {app_id: [rx, tx, prx, ptx]} for the 10 s bucket starting at ts."""
        if not counts:
            return
        rows = [(aid, *v) for aid, v in counts.items() if any(v)]
        if not rows:
            return
        with self._lock:
            for gran in TABLES:
                b = bucket_start(ts, gran)
                self.conn.executemany(
                    f"INSERT INTO traffic_{gran}(ts,app_id,rx,tx,prx,ptx) VALUES(?,?,?,?,?,?)"
                    " ON CONFLICT(ts,app_id) DO UPDATE SET rx=rx+excluded.rx, tx=tx+excluded.tx,"
                    " prx=prx+excluded.prx, ptx=ptx+excluded.ptx",
                    [(b, *r) for r in rows])
            self.conn.executemany("UPDATE apps SET last_seen=? WHERE id=?",
                                  [(int(ts), r[0]) for r in rows])
            self.conn.commit()

    def cleanup(self):
        now = time.time()
        with self._lock:
            for gran, keep in self.retention.items():
                if keep:
                    self.conn.execute(f"DELETE FROM traffic_{gran} WHERE ts < ?", (int(now - keep),))
            self.conn.commit()
            self.conn.execute("PRAGMA optimize")
