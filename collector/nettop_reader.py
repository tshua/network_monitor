"""Run `nettop` in CSV logging mode and turn its output into per-sample batches.

nettop block-buffers its output when stdout is a pipe (samples arrive about a
minute late), so it is run on a pseudo-terminal instead.

Each sample starts with a header line such as ",bytes_in,bytes_out,". Lines
after it are either process rows ("Name With Spaces.1234,in,out,") or, without
-P, connection rows ("tcp4 127.0.0.1:5000<->127.0.0.1:7890,in,out,") that
belong to the process row above them.
"""
import os
import pty
import re
import subprocess
import threading
import time
import tty

PROC_RE = re.compile(r"^(?P<name>.*)\.(?P<pid>\d+)$")


def _int(s):
    try:
        return int(s)
    except ValueError:
        return 0


def parse_row(line):
    """Return (label, bytes_in, bytes_out) or None."""
    line = line.rstrip("\r\n")
    if not line or line.startswith(","):
        return None
    parts = line.rsplit(",", 3)  # label may contain commas? (process names can) -> rsplit
    if len(parts) < 4:
        return None
    label, bin_, bout, _ = parts
    return label, _int(bin_), _int(bout)


class NettopStream:
    """Background thread feeding complete samples to `on_sample(rows)`.

    rows is a list of dicts:
      {"pid": int, "name": str, "in": int, "out": int, "conns": [(label, in, out), ...]}
    The nettop process is restarted if it exits.
    """

    def __init__(self, args, on_sample, name):
        self.args = ["nettop"] + args
        self.on_sample = on_sample
        self.name = name
        self.proc = None
        self._stop = threading.Event()
        self.thread = threading.Thread(target=self._run, name=f"nettop-{name}", daemon=True)

    def start(self):
        self.thread.start()

    def stop(self):
        self._stop.set()
        if self.proc and self.proc.poll() is None:
            self.proc.kill()

    def _spawn(self):
        master, slave = pty.openpty()
        tty.setraw(slave)
        # stdin must be the pty too: with stdin at /dev/null nettop busy-loops
        # on EOF and burns more than a full CPU core.
        self.proc = subprocess.Popen(
            self.args, stdout=slave, stderr=subprocess.DEVNULL, stdin=slave,
            close_fds=True,
        )
        os.close(slave)
        return os.fdopen(master, "r", encoding="utf-8", errors="replace")

    def _run(self):
        while not self._stop.is_set():
            try:
                f = self._spawn()
            except OSError as e:
                print(f"[nettop-{self.name}] failed to start: {e}")
                time.sleep(5)
                continue
            rows, cur, started = [], None, False
            try:
                for line in f:
                    if self._stop.is_set():
                        break
                    if line.startswith(","):
                        if started:
                            self._emit(rows)
                        rows, cur, started = [], None, True
                        continue
                    parsed = parse_row(line)
                    if not parsed:
                        continue
                    label, bin_, bout = parsed
                    m = PROC_RE.match(label)
                    if m and not _is_conn_label(label):
                        cur = {"pid": int(m.group("pid")), "name": m.group("name"),
                               "in": bin_, "out": bout, "conns": []}
                        rows.append(cur)
                    elif cur is not None:
                        cur["conns"].append((label, bin_, bout))
            except OSError:
                pass  # pty closed (EIO) when nettop exits
            finally:
                try:
                    f.close()
                except OSError:
                    pass
            if self.proc and self.proc.poll() is None:
                self.proc.kill()
            if not self._stop.is_set():
                print(f"[nettop-{self.name}] exited, restarting")
                time.sleep(1)

    def _emit(self, rows):
        try:
            self.on_sample(rows)
        except Exception as e:  # never let a bug kill the reader thread
            import traceback
            traceback.print_exc()
            print(f"[nettop-{self.name}] on_sample error: {e}")


_CONN_PREFIXES = ("tcp4 ", "tcp6 ", "udp4 ", "udp6 ", "tcp ", "udp ")


def _is_conn_label(label):
    return label.startswith(_CONN_PREFIXES)


CONN_RE = re.compile(
    r"^(?P<proto>tcp|udp)\d?\s+(?P<laddr>.+?)<->(?P<raddr>.+)$"
)


def split_addr(addr):
    """'127.0.0.1:7890' / '::1.7890' / '*:*' -> (host, port|None)."""
    if addr in ("*:*", "*.*"):
        return "*", None
    if addr.count(":") == 1 and "." in addr.split(":")[0]:
        host, port = addr.rsplit(":", 1)
    else:  # IPv6 style uses '.' before the port
        host, _, port = addr.rpartition(".")
    try:
        return host, int(port)
    except ValueError:
        return host, None


def parse_conn(label):
    """Return (proto, (lhost, lport), (rhost, rport)) or None."""
    m = CONN_RE.match(label)
    if not m:
        return None
    return m.group("proto"), split_addr(m.group("laddr")), split_addr(m.group("raddr"))
