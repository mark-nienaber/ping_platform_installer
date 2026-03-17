#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: configure_journeys.sh
# Description: Phase 3 — Creates essential AM authentication journeys via REST
#              API. Only 5 core journeys are installed (+ ForgottenUsername if
#              INSTALL_SELF_SERVICE=true). All demo/social journeys removed.
#
#              Journeys created:
#                - PlatformLogin       (required)
#                - PlatformRegistration (required)
#                - PlatformResetPassword (required)
#                - PlatformUpdatePassword (required)
#                - Agent               (required)
#                - PlatformForgottenUsername (if INSTALL_SELF_SERVICE=true)
#
#              All operations are idempotent — existing journeys and their
#              nodes are deleted and recreated on each run.
#
# Requires:    AM Phase 2 complete (realm exists)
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

source "${_LIB_DIR}/rest_helpers.sh"

# Standard static node UUIDs used by the Ping Platform UI
# These are well-known UUIDs for SUCCESS/FAILURE terminal nodes
readonly _SUCCESS_NODE="70e691a5-1e33-4ac3-a356-e7b6d60d92e0"
readonly _FAILURE_NODE="e301438c-0bd0-429c-ab0c-66126501069a"

# Base URL for journey-related REST calls
_TREE_BASE="$(am_realm_url)/realm-config/authentication/authenticationtrees"
_NODE_BASE="${_TREE_BASE}/nodes"

# -----------------------------------------------------------------------------
# create_node <nodeType> <json_body>
# Creates a node and returns its UUID on stdout.
# -----------------------------------------------------------------------------
function create_node() {
    local node_type=$1
    local body=${2:-"{}"}

    local response
    response=$(am_post "${_NODE_BASE}/${node_type}?_action=create" "$body") || {
        error "Failed to create node of type ${node_type}"
        return 1
    }

    local node_id
    node_id=$(echo "$response" | python3 -c \
        "import sys,json; print(json.load(sys.stdin).get('_id',''))" 2>/dev/null) || true

    if [[ -z "$node_id" ]]; then
        error "Could not extract node ID from response for type ${node_type}"
        error "Response was: $response"
        return 1
    fi

    echo "$node_id"
}

