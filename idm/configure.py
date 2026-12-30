"""Apply the platform's settings to a freshly unzipped PingIDM.

Usage: configure.py <openidm directory>   (settings come from platformconfig.env, through the environment)

It edits the files that come with the product, so everything not mentioned here keeps the
defaults of the installed version. Only conf/authentication.json is replaced as a whole.
"""
import json, os, sys

HOME = sys.argv[1]
HERE = os.path.dirname(os.path.abspath(__file__))
E = os.environ


def load(path):
    with open(os.path.join(HOME, path)) as f: return json.load(f)


def save(path, data):
    with open(os.path.join(HOME, path), "w") as f: json.dump(data, f, indent=4)
    print("  conf: " + os.path.basename(path))


def simple(attribute, **more): return dict(type="simple", ldapAttribute=attribute, **more)


def boot():
    """Ports, host name and secrets."""
    values = {
        "openidm.port.http": E["BOOT_PORT_HTTP"],
        "openidm.port.https": E["BOOT_PORT_HTTPS"],
        "openidm.port.mutualauth": E["BOOT_PORT_MUTUALAUTH"],
        "openidm.auth.clientauthonlyports": E["BOOT_PORT_MUTUALAUTH"],
        "openidm.host": E["BOOT_HOST"],
        "openidm.metrics.enabled": "true",
        "rs.client.secret": E["DEFAULT_PASSWORD"],    # client idm-resource-server in AM
    }
    path = os.path.join(HOME, "resolver/boot.properties")
    with open(path) as f: lines = f.read().splitlines()
    lines = [l for l in lines if l.split("=")[0].strip() not in values]
    lines += ["", "# Set by the platform installer"]
    lines += ["%s=%s" % (k, v.replace("\\", "\\\\")) for k, v in values.items()]
    with open(path, "w") as f: f.write("\n".join(lines) + "\n")
    os.chmod(path, 0o600)
    print("  resolver: boot.properties")


def repo():
    """Use the DS idrepo, and keep users in the same entries as AM."""
    r = load("db/ds/conf/repo.ds-external.json")
    ldap = r["ldapConnectionFactories"]
    ldap["bind"]["primaryLdapServers"] = [dict(hostname=E["DS_IDREPO_SERVER"], port=int(E["DS_IDREPO_SERVER_LDAP_PORT"]))]
    ldap["root"]["authentication"]["simple"] = dict(bindDn=E["DS_ADMIN_DN"], bindPassword=E["LDAP_BIND_PASSWORD"])

    user = load("db/ds/conf/repo.ds-explicit-managed-user.json")["resourceMapping"]["explicitMapping"]["managed/user"]
    user["dnTemplate"] = "ou=people,ou=identities"
    user["namingStrategy"] = dict(type="clientDnNaming", dnAttribute="fr-idm-uuid")
    user["nativeId"] = False
    user["objectClasses"] = [
        "person", "organizationalPerson", "inetOrgPerson", "iplanet-am-user-service", "devicePrintProfilesContainer",
        "kbaInfoContainer", "fr-idm-managed-user-explicit", "forgerock-am-dashboard-service", "inetuser",
        "iplanet-am-auth-configuration-service", "iplanet-am-managed-person", "iPlanetPreferences",
        "oathDeviceProfilesContainer", "pushDeviceProfilesContainer", "sunAMAuthAccountLockout",
        "sunFMSAML2NameIdentifier", "webauthnDeviceProfilesContainer"]
    user["properties"].update(
        _id=simple("fr-idm-uuid", primaryKey=True),
        _rev=simple("etag"),
        userName=simple("uid"),
        cn=simple("cn"),
        password=simple("userPassword"),
        aliasList=simple("iplanet-am-user-alias-list", isMultiValued=True),
        assignedDashboard=simple("assignedDashboard", isMultiValued=True),
        organizationName=simple("organizationName"),
        profileImage=simple("labeledURI"))
    r["resourceMapping"]["genericMapping"].pop("managed/user", None)
    r["resourceMapping"]["explicitMapping"]["managed/user"] = user
    save("conf/repo.ds.json", r)


def managed():
    """AM checks passwords, so DS hashes them and users change them in a journey."""
    m = load("conf/managed.json")
    p = next(o for o in m["objects"] if o["name"] == "user")["schema"]["properties"]
    p["password"].pop("encryption", None)
    p["password"]["userEditable"] = False
    p["cn"] = dict(title="Common Name", description="Common Name", type="string", viewable=False, searchable=False,
                   userEditable=False, scope="private", isPersonal=True, isVirtual=True,
                   onStore=dict(type="text/javascript", source="object.cn || (object.givenName + ' ' + object.sn)"))
    p["aliasList"] = dict(title="User Alias Names List", type="array", items=dict(type="string", title="User Alias Names Items"),
                          description="List of identity aliases used primarily to record social IdP subjects for this user",
                          viewable=False, searchable=False, userEditable=True, returnByDefault=False, isVirtual=False)
    save("conf/managed.json", m)


def ui():
    """Tell the UI where AM is, and let the sign-in page read its theme."""
    c = load("conf/ui-configuration.json")
    c["configuration"]["platformSettings"] = dict(
        adminOauthClient="idm-admin-ui", adminOauthClientScopes="fr:idm:*", loginUrl="",
        amUrl="https://%s:%s/%s" % (E["IG_HOSTNAME"], E["IG_HTTPS_PORT"], E["AM_CONTEXT"]))
    save("conf/ui-configuration.json", c)

    # The UI needs this file to exist. Themes made in the admin console are saved in it.
    save("conf/ui-themerealm.json", dict(realm={}))

    a = load("conf/access.json")
    a["configs"].insert(0, dict(pattern="config/ui/themerealm", roles="*", methods="read", actions="*"))
    save("conf/access.json", a)


def authentication():
    """Accept access tokens from AM instead of IDM's own sign-in."""
    with open(os.path.join(HERE, "authentication.json")) as f: text = f.read()
    save("conf/authentication.json", json.loads(text.replace("{{AM_URL}}", E["AM_URL"])))


for step in boot, repo, managed, ui, authentication: step()
