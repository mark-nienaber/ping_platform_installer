import argparse, base64, os, re, sys, time
from core import *

HUE = {"am": "35", "idm": "34", "gateway": "36", "lb": "33"}
def tag(name): return paint(HUE.get(name, "32"), "%-9s" % name)
def paint_level(level): return {"ERROR": red, "WARN": yellow, "DEBUG": dim}.get(level, str)("%-5s" % level)

def show(e, full=False):
    text = e.msg if e.level in ("INFO", "DEBUG") else (red if e.level == "ERROR" else yellow)(e.msg)
    line = "%s  %s %s %s" % (dim(clock(e.ts)), tag(e.comp), paint_level(e.level), text)
    print(line if full or not sys.stdout.isatty() else clip(line, width()))
    if full:
        for m in e.more: print(dim(" " * 26 + m))
    elif e.level == "ERROR" and cause_of(e): print(clip(dim(" " * 26 + cause_of(e)), width()))

def show_request(a):
    code = (green if a.code < 400 else yellow if a.code < 500 else red)(a.code)
    slow = (yellow if a.ms >= 1000 else dim)("%6d ms" % a.ms)
    print(clip("%s  %s %s %-6s %s  %s  %s" % (dim(clock(a.ts)), tag(a.comp), code, a.method, slow, a.path, dim(a.user)), width() if sys.stdout.isatty() else 400))
def show_login(a):
    mark = green("signed in") if a.ok else red("REFUSED  ")
    print("%s  %s  %-24s realm %-8s journey %-22s %s" % (dim(clock(a.ts)), mark, a.user, a.realm, a.tree, dim("from " + a.ip) if a.ok or not a.node else "stopped at: " + a.node[0]))

def span(text):
    m = re.fullmatch(r"(\d+)([smhd]?)", text)
    if not m: raise argparse.ArgumentTypeError("use something like 30s, 15m, 2h or 1d")
    return int(m.group(1)) * {"s": 1, "m": 60, "h": 3600, "d": 86400, "": 60}[m.group(2)]

class Follow:
    """Yields new lines of a file as they arrive, across log rotation."""
    def __init__(self, path):
        self.path, self.rest = path, b""
        try: st = os.stat(path); self.pos, self.ino = st.st_size, st.st_ino
        except OSError: self.pos, self.ino = 0, None
    def lines(self):
        try:
            st = os.stat(self.path)
            if st.st_ino != self.ino or st.st_size < self.pos: self.pos, self.ino, self.rest = 0, st.st_ino, b""
            if st.st_size == self.pos: return []
            with open(self.path, "rb") as f: f.seek(self.pos); data = self.rest + f.read(4 << 20); self.pos = f.tell()
        except OSError: return []
        *lines, self.rest = data.split(b"\n")
        return [l.decode("utf-8", "replace") for l in lines]

def follow_events(names, keep, full):
    files = [(Follow(p), Parser(n)) for n in names for p in BY_NAME[n].logs]
    while True:
        time.sleep(0.5); batch = []
        for f, p in files:
            lines = f.lines()
            batch += [p.feed(l) for l in lines]
            if not lines: batch.append(p.flush())
        for e in sorted((e for e in batch if e and keep(e)), key=lambda e: e.ts): show(e, full)
        sys.stdout.flush()

def follow_audit(kind, keep, printer):
    files = [(Follow(p), c) for c, p in audit_files(kind)]
    while True:
        time.sleep(0.5)
        for f, c in files:
            for line in f.lines():
                try: a = Audit(c, json.loads(line))
                except (ValueError, KeyError, TypeError): continue
                if a.kind and keep(a): printer(a)
        sys.stdout.flush()

def errors_view(events, want_all):
    groups = group_errors(events)
    known = [g for g in groups if g.note and g.note[0]]; real = [g for g in groups if g not in known]
    for g in real + (known if want_all else []):
        print("%s %s  %s" % (red(sym("✖", "x")) if g not in known else dim("-"), bold(BY_NAME[g.comp].label),
              dim("%s, last at %s (%s)" % ("once" if g.count == 1 else "%d times" % g.count, clock(g.last), ago(g.last)))))
        print("  " + clip(g.event.msg, 220))
        if cause_of(g.event): print("  " + dim(clip(cause_of(g.event), 220)))
        if g.note: print("  %s %s" % (cyan("means:"), g.note[1]))
        if g.note and g.note[2]: print("  %s   %s" % (cyan("fix:"), g.note[2]))
        if g.event.tx: print("  %s %s" % (cyan("trace:"), "bin/platform8-logs.sh --trace " + g.event.tx))
        print()
    if not real: print(green(sym("✔", "ok")) + "  No errors that need attention")
    if known and not want_all: print(dim("%d known harmless kind(s) hidden; add --all to see them" % len(known)))

