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
# Create realm (idempotent via PUT)
# -----------------------------------------------------------------------------
function create_realm() {
    info "Creating realm '${REALM_NAME}'..."

    local realm_url="${AM_URL}/json/realms/root/realms/${REALM_NAME}"

    if rest_check_exists "$realm_url"; then
        info "Realm '${REALM_NAME}' already exists — skipping"
        return 0
    fi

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

    if am_put "$realm_url" "$payload"; then
        success "Realm '${REALM_NAME}' created"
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
  "sun-idrepo-ldapv3-config-ssl-enabled": "true",
  "sun-idrepo-ldapv3-config-connection-pool-min-size": "1",
  "sun-idrepo-ldapv3-config-connection-pool-max-size": "10",
  "sun-idrepo-ldapv3-config-heartbeat": "10",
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

    local payload
    payload=$(cat <<EOF
{
  "advancedOIDCConfig": {
    "supportedRequestParameterEncryptionAlgorithms": ["RSA-OAEP-256", "RSA-OAEP"],
    "claimsParameterSupported": false,
    "AMRValuesMap": [],
    "supportedRequestParameterEncryptionEnc": ["A256GCM", "A192GCM", "A128GCM", "A128CBC-HS256"],
    "supportedTokenIntrospectionResponseEncryptionAlgorithms": ["RSA-OAEP-256", "RSA-OAEP"],
    "supportedTokenIntrospectionResponseEncryptionEnc": ["A256GCM", "A192GCM", "A128GCM", "A128CBC-HS256"],
    "loaMapping": []
  },
  "advancedOAuth2Config": {
    "tokenCompressionEnabled": false,
    "tokenEncryptionEnabled": false,
    "defaultScopes": ["openid", "profile", "email"],
    "supportedScopes": ["openid", "profile", "email", "address", "phone", "offline_access"],
    "tlsCertificateBoundAccessTokensEnabled": true,
    "codeVerifierEnforced": "false",
    "tokenSigningAlgorithm": "RS256",
    "hashSalt": "changeme",
    "passwordGrantAuthService": "[Empty]",
    "refreshTokenGracePeriod": 0,
    "macaroonTokenFormat": "V2",
    "usePolicyEngineForScope": false,
    "issueRefreshTokenOnRefreshedToken": true,
    "issueRefreshToken": true,
    "moduleMessageEnabledInPasswordGrant": false,
    "displayNameAttribute": "cn",
    "tokenValidatorClass": []
  },
  "coreOAuth2Config": {
    "statelessTokensEnabled": false,
    "usePolicyEngineForScope": false,
    "accessTokenLifetime": 3600,
    "refreshTokenLifetime": 604800,
    "authorizationCodeLifetime": 120
  },
  "consent": {
    "enableRemoteConsent": false,
    "savedConsentAttribute": "iplanet-am-user-oauth2-permissions",
    "clientsCanSkipConsent": true
  }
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

    local payload
    payload=$(cat <<EOF
{
  "orgAliasMappingEnabled": false,
  "orgConfig": {
    "iplanet-am-auth-org-config-login-success-url": ["/"],
    "iplanet-am-auth-org-config-login-failure-url": [],
    "iplanet-am-auth-org-config-logout-url": []
  }
}
EOF
)

    if am_patch "$auth_url" "[{\"operation\":\"replace\",\"field\":\"/orgConfig/iplanet-am-auth-org-config-login-success-url\",\"value\":[\"/\"]}]"; then
        success "Authentication settings updated"
    else
        warning "Authentication settings update returned non-fatal response — continuing"
    fi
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

    echo
    success "Phase 2 AM REST configuration complete"
    echo "  Realm '${REALM_NAME}' is ready at: ${AM_URL}/console/?realm=/${REALM_NAME}"
    echo
}

main "$@"
