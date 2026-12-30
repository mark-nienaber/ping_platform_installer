#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: paz.sh
# Description: PingAuthorize Server and Policy Editor installation script
#              Integrated with platform installer via platformconfig.env
################################################################################

# -----------------------------------------------------------------------------
# Load central configuration
# -----------------------------------------------------------------------------

# Work from the project directory, wherever this was started from
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Load environment variables
source ./platformconfig.env

# Short aliases for PAZ variables from platformconfig.env
SOFTWARE_DIR="${PAZ_SOFTWARE_DIR}"
LICENSE_FILE="${PAZ_LICENSE_FILE}"
ROOT_USER_DN="${PAZ_ROOT_USER_DN}"
ROOT_USER_PASSWORD="${PAZ_ROOT_USER_PASSWORD}"
DECISION_POINT_SHARED_SECRET="${PAZ_DECISION_POINT_SHARED_SECRET}"
SIDEBAND_SHARED_SECRET="${PAZ_SIDEBAND_SECRET}"
SIDEBAND_HEADER_NAME="${PAZ_SIDEBAND_HEADER_NAME:-CLIENT-TOKEN}"

# Load shared logging library
_LIB_DIR="${PWD}/lib"
if [[ -f "${_LIB_DIR}/logging.sh" ]]; then
    source "${_LIB_DIR}/logging.sh"
else
    info()    { echo "[INFO]  $*"; }
    success() { echo "[OK]    $*"; }
    warning() { echo "[WARN]  $*"; }
    error()   { echo "[ERROR] $*"; }
fi

# -----------------------------------------------------------------------------
# Dynamic file detection
# -----------------------------------------------------------------------------
function detect_software_files() {
    info "Detecting software files in ${SOFTWARE_DIR}..."

    # Detect PingAuthorize Server ZIP
    PAZ_ZIP=$(find "${SOFTWARE_DIR}" -name "PingAuthorize-*.zip" -type f ! -name "*PAP*" | sort -V | tail -n 1)
    if [[ -z "$PAZ_ZIP" || ! -f "$PAZ_ZIP" ]]; then
        error "No PingAuthorize Server ZIP found in ${SOFTWARE_DIR}"
        error "Expected: PingAuthorize-<version>.zip"
        return 1
    fi
    info "Found PingAuthorize Server: $(basename "$PAZ_ZIP")"

    # Detect PingAuthorize Policy Editor ZIP
    PAP_ZIP=$(find "${SOFTWARE_DIR}" -name "PingAuthorize-PAP*.zip" -type f | sort -V | tail -n 1)
    if [[ -z "$PAP_ZIP" || ! -f "$PAP_ZIP" ]]; then
        error "No PingAuthorize Policy Editor ZIP found in ${SOFTWARE_DIR}"
        error "Expected: PingAuthorize-PAP-<version>.zip"
        return 1
    fi
    info "Found Policy Editor: $(basename "$PAP_ZIP")"

    # Check license file
    if [[ ! -f "$LICENSE_FILE" ]]; then
        error "No license (.lic) found in ${SOFTWARE_DIR}"
        return 1
    fi
    local expiry
    expiry=$(paz_license_expiry "$LICENSE_FILE")
    if [[ -n "$expiry" && ! "$expiry" > "$(date +%F)" ]]; then
        error "The license ${LICENSE_FILE} expired on ${expiry}. Put a new one in ${SOFTWARE_DIR}"
        return 1
    fi
    info "Found license file: $(basename "$LICENSE_FILE") (valid until ${expiry:-unknown})"

    success "All software files detected"
}