def trace_view(tx, names):
    """Everything any product recorded for one transaction, in order."""
    rows, tx = [], tx.split("/")[0]
    for kind in ("access", "authentication", "activity"):
        for a in read_audit(kind, 0):
            if a.tx.split("/")[0] != tx: continue
            if a.kind == "request": text = "%s %s -> %s, %d ms" % (a.method, a.path, a.code, a.ms)
            elif a.kind == "login": text = "%s %s (journey %s)" % ("signed in:" if a.ok else "REFUSED:", a.user, a.tree)
            else: text = a.what
            rows.append((a.ts, a.comp, text))
    for name in names:
        if not name.startswith("ds-"): continue
        for line in tail_lines("%s/%s/opendj/logs/ldap-access.audit.json" % (E["DS_DIR"], name[3:]), 64 << 20):
            if '"TransactionId"' not in line: continue
            try: r = json.loads(line)
            except ValueError: continue
            req, resp = r.get("request", {}), r.get("response", {})
            sent = [c.get("value", "") for c in req.get("controls", []) if c.get("control") == "TransactionId"]
            try: sent = base64.b64decode(sent[0]).decode() if sent else ""
            except ValueError: sent = ""
            if sent.split("/")[0] != tx: continue
            rows.append((iso(r["timestamp"]), name, "%s %s -> %s, %s ms" % (req.get("operation", ""), re.sub(r"(coreTokenId=)[^,]+", r"\1...", req.get("dn", "")), resp.get("statusCode", "?"), resp.get("elapsedTime", "?"))))
    for e in read_events(names, 0, "INFO"):
        if e.tx.split("/")[0] == tx: rows.append((e.ts, e.comp, "%s: %s" % (e.level, e.msg)))
    if not rows: print("Nothing recorded for transaction %s" % tx); return 1
    rows.sort(key=lambda r: r[0])
    for ts, comp, text in rows:
        print(clip("%s  %s %s" % (dim("+%5d ms" % ((ts - rows[0][0]) * 1000)), tag(comp), text), width() if sys.stdout.isatty() else 400))
    print(dim("%d steps, starting at %s" % (len(rows), clock(rows[0][0])))); return 0

def main():
    ap = argparse.ArgumentParser(prog="bin/platform8-logs.sh", formatter_class=argparse.RawDescriptionHelpFormatter,
        description="Every product's log as one readable timeline.",
        epilog="""examples:
  bin/platform8-logs.sh                         follow everything
  bin/platform8-logs.sh am idm --since 10m      what AM and IDM did in the last 10 minutes
  bin/platform8-logs.sh --errors                what went wrong, grouped and explained
  bin/platform8-logs.sh --logins                who signed in, and who was refused
  bin/platform8-logs.sh --requests --grep authenticate
  bin/platform8-logs.sh --trace ID              follow one request through AM, IDM and DS

components: ds """ + " ".join(BY_NAME))
    ap.add_argument("component", nargs="*", help="only these (default: all)")
    view = ap.add_mutually_exclusive_group()
    view.add_argument("--errors", action="store_true", help="group and explain errors (last 24h, or --since)")
    view.add_argument("--logins", action="store_true", help="show sign-ins")
    view.add_argument("--requests", action="store_true", help="show requests to AM and IDM with status and time")
    view.add_argument("--trace", metavar="ID", help="show one transaction across products")
    view.add_argument("--files", action="store_true", help="show where the log files are")
    ap.add_argument("--since", type=span, metavar="TIME", help="show this much history and stop, for example 15m or 2h")
    ap.add_argument("--follow", "-f", action="store_true", help="with --since: keep following afterwards")
    ap.add_argument("-n", type=int, default=20, help="lines of history before following (default 20)")
    ap.add_argument("--grep", metavar="TEXT", help="only lines that match (regular expression, any case)")
    ap.add_argument("--level", choices=["debug", "info", "warn", "error"], default="info", help="least important level to show")
    ap.add_argument("--full", action="store_true", help="show stack traces and do not shorten lines")
    ap.add_argument("--all", action="store_true", help="also show known harmless errors and health checks")
    o = ap.parse_args()

    alias = {"ig": ["gateway"], "tomcat": ["am"], "nginx": ["lb"], "ds": [n for n in BY_NAME if n.startswith("ds-")]}
    names = [n for c in o.component for n in alias.get(c, [c])] or list(BY_NAME)
    for n in names:
        if n not in BY_NAME: ap.error("unknown component '%s'; choose from: ds %s" % (n, " ".join(BY_NAME)))
    try: pattern = re.compile(o.grep or "", re.I)
    except re.error as e: ap.error("--grep: %s" % e)
    since = time.time() - (o.since or 86400)

    if o.files:
        for n in names:
            for p in BY_NAME[n].logs: print("%s %s" % (tag(n), p))
        return 0
    if o.trace: return trace_view(o.trace, names)
    if o.errors:
        errors_view([e for e in read_events(names, since, "ERROR") if pattern.search(e.msg)], o.all); return 0
    if o.logins or o.requests:
        kind, printer = ("authentication", show_login) if o.logins else ("access", show_request)
        def keep(a):
            if a.kind != ("login" if o.logins else "request") or a.comp not in names: return False
            if o.requests and a.probe and not o.all: return False
            return bool(pattern.search(a.user + " " + (a.tree if o.logins else "%s %s %s" % (a.method, a.path, a.code))))
        rows = sorted((a for a in read_audit(kind, since) if keep(a)), key=lambda a: a.ts)
        for a in rows if o.since else rows[len(rows) - min(o.n, len(rows)):]: printer(a)
        if not rows: print(dim("Nothing in this period"))
        if o.since and not o.follow: return 0
        print(dim("--- following; Ctrl+C to stop ---")); sys.stdout.flush(); follow_audit(kind, keep, printer)
    floor = LEVELS[o.level.upper()]
    def keep(e):
        if LEVELS[e.level] < floor or not pattern.search(e.msg + " ".join(e.more)): return False
        return o.all or o.level == "debug" or not (e.level == "ERROR" and (explain(e) or [0])[0])
    rows = [e for e in read_events(names, since, o.level.upper()) if keep(e)]
    for e in rows if o.since else rows[len(rows) - min(o.n, len(rows)):]: show(e, o.full)
    if o.since and not o.follow:
        if not rows: print(dim("Nothing in this period"))
        return 0
    print(dim("--- following; Ctrl+C to stop ---")); sys.stdout.flush()
    follow_events(names, keep, o.full)

try: sys.exit(main())
except KeyboardInterrupt: print(); sys.exit(0)
except BrokenPipeError: os.dup2(os.open(os.devnull, os.O_WRONLY), 1); sys.exit(0)
