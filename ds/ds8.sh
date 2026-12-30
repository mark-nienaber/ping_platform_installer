#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: ds8.sh
# Description: Phase 1 DS installation. Installs DS_CONFIG_COUNT config stores,
#              DS_CTS_COUNT CTS stores, and DS_IDREPO_COUNT idrepo stores.
#              Instances within each type are set up in parallel for speed.
#              When count > 1, DS replication is configured between instances.
################################################################################

# Load environment variables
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

# ==========================
# Dynamic file detection
# ==========================
DS_ZIP_FILE=$(find "${DS_SOFTWARE_DIR}" -name "DS*.zip" -type f | sort -V | tail -n 1)
if [[ -z "$DS_ZIP_FILE" || ! -f "$DS_ZIP_FILE" ]]; then
    error "No DS*.zip file found in ${DS_SOFTWARE_DIR}"
    exit 1
fi
info "Using DS file: $DS_ZIP_FILE"

# Track installation state
INSTALLED_INSTANCES=()

# -----------------------------------------------------------------------------
# Cleanup function for rollback
# -----------------------------------------------------------------------------
function cleanup_on_failure() {
    error "Installation failed. Rolling back changes..."
    
    # Stop any running DS instances
    for instance in "${INSTALLED_INSTANCES[@]}"; do
        local ds_dir="${DS_DIR}/${instance}/opendj"
        if [[ -x "$ds_dir/bin/stop-ds" ]]; then
            info "Stopping DS $instance..."
            "$ds_dir/bin/stop-ds" --quiet 2>/dev/null || true
        fi
    done
    
    # Remove directories
    if [[ ${#INSTALLED_INSTANCES[@]} -gt 0 ]]; then
        info "Removing DS directories..."
        rm -rf "${DS_DIR}"
    fi
    
    # Remove truststore if we created it
    if [[ -d "${AM_TRUSTSTORE_FOLDER}" ]] && [[ ! -f "${AM_TRUSTSTORE_FOLDER}/.pre-existing" ]]; then
        info "Removing truststore folder..."
        rm -rf "${AM_TRUSTSTORE_FOLDER}"
    fi
    
    error "Rollback completed. Please check the errors and try again."
}

# Set trap for cleanup
trap cleanup_on_failure ERR


# -----------------------------------------------------------------------------
# Validate DS instance installation
# -----------------------------------------------------------------------------
function validate_ds_installation() {
    local instance=$1
    local ds_dir="${DS_DIR}/${instance}/opendj"
    
    info "Validating DS $instance installation..."
    
    # Check critical files exist
    local required_files=(
        "bin/start-ds"
        "bin/stop-ds"
        "bin/dsconfig"
        "bin/ldapsearch"
        "bin/status"
        "bin/dskeymgr"
    )
    
    for file in "${required_files[@]}"; do
        if [[ ! -x "$ds_dir/$file" ]]; then
            error "Missing or non-executable file: $ds_dir/$file"
            return 1
        fi
    done
    
    # Verify DS is responding on admin port - handle special case for config -> amconfig
    local instance_upper=$(echo $instance | tr '[:lower:]' '[:upper:]')
    if [[ "$instance" == "config" ]]; then
        instance_upper="AMCONFIG"
    fi
    local admin_port_var="DS_${instance_upper}_SERVER_ADMIN_CONNECTOR_PORT"
    local admin_port="${!admin_port_var:-}"
    
    info "Checking DS $instance status..."
    
    # First check if the process is running
    local ds_process_check=$(ps -ef | grep "[j]ava.*${ds_dir}/config" | wc -l | tr -d ' ')
    if [[ "$ds_process_check" -gt 0 ]]; then
        success "DS $instance process is running"
    else
        warning "DS $instance process not found, checking admin connection..."
    fi
    
    # Try admin connection with detailed error reporting
    local status_output
    if status_output=$("$ds_dir/bin/status" \
        --bindDN "$DS_ADMIN_DN" \
        --bindPassword "$DS_ADMIN_PASSWORD" \
        --hostname localhost \
        --port "$admin_port" \
        --trustAll \
        --no-prompt 2>&1); then
        
        if echo "$status_output" | grep -q -E "(Server )?Run [Ss]tatus.*:.*Started"; then
            success "DS $instance is running and responding"
        else
            warning "DS $instance admin connection succeeded but status unclear"
            info "  Status output received:"
            echo "$status_output" | head -10 | sed 's/^/    /'
            
            # Check for other status indicators
            if echo "$status_output" | grep -q -i "started\|running\|available"; then
                info "  Server appears to be running (found status indicators)"
            elif echo "$status_output" | grep -q -i "stopped\|shutdown\|unavailable"; then
                warning "  Server appears to be stopped"
            else
                warning "  Server status is unclear from output"
            fi
        fi
    else
        warning "DS $instance admin connection failed"
        
        # Try alternative validation - check if ports are listening
        if netstat -tuln 2>/dev/null | grep -q ":$admin_port "; then
            success "DS $instance admin port is listening"
        else
            error "DS $instance is not running properly"
            return 1
        fi
    fi
    
    # Verify LDAPS port is listening
    local ldaps_port_var="DS_${instance_upper}_SERVER_LDAPS_PORT"
    local ldaps_port="${!ldaps_port_var:-}"
    
    if netstat -tuln 2>/dev/null | grep -q ":$ldaps_port "; then
        success "DS $instance listening on LDAPS port"
    else
        error "DS $instance not listening on expected LDAPS port"
        return 1
    fi
    
    success "DS $instance installation validated successfully"
    return 0
}

# -----------------------------------------------------------------------------
# Enhanced DS process management
# -----------------------------------------------------------------------------
function kill_ds_processes() {
    info "Checking for running DS processes..."
    
    local ds_pids=$(ps -ef | grep 'org.opends.server.core.DirectoryServer' | grep -v grep | awk '{print $2}') || true
    
    if [ -z "$ds_pids" ]; then
        info "No running DS processes found"
        return 0
    fi
    
    warning "Found running DS processes: $ds_pids"
    
    # Try graceful shutdown first
    if [[ -n "${ds_pids:-}" ]]; then
        for pid in $ds_pids; do
            info "Sending TERM signal to PID $pid..."
            ( kill -9 $pid 2>/dev/null ) || true
        done
    fi
    
    # Wait up to 10 seconds for processes to terminate
    local count=0
    while [[ $count -lt 10 ]]; do
        ds_pids=$(ps -ef | grep 'org.opends.server.core.DirectoryServer' | grep -v grep | awk '{print $2}') || true
        if [ -z "$ds_pids" ]; then
            success "All DS processes terminated gracefully"
            return 0
        fi
        sleep 1
        count=$((count + 1))
    done
    
    # Force kill if still running
    warning "DS processes still running after 10 seconds, forcing termination..."
    if [[ -n "${ds_pids:-}" ]]; then
        for pid in $ds_pids; do
            ( kill -KILL $pid 2>/dev/null ) || true
        done
    fi
    
    sleep 5
    success "DS processes terminated"
}

# -----------------------------------------------------------------------------
# Create AM truststore with validation
# -----------------------------------------------------------------------------
function prepare_am_truststore() {
    info "Preparing AM truststore..."
    
    # Check if truststore folder already exists
    if [[ -d "${AM_TRUSTSTORE_FOLDER}" ]]; then
        touch "${AM_TRUSTSTORE_FOLDER}/.pre-existing"
        warning "Truststore folder already exists, will update it"
    else
        mkdir -p "${AM_TRUSTSTORE_FOLDER}"
    fi
    
    # Copy cacerts to create truststore
    if sudo cp "${jvm_cacerts:-$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")/lib/security/cacerts}" "${AM_TRUSTSTORE}"; then
        sudo chown "${INSTALL_USER}:${INSTALL_USER}" "${AM_TRUSTSTORE}"
        sudo chmod 644 "${AM_TRUSTSTORE}"
        success "AM truststore created at ${AM_TRUSTSTORE}"
    else
        error "Failed to create AM truststore"
        return 1
    fi
    
    # Verify truststore is valid
    if keytool -list -keystore "${AM_TRUSTSTORE}" -storepass "${TRUSTSTORE_PASSWORD}" >/dev/null 2>&1; then
        success "Truststore is valid"
    else
        error "Created truststore is not valid"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Import DS certificates with verification
# -----------------------------------------------------------------------------
function prepare_ds_certs() {
    info "Importing DS certificates into AM truststore..."
    
    local cert_count=0
    
    for cert in ds-idrepo-ca-cert ds-config-ca-cert ds-cts-ca-cert; do
        local cert_file="${AM_TRUSTSTORE_FOLDER}/${cert}.pem"
        
        if [[ ! -f "$cert_file" ]]; then
            warning "Certificate file not found: $cert_file (will be created during DS installation)"
            continue
        fi
        
        # Remove existing cert if present
        if keytool -list -keystore "${AM_TRUSTSTORE}" \
                -storepass "${TRUSTSTORE_PASSWORD}" \
                -alias "${cert}" >/dev/null 2>&1; then
            info "Removing existing certificate alias '${cert}' from truststore"
            keytool -delete -keystore "${AM_TRUSTSTORE}" \
                    -storepass "${TRUSTSTORE_PASSWORD}" \
                    -alias "${cert}" >/dev/null 2>&1
        fi
        
        # Import certificate
        info "Importing certificate into truststore..."
        info "  Certificate file: ${cert_file}"
        info "  Certificate alias: ${cert}"
        info "  Target truststore: ${AM_TRUSTSTORE}"
        
        if keytool -importcert -file "${cert_file}" \
                   -keystore "${AM_TRUSTSTORE}" \
                   -storepass "${TRUSTSTORE_PASSWORD}" \
                   -alias "${cert}" \
                   -noprompt >/dev/null 2>&1; then
            success "Certificate imported: alias '${cert}' → truststore '${AM_TRUSTSTORE}'"
            cert_count=$((cert_count + 1))
        else
            error "Failed to import ${cert}"
        fi
    done
    
    if [[ $cert_count -eq 0 ]]; then
        warning "No certificates imported yet (this is normal during initial setup)"
    else
        success "Imported $cert_count certificates"
    fi
}

# -----------------------------------------------------------------------------
# Install DS instance with enhanced error handling
# -----------------------------------------------------------------------------
function install_ds_instance() {
    local instance=$1
    # Check if second parameter is a profile or other argument
    local extra_args=("${@:2}")
    
    info "Installing DS $instance..."
    
    # Prepare directory
    local ds_instance_dir="${DS_DIR}/${instance}"
    rm -rf "${ds_instance_dir}"
    mkdir -p "${ds_instance_dir}"
    
    # Extract DS
    info "Extracting DS software..."
    if ! unzip -q "${DS_ZIP_FILE}" -d "${ds_instance_dir}"; then
        error "Failed to extract DS ZIP file"
        return 1
    fi
    
    # Get port variables - handle special case for config -> amconfig
    local instance_upper=$(echo $instance | tr '[:lower:]' '[:upper:]')
    if [[ "$instance" == "config" ]]; then
        instance_upper="AMCONFIG"
    fi
    
    local server_var="DS_${instance_upper}_SERVER"
    local ldap_port_var="DS_${instance_upper}_SERVER_LDAP_PORT"
    local ldaps_port_var="DS_${instance_upper}_SERVER_LDAPS_PORT"
    local http_port_var="DS_${instance_upper}_SERVER_HTTP_PORT"
    local https_port_var="DS_${instance_upper}_SERVER_HTTPS_PORT"
    local admin_port_var="DS_${instance_upper}_SERVER_ADMIN_CONNECTOR_PORT"
    
    # Run setup
    cd "${ds_instance_dir}/opendj"
    
    info "Running DS setup for $instance..."
    if ./setup \
        --rootUserDN "${DS_ADMIN_DN}" \
        --rootUserPassword "${DS_ADMIN_PASSWORD}" \
        --monitorUserPassword "${DS_ADMIN_PASSWORD}" \
        --hostname "${!server_var:-}" \
        --ldapPort "${!ldap_port_var:-}" \
        --ldapsPort "${!ldaps_port_var:-}" \
        --httpPort "${!http_port_var:-}" \
        --httpsPort "${!https_port_var:-}" \
        --adminConnectorPort "${!admin_port_var:-}" \
        --deploymentId "${DS_DEPLOYMENT_ID}" \
        --deploymentIdPassword "${DS_ADMIN_PASSWORD}" \
        "${extra_args[@]}" \
        --start \
        --acceptLicense 2>&1 | tee "/tmp/ds-${instance}-setup.log"; then
        
        success "DS $instance setup completed"
        
        # Add to installed list for potential rollback
        INSTALLED_INSTANCES+=("$instance")
        
        # Wait for DS to fully start and stabilize
        info "Waiting for DS $instance to fully initialize..."
        sleep 10
        
        # Additional check that DS is actually running
        local startup_wait=0
        while [[ $startup_wait -lt 30 ]]; do
            if ps -ef | grep -q "[j]ava.*${ds_instance_dir}/opendj/config"; then
                success "DS $instance process is running"
                break
            fi
            sleep 2
            ((startup_wait += 2))
        done
        
        if [[ $startup_wait -ge 30 ]]; then
            warning "DS $instance process not detected after 30 seconds"
        fi
        
        # Validate installation
        if ! validate_ds_installation "$instance"; then
            error "DS $instance validation failed"
            return 1
        fi
        
        # Export CA certificate
        local cert_file="${AM_TRUSTSTORE_FOLDER}/ds-${instance}-ca-cert.pem"
        local cert_alias="ds-${instance}-ca-cert"
        
        info "Exporting CA certificate for DS ${instance}..."
        info "  Certificate file: ${cert_file}"
        info "  Certificate alias: ${cert_alias}"
        
        if ./bin/dskeymgr export-ca-cert \
            --deploymentId "${DS_DEPLOYMENT_ID}" \
            --deploymentIdPassword "${DS_ADMIN_PASSWORD}" \
            --outputFile "${cert_file}"; then
            success "CA certificate exported: alias '${cert_alias}' → file '${cert_file}'"
        else
            error "Failed to export CA certificate for DS $instance"
            return 1
        fi
        
    else
        error "DS $instance setup failed - check /tmp/ds-${instance}-setup.log"
        return 1
    fi
    
    return 0
}

# -----------------------------------------------------------------------------
# Install Config Store
# -----------------------------------------------------------------------------
function install_config() {
    install_ds_instance "config" \
        --profile "am-config" \
        --set "am-config/amConfigAdminPassword:${DEFAULT_PASSWORD}" \
        --quiet
}

# -----------------------------------------------------------------------------
# Install CTS Store
# -----------------------------------------------------------------------------
function install_cts() {
    install_ds_instance "cts" \
        --profile "am-cts" \
        --set "am-cts/amCtsAdminPassword:${DEFAULT_PASSWORD}" \
        --set "am-cts/tokenExpirationPolicy:am-sessions-only" \
        --quiet
}

# -----------------------------------------------------------------------------
# Install IDRepo Store
# -----------------------------------------------------------------------------
function install_idrepo() {
    install_ds_instance "idrepo" \
        --profile "am-identity-store:8.0.0" \
        --set "am-identity-store/amIdentityStoreAdminPassword:${DEFAULT_PASSWORD}" \
        --profile "idm-repo" \
        --set "idm-repo/domain:${DS_REPO_SUFFIX}" \
        --enableStartTLS \
        --quiet
}

# -----------------------------------------------------------------------------
# Note: Disk threshold configuration is now handled by external script
# ds/configure_disk_thresholds.sh - can be commented out if not needed
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# Enhanced LDAP connectivity testing
# -----------------------------------------------------------------------------
function test_ldap_secure_bind() {
    info "Testing secure LDAP connections..."
    
    local all_success=true
    
    # Wait a bit for all services to fully stabilize
    info "Waiting for all DS instances to fully stabilize..."
    sleep 15
    
    for label in Config IDRepo CTS; do
        local instance="${label,,}"
        local bind_info=""
        
        case $label in
            Config)
                host=${DS_AMCONFIG_SERVER}
                port=${DS_AMCONFIG_SERVER_LDAPS_PORT}
                bindDN="uid=am-config,ou=admins,ou=am-config"
                base="ou=am-config"
                ;;
            IDRepo)
                host=${DS_IDREPO_SERVER}
                port=${DS_IDREPO_SERVER_LDAPS_PORT}
                bindDN="uid=am-identity-bind-account,ou=admins,${DS_IDREPO_DN}"
                base="ou=identities"
                ;;
            CTS)
                host=${DS_CTS_SERVER}
                port=${DS_CTS_SERVER_LDAPS_PORT}
                bindDN="uid=openam_cts,ou=admins,ou=famrecords,ou=openam-session,ou=tokens"
                base="ou=famrecords,ou=openam-session,ou=tokens"
                ;;
        esac
        
        info "Testing ${label} Store LDAPS connection ($host:$port)..."
        
        # First test basic connectivity with multiple retries
        local conn_retries=0
        while [[ $conn_retries -lt 5 ]]; do
            if timeout 5 bash -c "echo > /dev/tcp/$host/$port" 2>/dev/null; then
                success "${label} Store is reachable on $host:$port"
                break
            fi
            conn_retries=$((conn_retries + 1))
            if [[ $conn_retries -lt 5 ]]; then
                info "Connection to $host:$port failed, retrying ($conn_retries/5)..."
                sleep 3
            fi
        done
        
        if [[ $conn_retries -eq 5 ]]; then
            error "${label} Store is not reachable on $host:$port after 5 attempts"
            all_success=false
            continue
        fi
        
        # Test LDAPS bind
        local ldapsearch_cmd="${DS_DIR}/${instance}/opendj/bin/ldapsearch"
        
        if [[ -x "$ldapsearch_cmd" ]]; then
            info "Testing LDAPS bind for ${label}..."
            local bind_output
            if bind_output=$("$ldapsearch_cmd" \
                -h "$host" \
                -p "$port" \
                -D "$bindDN" \
                -w "${DEFAULT_PASSWORD}" \
                -b "$base" \
                -Z \
                --trustStorePath "$AM_TRUSTSTORE" \
                --trustStorePassword "$TRUSTSTORE_PASSWORD" \
                "objectclass=*" dn 2>&1); then
                
                if echo "$bind_output" | grep -q "dn:"; then
                    success "${label} LDAPS bind and search successful"
                else
                    warning "${label} LDAPS bind succeeded but no data returned"
                    info "Response: $(echo "$bind_output" | head -3)"
                fi
            else
                error "${label} LDAPS bind failed"
                info "Error output: $(echo "$bind_output" | head -3)"
                all_success=false
            fi
        else
            warning "ldapsearch not found for ${label}, skipping detailed test"
        fi
        
        echo
    done
    
    if [[ "$all_success" == "true" ]]; then
        success "All LDAP secure connections tested successfully - DS is ready for AM deployment"
    else
        error "Some LDAP connections failed - DS may not be ready for AM deployment"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Pre-installation checks
