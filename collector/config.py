"""Paths and user-tunable settings.

User overrides live in ~/Library/Application Support/network_monitor/config.json, e.g.:

{
  "port": 8787,
  "proxy_process_names": ["gost", "sing-box"],
  "extra_proxy_ports": [7890],
  "rules": [
    {"match": "node", "name": "Node.js"},
    {"path_regex": "/opt/homebrew/bin/.*", "name": "Homebrew 工具"}
  ]
}
"""
import json
import os

APP_NAME = "network_monitor"
DATA_DIR = os.path.expanduser(f"~/Library/Application Support/{APP_NAME}")
DB_PATH = os.path.join(DATA_DIR, "traffic.db")
ICON_DIR = os.path.join(DATA_DIR, "icons")
CONFIG_PATH = os.path.join(DATA_DIR, "config.json")
PROJECT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WEB_DIR = os.path.join(PROJECT_DIR, "web")

DEFAULTS = {
    "host": "127.0.0.1",
    "port": 8787,
    # Executable basenames (lower-case) treated as proxy / tunnel processes.
    # Their own traffic is the forwarded copy of other apps' traffic, so it is
    # kept out of per-app rankings and totals to avoid double counting.
    "proxy_process_names": [
        "gost", "sing-box", "clash", "clash-meta", "mihomo", "xray", "v2ray",
        "hysteria", "hysteria2", "tuic-client", "naive", "trojan", "trojan-go",
        "ss-local", "sslocal", "shadowsocks", "privoxy", "surge", "surge-cli",
        "clashx", "clashx pro", "clash verge", "verge-mihomo", "stash",
        "shadowrocket", "quantumult x", "loon", "v2rayn",
    ],
    "extra_proxy_ports": [],
    # Relay tools that forward one accepted loopback connection to a remote host
    # (launchd inetd-style services, socat port forwards ...). Their traffic is
    # credited to the client that connected to them.
    "relay_process_names": ["nc", "ncat", "netcat", "socat", "stunnel"],
    "rules": [],
    # Retention in seconds per granularity table; None = forever.
    "retention": {"10s": 2 * 86400, "1m": 30 * 86400, "1h": 365 * 86400, "1d": None},
}


def load():
    cfg = json.loads(json.dumps(DEFAULTS))
    try:
        with open(CONFIG_PATH, encoding="utf-8") as f:
            user = json.load(f)
        for k, v in user.items():
            if k == "proxy_process_names":
                cfg[k] = sorted(set(cfg[k]) | {s.lower() for s in v})
            else:
                cfg[k] = v
    except FileNotFoundError:
        pass
    except (OSError, ValueError) as e:
        print(f"[config] ignoring invalid {CONFIG_PATH}: {e}")
    return cfg


def ensure_dirs():
    os.makedirs(DATA_DIR, exist_ok=True)
    os.makedirs(ICON_DIR, exist_ok=True)