# -----------------------------------------------------------------------------
# Pre-installation validation
# -----------------------------------------------------------------------------
function validate_prerequisites() {
    info "Validating prerequisites..."

    # Check Java
    if ! command -v java &>/dev/null; then
        error "Java not found. Please install Java 11 or higher."
        return 1
    fi

    local java_version=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1)
    if [[ "$java_version" -lt 11 ]]; then
        error "Java 11 or higher required (found: Java $java_version)"
        return 1
    fi
    info "Java version: $java_version"

    # Check if ports are available
    local ports=("$PAZ_HTTPS_PORT" "$PAZ_LDAP_PORT" "$PAZ_LDAPS_PORT" "$PAP_PORT" "$PAP_ADMIN_PORT")
    local ports_in_use=()

    for port in "${ports[@]}"; do
        if netstat -tuln 2>/dev/null | grep -q ":$port " || \
           lsof -i ":$port" &>/dev/null; then
            ports_in_use+=("$port")
        fi
    done

    if [[ ${#ports_in_use[@]} -gt 0 ]]; then
        warning "The following ports are in use: ${ports_in_use[*]}"
        warning "Installation will continue but may fail if ports conflict"
    fi

    # Check disk space
    local available_space=$(df -k "$BASE_INSTALL_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || echo "0")
    if [[ "$available_space" -lt 2097152 ]]; then  # 2GB in KB
        warning "Less than 2GB available in $BASE_INSTALL_DIR"
    fi

    # Verify PAZ hostnames in /etc/hosts
    for hostname in "$PAZ_HOSTNAME" "$PAP_HOSTNAME"; do
        if ! getent hosts "$hostname" &>/dev/null && ! grep -q "$hostname" /etc/hosts 2>/dev/null; then
            warning "Hostname $hostname is not resolvable. Adding to /etc/hosts..."
            echo "127.0.0.1 $hostname" | sudo tee -a /etc/hosts >/dev/null
        fi
    done

    success "Prerequisites validated"
}

# -----------------------------------------------------------------------------
# Stop running processes
# -----------------------------------------------------------------------------
function stop_paz_processes() {
    info "Stopping any running PingAuthorize processes..."

    # Stop PingAuthorize Server
    if [[ -x "${PAZ_DIR}/bin/stop-server" ]]; then
        info "Stopping PingAuthorize Server..."
        "${PAZ_DIR}/bin/stop-server" --quiet 2>/dev/null || true
        sleep 2
    fi

    # Stop Policy Editor
    if [[ -x "${PAP_DIR}/bin/stop-server" ]]; then
        info "Stopping Policy Editor..."
        "${PAP_DIR}/bin/stop-server" --quiet 2>/dev/null || true
        sleep 2
    fi

    # Kill any remaining processes
    local paz_pids=$(pgrep -f "pingauthorize|PingAuthorize" 2>/dev/null || true)
    if [[ -n "$paz_pids" ]]; then
        warning "Found running processes: $paz_pids - terminating..."
        for pid in $paz_pids; do
            kill -TERM "$pid" 2>/dev/null || true
        done
        sleep 3

        # Force kill if still running
        paz_pids=$(pgrep -f "pingauthorize|PingAuthorize" 2>/dev/null || true)
        if [[ -n "$paz_pids" ]]; then
            for pid in $paz_pids; do
                kill -9 "$pid" 2>/dev/null || true
            done
        fi
    fi

    success "Processes stopped"
}

# -----------------------------------------------------------------------------
# Clean previous installation
# -----------------------------------------------------------------------------
function clean_installation() {
    info "Cleaning previous installation..."

    stop_paz_processes

    if [[ -d "$PAZ_DIR" ]]; then
        info "Removing PingAuthorize Server directory: $PAZ_DIR"
        rm -rf "$PAZ_DIR"
    fi

    if [[ -d "$PAP_DIR" ]]; then
        info "Removing Policy Editor directory: $PAP_DIR"
        rm -rf "$PAP_DIR"
    fi

    success "Previous installation cleaned"
}

# -----------------------------------------------------------------------------
# Install PingAuthorize Server (PAS)
# -----------------------------------------------------------------------------
function install_pingauthorize_server() {
    info "Installing PingAuthorize Server..."

    # Create installation directory. The marker stays if this install fails, so
    # that the next bin/install_platform8.sh --with-paz tries again.
    mkdir -p "$PAZ_DIR"
    touch "${PAZ_DIR}/.incomplete"

    # Extract software
    info "Extracting PingAuthorize Server..."
    if ! unzip -q "$PAZ_ZIP" -d "$PAZ_DIR"; then
        error "Failed to extract PingAuthorize Server"
        return 1
    fi

    # Find the extracted directory and move contents up if needed
    local extracted_dir=$(find "$PAZ_DIR" -maxdepth 1 -type d -name "PingAuthorize*" | head -n 1)
    if [[ -n "$extracted_dir" && "$extracted_dir" != "$PAZ_DIR" ]]; then
        mv "$extracted_dir"/* "$PAZ_DIR"/ 2>/dev/null || true
        mv "$extracted_dir"/.* "$PAZ_DIR"/ 2>/dev/null || true
        rmdir "$extracted_dir" 2>/dev/null || true
    fi

    # Verify extraction
    if [[ ! -f "${PAZ_DIR}/setup" ]]; then
        error "PingAuthorize Server extraction incomplete - setup not found"
        return 1
    fi

    # Make scripts executable
    chmod +x "${PAZ_DIR}/setup" "${PAZ_DIR}/bin/"* 2>/dev/null || true

    # Create password file
    local password_file="/tmp/paz-root-password.txt"
    echo -n "$ROOT_USER_PASSWORD" > "$password_file"
    chmod 600 "$password_file"

    # Generate self-signed cert with proper SAN for PAZ hostname
    info "Generating self-signed certificate with SAN for ${PAZ_HOSTNAME}..."
    local paz_key_file="/tmp/paz-server-key.pem"
    local paz_cert_file="/tmp/paz-server-cert.pem"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$paz_key_file" \
        -out "$paz_cert_file" \
        -days 365 \
        -subj "/CN=${PAZ_HOSTNAME}" \
        -addext "subjectAltName=DNS:${PAZ_HOSTNAME},DNS:localhost,IP:127.0.0.1" 2>/dev/null
    if [[ ! -s "$paz_cert_file" ]] || [[ ! -s "$paz_key_file" ]]; then
        error "Failed to generate PAZ server certificate"
        rm -f "$password_file" "$paz_key_file" "$paz_cert_file"
        return 1
    fi
    success "PAZ server certificate generated (SAN: ${PAZ_HOSTNAME})"

    # Run setup with generated cert
    info "Running PingAuthorize Server setup..."
    cd "$PAZ_DIR"

    if ./setup \
        --cli \
        --no-prompt \
        --acceptLicense \
        --licenseKeyFile "$LICENSE_FILE" \
        --rootUserDN "$ROOT_USER_DN" \
        --rootUserPasswordFile "$password_file" \
        --ldapPort "$PAZ_LDAP_PORT" \
        --ldapsPort "$PAZ_LDAPS_PORT" \
        --httpsPort "$PAZ_HTTPS_PORT" \
        --certificateChainPEMFile "$paz_cert_file" \
        --certificatePrivateKeyPEMFile "$paz_key_file" \
        --instanceName "pingauthorize1" \
        --location "Local" \
        --allowWeakRootUserPassword 2>&1 | tee /tmp/paz-setup.log; then
        success "PingAuthorize Server setup completed"
    else
        error "PingAuthorize Server setup failed - check /tmp/paz-setup.log"
        rm -f "$password_file" "$paz_key_file" "$paz_cert_file"
        return 1
    fi

    rm -f "$password_file" "$paz_key_file" "$paz_cert_file"

    # Check if server is already running (setup may have started it)
    if pgrep -f "pingauthorize.*${PAZ_DIR}" &>/dev/null || \
       netstat -tuln 2>/dev/null | grep -q ":${PAZ_HTTPS_PORT} "; then
        info "PingAuthorize Server is already running (started by setup)"
    else
        # Start the server
        info "Starting PingAuthorize Server..."
        if "${PAZ_DIR}/bin/start-server"; then
            success "PingAuthorize Server started"
        else
            error "Failed to start PingAuthorize Server"
            return 1
        fi
    fi

    # Wait for server to be ready
    info "Waiting for server to initialize..."
    sleep 10

    # Verify server is running
    if "${PAZ_DIR}/bin/status" --bindDN "$ROOT_USER_DN" \
        --bindPassword "$ROOT_USER_PASSWORD" \
        --trustAll --no-prompt 2>&1 | grep -q -i "started\|running"; then
        success "PingAuthorize Server is running"
    else
        warning "Server status check returned unexpected result"
    fi
}

# -----------------------------------------------------------------------------
# Install PingAuthorize Policy Editor (PAP)
# -----------------------------------------------------------------------------
function install_policy_editor() {
    info "Installing PingAuthorize Policy Editor..."

    # Create installation directory
    mkdir -p "$PAP_DIR"

    # Extract software
    info "Extracting Policy Editor..."
    if ! unzip -q "$PAP_ZIP" -d "$PAP_DIR"; then
        error "Failed to extract Policy Editor"
        return 1
    fi

    # Find the extracted directory and move contents up if needed
    local extracted_dir=$(find "$PAP_DIR" -maxdepth 1 -type d -name "PingAuthorize-PAP*" | head -n 1)
    if [[ -n "$extracted_dir" && "$extracted_dir" != "$PAP_DIR" ]]; then
        mv "$extracted_dir"/* "$PAP_DIR"/ 2>/dev/null || true
        mv "$extracted_dir"/.* "$PAP_DIR"/ 2>/dev/null || true
        rmdir "$extracted_dir" 2>/dev/null || true
    fi

    # Verify extraction
    if [[ ! -f "${PAP_DIR}/bin/setup" ]]; then
        error "Policy Editor extraction incomplete - bin/setup not found"
        return 1
    fi

    # Make scripts executable
    chmod +x "${PAP_DIR}/bin/"* 2>/dev/null || true

    # Run setup in demo mode (no external DB needed)
    info "Running Policy Editor setup in demo mode..."
    cd "$PAP_DIR"

    if ./bin/setup demo \
        --adminUsername "$PAP_ADMIN_USERNAME" \
        --generateSelfSignedCertificate \
        --decisionPointSharedSecret "$DECISION_POINT_SHARED_SECRET" \
        --hostname "$PAP_HOSTNAME" \
        --port "$PAP_PORT" \
        --adminPort "$PAP_ADMIN_PORT" \
        --licenseKeyFile "$LICENSE_FILE" 2>&1 | tee /tmp/pap-setup.log; then
        success "Policy Editor setup completed"
    else
        error "Policy Editor setup failed - check /tmp/pap-setup.log"
        return 1
    fi

    # Check if Policy Editor is already running (setup may have started it)
    if pgrep -f "pingauthorize.*${PAP_DIR}" &>/dev/null || \
       netstat -tuln 2>/dev/null | grep -q ":${PAP_PORT} "; then
        info "Policy Editor is already running (started by setup)"
    else
        # Start the Policy Editor
        info "Starting Policy Editor..."
        if "${PAP_DIR}/bin/start-server"; then
            success "Policy Editor started"
        else
            error "Failed to start Policy Editor"
            return 1
        fi
    fi

    # Wait for server to be ready
    info "Waiting for Policy Editor to initialize..."
    sleep 10

    # Check if port is listening
    local max_wait=30
    local count=0
    while [[ $count -lt $max_wait ]]; do
        if netstat -tuln 2>/dev/null | grep -q ":${PAP_PORT} " || \
           lsof -i ":${PAP_PORT}" &>/dev/null 2>&1; then
            success "Policy Editor is listening on port $PAP_PORT"
            break
        fi
        sleep 1
        ((count++))
    done

    if [[ $count -eq $max_wait ]]; then
        warning "Policy Editor may not be fully started yet"
    fi
}

# -----------------------------------------------------------------------------
# Export PAZ cert and import into IG's JVM cacerts
# -----------------------------------------------------------------------------
function export_paz_cert_to_ig_truststore() {
    info "Exporting PAZ self-signed certificate and importing into IG JVM truststore..."

    # Export the PAZ self-signed cert via openssl
    local paz_cert_file="/tmp/paz-server-cert.pem"
    info "Extracting certificate from ${PAZ_HOSTNAME}:${PAZ_HTTPS_PORT}..."
    if ! openssl s_client -connect "${PAZ_HOSTNAME}:${PAZ_HTTPS_PORT}" < /dev/null 2>/dev/null \
        | openssl x509 > "$paz_cert_file" 2>/dev/null; then
        error "Failed to extract PAZ certificate"
        return 1
    fi

    # Verify we got a valid cert
    if [[ ! -s "$paz_cert_file" ]]; then
        error "PAZ certificate file is empty - is PAZ running on ${PAZ_HOSTNAME}:${PAZ_HTTPS_PORT}?"
        rm -f "$paz_cert_file"
        return 1
    fi

    info "PAZ certificate extracted:"
    openssl x509 -in "$paz_cert_file" -noout -subject -issuer -dates 2>/dev/null | sed 's/^/  /'

    # Find the JVM cacerts used by IG
    local java_bin
    java_bin=$(readlink -f "$(which java)")
    local java_home="${java_bin%/bin/java}"
    local jvm_cacerts="${java_home}/lib/security/cacerts"

    if [[ ! -f "$jvm_cacerts" ]]; then
        error "JVM cacerts not found at: $jvm_cacerts"
        rm -f "$paz_cert_file"
        return 1
    fi
    info "JVM cacerts: $jvm_cacerts"

    # Remove existing PAZ cert alias if present (use sudo for system cacerts)
    sudo keytool -delete -cacerts \
        -storepass changeit \
        -alias "paz-server-cert" 2>/dev/null || true

    # Import the PAZ cert (use sudo and -cacerts for system cacerts)
    if sudo keytool -importcert -cacerts \
        -storepass changeit \
        -alias "paz-server-cert" \
        -file "$paz_cert_file" \
        -noprompt 2>&1; then
        success "PAZ certificate imported into JVM cacerts (alias: paz-server-cert)"
    else
        error "Failed to import PAZ certificate into JVM cacerts"
        rm -f "$paz_cert_file"
        return 1
    fi

    # Verify import
    if keytool -list -cacerts -storepass changeit -alias "paz-server-cert" >/dev/null 2>&1; then
        success "PAZ certificate verified in JVM cacerts"
    else
        error "PAZ certificate not found in cacerts after import"
    fi

    rm -f "$paz_cert_file"
}


# -----------------------------------------------------------------------------
# Configure PAS to use PAP (requires both to be running)
# -----------------------------------------------------------------------------
function configure_pas_to_use_pap() {
    info "Configuring PingAuthorize Server to use Policy Editor..."

    # This uses dsconfig to create a Policy External Server
    # and configure the server to use external PDP mode

    cd "$PAZ_DIR"

    # Enable the Blind Trust trust manager provider
    info "Enabling Blind Trust trust manager provider..."
    if ./bin/dsconfig set-trust-manager-provider-prop \
        --provider-name "Blind Trust" \
        --set enabled:true \
        --bindDN "$ROOT_USER_DN" \
        --bindPassword "$ROOT_USER_PASSWORD" \
        --trustAll \
        --no-prompt 2>&1; then
        success "Blind Trust trust manager provider enabled"
    else
        warning "Failed to enable Blind Trust (may already be enabled)"
    fi

    # Create Policy External Server pointing to PAP
    info "Creating Policy External Server configuration..."
    local external_server_created=false
    if ./bin/dsconfig create-external-server \
        --server-name "PolicyEditor" \
        --type policy \
        --set "base-url:https://${PAP_HOSTNAME}:${PAP_PORT}" \
        --set "shared-secret:${DECISION_POINT_SHARED_SECRET}" \
        --set "branch:Default Policies" \
        --set "hostname-verification-method:allow-all" \
        --set "trust-manager-provider:Blind Trust" \
        --bindDN "$ROOT_USER_DN" \
        --bindPassword "$ROOT_USER_PASSWORD" \
        --trustAll \
        --no-prompt 2>&1; then
        success "Policy External Server created"
        external_server_created=true
    else
        # Check if it already exists
        if ./bin/dsconfig list-external-servers \
            --bindDN "$ROOT_USER_DN" \
            --bindPassword "$ROOT_USER_PASSWORD" \
            --trustAll \
            --no-prompt 2>&1 | grep -q "PolicyEditor"; then
            info "Policy External Server 'PolicyEditor' already exists"
            external_server_created=true
        else
            error "Failed to create Policy External Server"
        fi
    fi

    # Configure Policy Decision Service to use external PDP mode (only if external server exists)
    if [[ "$external_server_created" == "true" ]]; then
        info "Configuring Policy Decision Service..."
        if ./bin/dsconfig set-policy-decision-service-prop \
            --set pdp-mode:external \
            --set "policy-server:PolicyEditor" \
            --set trust-framework-version:v2 \
            --bindDN "$ROOT_USER_DN" \
            --bindPassword "$ROOT_USER_PASSWORD" \
            --trustAll \
            --no-prompt 2>&1; then
            success "Policy Decision Service configured"
        else
            warning "Policy Decision Service configuration may have failed"
        fi
    else
        error "Skipping Policy Decision Service configuration - external server not available"
    fi
}

# -----------------------------------------------------------------------------
# Configure the Sideband API for native PingGateway integration
# -----------------------------------------------------------------------------
# PingGateway 2026.3 introduced the native PingAuthorizeFilter which talks to
# the PingAuthorize Sideband API (/sideband/request). This function:
#   1. Creates the sideband shared secret 'pg-sideband' with value $SIDEBAND_SHARED_SECRET
#   2. Sets request-context-method=state on the Sideband API HTTP Servlet Extension
#   3. Attaches 'pg-sideband' to the extension's shared-secrets list (additive)
# The matching base64-encoded value is installed into ~/.openig/bin/env.sh by
# ig/ig8.sh (via the {{PAZ_SIDEBAND_SECRET_B64}} placeholder).
function configure_sideband_api() {
    info "Configuring PingAuthorize Sideband API for native PingGateway integration..."
    cd "$PAZ_DIR"

    # 1. Create the sideband shared secret used by PingGateway
    if ./bin/dsconfig create-sideband-api-shared-secret \
        --secret-name "pg-sideband" \
        --set "shared-secret:${SIDEBAND_SHARED_SECRET}" \
        --bindDN "$ROOT_USER_DN" \
        --bindPassword "$ROOT_USER_PASSWORD" \
        --trustAll \
        --no-prompt 2>&1; then
        success "Sideband shared secret 'pg-sideband' created"
    else
        if ./bin/dsconfig list-sideband-api-shared-secrets \
            --bindDN "$ROOT_USER_DN" \
            --bindPassword "$ROOT_USER_PASSWORD" \
            --trustAll --no-prompt 2>&1 | grep -q "pg-sideband"; then
            info "Sideband shared secret 'pg-sideband' already exists"
        else
            error "Failed to create sideband shared secret 'pg-sideband'"
            return 1
        fi
    fi

    # 2. Configure the Sideband API HTTP Servlet Extension
    #    - request-context-method=state enables stateful context across inbound/outbound
    #    - shared-secret-header-name is driven by PAZ_SIDEBAND_HEADER_NAME in
    #      platformconfig.env. PingAuthorize's true default is CLIENT-TOKEN; many
    #      deployments customise this (PDG-TOKEN, x-shared-secret, etc.) and the
    #      value MUST match PingGateway's sharedSecretHeaderName on the filter.
    #    - shared-secrets += pg-sideband (additive, preserves any existing entries)
    if ./bin/dsconfig set-http-servlet-extension-prop \
        --extension-name "Sideband API" \
        --set request-context-method:state \
        --set "shared-secret-header-name:${SIDEBAND_HEADER_NAME}" \
        --add "shared-secrets:pg-sideband" \
        --bindDN "$ROOT_USER_DN" \
        --bindPassword "$ROOT_USER_PASSWORD" \
        --trustAll \
        --no-prompt 2>&1; then
        success "Sideband API extension configured (header=${SIDEBAND_HEADER_NAME}, request-context-method=state, pg-sideband attached)"
    else
        warning "Sideband API extension configuration may have already been applied"
    fi
}

# -----------------------------------------------------------------------------
# Display summary
# -----------------------------------------------------------------------------
function show_summary() {
    echo
    banner "PingAuthorize Installation Complete"
    echo
    info "PingAuthorize Server (PAS):"
    echo "  Console:    https://${PAZ_HOSTNAME}:${PAZ_HTTPS_PORT}/console/"
    echo "  LDAP:       ldap://${PAZ_HOSTNAME}:${PAZ_LDAP_PORT}"
    echo "  LDAPS:      ldaps://${PAZ_HOSTNAME}:${PAZ_LDAPS_PORT}"
    echo "  Directory:  ${PAZ_DIR}"
    echo "  Root DN:    ${ROOT_USER_DN}"
    echo
    info "PingAuthorize Policy Editor (PAP):"
    echo "  URL:        https://${PAP_HOSTNAME}:${PAP_PORT}"
    echo "  Admin:      https://${PAP_HOSTNAME}:${PAP_ADMIN_PORT}"
    echo "  Directory:  ${PAP_DIR}"
    echo "  Username:   ${PAP_ADMIN_USERNAME}"
    echo "  Password:   ${PAP_ADMIN_PASSWORD}"
    echo
    info "Shared Secret for Decision Point: ${DECISION_POINT_SHARED_SECRET}"
    echo
    info "Management Commands:"
    echo "  Start PAS:  ${PAZ_DIR}/bin/start-server"
    echo "  Stop PAS:   ${PAZ_DIR}/bin/stop-server"
    echo "  PAS Status: ${PAZ_DIR}/bin/status"
    echo "  Start PAP:  ${PAP_DIR}/bin/start-server"
    echo "  Stop PAP:   ${PAP_DIR}/bin/stop-server"
    echo
    warning "IMPORTANT: Add hostnames to /etc/hosts:"
    echo "  127.0.0.1 ${PAZ_HOSTNAME} ${PAP_HOSTNAME}"
    echo
    info "Next Steps:"
    echo "  1. Add hostnames to /etc/hosts if not already done"
    echo "  2. Access Policy Editor at https://${PAP_HOSTNAME}:${PAP_PORT}"
    echo "  3. Create policies in the Policy Editor"
    echo "  4. Deploy policies to PingAuthorize Server"
    echo
}

# -----------------------------------------------------------------------------
# Main execution
# -----------------------------------------------------------------------------
function main() {
    banner "PingAuthorize Installation"
    info "Installation time: $(date)"

    # Change to project directory
    cd "$SCRIPT_DIR"

    # Detect software files
    detect_software_files

    # Validate prerequisites
    validate_prerequisites

    # Clean previous installation
    clean_installation

    # Install PingAuthorize Server
    install_pingauthorize_server

    # Export PAZ cert into IG's JVM truststore
    export_paz_cert_to_ig_truststore

    # Install Policy Editor
    install_policy_editor

    # Configure PAS to use PAP
    configure_pas_to_use_pap

    # Configure the Sideband API for native PingGateway integration
    configure_sideband_api

    rm -f "${PAZ_DIR}/.incomplete"

    # PingGateway reads trusted certificates only when it starts
    cd "$SCRIPT_DIR"
    if [[ -d "$IG_DIR" ]]; then
        bash bin/platform8-control.sh restart gateway || warning "Restart PingGateway so that it trusts PingAuthorize"
    fi

    # Show summary
    show_summary
}

# Execute main function
main "$@"
