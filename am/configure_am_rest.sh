#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: configure_am_rest.sh
# Description: Phase 2 AM configuration via REST API.
#              Creates the realm, configures the identity store, and sets up
#              the OAuth2 provider. All operations are idempotent — safe to
#              re-run without producing errors.
#
# Requires:    AM to be fully started (Phase 1 complete)
#              platformconfig.env sourced
#              lib/rest_helpers.sh
################################################################################

# Load environment
source ./platformconfig.env

# Load shared logging library
_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
if [[ -f "${_LIB_DIR}/logging.sh" ]]; then
    source "${_LIB_DIR}/logging.sh"
else
    info()    { echo "[INFO]  $*"; }
    success() { echo "[OK]    $*"; }
    warning() { echo "[WARN]  $*"; }
    error()   { echo "[ERROR] $*"; }
fi

# Load REST helpers
source "${_LIB_DIR}/rest_helpers.sh"

# -----------------------------------------------------------------------------
# Create realm (idempotent — POST returns 409 if already exists, treated as OK)
# -----------------------------------------------------------------------------
function create_realm() {
    info "Creating realm '${REALM_NAME}'..."

    local realm_url="${AM_URL}/json/global-config/realms?_action=create"

    local payload
    payload=$(cat <<EOF
{
  "name": "${REALM_NAME}",
  "active": true,
  "parentPath": "/",
  "aliases": []
}
EOF
)

    # global-config/realms uses resource=1.0 (realm-scoped endpoints use 2.0)
    if am_post "$realm_url" "$payload" "resource=1.0"; then
        success "Realm '${REALM_NAME}' created (or already existed)"
    else
        error "Failed to create realm '${REALM_NAME}'"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Configure AM identity store pointing at DS IDRepo (idempotent)
# -----------------------------------------------------------------------------
function configure_identity_store() {
    info "Configuring identity store for realm '${REALM_NAME}'..."

    local store_name="OpenDJ"
    local store_url
    store_url="$(am_realm_url)/realm-config/services/id-repositories/LDAPv3ForOpenDS/${store_name}"

    local payload
    payload=$(cat <<EOF
{
  "_id": "${store_name}",
  "ldapsettings": {
    "sun-idrepo-ldapv3-config-ldap-server": [
      "${DS_IDREPO_SERVER}:${DS_IDREPO_SERVER_LDAPS_PORT}"
    ],
    "sun-idrepo-ldapv3-config-authid": "uid=am-identity-bind-account,ou=admins,${DS_IDREPO_DN}",
    "sun-idrepo-ldapv3-config-authpw": "${DEFAULT_PASSWORD}",
    "sun-idrepo-ldapv3-config-organization_name": "${DS_IDREPO_DN}",
    "sun-idrepo-ldapv3-config-connection-mode": "LDAPS",
    "sun-idrepo-ldapv3-config-connection_pool_min_size": 1,
    "sun-idrepo-ldapv3-config-connection_pool_max_size": 10,
    "sun-idrepo-ldapv3-config-search-scope": "SCOPE_ONE",
    "sun-idrepo-ldapv3-config-max-result": 1000,
    "sun-idrepo-ldapv3-config-time-limit": 10,
    "openam-idrepo-ldapv3-heartbeat-interval": 10,
    "openam-idrepo-ldapv3-heartbeat-timeunit": "SECONDS",
    "openam-idrepo-ldapv3-behera-support-enabled": true
  },
  "userconfig": {
    "sun-idrepo-ldapv3-config-users-search-attribute": "fr-idm-uuid",
    "sun-idrepo-ldapv3-config-users-search-filter": "(objectclass=inetorgperson)",
    "sun-idrepo-ldapv3-config-people-container-name": "ou",
    "sun-idrepo-ldapv3-config-people-container-value": "people",
    "sun-idrepo-ldapv3-config-isactive": "inetuserstatus",
    "sun-idrepo-ldapv3-config-active": "Active",
    "sun-idrepo-ldapv3-config-inactive": "Inactive",
    "sun-idrepo-ldapv3-config-createuser-attr-mapping": ["cn", "sn"],
    "sun-idrepo-ldapv3-config-user-objectclass": [
      "iplanet-am-managed-person", "inetuser", "sunFMSAML2NameIdentifier",
      "inetorgperson", "devicePrintProfilesContainer", "boundDevicesContainer",
      "iplanet-am-user-service", "iPlanetPreferences", "pushDeviceProfilesContainer",
      "forgerock-am-dashboard-service", "organizationalperson", "top",
      "kbaInfoContainer", "person", "sunAMAuthAccountLockout",
      "oathDeviceProfilesContainer", "webauthnDeviceProfilesContainer",
      "iplanet-am-auth-configuration-service", "deviceProfilesContainer"
    ]
  },
  "groupconfig": {
    "sun-idrepo-ldapv3-config-groups-search-attribute": "cn",
    "sun-idrepo-ldapv3-config-groups-search-filter": "(objectclass=groupOfUniqueNames)",
    "sun-idrepo-ldapv3-config-group-container-name": "ou",
    "sun-idrepo-ldapv3-config-group-container-value": "groups",
    "sun-idrepo-ldapv3-config-uniquemember": "uniqueMember",
    "sun-idrepo-ldapv3-config-group-objectclass": ["top", "groupofuniquenames"]
  },
  "authentication": {
    "sun-idrepo-ldapv3-config-auth-naming-attr": "uid"
  }
}
EOF
)

    if am_put "$store_url" "$payload"; then
        success "Identity store configured"
    else
        error "Failed to configure identity store"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Configure OAuth2 provider for the root realm (idempotent)
# The root realm provider is required because the Platform UI OAuth2 clients
# (end-user-ui, idm-admin-ui) authorize against /am/oauth2/authorize which
# resolves to the root realm. Without this, login redirects get a 404.
# -----------------------------------------------------------------------------
function configure_oauth2_provider_root() {
    info "Configuring OAuth2 provider for root realm..."

    local oauth2_url="${AM_URL}/json/realms/root/realm-config/services/oauth-oidc"

    # Check if already configured
    if rest_check_exists "$oauth2_url"; then
        info "OAuth2 provider already configured in root realm — skipping"
        return 0
    fi

    local payload
    payload=$(cat <<EOF
{
  "advancedOAuth2Config": {
    "passwordGrantAuthService": "[Empty]",
    "persistentClaims": [],
    "supportedScopes": [
      "am-introspect-all-tokens",
      "am-introspect-all-tokens-any-realm",
      "fr:idm:*",
      "openid"
    ]
  },
  "clientsCanSkipConsent": true,
  "advancedOIDCConfig": {
    "authorisedOpenIdConnectSSOClients": []
  },
  "pluginsConfig": {
    "oidcClaimsClass": "",
    "accessTokenModifierClass": ""
  }
}
EOF
)

    if am_put "$oauth2_url" "$payload"; then
        success "OAuth2 provider configured in root realm"
    else
        error "Failed to configure OAuth2 provider in root realm"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Configure OAuth2 provider for the realm (idempotent)
# -----------------------------------------------------------------------------
function configure_oauth2_provider() {
    info "Configuring OAuth2 provider for realm '${REALM_NAME}'..."

    local oauth2_url
    oauth2_url="$(am_realm_url)/realm-config/services/oauth-oidc"

    # Check if already configured
    if rest_check_exists "$oauth2_url"; then
        info "OAuth2 provider already configured — skipping"
        return 0
    fi

    # AM 8 uses flat attribute names (no nested config objects)
    local payload
    payload=$(cat <<EOF
{
  "accessTokenLifetime": 3600,
  "refreshTokenLifetime": 604800,
  "codeLifetime": 120,
  "statelessTokensEnabled": false,
  "usePolicyEngineForScope": false,
  "issueRefreshToken": true,
  "issueRefreshTokenOnRefreshedToken": true,
  "tokenSigningAlgorithm": "HS256",
  "tokenCompressionEnabled": false,
  "tokenEncryptionEnabled": false,
  "tlsCertificateBoundAccessTokensEnabled": true,
  "codeVerifierEnforced": "false",
  "hashSalt": "changeme",
  "passwordGrantAuthService": "[Empty]",
  "refreshTokenGracePeriod": 0,
  "macaroonTokenFormat": "V2",
  "moduleMessageEnabledInPasswordGrant": false,
  "displayNameAttribute": "cn",
  "tokenValidatorClasses": [],
  "defaultScopes": [],
  "supportedScopes": ["fr:idm:*", "openid"],
  "enableRemoteConsent": false,
  "savedConsentAttribute": "iplanet-am-user-oauth2-permissions",
  "clientsCanSkipConsent": true,
  "claimsParameterSupported": false,
  "loaMapping": [],
  "amrMappings": []
}
EOF
)

    if am_put "$oauth2_url" "$payload"; then
        success "OAuth2 provider configured"
    else
        error "Failed to configure OAuth2 provider"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Configure AM authentication settings for the realm
# Sets the default authentication service to use the platform login journey
# -----------------------------------------------------------------------------
function configure_auth_settings() {
    info "Configuring authentication settings for realm '${REALM_NAME}'..."

    local auth_url
    auth_url="$(am_realm_url)/realm-config/authentication"

    if am_put "$auth_url" '{"loginSuccessUrl":["/"],"loginFailureUrl":[],"moduleBasedAuthEnabled":false}'; then
        success "Authentication settings updated"
    else
        warning "Authentication settings update returned non-fatal response — continuing"
    fi
}

# -----------------------------------------------------------------------------
# Create PingGateway site (idempotent — POST returns 409 if already exists)
# Required so AM knows about the IG reverse proxy front-end URL.
# -----------------------------------------------------------------------------
function configure_ping_gateway_site() {
    info "Creating PingGateway site..."

    local site_url="${AM_URL}/json/global-config/sites?_action=create"
    local payload
    payload=$(cat <<EOF
{
  "url": "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}",
  "secondaryURLs": ["http://${AM_HOSTNAME}:${TOMCAT_HTTP_PORT}"],
  "_id": "PingGateway"
}
EOF
)

    if am_post "$site_url" "$payload" "resource=1.0, protocol=1.0" >/dev/null; then
        success "PingGateway site created"
    else
        warning "PingGateway site creation returned non-success — may already exist"
    fi
}

# -----------------------------------------------------------------------------
# Assign AM server to PingGateway site and set debug logging
# -----------------------------------------------------------------------------
function configure_server_site() {
    info "Assigning AM server to PingGateway site..."

    local server_url="${AM_URL}/json/global-config/servers/01/properties/general"
    local payload
    payload=$(cat <<EOF
{
  "amconfig.header.site": {
    "singleChoiceSite": "PingGateway"
  },
  "amconfig.header.installdir": {
    "com.iplanet.services.configpath": {"value": "${AM_DIR}", "inherited": false},
    "com.iplanet.am.locale": {"value": "en_US", "inherited": false},
    "com.sun.identity.client.notification.url": {"value": "%SERVER_PROTO%://%SERVER_HOST%:%SERVER_PORT%/%SERVER_URI%/notificationservice", "inherited": true},
    "com.iplanet.am.util.xml.validating": {"value": "off", "inherited": true}
  },
  "amconfig.header.debug": {
    "com.iplanet.services.debug.level": {"value": "error", "inherited": false},
    "com.sun.services.debug.mergeall": {"value": "off", "inherited": false},
    "com.iplanet.services.debug.directory": {"value": "%BASE_DIR%/var/debug", "inherited": true}
  },
  "amconfig.header.mailserver": {
    "com.iplanet.am.smtphost": {"value": "localhost", "inherited": true},
    "com.iplanet.am.smtpport": {"value": "25", "inherited": true}
  }
}
EOF
)

    if am_put "$server_url" "$payload" "resource=1.0, protocol=1.0"; then
        success "Server assigned to PingGateway site"
    else
        error "Failed to assign server to PingGateway site"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Configure IDM Integration Service (global)
# Links AM to IDM for provisioning via the idm-provisioning client.
# -----------------------------------------------------------------------------
function configure_idm_integration_service() {
    info "Configuring IDM integration service..."

    local url="${AM_URL}/json/global-config/services/idm-integration"
    local payload
    payload=$(cat <<EOF
{
  "configurationCacheDuration": 0,
  "provisioningEncryptionKeyAlias": "",
  "provisioningSigningKeyAlias": "",
  "jwtSigningCompatibilityMode": false,
  "provisioningEncryptionAlgorithm": "",
  "idmDeploymentPath": "openidm",
  "idmDeploymentUrl": "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}",
  "idmProvisioningClient": "idm-provisioning",
  "provisioningSigningAlgorithm": "",
  "provisioningEncryptionMethod": "",
  "useInternalOAuth2Provider": false,
  "enabled": true,
  "provisioningClientScopes": ["fr:idm:*"]
}
EOF
)

    if am_put "$url" "$payload" "resource=1.0, protocol=1.0"; then
        success "IDM integration service configured"
    else
        error "Failed to configure IDM integration service"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Configure validation service (goto URL whitelist)
# Must be set in both root and alpha realms so redirects after login work.
# -----------------------------------------------------------------------------
function configure_validation_service() {
    local realm_label=$1
    local realm_url=$2

    info "Configuring validation service for ${realm_label} realm..."

    local url="${realm_url}/realm-config/services/validation?_action=create"
    local payload
    payload=$(cat <<EOF
{
  "validGotoDestinations": [
    "http://${ADMIN_HOSTNAME}:${ADMIN_PORT}/*",
    "http://${ADMIN_HOSTNAME}:${ADMIN_PORT}/*?*",
    "http://${LOGIN_HOSTNAME}:${LOGIN_PORT}/*",
    "http://${LOGIN_HOSTNAME}:${LOGIN_PORT}/*?*",
    "http://${ENDUSER_HOSTNAME}:${ENDUSER_PORT}/*",
    "http://${ENDUSER_HOSTNAME}:${ENDUSER_PORT}/*?*",
    "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/*",
    "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/*?*",
    "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/*",
    "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/*?*"
  ]
}
EOF
)

    if am_post "$url" "$payload" "resource=1.0, protocol=1.0" >/dev/null; then
        success "Validation service configured for ${realm_label} realm"
    else
        warning "Validation service for ${realm_label} may already exist — continuing"
    fi
}

# -----------------------------------------------------------------------------
# Create CORS service configuration (global)
# Required for browser-based UI JavaScript calls to AM endpoints.
# -----------------------------------------------------------------------------
function configure_cors_service() {
    info "Creating CORS service configuration..."

    local url="${AM_URL}/json/global-config/services/CorsService/configuration?_action=create"
    local payload
    payload=$(cat <<EOF
{
  "acceptedHeaders": [
    "accept-api-version",
    "authorization",
    "cache-control",
    "content-type",
    "if-match",
    "if-none-match",
    "user-agent",
    "x-forgerock-transactionid",
    "x-openidm-nosession",
    "x-openidm-password",
    "x-openidm-username",
    "x-requested-with"
  ],
  "exposedHeaders": ["WWW-Authenticate"],
  "acceptedMethods": ["DELETE", "GET", "HEAD", "PATCH", "POST", "PUT"],
  "acceptedOrigins": [
    "http://${LOGIN_HOSTNAME}:${LOGIN_PORT}",
    "http://${ADMIN_HOSTNAME}:${ADMIN_PORT}",
    "http://${ENDUSER_HOSTNAME}:${ENDUSER_PORT}",
    "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}",
    "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}"
  ],
  "maxAge": 600,
  "allowCredentials": true,
  "enabled": true,
  "_id": "Cors Configuration"
}
EOF
)

    if am_post "$url" "$payload" "resource=1.0, protocol=1.0" >/dev/null; then
        success "CORS service configured"
    else
        warning "CORS service may already exist — continuing"
    fi
}

# -----------------------------------------------------------------------------
# Set external login page URL
# Root realm redirects to the platform login UI; alpha uses default (empty).
# -----------------------------------------------------------------------------
function configure_external_login_pages() {
    info "Setting external login page URLs..."

    # Root realm — redirect to platform login UI, success goes to platform UI
    local root_auth_url="${AM_URL}/json/realms/root/realm-config/authentication"
    local root_payload
    root_payload=$(cat <<EOF
{
  "postauthprocess": {
    "loginSuccessUrl": ["https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform-ui/"],
    "loginFailureUrl": []
  },
  "general": {
    "twoFactorRequired": false,
    "defaultAuthLevel": 0,
    "userStatusCallbackPlugins": [],
    "identityType": ["agent", "user"],
    "externalLoginPageUrl": "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform-login",
    "statelessSessionsEnabled": false,
    "locale": "en_US"
  }
}
EOF
)

    if am_put "$root_auth_url" "$root_payload" "resource=1.0, protocol=1.0"; then
        success "External login page set for root realm"
    else
        warning "Could not set external login page for root realm"
    fi

    # Alpha realm — use default (empty external login URL)
    local alpha_auth_url="$(am_realm_url)/realm-config/authentication"
    local alpha_payload
    alpha_payload=$(cat <<EOF
{
  "twoFactorRequired": false,
  "defaultAuthLevel": 0,
  "userStatusCallbackPlugins": [],
  "identityType": ["agent", "user"],
  "externalLoginPageUrl": "",
  "statelessSessionsEnabled": false,
  "locale": "en_US"
}
EOF
)

    if am_put "$alpha_auth_url" "$alpha_payload" "resource=1.0, protocol=1.0"; then
        success "External login page set for alpha realm"
    else
        warning "Could not set external login page for alpha realm"
    fi
}

# -----------------------------------------------------------------------------
# Map self-service trees in the alpha realm
# Maps registration, login, and password reset to platform journeys.
# -----------------------------------------------------------------------------
function configure_self_service_trees() {
    info "Mapping self-service trees in alpha realm..."

    local url="$(am_realm_url)/realm-config/services/selfServiceTrees?_action=create"
    local payload
    payload=$(cat <<EOF
{
  "treeMapping": {
    "registration": "PlatformRegistration",
    "login": "PlatformLogin",
    "resetPassword": "PlatformResetPassword"
  }
}
EOF
)

    if am_post "$url" "$payload" "resource=1.0, protocol=1.0" >/dev/null; then
        success "Self-service trees mapped"
    else
        warning "Self-service tree mapping may already exist — continuing"
    fi
}

# -----------------------------------------------------------------------------
# Set AM cookie domain for SSO across platform subdomains
# -----------------------------------------------------------------------------
function configure_cookie_domain() {
    info "Setting AM cookie domain..."

    local url="${AM_URL}/json/global-config/services/platform"
    local payload
    payload=$(cat <<EOF
{
  "cookieDomains": ["${COOKIE_DOMAIN}"],
  "locale": "en_US"
}
EOF
)

    if am_put "$url" "$payload" "resource=1.0, protocol=1.0"; then
        success "AM cookie domain set to '${COOKIE_DOMAIN}'"
    else
        error "Failed to set AM cookie domain"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Configure Base URL service (root + alpha)
# Tells AM the correct external URL (behind IG) for generating redirects.
# -----------------------------------------------------------------------------
function configure_base_url_service() {
    info "Configuring base URL service..."

    local base_payload
    base_payload=$(cat <<EOF
{
  "extensionClassName": "",
  "fixedValue": "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}",
  "contextPath": "/am",
  "source": "FIXED_VALUE"
}
EOF
)

    # Root realm — create then configure
    local root_create_url="${AM_URL}/json/realms/root/realm-config/services/baseurl?_action=create"
    am_post "$root_create_url" '{"extensionClassName":""}' "resource=1.0, protocol=1.0" >/dev/null 2>&1 || true

    local root_url="${AM_URL}/json/realms/root/realm-config/services/baseurl"
    if am_put "$root_url" "$base_payload" "resource=1.0, protocol=1.0"; then
        success "Base URL service configured for root realm"
    else
        warning "Could not configure base URL service for root realm"
    fi

    # Alpha realm — create then configure
    local alpha_create_url="$(am_realm_url)/realm-config/services/baseurl?_action=create"
    am_post "$alpha_create_url" '{"extensionClassName":""}' "resource=1.0, protocol=1.0" >/dev/null 2>&1 || true

    local alpha_url="$(am_realm_url)/realm-config/services/baseurl"
    if am_put "$alpha_url" "$base_payload" "resource=1.0, protocol=1.0"; then
        success "Base URL service configured for alpha realm"
    else
        warning "Could not configure base URL service for alpha realm"
    fi
}

# -----------------------------------------------------------------------------
# Import Agent journey into alpha realm
# Workaround: alpha's default Agent tree lacks the PageNode fallback that IG
# needs for agent authentication. The root realm has the correct structure,
# so we import from a saved export.
# -----------------------------------------------------------------------------
function configure_agent_journey() {
    info "Importing Agent journey into alpha realm..."

    local export_file="${SCRIPT_DIR}/am/misc/Agent-journey-root-realm-export.json"
    if [[ ! -f "$export_file" ]]; then
        warning "Agent journey export file not found: $export_file — skipping"
        return 0
    fi

    am_authenticate || return 1

    local alpha_base="${AM_URL}/json/realms/root/realms/${REALM_NAME}/realm-config/authentication/authenticationtrees"

    # Parse and import using python3
    local import_script='
import json, sys

export = json.load(open(sys.argv[1]))
agent = export["trees"]["Agent"]

items = []

# Inner nodes first (PageNode children)
for nid, nconfig in agent.get("innerNodes", {}).items():
    node_type = nconfig["_type"]["_id"]
    body = {k: v for k, v in nconfig.items() if k not in ("_rev", "_type", "_outcomes")}
    items.append(("innerNode", node_type, nid, json.dumps(body)))

# Regular nodes — non-PageNodes first
for nid, nconfig in agent.get("nodes", {}).items():
    node_type = nconfig["_type"]["_id"]
    if node_type != "PageNode":
        body = {k: v for k, v in nconfig.items() if k not in ("_rev", "_type", "_outcomes")}
        items.append(("node", node_type, nid, json.dumps(body)))

# PageNodes last (reference inner nodes)
for nid, nconfig in agent.get("nodes", {}).items():
    node_type = nconfig["_type"]["_id"]
    if node_type == "PageNode":
        body = {k: v for k, v in nconfig.items() if k not in ("_rev", "_type", "_outcomes")}
        items.append(("node", node_type, nid, json.dumps(body)))

# Tree structure
tree = agent["tree"]
tree_body = {
    "_id": tree["_id"],
    "entryNodeId": tree["entryNodeId"],
    "enabled": tree.get("enabled", True),
    "nodes": tree["nodes"]
}
items.append(("tree", "Agent", "Agent", json.dumps(tree_body)))

for kind, ntype, nid, body in items:
    print(f"{kind}\t{ntype}\t{nid}\t{body}")
'

    local fail_count=0
    while IFS=$'\t' read -r kind node_type node_id body; do
        local url
        case "$kind" in
            innerNode|node) url="${alpha_base}/nodes/${node_type}/${node_id}" ;;
            tree)           url="${alpha_base}/trees/${node_id}" ;;
        esac

        if ! am_put "$url" "$body" "resource=1.0, protocol=2.1"; then
            warning "Failed to import ${kind} ${node_type}/${node_id}"
            fail_count=$((fail_count + 1))
        fi
    done < <(python3 -c "$import_script" "$export_file")

    if [[ $fail_count -eq 0 ]]; then
        success "Agent journey imported into alpha realm"
    else
        warning "Agent journey import had ${fail_count} failures"
    fi
}

# -----------------------------------------------------------------------------
# Create IG agent (IdentityGatewayAgent) in alpha realm
# Required for IG CDSSO integration (CrossDomainSingleSignOnFilter).
# -----------------------------------------------------------------------------
function configure_ig_agent() {
    info "Creating IG agent in alpha realm..."

    local agent_url="$(am_realm_url)/realm-config/agents/IdentityGatewayAgent/igagent"

    # Step 1: Create with initial password
    local create_payload
    create_payload=$(cat <<EOF
{
  "igTokenIntrospection": "Realm_Subs",
  "secretLabelIdentifier": null,
  "userpassword": "${DEFAULT_PASSWORD}"
}
EOF
)

    if ! am_put "$agent_url" "$create_payload" "resource=1.0, protocol=2.1"; then
        warning "Could not create IG agent — may already exist"
    fi

    # Step 2: Update with full configuration (CDSSO redirects, status)
    local update_payload
    update_payload=$(cat <<EOF
{
  "_id": "igagent",
  "userpassword": "${DEFAULT_PASSWORD}",
  "secretLabelIdentifier": {"inherited": false, "value": null},
  "igTokenIntrospection": {"inherited": false, "value": "Realm_Subs"},
  "igCdssoLoginUrlTemplate": {"inherited": false},
  "status": {"inherited": false, "value": "Active"},
  "igCdssoRedirectUrls": {
    "inherited": false,
    "value": [
      "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/ssosampleapp/cdsso/redirect",
      "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/secure/cdsso/redirect"
    ]
  }
}
EOF
)

    if am_put "$agent_url" "$update_payload" "resource=1.0, protocol=2.1"; then
        success "IG agent configured in alpha realm"
    else
        warning "Could not update IG agent configuration"
    fi
}

# -----------------------------------------------------------------------------
# Create essential OAuth2 clients for platform operation.
# AM fills in its defaults (response types, signing and so on) only when it
# creates a client. A PUT to an existing client clears every setting left out of
# the payload, so an existing client is deleted and created again.
# -----------------------------------------------------------------------------

# Args: client_url payload
function _replace_client() {
    if rest_check_exists "$1"; then
        curl -sf -o /dev/null -X DELETE -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
            -H "Accept-API-Version: resource=1.0" "$1" || { error "Could not replace $1"; return 1; }
    fi
    am_put "$1" "$2" "resource=2.0"
}

# Helper: create a confidential OAuth2 client
# Args: realm_url client_id client_secret grant_types_json scopes_json
function _create_confidential_client() {
    local realm_url=$1 client_id=$2 client_secret=$3 grant_types=$4 scopes=$5

    local client_url="${realm_url}/realm-config/agents/OAuth2Client/${client_id}"

    local payload
    payload=$(python3 -c "
import json, sys
print(json.dumps({
    'userpassword': sys.argv[1],
    'clientType': 'Confidential',
    'tokenEndpointAuthMethod': 'client_secret_basic',
    'grantTypes': json.loads(sys.argv[2]),
    'scopes': json.loads(sys.argv[3]),
    'isConsentImplied': False
}))
" "$client_secret" "$grant_types" "$scopes")

    if _replace_client "$client_url" "$payload"; then
        success "OAuth2 client '${client_id}' configured"
    else
        warning "Could not configure OAuth2 client '${client_id}'"
    fi
}

# Helper: create a public OAuth2 client with redirect URIs
# Args: realm_url client_id scopes_json redirect_uris_json
function _create_public_client() {
    local realm_url=$1 client_id=$2 scopes=$3 redirect_uris=$4

    local client_url="${realm_url}/realm-config/agents/OAuth2Client/${client_id}"

    local payload
    payload=$(python3 -c "
import json, sys
print(json.dumps({
    'clientType': 'Public',
    'tokenEndpointAuthMethod': 'none',
    'grantTypes': ['authorization_code', 'implicit'],
    'scopes': json.loads(sys.argv[1]),
    'redirectionUris': json.loads(sys.argv[2]),
    'isConsentImplied': True
}))
" "$scopes" "$redirect_uris")

    if _replace_client "$client_url" "$payload"; then
        success "OAuth2 client '${client_id}' configured"
    else
        warning "Could not configure OAuth2 client '${client_id}'"
    fi
}

function create_oauth2_clients() {
    info "Creating essential OAuth2 clients..."

    local alpha_url root_url
    alpha_url="$(am_realm_url)"                        # .../realms/root/realms/alpha
    root_url="${AM_URL}/json/realms/root"               # .../realms/root

    # -------------------------------------------------------------------------
    # idm-provisioning (alpha realm)
    #   client_credentials grant — used by IDM provisioning engine to call AM
    # -------------------------------------------------------------------------
    _create_confidential_client "$alpha_url" \
        "idm-provisioning" "${DEFAULT_PASSWORD}" \
        '["client_credentials"]' '["fr:idm:*"]'

    # -------------------------------------------------------------------------
    # idm-resource-server (root realm)
    #   Introspects tokens on behalf of IDM.
    #   Must be in root realm because tokens are issued by the root OAuth2
    #   provider. Uses am-introspect-all-tokens-any-realm to cover all realms.
    #   Secret must match rs.client.secret, set by idm/configure.py
    # -------------------------------------------------------------------------
    _create_confidential_client "$root_url" \
        "idm-resource-server" "${DEFAULT_PASSWORD}" \
        '["client_credentials"]' '["am-introspect-all-tokens","am-introspect-all-tokens-any-realm"]'

    # -------------------------------------------------------------------------
    # idm-admin-ui (alpha + root realms)
    #   Public client for Platform Admin and IDM Admin consoles
    # -------------------------------------------------------------------------
    local admin_ui_scopes='["openid","fr:idm:*"]'
    local admin_ui_redirects
    admin_ui_redirects=$(python3 -c "
import json
print(json.dumps([
    'http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/platform/appAuthHelperRedirect.html',
    'http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/platform/sessionCheck.html',
    'http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/admin/appAuthHelperRedirect.html',
    'http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/admin/sessionCheck.html',
    'http://${ADMIN_HOSTNAME}:${ADMIN_PORT}/appAuthHelperRedirect.html',
    'http://${ADMIN_HOSTNAME}:${ADMIN_PORT}/sessionCheck.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform/appAuthHelperRedirect.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform/sessionCheck.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/admin/appAuthHelperRedirect.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/admin/sessionCheck.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform-ui/appAuthHelperRedirect.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform-ui/sessionCheck.html'
]))
")

    _create_public_client "$alpha_url" "idm-admin-ui" "$admin_ui_scopes" "$admin_ui_redirects"
    _create_public_client "$root_url"  "idm-admin-ui" "$admin_ui_scopes" "$admin_ui_redirects"

    # -------------------------------------------------------------------------
    # end-user-ui (alpha + root realms)
    #   Public client for the End User self-service UI
    # -------------------------------------------------------------------------
    local enduser_ui_scopes='["openid","fr:idm:*"]'
    local enduser_ui_redirects
    enduser_ui_redirects=$(python3 -c "
import json
print(json.dumps([
    'http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/enduser-ui/appAuthHelperRedirect.html',
    'http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/enduser-ui/sessionCheck.html',
    'http://${ENDUSER_HOSTNAME}:${ENDUSER_PORT}/appAuthHelperRedirect.html',
    'http://${ENDUSER_HOSTNAME}:${ENDUSER_PORT}/sessionCheck.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/enduser-ui/appAuthHelperRedirect.html',
    'https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/enduser-ui/sessionCheck.html'
]))
")

    _create_public_client "$alpha_url" "end-user-ui" "$enduser_ui_scopes" "$enduser_ui_redirects"
    _create_public_client "$root_url"  "end-user-ui" "$enduser_ui_scopes" "$enduser_ui_redirects"

    # -------------------------------------------------------------------------
    # RCSClient (alpha realm)
    #   Confidential client for the Remote Consent Service (RCS) server
    #   Uses client_credentials grant with fr:idm:* scope
    # -------------------------------------------------------------------------
    _create_confidential_client "$alpha_url" \
        "RCSClient" "${DEFAULT_PASSWORD}" \
        '["client_credentials"]' '["fr:idm:*"]'
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
function main() {
    banner "AM Phase 2 — REST Configuration"
    info "Realm: ${REALM_NAME}"
    info "AM URL: ${AM_URL}"

    # Wait for AM to be ready
    am_wait_ready 60 5

    # Authenticate
    am_authenticate

    # Create realm
    create_realm

    # Configure identity store
    configure_identity_store

    # PingGateway site + server assignment
    configure_ping_gateway_site
    configure_server_site

    # Configure OAuth2 provider (root realm first, then sub-realm)
    configure_oauth2_provider_root
    configure_oauth2_provider

    # Create essential OAuth2 clients
    create_oauth2_clients

    # Import Agent journey into alpha realm (non-fatal if it fails)
    configure_agent_journey || warning "Agent journey import failed (non-fatal)"

    # Create IG agent profile
    configure_ig_agent

    # IDM integration service
    configure_idm_integration_service

    # Validation service (goto URL whitelist) — root + alpha
    configure_validation_service "root"  "${AM_URL}/json/realms/root"
    configure_validation_service "alpha" "$(am_realm_url)"

    # CORS service
    configure_cors_service

    # External login page URLs — root + alpha
    configure_external_login_pages

    # Configure auth settings for alpha realm
    configure_auth_settings

    # Self-service tree mappings
    configure_self_service_trees

    # AM cookie domain
    configure_cookie_domain

    # Base URL service — root + alpha
    configure_base_url_service

    echo
    success "Phase 2 AM REST configuration complete"
    echo "  Realm '${REALM_NAME}' is ready at: ${AM_URL}/console/?realm=/${REALM_NAME}"
    echo
}

main "$@"
