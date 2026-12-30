"""What the monitor, logs and troubleshoot tools share: the components, their
health, and one reader for the log format of every product."""
import base64, collections, datetime as dt, glob, json, os, re, shutil, socket, ssl, subprocess, sys, time
import urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

E = os.environ
PUBLIC = E.get("PUBLIC_URL", "")
AGENT = "ping-platform-tools"
Component = collections.namedtuple("Component", "name label port url logs")
COMPONENTS = []
for _l in E.get("PLATFORM_COMPONENTS", "").splitlines():
    n, label, port, url, logs = _l.split("\t")
    COMPONENTS.append(Component(n, label, int(port), url, [f for f in logs.split(":") if f]))
BY_NAME = {c.name: c for c in COMPONENTS}

# ---- colour -----------------------------------------------------------------
COLOR = sys.stdout.isatty() and not E.get("NO_COLOR") and E.get("TERM", "dumb") != "dumb"
UTF8 = (sys.stdout.encoding or "").lower().replace("-", "") == "utf8"
def paint(code, text): return "\033[%sm%s\033[0m" % (code, text) if COLOR else str(text)
def red(t): return paint("31", t)
def green(t): return paint("32", t)
def yellow(t): return paint("33", t)
def cyan(t): return paint("36", t)
def dim(t): return paint("2", t)
def bold(t): return paint("1", t)
def sym(fancy, plain): return fancy if UTF8 else plain
def plain(text): return re.sub(r"\033\[[0-9;]*m", "", text)
def width(): return shutil.get_terminal_size((110, 40)).columns
def clip(text, n):
    """Cut text to n visible characters, keeping its colours intact."""
    if len(plain(text)) <= n: return text
    out, seen = "", 0
    for part in re.split(r"(\033\[[0-9;]*m)", text):
        if part.startswith("\033"): out += part; continue
        take = part[:max(0, n - 1 - seen)]
        out += take; seen += len(take)
    return out + sym("…", "~") + ("\033[0m" if COLOR else "")
def pad(text, n): return text + " " * max(0, n - len(plain(text)))

# ---- health -----------------------------------------------------------------
TLS = ssl.create_default_context(); TLS.check_hostname = False; TLS.verify_mode = ssl.CERT_NONE

def http_get(url, timeout=5):
    """(status, milliseconds, body); status is 0 if nothing answered."""
    start = time.time()
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": AGENT}), timeout=timeout, context=TLS)
        code, body = r.status, r.read(65536)
    except urllib.error.HTTPError as e: code, body = e.code, b""
    except Exception: code, body = 0, b""
    return code, int((time.time() - start) * 1000), body

def port_open(port):
    try: socket.create_connection(("127.0.0.1", int(port)), 2).close(); return True
    except OSError: return False

def find_pids():
    """Map component name to pid, reading the process list once."""
    marks = {"am": "org.apache.catalina.startup.Bootstrap", "idm": "org.forgerock.openidm.launcher.Main",
             "gateway": "org.forgerock.openig.standalone.Start", "lb": "nginx: master",
             "paz": E.get("PAZ_DIR", "?") + "/", "pap": E.get("PAP_DIR", "?") + "/"}
    pids = {}
    for path in glob.glob("/proc/[0-9]*/cmdline"):
        try: cmd = open(path, "rb").read().replace(b"\0", b" ").decode("utf-8", "replace")
        except OSError: continue
        for c in COMPONENTS:
            if c.name.startswith("ds-"): hit = "DirectoryServer" in cmd and "%s/%s/opendj" % (E["DS_DIR"], c.name[3:]) in cmd
            elif c.name == "lb": hit = marks["lb"] in cmd
            else: hit = "java" in cmd.split(" ")[0] and marks[c.name] in cmd
            if hit: pids.setdefault(c.name, int(path.split("/")[2]))
    return pids

Health = collections.namedtuple("Health", "state ms detail pid")
def check(c, pids):
    pid = pids.get(c.name)
    if c.url:
        code, ms, _ = http_get(c.url)
        if code == 200: return Health("up", ms, "", pid)
        detail = "HTTP %d" % code if code else "no answer"
    else:
        start = time.time()
        if port_open(c.port): return Health("up", int((time.time() - start) * 1000), "", pid)
        detail = "port %d closed" % c.port
    return Health("starting" if pid else "down", None, detail if pid else "not running", pid)

