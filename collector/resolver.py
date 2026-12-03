"""Map a PID to the app it belongs to.

Rules, in order:
  1. user rules from config.json (match on executable basename or path regex)
  2. proxy / tunnel processes (by executable basename)            -> category "proxy"
  3. executable inside a .app bundle: the OUTERMOST bundle wins,
     so "Google Chrome Helper (Renderer)" folds into "Google Chrome" -> "app"
     (bundles under /System/Library or /usr count as "system")
  4. system daemons (/System, /usr/libexec, /usr/sbin, /sbin ...)  -> "system"
  5. everything else (node, python3, curl ...)                     -> "cli"
"""
import os
import plistlib
import re
import subprocess
import threading

SYSTEM_PREFIXES = ("/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/",
                   "/usr/lib/", "/Library/Developer/CommandLineTools/usr/libexec/")


class AppInfo:
    __slots__ = ("key", "name", "category", "path", "bundle_id", "icon_file")

    def __init__(self, key, name, category, path="", bundle_id="", icon_file=""):
        self.key, self.name, self.category = key, name, category
        self.path, self.bundle_id, self.icon_file = path, bundle_id, icon_file


class Resolver:
    def __init__(self, cfg):
        self.proxy_names = {n.lower() for n in cfg["proxy_process_names"]}
        self.rules = []
        for r in cfg.get("rules", []):
            try:
                self.rules.append((r.get("match", "").lower(),
                                   re.compile(r["path_regex"]) if r.get("path_regex") else None,
                                   r["name"], r.get("category", "cli")))
            except (KeyError, re.error) as e:
                print(f"[resolver] bad rule {r}: {e}")
        self._by_pid = {}      # pid -> (nettop_name, AppInfo)
        self._bundle_cache = {}
        self._lock = threading.Lock()

    # ---- public -------------------------------------------------------
    def resolve(self, pid, nettop_name):
        with self._lock:
            hit = self._by_pid.get(pid)
            if hit and hit[0] == nettop_name:
                return hit[1]
        path = self._pid_path(pid)
        info = self._classify(path, nettop_name)
        with self._lock:
            self._by_pid[pid] = (nettop_name, info)
        return info

    def resolve_many(self, pairs):
        """Resolve a batch of (pid, nettop_name) with one `ps` call for the unknown ones."""
        unknown = []
        with self._lock:
            for pid, name in pairs:
                hit = self._by_pid.get(pid)
                if not hit or hit[0] != name:
                    unknown.append((pid, name))
        if unknown:
            paths = self._pid_paths([p for p, _ in unknown])
            with self._lock:
                for pid, name in unknown:
                    self._by_pid[pid] = (name, self._classify(paths.get(pid, ""), name))
        with self._lock:
            return {pid: self._by_pid[pid][1] for pid, _ in pairs}

    def mark_proxy(self, pid, nettop_name):
        """Treat this PID as part of a proxy chain (detected from its connections)."""
        with self._lock:
            hit = self._by_pid.get(pid)
            if hit and hit[1].category == "proxy":
                return hit[1]
            base = os.path.basename(hit[1].path) if hit and hit[1].path else nettop_name
            info = AppInfo(f"proxy:{base.lower()}", base, "proxy", hit[1].path if hit else "")
            self._by_pid[pid] = (nettop_name, info)
            return info

    def is_proxy_pid(self, pid):
        with self._lock:
            hit = self._by_pid.get(pid)
        return bool(hit and hit[1].category == "proxy")

    def forget(self, alive_pids):
        with self._lock:
            for pid in list(self._by_pid):
                if pid not in alive_pids:
                    del self._by_pid[pid]

    # ---- internals ----------------------------------------------------
    @staticmethod
    def _pid_paths(pids):
        out = {}
        if not pids:
            return out
        try:
            res = subprocess.run(["ps", "-o", "pid=,comm=", "-p", ",".join(map(str, pids))],
                                 capture_output=True, text=True, timeout=5)
            for line in res.stdout.splitlines():
                line = line.strip()
                if not line:
                    continue
                pid_s, _, comm = line.partition(" ")
                if pid_s.isdigit():
                    out[int(pid_s)] = comm.strip()
        except (OSError, subprocess.SubprocessError):
            pass
        return out

    def _pid_path(self, pid):
        return self._pid_paths([pid]).get(pid, "")

    def _classify(self, path, nettop_name):
        base = os.path.basename(path) if path else nettop_name
        low = base.lower()

        for match, rx, name, cat in self.rules:
            if (match and match == low) or (rx and path and rx.search(path)):
                return AppInfo(f"rule:{name}", name, cat, path)

        bundle = self._outermost_bundle(path) if path else None
        bundle_name = os.path.basename(bundle)[:-4].lower() if bundle else ""
        if low in self.proxy_names or nettop_name.lower() in self.proxy_names \
                or bundle_name in self.proxy_names:
            return AppInfo(f"proxy:{low}", base, "proxy", path)

        if bundle:
            info = self._bundle_info(bundle)
            if info:
                return info

        if path.startswith(SYSTEM_PREFIXES) or path == "" and nettop_name in _KNOWN_SYSTEM:
            return AppInfo(f"proc:{base}", base, "system", path)
        if not path:
            # process already gone and name truncated: still group by name
            return AppInfo(f"proc:{nettop_name}", nettop_name, "cli", "")
        return AppInfo(f"proc:{base}", base, "cli", path)

    @staticmethod
    def _outermost_bundle(path):
        i = path.find(".app/")
        if i < 0:
            return None
        return path[: i + 4]

    def _bundle_info(self, bundle):
        if bundle in self._bundle_cache:
            return self._bundle_cache[bundle]
        info = None
        try:
            with open(os.path.join(bundle, "Contents", "Info.plist"), "rb") as f:
                pl = plistlib.load(f)
            bid = pl.get("CFBundleIdentifier", "")
            name = (pl.get("CFBundleDisplayName") or pl.get("CFBundleName")
                    or os.path.basename(bundle)[:-4])
            icon = pl.get("CFBundleIconFile", "")
            if icon and not icon.endswith(".icns"):
                icon += ".icns"
            icon_path = os.path.join(bundle, "Contents", "Resources", icon) if icon else ""
            if icon_path and not os.path.exists(icon_path):
                icon_path = ""
            cat = "system" if bundle.startswith(("/System/Library/", "/usr/")) else "app"
            info = AppInfo(f"app:{bid or bundle}", name, cat, bundle, bid, icon_path)
        except (OSError, plistlib.InvalidFileException, ValueError):
            name = os.path.basename(bundle)[:-4]
            info = AppInfo(f"app:{bundle}", name, "app", bundle)
        self._bundle_cache[bundle] = info
        return info


_KNOWN_SYSTEM = {"kernel_task", "launchd", "mDNSResponder", "configd", "apsd", "nsurlsessiond"}
