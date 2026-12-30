import argparse, hashlib, http.cookiejar, os, pwd, secrets, subprocess, sys, tempfile, time, urllib.parse
from core import *

ap = argparse.ArgumentParser(prog="bin/platform8-troubleshoot.sh", description="Find out what is wrong with the installed platform, why, and how to fix it. "
    "Changes nothing unless you use --fix. The exit code is 1 if a problem was found.")
ap.add_argument("--fix", action="store_true", help="offer to apply each fix that is safe to automate")
ap.add_argument("--yes", "-y", action="store_true", help="with --fix: apply them without asking")
ap.add_argument("--report", metavar="FILE", help="also save the result to share; read it first, it can contain user names")
o = ap.parse_args()

Problem = collections.namedtuple("Problem", "what why fix command")
problems, transcript, blocked = [], [], set()
def say(text=""): transcript.append(plain(text)); print(text); sys.stdout.flush()
def group(text): say("\n" + bold(text))
def good(what, detail=""): say("  %s  %-24s %s" % (green(sym("✔", "ok")), what, dim(detail)))
def skip(what, detail): say("  %s  %-24s %s" % (dim("-"), what, dim(detail)))
def note(what, detail): say("  %s  %-24s %s" % (yellow(sym("⚠", "!")), what, detail))
def bad(what, why, fix, command=None):
    """command is a list to run for --fix; leave it out if a person must decide."""
    problems.append(Problem(what, why, fix, command)); say("  %s  %-24s %s" % (red(sym("✖", "x")), what, why))
def shell(*cmd, **kw): return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True, **kw)

# ---- the host ---------------------------------------------------------------
def java_major(home):
    try: m = re.search(r'version "(\d+)', shell(home + "/bin/java", "-version").stdout)
    except OSError: return 0
    return int(m.group(1)) if m else 0