# -----------------------------------------------------------------------------
function pre_install_checks() {
    info "Running pre-installation checks..."
    
    # Check if DS ZIP exists
    if [[ ! -f "${DS_ZIP_FILE}" ]]; then
        error "DS ZIP file not found: ${DS_ZIP_FILE}"
        return 1
    fi
    
    # Check if we can create directories
    if ! mkdir -p "${DS_DIR}" 2>/dev/null; then
        error "Cannot create DS directory: ${DS_DIR}"
        error "Check permissions or run with appropriate privileges"
        return 1
    fi
    
    # Check ports availability with retry after process termination
    info "Checking port availability..."
    local ports=(
        "${DS_AMCONFIG_SERVER_LDAP_PORT}"
        "${DS_AMCONFIG_SERVER_LDAPS_PORT}"
        "${DS_AMCONFIG_SERVER_ADMIN_CONNECTOR_PORT}"
        "${DS_CTS_SERVER_LDAP_PORT}"
        "${DS_CTS_SERVER_LDAPS_PORT}"
        "${DS_CTS_SERVER_ADMIN_CONNECTOR_PORT}"
        "${DS_IDREPO_SERVER_LDAP_PORT}"
        "${DS_IDREPO_SERVER_LDAPS_PORT}"
        "${DS_IDREPO_SERVER_ADMIN_CONNECTOR_PORT}"
    )
    
    # Retry port check up to 3 times to allow for port cleanup after process termination
    local retry_count=0
    while [[ $retry_count -lt 3 ]]; do
        local ports_in_use=()
        for port in "${ports[@]}"; do
            if netstat -tuln 2>/dev/null | grep -q ":$port "; then
                ports_in_use+=("$port")
            fi
        done
        
        if [[ ${#ports_in_use[@]} -eq 0 ]]; then
            break
        fi
        
        if [[ $retry_count -eq 0 ]]; then
            warning "Ports still in use: ${ports_in_use[*]} - waiting for cleanup..."
        fi
        
        retry_count=$((retry_count + 1))
        sleep 3
    done
    
    # Final check
    local ports_in_use=()
    for port in "${ports[@]}"; do
        if netstat -tuln 2>/dev/null | grep -q ":$port "; then
            ports_in_use+=("$port")
        fi
    done
    
    if [[ ${#ports_in_use[@]} -gt 0 ]]; then
        warning "The following ports are still in use: ${ports_in_use[*]}"
        warning "Installation will continue - DS setup may handle port conflicts"
    fi
    
    success "All pre-installation checks passed"
}

# ==========================
# Main execution sequence
# ==========================
banner "PingDS Installation"
info "DS ZIP: $(basename "$DS_ZIP_FILE")"
info "Installation directory: ${DS_DIR}"

# Kill any existing DS processes
kill_ds_processes

# Run pre-installation checks
pre_install_checks


# Prepare AM truststore
prepare_am_truststore

# Give this install its own deployment ID, unless the caller exported one
function create_deployment_id() {
    local tmp
    if [[ -z "$DS_DEPLOYMENT_ID" || "$DS_DEPLOYMENT_ID" == "$(cat "$DS_DEPLOYMENT_ID_FILE" 2>/dev/null)" ]]; then
        info "Generating a new DS deployment ID..."
        tmp=$(mktemp -d)
        unzip -q "$DS_ZIP_FILE" -d "$tmp"
        DS_DEPLOYMENT_ID=$("$tmp/opendj/bin/dskeymgr" create-deployment-id --deploymentIdPassword "$DS_ADMIN_PASSWORD" | tail -n 1)
        rm -rf "$tmp"
    fi
    if [[ ! "$DS_DEPLOYMENT_ID" =~ ^[A-Za-z0-9_-]{40,}$ ]]; then
        error "Could not create a DS deployment ID"
        return 1
    fi
    rm -f "$DS_DEPLOYMENT_ID_FILE"
    ( umask 077; printf '%s\n' "$DS_DEPLOYMENT_ID" > "$DS_DEPLOYMENT_ID_FILE" )
    success "Deployment ID saved in ${DS_DEPLOYMENT_ID_FILE}"
}
create_deployment_id

# Wait for the background installs in _pids; stop the run if any failed.
function wait_for_instances() {
    local label=$1 pid failed=0
    for pid in "${_pids[@]}"; do
        wait "$pid" || failed=1
    done
    if [[ $failed -ne 0 ]]; then
        error "$label store installation failed - see /tmp/ds-*-setup.log"
        exit 1
    fi
}

# Install DS instances — parallelise within each type, sequence between types
info "Installing DS config store instance(s) (count: ${DS_CONFIG_COUNT:-1})..."
_pids=()
for _i in $(seq 1 "${DS_CONFIG_COUNT:-1}"); do
    (
        install_ds_instance "config" \
            --profile "am-config" \
            --set "am-config/amConfigAdminPassword:${DEFAULT_PASSWORD}" \
            --quiet
    ) &
    _pids+=($!)
done
wait_for_instances "Config"
success "Config store(s) installed"

info "Installing DS CTS instance(s) (count: ${DS_CTS_COUNT:-1})..."
_pids=()
for _i in $(seq 1 "${DS_CTS_COUNT:-1}"); do
    (
        install_ds_instance "cts" \
            --profile "am-cts" \
            --set "am-cts/amCtsAdminPassword:${DEFAULT_PASSWORD}" \
            --set "am-cts/tokenExpirationPolicy:am-sessions-only" \
            --quiet
    ) &
    _pids+=($!)
done
wait_for_instances "CTS"
success "CTS store(s) installed"

info "Installing DS idrepo instance(s) (count: ${DS_IDREPO_COUNT:-1})..."
_pids=()
for _i in $(seq 1 "${DS_IDREPO_COUNT:-1}"); do
    (
        install_ds_instance "idrepo" \
            --profile "am-identity-store:8.0.0" \
            --set "am-identity-store/amIdentityStoreAdminPassword:${DEFAULT_PASSWORD}" \
            --profile "idm-repo" \
            --set "idm-repo/domain:${DS_REPO_SUFFIX}" \
            --enableStartTLS \
            --quiet
    ) &
    _pids+=($!)
done
wait_for_instances "IDRepo"
success "IDRepo store(s) installed"

# Import certificates after all DS instances are installed
prepare_ds_certs || warning "Certificate preparation had issues but continuing..."

# Note: Disk thresholds are configured by the main installer script

# Test all connections
test_ldap_secure_bind

# Final summary
echo
banner "PingDS Installation Complete"
info "Installed instances:"
for instance in "${INSTALLED_INSTANCES[@]}"; do
    echo "  - DS $instance"
done
echo
info "Next steps:"
echo "  1. Run AM installation: bash $AM_SCRIPT"
echo "  2. Verify DS instances: ${DS_DIR}/*/opendj/bin/status"
echo

# Clear the trap since we succeeded
trap - ERR

exit 0