# -----------------------------------------------------------------------------
# delete_tree <treeName>
# Deletes a tree and all its nodes (idempotent — 404 is OK).
# -----------------------------------------------------------------------------
function delete_tree() {
    local tree_name=$1
    local tree_url="${_TREE_BASE}/trees/${tree_name}"

    if ! rest_check_exists "$tree_url"; then
        return 0
    fi

    info "Removing existing tree '${tree_name}'..."

    # Fetch node IDs before deleting the tree (nodes can only be deleted after tree is gone)
    local tree_json
    tree_json=$(curl -sf \
        -H "iPlanetDirectoryPro: ${_AM_SSO_TOKEN}" \
        -H "Accept-API-Version: protocol=2.1,resource=1.0" \
        "$tree_url" 2>/dev/null) || true

    # Delete the tree first — nodes cannot be deleted while still connected to a tree
    am_delete "$tree_url" "protocol=2.1,resource=1.0" || true

    # Now delete orphaned nodes
    if [[ -n "$tree_json" ]]; then
        while IFS=$'\t' read -r node_type node_id; do
            [[ -n "$node_type" && -n "$node_id" ]] && \
                am_delete "${_NODE_BASE}/${node_type}/${node_id}" "protocol=2.1,resource=1.0" || true
        done < <(echo "$tree_json" | python3 -c '
import sys, json
data = json.load(sys.stdin)
for uid, node in data.get("nodes", {}).items():
    print(node.get("nodeType","") + "\t" + uid)
' 2>/dev/null)
    fi
}

# -----------------------------------------------------------------------------
# put_tree <treeName> <json>
# Creates or replaces a tree via PUT.
# -----------------------------------------------------------------------------
function put_tree() {
    local tree_name=$1
    local json=$2

    # Trees live at .../authenticationtrees/trees/{name}
    # Requires protocol=2.1,resource=1.0 API version
    if am_put "${_TREE_BASE}/trees/${tree_name}" "$json" "protocol=2.1,resource=1.0"; then
        success "Journey '${tree_name}' created"
    else
        error "Failed to create journey '${tree_name}'"
        return 1
    fi
}

# =============================================================================
# JOURNEY DEFINITIONS
# =============================================================================

# -----------------------------------------------------------------------------
# PlatformLogin
# Flow: PageNode(username+password) → DataStoreDecision
#         true  → IncrementLoginCount → SUCCESS
#         false → FAILURE
# -----------------------------------------------------------------------------
function create_journey_platform_login() {
    local name="PlatformLogin"
    info "Creating journey: ${name}"
    delete_tree "$name"

    # Create inner nodes for PageNode
    local username_id; username_id=$(create_node "ValidatedUsernameNode" '{
        "validateInput": false,
        "usernameAttribute": "userName"
    }')
    local password_id; password_id=$(create_node "ValidatedPasswordNode" '{
        "validateInput": false
    }')

    # Create PageNode containing username + password collectors
    local page_id; page_id=$(create_node "PageNode" "$(cat <<EOF
{
  "nodes": [
    {"_id": "${username_id}", "nodeType": "ValidatedUsernameNode", "displayName": "Platform Username"},
    {"_id": "${password_id}", "nodeType": "ValidatedPasswordNode", "displayName": "Platform Password"}
  ],
  "pageHeader": {"en": "Sign In"},
  "pageDescription": {"en": ""}
}
EOF
)")

    # Create decision + counter nodes
    local datastore_id; datastore_id=$(create_node "DataStoreDecisionNode" '{}')
    local increment_id; increment_id=$(create_node "IncrementLoginCountNode" '{}')

    put_tree "$name" "$(cat <<EOF
{
  "_id": "${name}",
  "description": "Platform Login",
  "nodes": {
    "${page_id}":      {"displayName": "Page Node",            "nodeType": "PageNode",                "x": 136, "y":  59, "connections": {"outcome": "${datastore_id}"}},
    "${datastore_id}": {"displayName": "Data Store Decision",  "nodeType": "DataStoreDecisionNode",   "x": 315, "y": 140, "connections": {"true": "${increment_id}", "false": "${_FAILURE_NODE}"}},
    "${increment_id}": {"displayName": "Increment Login Count","nodeType": "IncrementLoginCountNode", "x": 564, "y": 132, "connections": {"outcome": "${_SUCCESS_NODE}"}}
  },
  "staticNodes": {
    "startNode":         {"x":  50, "y":  25},
    "${_SUCCESS_NODE}":  {"x": 760, "y": 132},
    "${_FAILURE_NODE}":  {"x": 624, "y": 267}
  },
  "entryNodeId": "${page_id}"
}
EOF
)"
}

# -----------------------------------------------------------------------------
# PlatformRegistration
# Flow: PageNode(username+attrs+password) → CreateObject
#         CREATED → IncrementLoginCount → SUCCESS
#         FAILURE → FAILURE
# -----------------------------------------------------------------------------
function create_journey_platform_registration() {
    local name="PlatformRegistration"
    info "Creating journey: ${name}"
    delete_tree "$name"

    local username_id; username_id=$(create_node "ValidatedUsernameNode" '{
        "validateInput": false,
        "usernameAttribute": "userName"
    }')
    local attr_id; attr_id=$(create_node "AttributeCollectorNode" '{
        "attributesToCollect": ["givenName", "sn", "mail"],
        "required": true
    }')
    local password_id; password_id=$(create_node "ValidatedPasswordNode" '{
        "validateInput": false
    }')
    local page_id; page_id=$(create_node "PageNode" "$(cat <<EOF
{
  "nodes": [
    {"_id": "${username_id}", "nodeType": "ValidatedUsernameNode",  "displayName": "Platform Username"},
    {"_id": "${attr_id}",     "nodeType": "AttributeCollectorNode", "displayName": "Attribute Collector"},
    {"_id": "${password_id}", "nodeType": "ValidatedPasswordNode",  "displayName": "Platform Password"}
  ],
  "pageHeader":      {"en": "Sign Up"},
  "pageDescription": {"en": "Already have an account? <a href='#/service/PlatformLogin'>Sign In</a>"}
}
EOF
)")
    local create_id; create_id=$(create_node "CreateObjectNode" '{}')
    local increment_id; increment_id=$(create_node "IncrementLoginCountNode" '{}')

    put_tree "$name" "$(cat <<EOF
{
  "_id": "${name}",
  "description": "Platform Registration",
  "nodes": {
    "${page_id}":   {"displayName": "Page Node",            "nodeType": "PageNode",              "x": 261, "y": 168, "connections": {"outcome": "${create_id}"}},
    "${create_id}": {"displayName": "Create Object",         "nodeType": "CreateObjectNode",      "x": 537, "y": 206, "connections": {"CREATED": "${increment_id}", "FAILURE": "${_FAILURE_NODE}"}},
    "${increment_id}": {"displayName": "Increment Login Count","nodeType": "IncrementLoginCountNode","x": 681, "y": 144, "connections": {"outcome": "${_SUCCESS_NODE}"}}
  },
  "staticNodes": {
    "startNode":        {"x":  50, "y":  25},
    "${_SUCCESS_NODE}": {"x": 905, "y": 171},
    "${_FAILURE_NODE}": {"x": 741, "y": 293}
  },
  "entryNodeId": "${page_id}"
}
EOF
)"
}