def check_host():
    group("Host and settings")
    d = shutil.disk_usage(E["BASE_INSTALL_DIR"]); used = 100 - d.free * 100 // d.total
    if used < 90: good("Disk", "%d%% used, %.1f GB free" % (used, d.free / 2**30))
    else: bad("Disk", "%d%% used; DS stops accepting writes when the disk is nearly full" % used, "See what is big: sudo du -xh --max-depth=2 %s %s | sort -h | tail" % (E["BASE_INSTALL_DIR"], E["TOMCAT_DIR"]))
    mem = {l.split(":")[0]: int(l.split()[1]) // 1024 for l in open("/proc/meminfo")}
    if mem["MemAvailable"] > 400: good("Memory", "%d MB available" % mem["MemAvailable"])
    else: bad("Memory", "only %d MB available, so products can be slow or be killed" % mem["MemAvailable"], "See what uses it: ps aux --sort=-rss | head")
    try: killed = shell("sudo", "-n", "journalctl", "-k", "-b", "--no-pager", "-o", "cat").stdout
    except OSError: killed = ""
    killed = re.findall(r"Killed process \d+ \((java|\S*tomcat\S*)\)", killed)
    if killed: bad("Killed by Linux", "Java was killed %d time(s) since boot because memory ran out" % len(killed), "Add memory or lower -Xmx, then: bin/platform8-control.sh start")
    names = [E[k] for k in ("AM_HOSTNAME", "IDM_HOSTNAME", "PLATFORM_HOSTNAME", "CTS_HOSTNAME", "AMCONFIG_HOSTNAME", "AMIDMREPO_HOSTNAME")]
    lost = []
    for n in names:
        try: socket.getaddrinfo(n, None)
        except OSError: lost.append(n)
    if lost: bad("Hostnames", "do not resolve: " + ", ".join(lost), "bin/platform8-setup.sh hosts", ["bin/platform8-setup.sh", "hosts"])
    else: good("Hostnames", "all resolve")
    ds, idm = java_major(E["DS_JAVA_HOME"]), java_major(E["IDM_JAVA_HOME"])
    if ds >= 25 and idm == 21: good("Java", "%d for DS, AM and the gateway; %d for IDM" % (ds, idm))
    else: bad("Java", "DS needs 25 and IDM needs 21, but found %s and %s" % (ds or "none", idm or "none"), "bin/platform8-setup.sh java", ["bin/platform8-setup.sh", "java"])
    # One command run as root leaves files that the services cannot write
    dirs = [E[k] for k in ("DS_DIR", "AM_DIR", "AM_FBC", "IDM_EXTRACT_DIR", "IG_CFG_DIR") if os.path.isdir(E[k])]
    try: pwd.getpwnam(E["INSTALL_USER"])
    except KeyError: bad("File ownership", "user %s does not exist" % E["INSTALL_USER"], "Check INSTALL_USER in platformconfig.env"); return
    stray = shell("sudo", "-n", "find", *dirs, "!", "-user", E["INSTALL_USER"], "-print").stdout.split("\n")[:-1]
    if stray: bad("File ownership", "%d file(s) do not belong to %s, for example %s" % (len(stray), E["INSTALL_USER"], stray[0]),
                  "sudo chown -R %s %s" % (E["INSTALL_USER"], " ".join(dirs)), ["sudo", "chown", "-R", E["INSTALL_USER"]] + dirs)
    else: good("File ownership", "everything belongs to " + E["INSTALL_USER"])

# ---- the products, in the order they depend on each other ---------------------
NEEDS = {"am": ["ds-config", "ds-cts", "ds-idrepo"], "idm": ["ds-idrepo"], "lb": ["gateway"]}
def check_products():
    group("Products")
    health = check_all()
    for c in COMPONENTS:
        h = health[c.name]; missing = [BY_NAME[n].label for n in NEEDS.get(c.name, []) if n in blocked]
        if h.state == "up": good(c.label, "answers on port %d in %d ms" % (c.port, h.ms)); continue
        blocked.add(c.name)
        if missing:
            # Not a second problem: it will not work until the first one is fixed
            say("  %s  %-24s %s" % (yellow(sym("↳", ">")), c.label, "%s, and it needs %s first" % (h.detail, ", ".join(missing))))
            continue
        why = h.detail
        errors = [g for g in group_errors(read_events([c.name], time.time() - 3600, "ERROR")) if not (g.note and g.note[0])]
        if h.state == "down" and port_open(c.port):
            who = re.search(r'users:\(\("([^"]+)",pid=(\d+)', shell("sudo", "-n", "ss", "-ltnpH", "sport = :%d" % c.port).stdout)
            bad(c.label, "port %d is taken by %s" % (c.port, "%s (pid %s)" % who.groups() if who else "another program"), "Stop that program, then: bin/platform8-control.sh start " + c.name); continue
        if errors: why += "; last error: " + (errors[0].note[1] if errors[0].note else errors[0].event.msg)
        if h.state == "down" and sum(x.state == "down" for x in health.values()) > 1:
            bad(c.label, why, "bin/platform8-control.sh start", ["bin/platform8-control.sh", "start"]); continue
        action = "start" if h.state == "down" else "restart"
        bad(c.label, why if h.state == "down" else "is running but gives " + why, "bin/platform8-control.sh %s %s" % (action, c.name), ["bin/platform8-control.sh", action, c.name])

def check_directories():
    """A listening port is not enough: ask each DS a question with the password we have."""
    names = [n for n in BY_NAME if n.startswith("ds-") and n not in blocked]
    with tempfile.NamedTemporaryFile("w") as pw:
        pw.write(E["DS_ADMIN_PASSWORD"]); pw.flush()
        def ask(n):
            return shell("%s/%s/opendj/bin/ldapsearch" % (E["DS_DIR"], n[3:]), "--hostname", "localhost", "--port", str(BY_NAME[n].port), "--useSsl", "--trustAll",
                "--bindDn", E["DS_ADMIN_DN"], "--bindPassword:file", pw.name, "--baseDn", "", "--searchScope", "base", "(objectClass=*)", "vendorVersion", timeout=40)
        with ThreadPoolExecutor(3) as pool: answers = dict(zip(names, pool.map(ask, names)))
    wrong = [n for n in names if answers[n].returncode == 49]; other = [n for n in names if answers[n].returncode not in (0, 49)]
    if wrong: bad("DS sign-in", "%s refused the password of %s" % (", ".join(wrong), E["DS_ADMIN_DN"]), "Set DS_ADMIN_PASSWORD in platformconfig.env to the current password")
    if other: bad("DS queries", "%s: %s" % (other[0], answers[other[0]].stdout.strip().split("\n")[-1][:160]), "bin/platform8-logs.sh %s --errors" % other[0])
    if names and not wrong and not other: good("DS queries", "%d of 3 answer with the configured password" % len(names))

# ---- do what users do ---------------------------------------------------------
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k): return None
class Browser:
    def __init__(self):
        self.open = urllib.request.build_opener(urllib.request.HTTPSHandler(context=TLS), urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()), NoRedirect()).open
    def call(self, method, path, body=None, headers=None):
        head = {"User-Agent": AGENT, "Accept-API-Version": "protocol=2.1,resource=2.1"}; head.update(headers or {})
        if isinstance(body, dict): body = urllib.parse.urlencode(body).encode(); head["Content-Type"] = "application/x-www-form-urlencoded"
        elif method == "POST": body = body or b"{}"; head.setdefault("Content-Type", "application/json")
        try: r = self.open(urllib.request.Request(PUBLIC + path, data=body, headers=head, method=method), timeout=20)
        except urllib.error.HTTPError as e: r = e
        except Exception as e: return 0, {"message": str(e)}, ""
        text = r.read().decode("utf-8", "replace")
        try: data = json.loads(text)
        except ValueError: data = {}
        return r.status if hasattr(r, "status") else r.code, data if isinstance(data, dict) else {}, r.headers.get("Location") or ""

