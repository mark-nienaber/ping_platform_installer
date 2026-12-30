import argparse, os, select, subprocess, sys, termios, threading, time, tty
from core import *

HZ, PAGE = os.sysconf("SC_CLK_TCK"), os.sysconf("SC_PAGE_SIZE")
BLOCKS = sym(" ▁▂▃▄▅▆▇█", " .:-=+*#@")
DOT = sym("●", "*")

def spark(values, n, least=1):
    """least is the smallest full scale, so that a calm line looks calm"""
    values = list(values)[-n:]; top = max(values + [least])
    return "".join(BLOCKS[0 if not v else max(1, min(8, round(v * 8 / top)))] for v in values).rjust(n)
def bar(share, n=10):
    fill = max(0, min(n, round(share * n))); hue = red if share >= .9 else yellow if share >= .75 else green
    return hue(sym("█", "#") * fill) + dim(sym("░", ".") * (n - fill))
def size(mb): return "%.1f GB" % (mb / 1024) if mb >= 1000 else "%d MB" % mb
def duration(s): return "%ds" % s if s < 60 else "%dm" % (s // 60) if s < 3600 else "%dh %02dm" % (s // 3600, s % 3600 // 60) if s < 86400 else "%dd %dh" % (s // 86400, s % 86400 // 3600)

class State:
    """Everything on the screen. Collected in the background so keys respond."""
    def __init__(self):
        self.health, self.cpu, self.mem, self.up, self.ticks = {}, {}, {}, {}, {}
        self.history = {c.name: collections.deque(maxlen=30) for c in COMPONENTS}
        self.changes = collections.deque(maxlen=50)
        self.host_ticks = None; self.host = dict(cpu=0, mem=0, total=0, disk=0, free=0)
        self.requests, self.logins, self.problems = [], [], []; self.ready = threading.Event()
    def sample_processes(self):
        now, uptime = time.time(), float(open("/proc/uptime").read().split()[0])
        for name, h in self.health.items():
            try: f = open("/proc/%d/stat" % h.pid).read().rsplit(")", 1)[1].split() if h.pid else None
            except OSError: f = None
            if not f:
                for d in (self.cpu, self.mem, self.up, self.ticks): d.pop(name, None)
                continue
            used, start = int(f[11]) + int(f[12]), int(f[19]) / HZ
            old = self.ticks.get(name); self.ticks[name] = (h.pid, used, now)
            if old and old[0] == h.pid and now > old[2]: self.cpu[name] = (used - old[1]) / HZ / (now - old[2]) * 100 / os.cpu_count()
            self.mem[name] = int(f[21]) * PAGE / 1048576; self.up[name] = uptime - start
    def sample_host(self):
        t = list(map(int, open("/proc/stat").readline().split()[1:9])); idle, total = t[3] + t[4], sum(t)
        if self.host_ticks and total > self.host_ticks[1]: self.host["cpu"] = 1 - (idle - self.host_ticks[0]) / (total - self.host_ticks[1])
        self.host_ticks = (idle, total)
        m = {l.split(":")[0]: int(l.split()[1]) for l in open("/proc/meminfo")}
        self.host.update(mem=1 - m["MemAvailable"] / m["MemTotal"], total=m["MemTotal"] / 1024)
        d = shutil.disk_usage(E["BASE_INSTALL_DIR"]); self.host.update(disk=1 - d.free / d.total, free=d.free / 1048576)
    def collect(self):
        new, now = check_all(), time.time()
        for name, h in new.items():
            old = self.health.get(name)
            if old and old.state != h.state: self.changes.appendleft((now, name, h.state, h.detail))
            elif old and old.pid and h.pid and old.pid != h.pid: self.changes.appendleft((now, name, "restarted", ""))
            self.history[name].append(h.ms or 0)
        self.health = new; self.sample_processes(); self.sample_host()
        self.requests = [a for a in read_audit("access", now - 1800) if a.kind == "request" and not a.probe]
        self.logins = sorted((a for a in read_audit("authentication", now - 3600) if a.kind == "login"), key=lambda a: -a.ts)
        self.problems = [g for g in group_errors(read_events(list(BY_NAME), now - 3600, "ERROR")) if not (g.note and g.note[0])]
        self.ready.set()

def title(text, w, extra=""): return bold(cyan(text)) + ("  " + dim(extra) if extra else "") 

def frame(s, w, h, picked=None, message=""):
    down = [c for c in COMPONENTS if s.health[c.name].state != "up"]
    head = green(bold(DOT + " ALL HEALTHY")) if not down else red(bold(DOT + " %d NOT HEALTHY" % len(down)))
    route = "through the load balancer" if E.get("INSTALL_LB") == "true" else "PingGateway direct"
    out = [pad("%s   %s" % (bold("PING PLATFORM"), head), w - 10) + dim(time.strftime("%H:%M:%S")), dim("%s  (%s)" % (PUBLIC, route)), ""]

    graph = max(0, min(30, w - 78))
    out.append(dim("  %-16s %-10s %9s  %s %6s  %8s  %-10s  %s" % ("COMPONENT", "STATUS", "RESPONSE", pad("", graph), "CPU", "MEMORY", "", "UP FOR")))
    for i, c in enumerate(COMPONENTS):
        x = s.health[c.name]; hue = {"up": green, "starting": yellow}.get(x.state, red)
        mem = s.mem.get(c.name)
        line = "%s %-16s %s %9s  %s %6s  %8s  %s  %s" % (hue(DOT), c.label, hue("%-10s" % x.state.replace("starting", "not ready")), "%d ms" % x.ms if x.ms is not None else "-",
            cyan(spark(s.history[c.name], graph, 100)) if graph else "", "%.0f%%" % s.cpu[c.name] if c.name in s.cpu else "-",
            size(mem) if mem else "-", bar(mem / s.host["total"]) if mem else " " * 10, duration(s.up[c.name]) if c.name in s.up else x.detail)
        out.append(paint("7", pad(plain(line), w - 1)) if picked == i and COLOR else line)
    out.append("")
    host = s.host
    out += ["  CPU %s %3.0f%%    Memory %s %3.0f%% of %s    Disk %s %3.0f%%, %s free" % (bar(host["cpu"]), host["cpu"] * 100, bar(host["mem"]),
            host["mem"] * 100, size(host["total"]), bar(host["disk"]), host["disk"] * 100, size(host["free"])), ""]

    now = time.time(); per = [0] * 30
    for a in s.requests: per[min(29, max(0, 29 - int((now - a.ts) / 60)))] += 1
    recent = [a for a in s.requests if a.ts > now - 300]; times = sorted(a.ms for a in recent)
    bad = sum(a.code >= 500 for a in recent)
    out.append("%s  %s  %s in 5 min   %s   %s" % (title("REQUESTS", w, "AM and IDM, last 30 min"), cyan(spark(per, 30)), bold(len(recent)),
               "typical %d ms, slowest %d ms" % (times[len(times) // 2], times[-1]) if times else dim("none"),
               red("%d server errors" % bad) if bad else green("no server errors")))
    out.append("")

    room = max(2, h - len(out) - 9)
    good = sum(a.ok for a in s.logins); refused = len(s.logins) - good
    out.append("%s  %s signed in, %s refused" % (title("SIGN-INS", w, "last hour"), green(good), (red if refused else str)(refused)))
    for a in s.logins[:max(1, min(5, room // 2))]:
        out.append("  %s  %s  %-22s %s" % (dim(clock(a.ts)), green("signed in") if a.ok else red("refused  "), a.user,
                   dim("%s, %s" % (a.realm, a.tree)) if a.ok or not a.node else "stopped at: %s" % a.node[0]))
    out.append("")
    out.append("%s  %s" % (title("NEEDS ATTENTION", w, "last hour"), "" if s.problems or s.changes else green("nothing")))
    for ts, name, state, detail in list(s.changes)[:3]:
        out.append("  %s  %-14s %s %s" % (dim(clock(ts)), BY_NAME[name].label, (green if state in ("up", "restarted") else red)("is " + state.replace("starting", "not ready") if state != "restarted" else state), detail))
    for g in s.problems[:max(1, room - room // 2)]:
        out.append("  %s  %-14s %s %s" % (dim(clock(g.last)), BY_NAME[g.comp].label, yellow("x%d" % g.count), g.note[1] if g.note else g.event.msg))
    if picked is not None:
        out = out[:h - 2] + [""] * max(0, h - 2 - len(out))
        out.append(message or dim("up/down ") + "choose" + dim("  l ") + "logs" + dim("  e ") + "errors" + dim("  i ") + "sign-ins" + dim("  t ") + "troubleshoot" + dim("  r ") + "restart" + dim("  s ") + "start" + dim("  q ") + "quit")
    return [clip(l, w - 1) for l in out]

def live(s, interval):
    fd = sys.stdin.fileno(); saved = termios.tcgetattr(fd); picked, message, ask, stop = 0, "", None, threading.Event()
    lock = threading.Lock(); wake = threading.Event()
    def worker():
        while not stop.is_set():
            try:
                with lock: s.collect()
            except Exception as e: s.changes.appendleft((time.time(), COMPONENTS[0].name, "not measured", str(e)))
            wake.wait(interval); wake.clear()
    def enter(): tty.setcbreak(fd); sys.stdout.write("\033[?1049h\033[?25l")
    def leave(): sys.stdout.write("\033[?25h\033[?1049l"); sys.stdout.flush(); termios.tcsetattr(fd, termios.TCSADRAIN, saved)
    def run(pause, *cmd):
        leave()
        try: subprocess.run(["bash"] + list(cmd))
        except KeyboardInterrupt: pass
        if pause:
            try: input(dim("\nEnter to go back to the monitor "))
            except (EOFError, KeyboardInterrupt): pass
        enter(); wake.set()
    print("Collecting..."); threading.Thread(target=worker, daemon=True).start()
    while not s.ready.wait(0.2): pass
    enter()
    try:
        while True:
            size_now = shutil.get_terminal_size()
            sys.stdout.write("\033[H" + "\033[K\r\n".join(frame(s, size_now.columns, size_now.lines, picked, message)) + "\033[K\033[J"); sys.stdout.flush()
            if not select.select([fd], [], [], 0.5)[0]: continue
            key = os.read(fd, 8).decode("utf-8", "ignore"); name = COMPONENTS[picked].name
            if ask:
                action, ask, message = ask, None, ""
                if key in "yY": run(True, "bin/platform8-control.sh", action, name)
            elif key in ("q", "Q"): return
            elif key in ("\033[A", "\033OA", "k"): picked = (picked - 1) % len(COMPONENTS)
            elif key in ("\033[B", "\033OB", "j"): picked = (picked + 1) % len(COMPONENTS)
            elif key in ("l", "\n", "\r"): run(False, "bin/platform8-logs.sh", name)
            elif key == "e": run(True, "bin/platform8-logs.sh", "--errors")
            elif key == "i": run(True, "bin/platform8-logs.sh", "--logins", "--since", "1d")
            elif key == "t": run(True, "bin/platform8-troubleshoot.sh")
            elif key in ("r", "s"):
                ask = "restart" if key == "r" else "start"
                message = yellow("%s %s? y = yes, any other key = no" % (ask.capitalize(), COMPONENTS[picked].label))
    except KeyboardInterrupt: pass
    finally: stop.set(); leave()

ap = argparse.ArgumentParser(prog="bin/platform8-monitor.sh", description="Live dashboard: health, response times, requests, sign-ins and problems. "
    "Keys: up/down to choose a component, then l logs, r restart, s start; e errors, i sign-ins, t troubleshoot, q quit.")
ap.add_argument("--once", action="store_true", help="print one snapshot; the exit code is 1 if a component is not healthy")
ap.add_argument("--json", action="store_true", help="the same as JSON, for scripts")
ap.add_argument("--interval", "-i", type=float, default=5, help="seconds between refreshes (default 5)")
o = ap.parse_args(); s = State()
if o.once or o.json or not (sys.stdin.isatty() and sys.stdout.isatty()):
    s.health = check_all(); s.sample_processes(); s.sample_host(); time.sleep(1); s.collect()
    if o.json: print(json.dumps({"healthy": all(h.state == "up" for h in s.health.values()),
        "components": {n: dict(state=h.state, response_ms=h.ms, cpu_percent=round(s.cpu.get(n, 0), 1), memory_mb=round(s.mem.get(n, 0)), up_seconds=round(s.up.get(n, 0))) for n, h in s.health.items()},
        "requests_30m": len(s.requests), "server_errors_30m": sum(a.code >= 500 for a in s.requests),
        "sign_ins_1h": sum(a.ok for a in s.logins), "refused_1h": sum(not a.ok for a in s.logins), "problems_1h": len(s.problems)}, indent=2))
    else: print("\n".join(frame(s, max(100, width()), 50)))
    sys.exit(0 if all(h.state == "up" for h in s.health.values()) else 1)
live(s, max(1, o.interval))