# -----------------------------------------------------------------------------
# PlatformResetPassword
# Flow: PageNode(username) → IdentifyExistingUser → EmailSuspendNode
#         → PageNode(new password) → PatchObject
#           PATCHED → SUCCESS / FAILURE → FAILURE
# -----------------------------------------------------------------------------
function create_journey_platform_reset_password() {
    local name="PlatformResetPassword"
    info "Creating journey: ${name}"
    delete_tree "$name"

    local username_id; username_id=$(create_node "ValidatedUsernameNode" '{
        "validateInput": false,
        "usernameAttribute": "userName"
    }')
    local page1_id; page1_id=$(create_node "PageNode" "$(cat <<EOF
{
  "nodes": [
    {"_id": "${username_id}", "nodeType": "ValidatedUsernameNode", "displayName": "Platform Username"}
  ],
  "pageHeader":      {"en": "Reset Password"},
  "pageDescription": {"en": "Enter your username"}
}
EOF
)")
    local identify_id; identify_id=$(create_node "IdentifyExistingUserNode" '{
        "identifier": "userName",
        "identityAttribute": "userName"
    }')
    local email_suspend_id; email_suspend_id=$(create_node "EmailSuspendNode" '{
        "emailSuspendMessage": {"en": "An email has been sent to the address you provided. Click the link in the email."},
        "emailAttribute": "mail",
        "emailTemplateName": "resetPassword"
    }')
    local new_password_id; new_password_id=$(create_node "ValidatedPasswordNode" '{
        "validateInput": false
    }')
    local page2_id; page2_id=$(create_node "PageNode" "$(cat <<EOF
{
  "nodes": [
    {"_id": "${new_password_id}", "nodeType": "ValidatedPasswordNode", "displayName": "New Password"}
  ],
  "pageHeader":      {"en": "Reset Password"},
  "pageDescription": {"en": "Enter your new password"}
}
EOF
)")
    local patch_id; patch_id=$(create_node "PatchObjectNode" '{
        "identityAttribute": "userName",
        "identityResource": "managed/user",
        "ignoredFields": [],
        "patchAsObject": false
    }')

    put_tree "$name" "$(cat <<EOF
{
  "_id": "${name}",
  "description": "Platform Reset Password",
  "nodes": {
    "${page1_id}":        {"displayName": "Page Node (username)",   "nodeType": "PageNode",                "x": 103, "y":  50, "connections": {"outcome": "${identify_id}"}},
    "${identify_id}":     {"displayName": "Identify Existing User", "nodeType": "IdentifyExistingUserNode","x": 271, "y":  21, "connections": {"true": "${email_suspend_id}", "false": "${_FAILURE_NODE}"}},
    "${email_suspend_id}":{"displayName": "Email Suspend Node",     "nodeType": "EmailSuspendNode",        "x": 453, "y":  66, "connections": {"outcome": "${page2_id}"}},
    "${page2_id}":        {"displayName": "Page Node (password)",   "nodeType": "PageNode",                "x": 643, "y":  50, "connections": {"outcome": "${patch_id}"}},
    "${patch_id}":        {"displayName": "Patch Object",           "nodeType": "PatchObjectNode",         "x": 819, "y":  61, "connections": {"PATCHED": "${_SUCCESS_NODE}", "FAILURE": "${_FAILURE_NODE}"}}
  },
  "staticNodes": {
    "startNode":        {"x":  25, "y":  25},
    "${_SUCCESS_NODE}": {"x": 970, "y":  79},
    "${_FAILURE_NODE}": {"x": 981, "y": 147}
  },
  "entryNodeId": "${page1_id}"
}
EOF
)"
}

