#!/bin/bash
################################################################################
# Library: rest_helpers.sh
# Description: Shared AM REST API helper functions used by configure_am_rest.sh
#              and configure_journeys.sh. Provides idempotent HTTP operations
#              and session token management.
#
# Usage:
#   source ./lib/rest_helpers.sh
#
# Requires: curl, platformconfig.env sourced before this file
################################################################################

# Cached SSO token (session-scoped)
_AM_SSO_TOKEN=""

# -----------------------------------------------------------------------------
# am_authenticate
# Authenticate as amadmin and cache the SSO token in _AM_SSO_TOKEN.
# Re-uses cached token if already set.
#
# Usage: am_authenticate
# Returns: 0 on success, 1 on failure
# Sets: _AM_SSO_TOKEN
# -----------------------------------------------------------------------------
function am_authenticate() {
    if [[ -n "$_AM_SSO_TOKEN" ]]; then
        return 0
    fi

    info "Authenticating with AM as amadmin..."

    local response
    response=$(curl -sf \
        -X POST \
        -H "X-OpenAM-Username: amadmin" \
        -H "X-OpenAM-Password: ${DEFAULT_PASSWORD}" \
        -H "Content-Type: application/json" \
        -H "Accept-API-Version: resource=2.0, protocol=1.0" \
        "${AM_URL}/json/realms/root/authenticate" 2>/dev/null) || {
        error "AM authentication request failed"
        return 1
    }

    _AM_SSO_TOKEN=$(echo "$response" | python3 -c \
        "import sys,json; print(json.load(sys.stdin).get('tokenId',''))" 2>/dev/null) || true

    if [[ -z "$_AM_SSO_TOKEN" ]]; then
        error "Failed to extract SSO token from AM response"
        error "Response: $response"
        return 1
    fi

    success "AM authentication successful"
    return 0
}

# -----------------------------------------------------------------------------
# am_get
# Perform a GET request against the AM REST API.
#
# Usage: am_get <url>
# Returns: 0 on 200/204, 1 on 404/other errors
# Stdout: response body
# -----------------------------------------------------------------------------
function am_get() {
    local url=$1
    am_authenticate || return 1

    local http_code
    local body
    body=$(curl -sf \
        -o >(cat) \
        -w "%{http_code}" \
        -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
        -H "Content-Type: application/json" \
        -H "Accept-API-Version: resource=2.0, protocol=2.1" \
        "$url" 2>/dev/null) || true

    http_code=$(echo "$body" | tail -1)
    echo "$body" | head -n -1
    [[ "$http_code" =~ ^2 ]]
}

# -----------------------------------------------------------------------------
# rest_check_exists
# Check whether a REST resource exists (HTTP 200).
#
# Usage: rest_check_exists <url>
# Returns: 0 if resource exists (200), 1 if not found (404) or error
# -----------------------------------------------------------------------------
function rest_check_exists() {
    local url=$1
    am_authenticate || return 1

    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
        -H "Accept-API-Version: resource=2.0, protocol=2.1" \
        "$url" 2>/dev/null) || echo "000"

    [[ "$http_code" == "200" ]]
}

# -----------------------------------------------------------------------------
# am_put
# Idempotent PUT to create or overwrite a resource.
# HTTP 200, 201, and 409 (conflict/already-exists) are all treated as success.
#
# Usage: am_put <url> <json_payload>
# Returns: 0 on success, 1 on failure
# -----------------------------------------------------------------------------
function am_put() {
    local url=$1
    local payload=$2
    local api_version="${3:-resource=2.0, protocol=2.1}"
    am_authenticate || return 1

    local response
    local http_code
    response=$(curl -s \
        -o /tmp/am_put_response_$$.json \
        -w "%{http_code}" \
        -X PUT \
        -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
        -H "Content-Type: application/json" \
        -H "Accept-API-Version: ${api_version}" \
        -d "$payload" \
        "$url" 2>/dev/null) || { error "am_put curl failed for $url"; return 1; }

    http_code="$response"

    if [[ "$http_code" =~ ^(200|201|409)$ ]]; then
        rm -f /tmp/am_put_response_$$.json
        return 0
    else
        error "am_put failed: HTTP $http_code for $url"
        error "Response: $(cat /tmp/am_put_response_$$.json 2>/dev/null | head -3)"
        rm -f /tmp/am_put_response_$$.json
        return 1
    fi
}

