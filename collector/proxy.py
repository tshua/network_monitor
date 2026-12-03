"""Find the local ports that proxy processes listen on.

`netstat -anv` lists the owning PID of every socket, including sockets of
root-owned processes (lsof cannot see those without sudo).
"""
import re
import subprocess

LISTEN_RE = re.compile(r"^(tcp|udp)[46]?\s+\d+\s+\d+\s+(\S+)\s+\S+\s+(LISTEN\s+)?")


def listening_ports_by_pid():
    """Return {pid: set(ports)} for TCP LISTEN and bound UDP sockets on loopback / any."""
    out = {}
    for proto in ("tcp", "udp"):
        try:
            res = subprocess.run(["netstat", "-anv", "-p", proto], capture_output=True,
                                 text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            continue
        lines = res.stdout.splitlines()
        header = next((l for l in lines if l.startswith("Proto")), None)
        if not header:
            continue
        cols = header.split()
        try:
            pid_idx = cols.index("pid")
        except ValueError:
            continue
        for line in lines:
            if not line.startswith(proto):
                continue
            parts = line.split()
            if proto == "tcp" and "LISTEN" not in parts:
                continue
            local = parts[3]
            host, _, port = local.rpartition(".")
            if not port.isdigit():
                continue
            if host not in ("127.0.0.1", "::1", "*", "localhost"):
                continue
            # The header splits "Local Address" / "Foreign Address" into two words
            # each (+2), and udp rows have no (state) column (-1 more).
            offset = -2 if proto == "tcp" else -3
            try:
                pid = int(parts[pid_idx + offset])
            except (ValueError, IndexError):
                continue
            out.setdefault(pid, set()).add(int(port))
    return out