def check_all():
    pids = find_pids()
    with ThreadPoolExecutor(len(COMPONENTS)) as pool:
        return dict(zip([c.name for c in COMPONENTS], pool.map(lambda c: check(c, pids), COMPONENTS)))

# ---- log parsing ------------------------------------------------------------
LEVELS = {"DEBUG": 0, "INFO": 1, "WARN": 2, "ERROR": 3}
def level_of(word):
    word = word.upper()
    if word in ("ERROR", "SEVERE", "FATAL", "CRITICAL", "CRIT", "ALERT", "EMERG"): return "ERROR"
    if word in ("WARN", "WARNING", "SEVERE_WARNING", "MILD_WARNING"): return "WARN"
    return "DEBUG" if word in ("DEBUG", "TRACE", "FINE", "FINER", "FINEST", "MESSAGE") else "INFO"

class Event:
    __slots__ = ("ts", "comp", "level", "msg", "more", "tx")
    def __init__(self, ts, comp, level, msg, tx=""): self.ts, self.comp, self.level, self.msg, self.more, self.tx = ts, comp, level, msg, [], tx

MONTHS = {m: i + 1 for i, m in enumerate("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split())}
def iso(text):
    text = text.replace(",", ".").replace("Z", "+00:00")
    text = re.sub(r"\.(\d+)", lambda m: "." + (m.group(1) + "000000")[:6], text)
    return dt.datetime.fromisoformat(text).timestamp()
def local(*parts): return dt.datetime(*map(int, parts)).timestamp()

DS_LINE = re.compile(r"\[(\d+)/(\w{3})/(\d{4}):(\d\d):(\d\d):(\d\d) ([+-]\d\d)(\d\d)\] category=(\S+) severity=(\S+) msgID=\S+ msg=(.*)")
TOMCAT_LINE = re.compile(r"(\d\d)-(\w{3})-(\d{4}) (\d\d):(\d\d):(\d\d)\.(\d+) (\w+) \[.*?\] (\S+) (.*)")
AM_HEAD = re.compile(r"(\S+): (\d{4}-\d\d-\d\dT[\d:.,]+(?:Z|[+-]\d\d:?\d\d)): Thread\[.*?\](?:: TransactionId\[(.*?)\])?")
AM_BODY = re.compile(r"(ERROR|WARNING|MESSAGE|INFO): ?(.*)")
GATEWAY_HEAD = re.compile(r"(\d{4}-\d\d-\d\dT[\d:.,]+Z) \| (\w+)")
NGINX_LINE = re.compile(r"(\d{4})/(\d\d)/(\d\d) (\d\d):(\d\d):(\d\d) \[(\w+)\] \S+ (.*)")

class Parser:
    """Turns the lines of one file into Events. Lines that do not start a new
    event (stack traces, wrapped text) are added to the one before."""
    def __init__(self, comp): self.comp, self.cur = comp, None
    def flush(self):
        e, self.cur = self.cur, None
        return e if e and e.msg else None
    def feed(self, line):
        line = line.rstrip("\n"); new = None
        try: new = self.start(line)
        except (ValueError, KeyError): pass
        if new:
            done = self.flush(); self.cur = new
            return done
        if self.cur: self.extend(line)
        return None
    def start(self, s):
        c = self.comp
        if s.startswith('{"'):
            r = json.loads(s)
            if "formattedMessage" not in r: return None
            e = Event(r["timestamp"] / 1000, c, level_of(r["level"]), r["formattedMessage"].strip().split("\n")[0], (r.get("mdc") or {}).get("transactionId", ""))
            if r.get("throwable"):
                t = r["throwable"]; e.more = [("%s: %s" % (t.get("className", ""), t.get("message", ""))) if isinstance(t, dict) else str(t)]
            return e
        m = DS_LINE.match(s)
        if m:
            d, mon, y, H, M, S, oh, om, cat, sev, msg = m.groups()
            zone = dt.timezone(dt.timedelta(hours=int(oh), minutes=int(oh[0] + om)))
            return Event(dt.datetime(int(y), MONTHS[mon], int(d), int(H), int(M), int(S), tzinfo=zone).timestamp(), c, level_of(sev), msg)
        m = TOMCAT_LINE.match(s)
        if m:
            d, mon, y, H, M, S, ms, lev, src, msg = m.groups()
            return Event(local(y, MONTHS[mon], d, H, M, S, ms.ljust(6, "0")), c, level_of(lev), "%s: %s" % (src.split(".")[-2] if "." in src else src, msg))
        m = AM_HEAD.match(s)
        if m: return Event(iso(re.sub(r"([+-]\d\d)(\d\d)$", r"\1:\2", m.group(2))), c, "INFO", "", m.group(3) or "")
        m = GATEWAY_HEAD.match(s)
        if m: return Event(iso(m.group(1)), c, level_of(m.group(2)), "")
        m = NGINX_LINE.match(s)
        if m: return Event(local(*m.groups()[:6]), c, level_of(m.group(7)), re.sub(r"^\*\d+ ", "", m.group(8)))
        return None
    def extend(self, s):
        e, s = self.cur, re.sub(r"^\s*\| ?|^\[CONTINUED\]", "", s).strip()
        if not s: return
        if not e.msg:
            m = AM_BODY.match(s)
            if m: e.level, e.msg = level_of(m.group(1)), m.group(2)
            elif " | " not in s: e.msg = s      # the gateway's "thread | logger | route" line is skipped
        elif len(e.more) < 40: e.more.append(s)

# ---- audit: who signed in, and every request ---------------------------------
def audit_files(kind):
    return [(c, p) for c, p in (("am", E.get("AM_DIR", "") + "/var/audit/%s.audit.json" % kind),
                                ("am", E.get("AM_FBC", "") + "/var/audit/%s.audit.json" % kind),
                                ("idm", E.get("IDM_EXTRACT_DIR", "") + "/audit/%s.audit.json" % kind)) if os.path.isfile(p)]

LAST_NODE = {}   # sign-in in progress -> the last journey step it passed
class Audit:
    """One audit record in a common shape. kind is login, request or change."""
    def __init__(self, comp, r):
        self.comp, self.kind, self.ts = comp, None, iso(r["timestamp"])
        self.tx, self.user = r.get("transactionId") or "", r.get("userId") or ""
        if self.user.startswith("id="): self.user = self.user[3:].split(",")[0]
        name, resp = r.get("eventName", ""), r.get("response") or {}
        self.realm = r.get("realm", "")
        info = ((r.get("entries") or [{}])[0] or {}).get("info", {}) if name.startswith("AM-") else {}
        tracking = (r.get("trackingIds") or [""])[0]
        if name == "AM-NODE-LOGIN-COMPLETED": LAST_NODE[tracking] = (info.get("displayName", "?"), str(info.get("nodeOutcome", "")))
        if name == "AM-TREE-LOGIN-COMPLETED":
            self.node = LAST_NODE.pop(tracking, None)
            self.kind, self.ok = "login", r.get("result") == "SUCCESSFUL"
            self.user, self.tree, self.ip = ", ".join(r.get("principal") or ["(unknown)"]), info.get("treeName", "?"), info.get("ipAddress", "")
        elif "http" in r and "status" in resp and name != "AM-ACCESS-ATTEMPT":
            req = r["http"]["request"]
            self.kind, self.method = "request", req.get("method", "")
            self.path = re.sub(r"^https?://[^/]+", "", req.get("path", "")).split("?")[0]
            code = str(resp.get("statusCode") or "")
            self.code = int(code) if code.isdigit() else (200 if resp["status"] == "SUCCESSFUL" else 500)
            self.ms = resp.get("elapsedTime") or 0
            agent = "".join((req.get("headers") or {}).get("user-agent", []))
            self.probe = AGENT in agent or (agent.startswith("curl") and self.path.endswith(("/info/ping", "/serverinfo/*")))
        elif r.get("operation") and "objectId" in r:
            self.kind, self.what = "change", "%s %s" % (r["operation"], r["objectId"])

def read_audit(kind, since):
    for comp, path in audit_files(kind):
        for line in tail_lines(path):
            try: a = Audit(comp, json.loads(line))
            except (ValueError, KeyError, TypeError): continue
            if a.kind and a.ts >= since: yield a

# ---- reading files ----------------------------------------------------------
def tail_lines(path, max_bytes=16 << 20):
    """The lines in the last part of a file, using sudo if we may not read it."""
    try:
        with open(path, "rb") as f:
            size = f.seek(0, 2); f.seek(max(0, size - max_bytes))
            if size > max_bytes: f.readline()
            data = f.read()
    except PermissionError: data = subprocess.run(["sudo", "-n", "tail", "-c", str(max_bytes), path], capture_output=True).stdout
    except OSError: return []
    return data.decode("utf-8", "replace").splitlines()

def read_events(names, since=0, level="INFO"):
    events = []
    for name in names:
        for path in BY_NAME[name].logs:
            p = Parser(name)
            for e in [p.feed(l) for l in tail_lines(path)] + [p.flush()]:
                if e and e.ts >= since and LEVELS[e.level] >= LEVELS[level]: events.append(e)
    return sorted(events, key=lambda e: e.ts)

# ---- errors we can explain --------------------------------------------------
# (pattern, harmless?, what it means, what to do)
KNOWN = [
    (r"prompt parameter equals none", True, "The UI checks for an existing session before showing the sign-in page", ""),
    (r"checkThreadLocalMapForLeaks|clearReferences|WebappClassLoaderBase", True, "Tomcat clean-up messages when AM stops", ""),
    (r"unable to create log message provider", True, "AM prints this at start-up, on healthy installs too", ""),
    (r"Persistent search failed|Unable to start persistent search", True, "AM lost its connection to DS, usually because DS restarted. It reconnects by itself", ""),
    (r"Failed to acquire LDAP connection|scanning for the next triggers", True, "IDM could not reach DS idrepo, usually because DS restarted. It reconnects by itself", ""),
    (r"HttpClosedException|Connection was closed|Connection reset|prematurely closed", True, "The other side closed the connection, usually during a restart", ""),
    (r"No client profile|Not able to get client from OpenAM|Unable to get Client Registration", False, "An application asked for a sign-in with an OAuth client ID that AM does not have", "Compare the client_id the application sends with the OAuth 2.0 clients in that realm"),
    (r"OutOfMemoryError", False, "Java ran out of heap memory", "Raise -Xmx for this product and restart it"),
    (r"Unsupported class file major version", False, "IDM is running on a Java newer than it supports", "Set IDM_JAVA_HOME to Java 21, then: bin/platform8-control.sh restart idm"),
    (r"Address already in use|BindException", False, "Another program has the port", "Find it with: sudo ss -ltnp"),
    (r"No space left on device|disk.*(full|low) threshold", False, "The disk is full, and DS refuses writes", "Free some space, then restart the platform"),
    (r"PKIX path|unable to find valid certification path|SSLHandshakeException", False, "A certificate is not trusted by the product that is connecting", "Check the trust store; a reinstall with --force recreates all certificates"),
    (r"UnknownHostException", False, "A hostname does not resolve", "bin/platform8-setup.sh hosts"),
    (r"Connection refused", False, "It could not reach another component", "bin/platform8-control.sh status"),
]
def explain(event):
    text = event.msg + " " + " ".join(event.more)
    for pattern, harmless, meaning, action in KNOWN:
        if re.search(pattern, text, re.I): return harmless, meaning, action
    return None

Group = collections.namedtuple("Group", "comp count first last event note")
def group_errors(events):
    """Fold repeats of the same error together, newest first."""
    groups = collections.OrderedDict()
    for e in events:
        if e.level != "ERROR": continue
        note = explain(e)
        key = (e.comp, note[1]) if note else (e.comp, re.sub(r"[0-9a-f]{8}-[0-9a-f-]{20,}|0x\w+|\d+", "#", e.msg)[:120])
        old = groups.get(key)
        groups[key] = Group(e.comp, old.count + 1 if old else 1, old.first if old else e.ts, e.ts, e, note)
    return sorted(groups.values(), key=lambda g: -g.last)

def cause_of(e):
    """The most telling line under an error: its cause, not the stack frames."""
    lines = [m for m in e.more if not re.match(r"at |\.\.\. \d+", m)]
    causes = [m for m in lines if m.startswith("Caused by")] or lines
    return causes[-1] if causes else ""

def clock(ts): return dt.datetime.fromtimestamp(ts).strftime("%H:%M:%S")
def ago(ts):
    s = max(0, int(time.time() - ts))
    return "%ds ago" % s if s < 60 else "%dm ago" % (s // 60) if s < 3600 else "%dh ago" % (s // 3600) if s < 86400 else "%dd ago" % (s // 86400)
