#!/usr/bin/env -S /usr/bin/python3 -u
# <swiftbar.title>网络流量监控</swiftbar.title>
# <swiftbar.version>1.0</swiftbar.version>
# <swiftbar.desc>Per-app network rates from network_monitor (http://127.0.0.1:8787)</swiftbar.desc>
# <swiftbar.type>streamable</swiftbar.type>
# <swiftbar.hideAbout>true</swiftbar.hideAbout>
# <swiftbar.hideRunInTerminal>true</swiftbar.hideRunInTerminal>
# <swiftbar.hideDisablePlugin>true</swiftbar.hideDisablePlugin>
"""SwiftBar streaming plugin: menu bar shows ↓/↑ rate, the menu lists the top apps.

Install: copy or symlink this file into your SwiftBar plugin folder
(scripts/install.sh --swiftbar does it) and make it executable.
"""
import json
import time
import urllib.request

BASE = "http://127.0.0.1:8787"
TOP = 8


def fmt(n):
    units = ["B", "K", "M", "G"]
    i = 0
    n = float(n)
    while n >= 1024 and i < len(units) - 1:
        n /= 1024
        i += 1
    return f"{n:.0f}{units[i]}" if i == 0 or n >= 100 else f"{n:.1f}{units[i]}"


def today():
    try:
        with urllib.request.urlopen(BASE + "/api/summary", timeout=3) as r:
            return json.load(r)["today"]
    except Exception:
        return None


def render(s, t):
    print("~~~")
    tot = s["total"]
    print(f"↓{fmt(tot['rx'])} ↑{fmt(tot['tx'])} | font=Menlo size=11")
    print("---")
    if t:
        print(f"今日 ↓{fmt(t['rx'])}  ↑{fmt(t['tx'])}  经代理 {fmt(t['prx'] + t['ptx'])}")
        print("---")
    apps = [a for a in s["apps"] if a["category"] != "proxy"][:TOP]
    if not apps:
        print("当前没有应用在传输数据 | color=gray")
    for a in apps:
        name = a["name"].replace("|", "/")[:28]
        print(f"{name}  ↓{fmt(a['rx'])}/s  ↑{fmt(a['tx'])}/s | font=Menlo size=12 href={BASE}/")
    print("---")
    print(f"打开仪表盘 | href={BASE}/")


def main():
    last_today, t = 0, None
    while True:
        try:
            with urllib.request.urlopen(BASE + "/api/live", timeout=30) as r:
                for raw in r:
                    line = raw.decode("utf-8", "replace").strip()
                    if not line.startswith("data:"):
                        continue
                    if time.time() - last_today > 10:
                        t, last_today = today(), time.time()
                    render(json.loads(line[5:]), t)
        except Exception:
            print("~~~")
            print("↓– ↑– | font=Menlo size=11")
            print("---")
            print("network_monitor 未运行 | color=gray")
            time.sleep(5)


if __name__ == "__main__":
    main()
