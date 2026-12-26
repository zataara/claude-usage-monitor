#!/usr/bin/env python3
"""Disk reads, CPU and wall time of a command, or of what a running app starts, per process.

    scripts/measure-io.py run <command> [args...]      start a command (its stdout is discarded)
    scripts/measure-io.py watch <seconds> <app pid>    follow the app's children until one busy run ends

Reads come from proc_pid_rusage (ri_diskio_bytesread), sampled every 20 ms, so the last 20 ms of a process can be
missed. They are real disk reads: data already in the page cache counts as 0, so quote CPU and wall time too.
"""
import ctypes
import subprocess
import sys
import time

FIELDS = ["user", "system", "idle_wakeups", "interrupts", "pageins", "wired", "resident", "footprint", "started",
          "exited", "child_user", "child_system", "child_idle", "child_interrupts", "child_pageins", "child_elapsed",
          "bytes_read", "bytes_written"]
INTERVAL = 0.02


class RusageV2(ctypes.Structure):  # struct rusage_info_v2, <sys/resource.h>
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(f, ctypes.c_uint64) for f in FIELDS]


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
timebase = Timebase()
ctypes.CDLL(None).mach_timebase_info(ctypes.byref(timebase))
SECONDS_PER_TICK = timebase.numer / timebase.denom / 1e9


def children(pid):
    pids = (ctypes.c_int * 4096)()
    return list(pids[:max(libproc.proc_listchildpids(pid, pids, ctypes.sizeof(pids)), 0)])


def tree(pid):
    return [pid] + [p for child in children(pid) for p in tree(child)]


def sample(pids, seen, began):
    for pid in pids:
        usage = RusageV2()
        if libproc.proc_pid_rusage(pid, 2, ctypes.byref(usage)) != 0:
            continue
        name = ctypes.create_string_buffer(256)
        libproc.proc_name(pid, name, 256)
        now = time.time() - began
        row = seen.setdefault(pid, {"first": now, "name": ""})
        row.update(name=name.value.decode() or row["name"], read=usage.bytes_read, last=now,
                   cpu=(usage.user + usage.system) * SECONDS_PER_TICK)


def report(seen):
    for pid, r in seen.items():
        print(f"  pid {pid} {r['name']:<12} read {r['read'] / 1e9:8.3f} GB  cpu {r['cpu']:6.2f} s  "
              f"alive {r['first']:.1f}-{r['last']:.1f} s")
    if seen:
        wall = max(r["last"] for r in seen.values()) - min(r["first"] for r in seen.values())
        print(f"total read {sum(r['read'] for r in seen.values()) / 1e9:.3f} GB, "
              f"cpu {sum(r['cpu'] for r in seen.values()):.2f} s, wall {wall:.2f} s")


def run(command):
    seen, began = {}, time.time()
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    while process.poll() is None:
        sample(tree(process.pid), seen, began)
        time.sleep(INTERVAL)
    print(f"exit {process.returncode}")
    report(seen)


def watch(limit, app):
    """Only descendants with real work are reported: the app also starts short `security` and `claude` calls."""
    seen, began, idle_since = {}, time.time(), None
    while time.time() - began < limit:
        live = [p for child in children(app) for p in tree(child)]
        sample(live, seen, began)
        busy = any(r["cpu"] > 0.5 for r in seen.values())
        idle_since = (idle_since or time.time()) if busy and not live else None
        if idle_since and time.time() - idle_since > 2:
            break
        time.sleep(INTERVAL)
    report(seen)


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "run":
        run(sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "watch":
        watch(float(sys.argv[2]), int(sys.argv[3]))
    else:
        sys.exit(__doc__)