def check_sign_in():
    group("Sign-in, the way a user does it, through %s" % PUBLIC)
    if blocked: skip("Sign-in tests", "not run until the products above are up"); return
    b = Browser()
    for wait in (6, 6, 6, 0):
        code, r, _ = b.call("POST", "/am/json/realms/root/authenticate", None, {"X-OpenAM-Username": "amadmin", "X-OpenAM-Password": E["DEFAULT_PASSWORD"]})
        if 0 < code < 500: break
        time.sleep(wait)    # AM needs a moment to reconnect after DS restarts
    if code == 401: bad("Admin password", "AM refused amadmin", "If you changed the password, set DEFAULT_PASSWORD in platformconfig.env to the new one"); return
    if code != 200 or "tokenId" not in r: bad("Admin sign-in", "AM gives HTTP %s" % (code or "no answer"), "bin/platform8-logs.sh am --errors"); return
    good("Admin password", "amadmin can sign in to AM"); session = r["tokenId"]
    try: check_admin_console(b, session)
    finally: b.call("POST", "/am/json/realms/root/sessions/?_action=logout", None, {"Accept-API-Version": "resource=3.1, protocol=1.0"})
    code, r, _ = Browser().call("POST", "/am/json/realms/root/realms/%s/authenticate?authIndexType=service&authIndexValue=PlatformLogin" % E["REALM_NAME"])
    if code == 200 and r.get("callbacks"): good("End-user sign-in page", "journey PlatformLogin asks for the user name")
    else: bad("End-user sign-in page", "journey PlatformLogin gives HTTP %s %s" % (code, r.get("message", "")), "Create the journeys again: bash am/configure_journeys.sh")

def check_admin_console(b, session):
    """The console gets an OAuth token from AM and uses it on IDM, so test that."""
    client = "/am/json/realms/root/realm-config/agents/OAuth2Client/idm-admin-ui"
    code, r, _ = b.call("GET", client, None, {"Accept-API-Version": "protocol=2.0,resource=1.0"})
    uris = (r.get("coreOAuth2ClientConfig") or {}).get("redirectionUris") or []
    if isinstance(uris, dict): uris = uris.get("value", [])
    uris = [u for u in uris if u.startswith(PUBLIC)]
    if not uris: bad("Admin console sign-in", "OAuth client idm-admin-ui is missing or has no address on this host", "Configure AM again: bash am/configure_am_rest.sh"); return
    verifier = secrets.token_urlsafe(48); challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    _, _, where = b.call("POST", "/am/oauth2/authorize", dict(client_id="idm-admin-ui", response_type="code", scope="openid fr:idm:*", redirect_uri=uris[0], state="x",
        code_challenge=challenge, code_challenge_method="S256", decision="allow", csrf=session))
    answer = urllib.parse.parse_qs(urllib.parse.urlparse(where).query)
    code, r, _ = b.call("POST", "/am/oauth2/access_token", dict(grant_type="authorization_code", client_id="idm-admin-ui", code=answer.get("code", [""])[0], redirect_uri=uris[0], code_verifier=verifier))
    if code != 200: bad("Admin console sign-in", "AM gives no token: %s" % (answer.get("error_description", [""])[0] or r.get("error_description") or "HTTP %s" % code), "bin/platform8-logs.sh am --errors"); return
    token = {"Authorization": "Bearer " + r["access_token"], "Accept-API-Version": "resource=1.0"}
    for path, what in (("/openidm/info/login", "who the user is"), ("/openidm/ui/theme/?_queryFilter=true", "the theme")):
        code, r, _ = b.call("GET", path, None, token)
        if code == 200 and path.endswith("login") and "internal/role/openidm-admin" not in json.dumps(r):
            bad("Admin console sign-in", "IDM accepts amadmin but does not see an administrator, so the console says Forbidden", "Compare idm/ in this repo with %s/conf" % E["IDM_EXTRACT_DIR"]); return
        if code != 200: bad("Admin console sign-in", "IDM refuses the token (HTTP %s) when the console asks for %s" % (code, what), "Compare idm/configure.py with %s/conf/access.json" % E["IDM_EXTRACT_DIR"]); return
    good("Admin console sign-in", "AM gives a token and IDM accepts it as administrator")

