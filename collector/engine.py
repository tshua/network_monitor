"""Combine nettop samples into per-app traffic, keep a live window, flush to SQLite.

Two nettop streams run side by side:

  all       `nettop -P`               per-process bytes on every interface
  loopback  `nettop -t loopback`      per-process and per-connection bytes on lo0

External traffic = all - loopback. (`nettop -t external` cannot be used: it
leaves out sockets routed through TUN devices such as sing-box's utun.)

Accounting per app:
  rx/tx   = external bytes + bytes it sent to / received from a local proxy port
  prx/ptx = the proxy part only

Proxy processes (gost, sing-box, clash ...) are stored under category "proxy".
Their traffic is the forwarded copy of other apps' traffic, so the dashboard
leaves them out of totals and rankings and shows them separately.

nettop counters are cumulative for the life of a process (they keep counting
after sockets close), so deltas between samples are exact. Counters seen in the
very first sample after start-up are a baseline and are not counted.
"""
import collections
import json
import queue
import threading
import time

from . import proxy as proxy_mod
from .nettop_reader import NettopStream, parse_conn

LOOPBACK_HOSTS = {"127.0.0.1", "::1", "localhost"}
LIVE_SECONDS = 600
STALE_PID_SECONDS = 3600


class Engine:
    def __init__(self, cfg, resolver, store):
        self.cfg = cfg
        self.resolver = resolver
        self.store = store
        self._lock = threading.Lock()
        self._cur = collections.defaultdict(lambda: [0, 0, 0, 0])   # this second
        self._pending = collections.defaultdict(lambda: [0, 0, 0, 0])  # this 10 s bucket
        self._pending_ts = None
        self.live = collections.deque(maxlen=LIVE_SECONDS)  # (ts, {app_id: (rx,tx,prx,ptx)})
        self.apps = {}  # app_id -> AppInfo
        self._ext_prev = {}   # pid -> [name, in, out, seen_ts]
        self._lb_prev = {}    # (pid, conn_label) -> [in, out, seen_ts]
        self._lb_proc_prev = {}  # pid -> [in, out, seen_ts] (whole-process loopback counters)
        self._lb_pure = {}    # pid -> True if all its loopback sockets go to a proxy
        self._lb_cum = {}     # pid -> (in, out) latest whole-process loopback counters
        self._ext_ready = False
        self._lb_ready = False
        self.proxy_ports = set(cfg.get("extra_proxy_ports", []))
        self._names = {}      # pid -> last nettop name
        self.listen_ports = set()   # every local listening port (refreshed with proxy ports)
        self._relay_ports = {}      # port -> last seen, ports served by relays such as nc
        self.relay_names = {n.lower() for n in cfg.get("relay_process_names", [])}
        self._subscribers = set()
        self._sub_lock = threading.Lock()
        self._stop = threading.Event()
        self.started = time.time()
        self.streams = [
            NettopStream(["-P", "-L", "0", "-s", "1", "-x",
                          "-J", "bytes_in,bytes_out"], self._on_all, "all"),
            NettopStream(["-L", "0", "-s", "1", "-x", "-n", "-t", "loopback",
                          "-J", "bytes_in,bytes_out"], self._on_loopback, "loopback"),
        ]

    # ---- lifecycle ----------------------------------------------------
    def start(self):
        self._refresh_proxy_ports()
        for s in self.streams:
            s.start()
        threading.Thread(target=self._ticker, name="ticker", daemon=True).start()
        threading.Thread(target=self._housekeeping, name="housekeeping", daemon=True).start()

    def stop(self):
        self._stop.set()
        for s in self.streams:
            s.stop()
        self._flush(force=True)

    # ---- sample handlers (called from nettop threads) ------------------
    def _app_for(self, infos, pid):
        info = infos[pid]
        aid = self.store.app_id(info)
        self.apps[aid] = info
        return aid

    def _on_all(self, rows):
        """Credit each process with its non-loopback bytes.

        external = (all bytes) - (loopback bytes), both per-process cumulative
        counters from the two streams. A negative difference (the two streams
        sample at slightly different moments) is carried as debt and paid off
        later, so over time the totals stay exact without double counting.
        """
        now = time.time()
        if not self._lb_ready:
            # wait for the loopback baseline so both counters start together
            for r in rows:
                l_in, l_out = self._lb_cum.get(r["pid"], (0, 0))
                self._ext_prev[r["pid"]] = [r["name"], r["in"], r["out"], now, l_in, l_out, 0, 0]
            return
        infos = self.resolver.resolve_many([(r["pid"], r["name"]) for r in rows])
        adds = []
        for r in rows:
            pid, name = r["pid"], r["name"]
            self._names[pid] = name
            l_in, l_out = self._lb_cum.get(pid, (0, 0))
            prev = self._ext_prev.get(pid)
            if prev and prev[0] == name and r["in"] >= prev[1] and r["out"] >= prev[2]:
                da_in, da_out = r["in"] - prev[1], r["out"] - prev[2]
                dl_in, dl_out = max(0, l_in - prev[4]), max(0, l_out - prev[5])
                debt_in, debt_out = prev[6], prev[7]
            elif not self._ext_ready:
                da_in = da_out = dl_in = dl_out = debt_in = debt_out = 0  # baseline
            else:
                # process (or reused pid) new since last sample
                da_in, da_out, dl_in, dl_out = r["in"], r["out"], l_in, l_out
                debt_in = debt_out = 0
            d_in = da_in - dl_in - debt_in
            d_out = da_out - dl_out - debt_out
            debt_in, d_in = (-d_in, 0) if d_in < 0 else (0, d_in)
            debt_out, d_out = (-d_out, 0) if d_out < 0 else (0, d_out)
            self._ext_prev[pid] = [name, r["in"], r["out"], now, l_in, l_out, debt_in, debt_out]
            if d_in or d_out:
                adds.append((self._app_for(infos, pid), d_in, d_out, 0, 0))
        self._ext_ready = True
        self._add(adds)

    def _delta(self, store, key, bin_, bout, ready, now):
        prev = store.get(key)
        if prev and bin_ >= prev[0] and bout >= prev[1]:
            d = (bin_ - prev[0], bout - prev[1])
        elif not ready:
            d = (0, 0)
        else:
            d = (bin_, bout)
        store[key] = [bin_, bout, now]
        return d

    def _on_loopback(self, rows):
        """Credit apps with the bytes they exchange with local proxy ports.

        Also detects proxy hops: a process that a proxy itself connects to over
        loopback (e.g. gost -> launchd-spawned `nc` -> remote server) is
        forwarding proxied traffic, so its own traffic counts as proxy traffic.
        """
        now = time.time()
        infos = self.resolver.resolve_many([(r["pid"], r["name"]) for r in rows])
        # Relays: e.g. launchd listens on 127.0.0.1:10222 and starts `nc` per
        # connection to forward it to a remote host. The relay's port acts like a
        # proxy port: its clients (ssh, gost ...) own the traffic, `nc` is a hop.
        for r in rows:
            if r["name"].lower() not in self.relay_names or infos[r["pid"]].category == "proxy":
                continue
            for label, _, _ in r["conns"]:
                c = parse_conn(label)
                if c and c[2][0] in LOOPBACK_HOSTS and c[1][1] in self.listen_ports:
                    self._relay_ports[c[1][1]] = now
                    infos[r["pid"]] = self.resolver.mark_proxy(r["pid"], r["name"])
                    self._app_for(infos, r["pid"])
        ports = self.proxy_ports | set(self._relay_ports)
        parsed = []
        proxy_out_ports = set()  # ephemeral local ports of connections a proxy opened
        for r in rows:
            self._names[r["pid"]] = r["name"]
            self._lb_cum[r["pid"]] = (r["in"], r["out"])
            conns = []
            for label, bin_, bout in r["conns"]:
                c = parse_conn(label)
                if not c:
                    continue
                _, (lhost, lport), (rhost, rport) = c
                if rhost not in LOOPBACK_HOSTS or rport is None:
                    continue
                conns.append((label, lport, rport, bin_, bout))
                if infos[r["pid"]].category == "proxy" and lport not in ports:
                    proxy_out_ports.add(lport)
            parsed.append((r, conns))

        adds = []
        for r, conns in parsed:
            pid = r["pid"]
            if infos[pid].category == "proxy":
                continue
            if any(rport in proxy_out_ports for _, _, rport, _, _ in conns):
                infos[pid] = self.resolver.mark_proxy(pid, r["name"])
                self._app_for(infos, pid)
                continue
            to_proxy = [c for c in conns if c[2] in ports]
            others = [c for c in conns if c[2] not in ports and (c[3] or c[4])]
            pd = self._delta(self._lb_proc_prev, pid, r["in"], r["out"], self._lb_ready, now)
            cd = [0, 0]
            for label, _, _, bin_, bout in to_proxy:
                d = self._delta(self._lb_prev, (pid, label), bin_, bout, self._lb_ready, now)
                cd[0] += d[0]; cd[1] += d[1]
            pure = bool(to_proxy) and not others
            if pure or (not conns and self._lb_pure.get(pid)):
                # Every loopback socket of this process talks to a proxy, so the
                # per-process counter (which also keeps bytes of connections that
                # closed between samples) is all proxied traffic.
                din, dout = pd
            else:
                din, dout = cd
            if conns:
                self._lb_pure[pid] = pure
            if din or dout:
                adds.append((self._app_for(infos, pid), din, dout, din, dout))
        self._lb_ready = True
        self._add(adds)

    def _add(self, adds):
        if not adds:
            return
        with self._lock:
            for aid, rx, tx, prx, ptx in adds:
                v = self._cur[aid]
                v[0] += rx; v[1] += tx; v[2] += prx; v[3] += ptx

    # ---- timing -------------------------------------------------------
    def _ticker(self):
        next_t = int(time.time()) + 1
        while not self._stop.is_set():
            time.sleep(max(0.0, next_t - time.time()))
            ts = next_t - 1  # the second that just ended
            next_t += 1
            with self._lock:
                cur = {k: tuple(v) for k, v in self._cur.items() if any(v)}
                self._cur.clear()
                bucket = ts // 10 * 10
                if self._pending_ts is not None and bucket != self._pending_ts:
                    to_write = (self._pending_ts, {k: list(v) for k, v in self._pending.items()})
                    self._pending.clear()
                else:
                    to_write = None
                self._pending_ts = bucket
                for k, v in cur.items():
                    p = self._pending[k]
                    for i in range(4):
                        p[i] += v[i]
            self.live.append((ts, cur))
            if to_write:
                try:
                    self.store.write_bucket(*to_write)
                except Exception as e:
                    print(f"[engine] write failed: {e}")
            self._publish(ts, cur)

    def _flush(self, force=False):
        with self._lock:
            if self._cur:
                for k, v in self._cur.items():
                    p = self._pending[k]
                    for i in range(4):
                        p[i] += v[i]
                self._cur.clear()
            if self._pending_ts is not None and self._pending:
                data = (self._pending_ts, {k: list(v) for k, v in self._pending.items()})
                self._pending.clear()
            else:
                data = None
        if data:
            self.store.write_bucket(*data)

    def _housekeeping(self):
        last_cleanup = 0
        while not self._stop.wait(15):
            self._refresh_proxy_ports()
            now = time.time()
            for d, idx in ((self._ext_prev, 3), (self._lb_prev, 2), (self._lb_proc_prev, 2)):
                for k in [k for k, v in list(d.items()) if now - v[idx] > STALE_PID_SECONDS]:
                    d.pop(k, None)
                    if d is self._lb_proc_prev:
                        self._lb_pure.pop(k, None)
                        self._lb_cum.pop(k, None)
            if now - last_cleanup > 3600:
                last_cleanup = now
                try:
                    self.store.cleanup()
                except Exception as e:
                    print(f"[engine] cleanup failed: {e}")
                alive = set(self._ext_prev) | {k[0] for k in self._lb_prev}
                self.resolver.forget(alive)

    def _refresh_proxy_ports(self):
        by_pid = proxy_mod.listening_ports_by_pid()
        pairs = [(pid, self._names.get(pid, "")) for pid in by_pid]
        infos = self.resolver.resolve_many(pairs) if pairs else {}
        ports = set(self.cfg.get("extra_proxy_ports", []))
        for pid, info in infos.items():
            if info.category == "proxy":
                ports |= by_pid[pid]
        ports.discard(53)
        self.proxy_ports = ports
        self.listen_ports = set().union(*by_pid.values()) if by_pid else set()
        now = time.time()
        for p in [p for p, t in self._relay_ports.items() if now - t > 3600]:
            del self._relay_ports[p]

    # ---- live data for the API ----------------------------------------
    def pending_snapshot(self):
        """Bytes counted but not yet written to SQLite: {app_id: [rx,tx,prx,ptx]}."""
        with self._lock:
            out = {k: list(v) for k, v in self._pending.items()}
            for k, v in self._cur.items():
                p = out.setdefault(k, [0, 0, 0, 0])
                for i in range(4):
                    p[i] += v[i]
        return out

    def app_meta(self, aid):
        info = self.apps.get(aid)
        if not info:
            return None
        return {"id": aid, "name": info.name, "category": info.category}

    def snapshot(self, ts=None, cur=None):
        if cur is None:
            if not self.live:
                return {"ts": int(time.time()), "apps": [], "total": {"rx": 0, "tx": 0},
                        "proxy": {"rx": 0, "tx": 0}, "proxied": {"rx": 0, "tx": 0}}
            ts, cur = self.live[-1]
        apps, total, prox, proxied = [], [0, 0], [0, 0], [0, 0]
        for aid, (rx, tx, prx, ptx) in cur.items():
            meta = self.app_meta(aid) or {"id": aid, "name": f"#{aid}", "category": "cli"}
            apps.append({**meta, "rx": rx, "tx": tx, "prx": prx, "ptx": ptx})
            if meta["category"] == "proxy":
                prox[0] += rx; prox[1] += tx
            else:
                total[0] += rx; total[1] += tx
                proxied[0] += prx; proxied[1] += ptx
        apps.sort(key=lambda a: a["rx"] + a["tx"], reverse=True)
        return {"ts": ts, "apps": apps,
                "total": {"rx": total[0], "tx": total[1]},
                "proxy": {"rx": prox[0], "tx": prox[1]},
                "proxied": {"rx": proxied[0], "tx": proxied[1]},
                "proxy_ports": sorted(self.proxy_ports | set(self._relay_ports))}

    def recent(self, seconds=300):
        """Per-second totals plus per-app series for the last `seconds`."""
        items = list(self.live)[-seconds:]
        out = []
        for ts, cur in items:
            rx = tx = 0
            per = {}
            for aid, v in cur.items():
                meta = self.apps.get(aid)
                if meta and meta.category == "proxy":
                    continue
                rx += v[0]; tx += v[1]
                per[aid] = [v[0], v[1]]
            out.append({"ts": ts, "rx": rx, "tx": tx, "apps": per})
        return out

    # ---- server-sent events -------------------------------------------
    def subscribe(self):
        q = queue.Queue(maxsize=30)
        with self._sub_lock:
            self._subscribers.add(q)
        return q

    def unsubscribe(self, q):
        with self._sub_lock:
            self._subscribers.discard(q)

    def _publish(self, ts, cur):
        with self._sub_lock:
            subs = list(self._subscribers)
        if not subs:
            return
        payload = json.dumps(self.snapshot(ts, cur), ensure_ascii=False)
        for q in subs:
            try:
                q.put_nowait(payload)
            except queue.Full:
                pass