# -----------------------------------------------------------------------------
# PlatformUpdatePassword
# Flow: PageNode(current password) → DataStoreDecision
#         true  → PageNode(new password) → PatchObject
#                   PATCHED → SUCCESS / FAILURE → FAILURE
#         false → FAILURE
# -----------------------------------------------------------------------------
function create_journey_platform_update_password() {
    local name="PlatformUpdatePassword"
    info "Creating journey: ${name}"
    delete_tree "$name"

    local current_pw_id; current_pw_id=$(create_node "ValidatedPasswordNode" '{
        "validateInput": false
    }')
    local page1_id; page1_id=$(create_node "PageNode" "$(cat <<EOF
{
  "nodes": [
    {"_id": "${current_pw_id}", "nodeType": "ValidatedPasswordNode", "displayName": "Current Password"}
  ],
  "pageHeader":      {"en": "Update Password"},
  "pageDescription": {"en": "Enter your current password"}
}
EOF
)")
    local datastore_id; datastore_id=$(create_node "DataStoreDecisionNode" '{}')
    local new_pw_id; new_pw_id=$(create_node "ValidatedPasswordNode" '{
        "validateInput": false
    }')
    local page2_id; page2_id=$(create_node "PageNode" "$(cat <<EOF
{
  "nodes": [
    {"_id": "${new_pw_id}", "nodeType": "ValidatedPasswordNode", "displayName": "New Password"}
  ],
  "pageHeader":      {"en": "Update Password"},
  "pageDescription": {"en": "Enter your new password"}
}
EOF
)")
    local patch_id; patch_id=$(create_node "PatchObjectNode" '{
        "identityAttribute": "userName",
        "identityResource": "managed/user",
        "ignoredFields": [],
        "patchAsObject": false
    }')

    put_tree "$name" "$(cat <<EOF
{
  "_id": "${name}",
  "description": "Update password using active session",
  "nodes": {
    "${page1_id}":     {"displayName": "Page Node (current pw)", "nodeType": "PageNode",              "x": 122, "y": 129, "connections": {"outcome": "${datastore_id}"}},
    "${datastore_id}": {"displayName": "Data Store Decision",    "nodeType": "DataStoreDecisionNode", "x": 315, "y": 200, "connections": {"true": "${page2_id}", "false": "${_FAILURE_NODE}"}},
    "${page2_id}":     {"displayName": "Page Node (new pw)",     "nodeType": "PageNode",              "x": 526, "y":  46, "connections": {"outcome": "${patch_id}"}},
    "${patch_id}":     {"displayName": "Patch Object",           "nodeType": "PatchObjectNode",       "x": 819, "y":  61, "connections": {"PATCHED": "${_SUCCESS_NODE}", "FAILURE": "${_FAILURE_NODE}"}}
  },
  "staticNodes": {
    "startNode":        {"x":  25, "y":  25},
    "${_SUCCESS_NODE}": {"x": 1000, "y":  61},
    "${_FAILURE_NODE}": {"x":  600, "y": 267}
  },
  "entryNodeId": "${page1_id}"
}
EOF
)"
}

# -----------------------------------------------------------------------------
# Agent
# Flow: AgentDataStoreDecision → true: SUCCESS / false: FAILURE
# -----------------------------------------------------------------------------
function create_journey_agent() {
    local name="Agent"
    info "Creating journey: ${name}"
    delete_tree "$name"

    local agent_datastore_id; agent_datastore_id=$(create_node "AgentDataStoreDecisionNode" '{}')

    put_tree "$name" "$(cat <<EOF
{
  "_id": "${name}",
  "description": "Agent authentication",
  "nodes": {
    "${agent_datastore_id}": {"displayName": "Agent Data Store Decision", "nodeType": "AgentDataStoreDecisionNode", "x": 200, "y": 100, "connections": {"true": "${_SUCCESS_NODE}", "false": "${_FAILURE_NODE}"}}
  },
  "staticNodes": {
    "startNode":        {"x":  50, "y": 100},
    "${_SUCCESS_NODE}": {"x": 400, "y":  70},
    "${_FAILURE_NODE}": {"x": 400, "y": 130}
  },
  "entryNodeId": "${agent_datastore_id}"
}
EOF
)"
}

