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

    local store_name="am-identity-store"
    local store_url
    store_url="$(am_realm_url)/realm-config/services/id-repositories/LDAPv3ForOpenDS/${store_name}"

    local payload
    payload=$(cat <<EOF
{
  "_id": "${store_name}",
  "sun-idrepo-ldapv3-config-ldap-server": [
    "${DS_IDREPO_SERVER}:${DS_IDREPO_SERVER_LDAPS_PORT}"
  ],
  "sun-idrepo-ldapv3-config-authid": "uid=am-identity-bind-account,ou=admins,${DS_IDREPO_DN}",
  "sun-idrepo-ldapv3-config-authpw": "${DEFAULT_PASSWORD}",
  "sun-idrepo-ldapv3-config-organization_name": "${DS_IDREPO_DN}",
  "sun-idrepo-ldapv3-config-connection-mode": "LDAPS",
  "sun-idrepo-ldapv3-config-connection_pool_min_size": 1,
  "sun-idrepo-ldapv3-config-connection_pool_max_size": 10,
  "openam-idrepo-ldapv3-heartbeat-interval": 10,
  "openam-idrepo-ldapv3-heartbeat-timeunit": "SECONDS"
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
  "tokenSigningAlgorithm": "RS256",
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
  "defaultScopes": ["openid", "profile", "email"],
  "supportedScopes": ["openid", "profile", "email", "address", "phone", "offline_access"],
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
# Create essential OAuth2 clients for platform operation.
# Uses a single PUT with flat attributes — AM accepts this for both create and
# update (idempotent).
# -----------------------------------------------------------------------------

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

    if am_put "$client_url" "$payload" "resource=2.0"; then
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

    if am_put "$client_url" "$payload" "resource=2.0"; then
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
    # idm-resource-server (alpha realm)
    #   Introspects tokens on behalf of IDM.
    #   Must be in same realm as the OAuth2 provider used for introspection.
    #   Secret must match rs.client.secret in IDM's authentication.json
    # -------------------------------------------------------------------------
    _create_confidential_client "$alpha_url" \
        "idm-resource-server" "password" \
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

    # Configure OAuth2 provider
    configure_oauth2_provider

    # Configure auth settings
    configure_auth_settings

    # Create essential OAuth2 clients
    create_oauth2_clients

    echo
    success "Phase 2 AM REST configuration complete"
    echo "  Realm '${REALM_NAME}' is ready at: ${AM_URL}/console/?realm=/${REALM_NAME}"
    echo
}

main "$@"