def check_public():
    code, _, body = http_get(PUBLIC + "/openidm/info/ping")
    if code == 200:
        state = json.loads(body).get("state", "?")
        good("IDM services", "all started") if state == "ACTIVE_READY" else bad("IDM services", "IDM says %s: some of its services did not start" % state, "bin/platform8-logs.sh idm --errors")
    ctx = ssl.create_default_context(cafile=E["IG_CA_CERT_FILE"]) if os.path.exists(E["IG_CA_CERT_FILE"]) else None
    if not ctx: return
    try:
        with ctx.wrap_socket(socket.create_connection((E["PLATFORM_HOSTNAME"], int(E["IG_HTTPS_PORT"])), 5), server_hostname=E["PLATFORM_HOSTNAME"]) as s: cert = s.getpeercert()
        days = int((ssl.cert_time_to_seconds(cert["notAfter"]) - time.time()) / 86400)
        if days > 14: good("Certificate", "matches %s, valid for %d more days" % (E["PLATFORM_HOSTNAME"], days))
        else: bad("Certificate", "expires in %d days" % days, "Replace the key pair in %s, or reinstall with --force" % E["IG_KEY_DIR"])
    except ssl.SSLCertVerificationError as e: bad("Certificate", e.verify_message, "Replace the key pair in %s, or reinstall with --force" % E["IG_KEY_DIR"])
    except OSError: pass    # already reported as a product that is down

def check_logs():
    group("Errors in the last hour")
    groups = [g for g in group_errors(read_events(list(BY_NAME), time.time() - 3600, "ERROR")) if not (g.note and g.note[0])]
    for g in groups[:6]:
        note("%s x%d" % (BY_NAME[g.comp].label, g.count), "%s, %s" % (clip(g.note[1] if g.note else g.event.msg, 130), ago(g.last)))
        if g.note and g.note[2]: say("     %s %s" % (cyan("fix:"), g.note[2]))
    if groups: say(dim("     Details: bin/platform8-logs.sh --errors"))
    else: good("Logs", "nothing that needs attention")

def summary():
    say()
    if not problems: say(green(bold("The platform works."))); return
    say(bold(red("%d problem%s." % (len(problems), "" if len(problems) == 1 else "s"))) + (" Start with the first; later ones may follow from it." if len(problems) > 1 else ""))
    for i, p in enumerate(problems, 1): say("\n  %d. %s: %s\n     %s %s" % (i, bold(p.what), p.why, cyan("fix:"), p.fix))

def apply_fixes():
    done, seen = 0, []
    for p in problems:
        if not p.command or p.command in seen: continue
        seen.append(p.command)
        if not o.yes:
            try: reply = input("\n%s\n  Run: %s ? [y/N] " % (bold(p.what), p.fix))
            except (EOFError, KeyboardInterrupt): print(); break
            if reply.strip().lower() not in ("y", "yes"): continue
        done += 1; print(cyan("> " + " ".join(p.command))); subprocess.run(p.command)
    if not done: print(dim("\nNothing was changed.")); return 1
    print(bold("\nChecking again...")); return subprocess.run([sys.executable, os.path.abspath(__file__)]).returncode

if not any(os.path.isdir(E[k]) for k in ("DS_DIR", "IDM_EXTRACT_DIR")):
    sys.exit("There is no platform in %s. To check this host before installing: bin/validate-platform8.sh" % E["BASE_INSTALL_DIR"])
try:
    check_host(); check_products(); check_directories(); check_sign_in(); check_public(); check_logs(); summary()
    if o.report:
        with open(os.open(o.report, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            f.write("Ping platform report, %s\n%s\n" % (time.strftime("%Y-%m-%d %H:%M"), " ".join(os.uname()[0:3:2])) + "\n".join(transcript) + "\n\nErrors in the last 24 hours\n\n")
            f.write(plain(shell("bash", "bin/platform8-logs.sh", "--errors").stdout))
        print("\nSaved: " + o.report)
    sys.exit(apply_fixes() if o.fix and problems else 1 if problems else 0)
except KeyboardInterrupt: print(); sys.exit(130)