# -----------------------------------------------------------------------------
# PlatformForgottenUsername (optional — only if INSTALL_SELF_SERVICE=true)
# Flow: PageNode(email) → IdentifyExistingUser → EmailSuspendNode → SUCCESS
#         not found → FAILURE
# -----------------------------------------------------------------------------
function create_journey_forgotten_username() {
    local name="PlatformForgottenUsername"
    info "Creating journey: ${name}"
    delete_tree "$name"

    local email_id; email_id=$(create_node "AttributeCollectorNode" '{
        "attributesToCollect": ["mail"],
        "required": true
    }')
    local page_id; page_id=$(create_node "PageNode" "$(cat <<EOF
{
  "nodes": [
    {"_id": "${email_id}", "nodeType": "AttributeCollectorNode", "displayName": "Email Collector"}
  ],
  "pageHeader":      {"en": "Forgotten Username"},
  "pageDescription": {"en": "Enter your email address"}
}
EOF
)")
    local identify_id; identify_id=$(create_node "IdentifyExistingUserNode" '{
        "identifier": "mail",
        "identityAttribute": "mail"
    }')
    local email_suspend_id; email_suspend_id=$(create_node "EmailSuspendNode" '{
        "emailSuspendMessage": {"en": "An email has been sent with your username."},
        "emailAttribute": "mail",
        "emailTemplateName": "forgottenUsername"
    }')

    put_tree "$name" "$(cat <<EOF
{
  "_id": "${name}",
  "description": "Forgotten Username recovery",
  "nodes": {
    "${page_id}":         {"displayName": "Page Node",              "nodeType": "PageNode",                "x": 103, "y":  50, "connections": {"outcome": "${identify_id}"}},
    "${identify_id}":     {"displayName": "Identify Existing User", "nodeType": "IdentifyExistingUserNode","x": 271, "y":  21, "connections": {"true": "${email_suspend_id}", "false": "${_FAILURE_NODE}"}},
    "${email_suspend_id}":{"displayName": "Email Suspend Node",     "nodeType": "EmailSuspendNode",        "x": 453, "y":  66, "connections": {"outcome": "${_SUCCESS_NODE}"}}
  },
  "staticNodes": {
    "startNode":        {"x":  25, "y":  25},
    "${_SUCCESS_NODE}": {"x": 650, "y":  66},
    "${_FAILURE_NODE}": {"x": 400, "y": 147}
  },
  "entryNodeId": "${page_id}"
}
EOF
)"
}

# =============================================================================
# Main
# =============================================================================
function main() {
    banner "AM Phase 3 — Journey Configuration"
    info "Realm: ${REALM_NAME}"
    info "INSTALL_SELF_SERVICE: ${INSTALL_SELF_SERVICE:-true}"

    # Wait for AM
    am_wait_ready 60 5

    # Authenticate
    am_authenticate

    # Set base URLs now that token is ready
    _TREE_BASE="$(am_realm_url)/realm-config/authentication/authenticationtrees"
    _NODE_BASE="${_TREE_BASE}/nodes"

    # Essential journeys (always installed)
    create_journey_platform_login
    create_journey_platform_registration
    create_journey_platform_reset_password
    create_journey_platform_update_password
    create_journey_agent

    # Optional self-service journey
    if [[ "${INSTALL_SELF_SERVICE:-true}" == "true" ]]; then
        create_journey_forgotten_username
    else
        info "Skipping PlatformForgottenUsername (INSTALL_SELF_SERVICE=false)"
    fi

    echo
    success "Phase 3 journey configuration complete"
    info "Journeys installed in realm '${REALM_NAME}':"
    echo "  - PlatformLogin"
    echo "  - PlatformRegistration"
    echo "  - PlatformResetPassword"
    echo "  - PlatformUpdatePassword"
    echo "  - Agent"
    [[ "${INSTALL_SELF_SERVICE:-true}" == "true" ]] && echo "  - PlatformForgottenUsername"
    echo
}

main "$@"
