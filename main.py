#!/usr/bin/env python3
"""network_monitor: per-app network traffic for macOS.

    python3 main.py            run collector + dashboard (http://127.0.0.1:8787)
"""
import signal
import sys
import threading

from collector import config
from collector.engine import Engine
from collector.resolver import Resolver
from collector.server import serve
from collector.store import Store


def main():
    config.ensure_dirs()
    cfg = config.load()
    store = Store(config.DB_PATH, cfg["retention"])
    engine = Engine(cfg, Resolver(cfg), store)
    engine.start()
    try:
        httpd = serve(engine, cfg)
    except OSError as e:
        print(f"cannot listen on {cfg['host']}:{cfg['port']}: {e}", file=sys.stderr)
        engine.stop()
        return 1

    done = threading.Event()

    def shutdown(*_):
        if done.is_set():
            return
        done.set()
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    print(f"network_monitor: http://{cfg['host']}:{cfg['port']}  db={config.DB_PATH}", flush=True)
    try:
        httpd.serve_forever(poll_interval=0.5)
    finally:
        engine.stop()
        httpd.server_close()
        print("network_monitor: stopped", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
