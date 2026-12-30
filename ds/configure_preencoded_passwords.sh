#!/bin/bash

# ==========================================================
# Configure DS to Allow Pre-Encoded Password Import
# ==========================================================
# This script enables the import of pre-encoded (hashed) passwords
# directly into DS without re-hashing. Useful for:
# - Migrating users from another directory server
# - Testing password hash compatibility
# - Bulk user imports with existing password hashes
#
# Usage: ./configure_preencoded_passwords.sh [enable|disable|status]
# ==========================================================

# Load environment variables
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../platformconfig.env" 2>/dev/null || source ./platformconfig.env

# Logging functions
function info()    { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
function success() { echo -e "\033[1;32m[OK]\033[0m    $*"; }
function error()   { echo -e "\033[1;31m[ERROR]\033[0m $*"; }
function warning() { echo -e "\033[1;33m[WARN]\033[0m  $*"; }

# Default password policy name
PASSWORD_POLICY_NAME="Default Password Policy"

# Configure pre-encoded passwords for a DS instance
function configure_preencoded() {
    local instance="$1"
    local hostname="$2"
    local port="$3"
    local action="$4"  # enable, disable, or status
    local ds_dir="${DS_DIR}/${instance}/opendj"

    info "Processing DS ${instance}..."
    info "  Hostname: ${hostname}"
    info "  Admin Port: ${port}"

    if [[ ! -x "${ds_dir}/bin/dsconfig" ]]; then
        error "dsconfig not found at ${ds_dir}/bin/dsconfig"
        warning "DS ${instance} may not be installed"
        return 1
    fi

    case "${action}" in
        enable)
            info "Enabling pre-encoded password import for DS ${instance}..."
            if "${ds_dir}/bin/dsconfig" \
                set-password-policy-prop \
                --policy-name "${PASSWORD_POLICY_NAME}" \
                --set allow-pre-encoded-passwords:true \
                --hostname "${hostname}" \
                --port "${port}" \
                --bindDn "${DS_ADMIN_DN}" \
                --bindPassword "${DS_ADMIN_PASSWORD}" \
                --trustAll \
                --no-prompt; then
                success "Pre-encoded passwords ENABLED for DS ${instance}"
            else
                error "Failed to enable pre-encoded passwords for DS ${instance}"
                return 1
            fi
            ;;
        disable)
            info "Disabling pre-encoded password import for DS ${instance}..."
            if "${ds_dir}/bin/dsconfig" \
                set-password-policy-prop \
                --policy-name "${PASSWORD_POLICY_NAME}" \
                --set allow-pre-encoded-passwords:false \
                --hostname "${hostname}" \
                --port "${port}" \
                --bindDn "${DS_ADMIN_DN}" \
                --bindPassword "${DS_ADMIN_PASSWORD}" \
                --trustAll \
                --no-prompt; then
                success "Pre-encoded passwords DISABLED for DS ${instance}"
            else
                error "Failed to disable pre-encoded passwords for DS ${instance}"
                return 1
            fi
            ;;
        status)
            info "Checking pre-encoded password status for DS ${instance}..."
            "${ds_dir}/bin/dsconfig" \
                get-password-policy-prop \
                --policy-name "${PASSWORD_POLICY_NAME}" \
                --property allow-pre-encoded-passwords \
                --hostname "${hostname}" \
                --port "${port}" \
                --bindDn "${DS_ADMIN_DN}" \
                --bindPassword "${DS_ADMIN_PASSWORD}" \
                --trustAll \
                --no-prompt
            ;;
        *)
            error "Unknown action: ${action}"
            return 1
            ;;
    esac
}

# Configure all DS instances
function configure_all_instances() {
    local action="$1"

    info "Configuring pre-encoded password import for all DS instances..."
    echo

    # Configuration for each DS instance
    local instances=(
        "config:${DS_AMCONFIG_SERVER}:${DS_AMCONFIG_SERVER_ADMIN_CONNECTOR_PORT}"
        "cts:${DS_CTS_SERVER}:${DS_CTS_SERVER_ADMIN_CONNECTOR_PORT}"
        "idrepo:${DS_IDREPO_SERVER}:${DS_IDREPO_SERVER_ADMIN_CONNECTOR_PORT}"
    )

    local failed=0

    for instance_config in "${instances[@]}"; do
        IFS=':' read -r instance hostname port <<< "$instance_config"

        configure_preencoded "${instance}" "${hostname}" "${port}" "${action}"
        local result=$?

        if [[ ${result} -ne 0 ]]; then
            failed=$((failed + 1))
        fi
        echo
    done

    if [[ ${failed} -eq 0 ]]; then
        success "Pre-encoded password configuration completed for all DS instances"
    else
        warning "${failed} instance(s) failed to configure"
    fi
}

# Configure only idrepo instance
function configure_idrepo_only() {
    local action="$1"

    info "Configuring pre-encoded password import for DS idrepo only..."
    echo

    configure_preencoded "idrepo" "${DS_IDREPO_SERVER}" "${DS_IDREPO_SERVER_ADMIN_CONNECTOR_PORT}" "${action}"
    echo
}

# Show usage
function show_usage() {
    echo "Configure DS to Allow Pre-Encoded Password Import"
    echo ""
    echo "Usage: $0 <action> [scope]"
    echo ""
    echo "Actions:"
    echo "  enable   - Allow pre-encoded passwords to be imported"
    echo "  disable  - Disallow pre-encoded passwords (default DS behavior)"
    echo "  status   - Show current configuration"
    echo ""
    echo "Scope (optional):"
    echo "  all      - Configure all DS instances (config, cts, idrepo) [default]"
    echo "  idrepo   - Configure only the idrepo instance"
    echo ""
    echo "Examples:"
    echo "  $0 enable              # Enable for all instances"
    echo "  $0 enable idrepo       # Enable for idrepo only"
    echo "  $0 status idrepo       # Check status of idrepo"
    echo "  $0 disable             # Disable for all instances"
    echo ""
    echo "Configuration:"
    echo "  DS IDRepo Server:  ${DS_IDREPO_SERVER:-idrepo1.example.com}"
    echo "  DS Admin Port:     ${DS_IDREPO_SERVER_ADMIN_CONNECTOR_PORT:-24444}"
    echo "  Password Policy:   ${PASSWORD_POLICY_NAME}"
    echo ""
    echo "Security Note:"
    echo "  Enabling pre-encoded passwords allows importing hashed passwords"
    echo "  without DS re-hashing them. This is required for password migration"
    echo "  but should be disabled after migration for security."
}

# Main execution
ACTION="${1:-}"
SCOPE="${2:-all}"

case "${ACTION}" in
    enable|disable|status)
        case "${SCOPE}" in
            all)
                configure_all_instances "${ACTION}"
                ;;
            idrepo)
                configure_idrepo_only "${ACTION}"
                ;;
            *)
                error "Unknown scope: ${SCOPE}"
                echo "Valid scopes: all, idrepo"
                exit 1
                ;;
        esac
        ;;
    *)
        show_usage
        exit 0
        ;;
esac