# -----------------------------------------------------------------------------
# am_post
# POST to create a resource (non-idempotent; use am_put for idempotent creates).
# HTTP 200, 201, and 409 (already-exists) are treated as success.
#
# Usage: am_post <url> <json_payload>
# Returns: 0 on success, 1 on failure
# Stdout: response body (for extracting created resource IDs)
# -----------------------------------------------------------------------------
function am_post() {
    local url=$1
    local payload=$2
    local api_version="${3:-resource=2.0, protocol=2.1}"
    am_authenticate || return 1

    local body
    local http_code
    body=$(curl -s \
        -w "\n%{http_code}" \
        -X POST \
        -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
        -H "Content-Type: application/json" \
        -H "Accept-API-Version: ${api_version}" \
        -d "$payload" \
        "$url" 2>/dev/null) || { error "am_post curl failed for $url"; return 1; }

    http_code=$(echo "$body" | tail -1)
    local response_body
    response_body=$(echo "$body" | sed '$d')

    if [[ "$http_code" =~ ^(200|201|409)$ ]]; then
        echo "$response_body"
        return 0
    else
        error "am_post failed: HTTP $http_code for $url"
        error "Response: $(echo "$response_body" | head -3)"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# am_patch
# PATCH a resource for partial updates.
# HTTP 200 is success.
#
# Usage: am_patch <url> <json_patch_array>
# Returns: 0 on success, 1 on failure
# -----------------------------------------------------------------------------
function am_patch() {
    local url=$1
    local payload=$2
    am_authenticate || return 1

    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        -X PATCH \
        -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
        -H "Content-Type: application/json" \
        -H "Accept-API-Version: resource=2.0, protocol=2.1" \
        -d "$payload" \
        "$url" 2>/dev/null) || { error "am_patch curl failed for $url"; return 1; }

    if [[ "$http_code" =~ ^2 ]]; then
        return 0
    else
        error "am_patch failed: HTTP $http_code for $url"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# am_delete
# Delete a resource. HTTP 200 and 404 are both treated as success
# (404 means already gone — idempotent).
#
# Usage: am_delete <url>
# Returns: 0 on success, 1 on failure
# -----------------------------------------------------------------------------
function am_delete() {
    local url=$1
    local api_version="${2:-resource=2.0, protocol=2.1}"
    am_authenticate || return 1

    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        -X DELETE \
        -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
        -H "Accept-API-Version: ${api_version}" \
        "$url" 2>/dev/null) || { error "am_delete curl failed for $url"; return 1; }

    if [[ "$http_code" =~ ^(200|204|404)$ ]]; then
        return 0
    else
        error "am_delete failed: HTTP $http_code for $url"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# am_wait_ready
# Poll AM until it responds with a valid server info response.
# Used before any REST configuration to ensure AM is fully up.
#
# Usage: am_wait_ready [max_attempts] [sleep_secs]
# Returns: 0 when ready, 1 on timeout
# -----------------------------------------------------------------------------
function am_wait_ready() {
    local max_attempts=${1:-60}
    local sleep_secs=${2:-5}
    local attempt=0

    info "Waiting for AM to be ready at ${AM_URL}..."

    while [[ $attempt -lt $max_attempts ]]; do
        local http_code
        http_code=$(curl -s -o /dev/null -w "%{http_code}" \
            "${AM_URL}/json/serverinfo/*" 2>/dev/null) || http_code="000"

        case "$http_code" in
            200|302)
                success "AM is ready (HTTP $http_code)"
                return 0
                ;;
            000)
                : ;;
            *)
                info "AM returned HTTP $http_code — waiting..."
                ;;
        esac

        ((attempt++))
        if [[ $((attempt % 12)) -eq 0 ]]; then
            info "Still waiting for AM... (${attempt}/${max_attempts})"
        fi
        sleep "$sleep_secs"
    done

    error "AM failed to become ready after $((max_attempts * sleep_secs)) seconds"
    return 1
}

# -----------------------------------------------------------------------------
# am_realm_url
# Build the realm-qualified base URL for REST calls.
# Uses REALM_NAME from platformconfig.env.
#
# Usage: am_realm_url [sub_path]
# Stdout: full URL string
# -----------------------------------------------------------------------------
function am_realm_url() {
    local sub_path="${1:-}"
    echo "${AM_URL}/json/realms/root/realms/${REALM_NAME}${sub_path}"
}
