#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: am8-improved.sh
# Description: Enhanced AM installation with DS-based configuration including
#              validation, error handling, and proper service management
################################################################################

# Load environment variables
source ./platformconfig.env

# -----------------------------------------------------------------------------
# Enhanced logging functions with timestamps
# -----------------------------------------------------------------------------
function info()    { echo -e "[$(date '+%H:%M:%S')] \033[1;34m[INFO]\033[0m  $*"; }
function success() { echo -e "[$(date '+%H:%M:%S')] \033[1;32m[✔]\033[0m     $*"; }
function warning() { echo -e "[$(date '+%H:%M:%S')] \033[1;33m[⚠]\033[0m     $*"; }
function error()   { echo -e "[$(date '+%H:%M:%S')] \033[1;31m[✖]\033[0m     $*"; }

# ==========================
# Dynamic file detection
# ==========================
AM_WAR=$(find "${AM_SOFTWARE_DIR}" -name "AM*.war" -type f | head -n 1)
if [[ -z "$AM_WAR" || ! -f "$AM_WAR" ]]; then
    error "No AM*.war file found in ${AM_SOFTWARE_DIR}"
    exit 1
fi
info "Using AM WAR file: $AM_WAR"

AMSTER_ZIP=$(find "${AMSTER_SOFTWARE_DIR}" -name "Amster-*.zip" -type f | head -n 1)
if [[ -z "$AMSTER_ZIP" || ! -f "$AMSTER_ZIP" ]]; then
    error "No Amster-*.zip file found in ${AMSTER_SOFTWARE_DIR}"
    exit 1
fi
info "Using Amster ZIP file: $AMSTER_ZIP"

# Track installation state
INSTALLED_COMPONENTS=()
AMSTER_OUTPUT_LOG="/tmp/amster-output-$$.log"

# -----------------------------------------------------------------------------
# Cleanup function for rollback
# -----------------------------------------------------------------------------
function cleanup_on_failure() {
    error "Installation failed. Rolling back changes..."
    
    # Stop any running services
    stop_tomcat || true
    
    # Remove installed components
    for component in "${INSTALLED_COMPONENTS[@]}"; do
        case $component in
            "AM_WAR")
                info "Removing AM WAR deployment..."
                rm -rf "${TOMCAT_WEBAPPS_DIR}/am*" || true
                ;;
            "AMSTER")
                info "Removing Amster installation..."
                rm -rf "${AMSTER_DIR}" || true
                ;;
        esac
    done
    
    # Clean up temp files
    rm -f "$AMSTER_OUTPUT_LOG"
    
    error "Rollback completed. Please check the errors and try again."
}

# Set trap for cleanup
trap cleanup_on_failure ERR

# -----------------------------------------------------------------------------
# Helper function to ensure JAVA_HOME is set for Amster operations
# -----------------------------------------------------------------------------
function ensure_java_home() {
    if [[ -z "${JAVA_HOME:-}" ]]; then
        info "JAVA_HOME not set, detecting Java installation..."
        if command -v java >/dev/null 2>&1; then
            export JAVA_HOME=$(dirname $(dirname $(readlink -f $(which java))))
            info "JAVA_HOME set to: $JAVA_HOME"
        else
            error "Java not found. Please install Java 21 first."
            return 1
        fi
    fi
    
    # Verify JAVA_HOME is valid
    if [[ ! -f "$JAVA_HOME/bin/java" ]]; then
        error "Invalid JAVA_HOME: $JAVA_HOME"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Validate prerequisites for AM installation
# -----------------------------------------------------------------------------
function validate_prerequisites() {
    info "Validating prerequisites for DS-based AM installation..."
    
    # Check AM WAR file
    if [[ ! -f "$AM_WAR" ]]; then
        error "AM WAR file not found: $AM_WAR"
        return 1
    fi
    
    # Validate WAR file
    if ! unzip -t "$AM_WAR" >/dev/null 2>&1; then
        error "AM WAR file is corrupted"
        return 1
    fi
    
    # Check Amster ZIP
    if [[ ! -f "$AMSTER_ZIP" ]]; then
        error "Amster ZIP not found: $AMSTER_ZIP"
        return 1
    fi
    
    # Check AM environment file
    if [[ ! -f "$AM_ENV_FILE" ]]; then
        error "AM environment file not found: $AM_ENV_FILE"
        return 1
    fi
    
    # Check Amster keys directory
    if [[ ! -d "${SCRIPT_DIR}/misc/keys" ]]; then
        error "Amster keys directory not found: ${SCRIPT_DIR}/misc/keys"
        return 1
    fi
    
    # Check Tomcat installation
    if [[ ! -d "$TOMCAT_DIR" ]]; then
        error "Tomcat directory not found: $TOMCAT_DIR"
        return 1
    fi
    
    # Check Java version
    local java_version=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | awk -F. '{print $1}')
    if [[ "$java_version" -lt 11 ]]; then
        error "Java 11 or higher required (found: $java_version)"
        return 1
    fi
    
    # Check if port is available
    if netstat -tuln 2>/dev/null | grep -q ":${TOMCAT_HTTP_PORT} "; then
        warning "Port ${TOMCAT_HTTP_PORT} is already in use"
        info "Will attempt to stop existing Tomcat instance"
    fi
    
    success "All prerequisites validated"
}

# -----------------------------------------------------------------------------
# Deploy AM environment file
# -----------------------------------------------------------------------------
function deploy_am_envfile() {
    info "Deploying AM environment configuration..."
    
    if [[ ! -f "$AM_ENV_FILE" ]]; then
        error "AM environment file not found: $AM_ENV_FILE"
        return 1
    fi
    
    info "Copying AM setenv.sh to Tomcat with variable substitution..."
    # Substitute template variables with actual values
    if sed -e "s|{{AM_TRUSTSTORE}}|${AM_TRUSTSTORE}|g" \
           -e "s|{{TRUSTSTORE_PASSWORD}}|${TRUSTSTORE_PASSWORD}|g" \
           "$AM_ENV_FILE" > "$AM_SETENV"; then
        success "AM setenv.sh deployed to $AM_SETENV"
    else
        error "Failed to copy $AM_ENV_FILE to $AM_SETENV"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Port validation helper function
# -----------------------------------------------------------------------------
function validate_tomcat_port_listening() {
    info "Verifying Tomcat listening on port ${TOMCAT_HTTP_PORT}..."
    
    if netstat -an 2>/dev/null | grep -q ":${TOMCAT_HTTP_PORT}"; then
        success "Tomcat is listening on port ${TOMCAT_HTTP_PORT}."
    else
        warning "Tomcat port check failed - but will proceed with AM configuration test..."
        info "This may be a false negative if Tomcat is actually running correctly."
    fi
}

# -----------------------------------------------------------------------------
# Clear previous AM installation and deploy new WAR
# -----------------------------------------------------------------------------
function clear_am() {
    info "Deleting old AM files from ${TOMCAT_WEBAPPS_DIR}..."
    rm -rf "${TOMCAT_WEBAPPS_DIR}/am*" ${AMSTER_DIR} && success "Old AM files removed." || error "Failed to remove old AM files"

    info "Deploying new AM WAR..."
    cp "${AM_WAR}" "${TOMCAT_WEBAPPS_DIR}/${AM_CONTEXT}.war" && success "New AM WAR copied to webapps." || error "Failed to copy AM WAR"

    # Verify file copy completed successfully by comparing file sizes
    info "Verifying WAR file copy completed successfully..."
    local source_size=$(stat -f%z "${AM_WAR}" 2>/dev/null || stat -c%s "${AM_WAR}" 2>/dev/null)
    local dest_size=$(stat -f%z "${TOMCAT_WEBAPPS_DIR}/${AM_CONTEXT}.war" 2>/dev/null || stat -c%s "${TOMCAT_WEBAPPS_DIR}/${AM_CONTEXT}.war" 2>/dev/null)
    
    local retry_count=0
    while [[ "$source_size" != "$dest_size" && $retry_count -lt 30 ]]; do
        info "WAR file copy in progress... source: ${source_size} bytes, dest: ${dest_size} bytes (attempt $((retry_count + 1))/30)"
        sleep 2
        dest_size=$(stat -f%z "${TOMCAT_WEBAPPS_DIR}/${AM_CONTEXT}.war" 2>/dev/null || stat -c%s "${TOMCAT_WEBAPPS_DIR}/${AM_CONTEXT}.war" 2>/dev/null)
        ((retry_count++))
    done
    
    if [[ "$source_size" == "$dest_size" ]]; then
        success "WAR file copy verified - file sizes match (${source_size} bytes)"
    else
        error "WAR file copy verification failed - source: ${source_size} bytes, dest: ${dest_size} bytes"
        return 1
    fi

    info "Waiting for AM to deploy..."
    sleep 20
    success "AM deployment delay complete."

    info "Current WARs in Tomcat:"
    ls -lart "${TOMCAT_WEBAPPS_DIR}/"

    # Use comprehensive port validation function
    validate_tomcat_port_listening
}

# -----------------------------------------------------------------------------
# Wait for AM to be ready for configuration
# -----------------------------------------------------------------------------
function wait_for_am_ready() {
    info "Waiting for AM to be ready for configuration..."
    
    local max_attempts=60
    local attempt=0
    
    while [[ $attempt -lt $max_attempts ]]; do
        # Check basic connectivity
        local status=$(curl -s -o /dev/null -w "%{http_code}" "$AM_URL/json/serverinfo/*" 2>/dev/null || echo "000")
        
        if [[ "$status" == "200" ]]; then
            success "AM is ready for Amster operations"
            return 0
        elif [[ "$status" == "302" ]]; then
            info "AM redirecting (configuration needed) - this is expected for fresh install"
            return 0
        else
            info "AM not responding yet (HTTP $status)... waiting"
        fi
        
        ((attempt++))
        sleep 5
        
        if [[ $((attempt % 12)) -eq 0 ]]; then
            info "Still waiting for AM... (attempt $attempt/$max_attempts)"
        fi
    done
    
    error "AM failed to become ready after $((max_attempts * 5)) seconds"
    info "Current status: HTTP $status"
    return 1
}

# -----------------------------------------------------------------------------
# Setup Amster tooling for AM configuration
# -----------------------------------------------------------------------------
function setup_amster() {
    info "Setting up Amster tooling..."

    # Remove existing Amster directory
    if [[ -d "$AMSTER_DIR" ]]; then
        info "Removing existing Amster directory..."
        rm -rf "$AMSTER_DIR"
    fi

    # Create parent directory
    mkdir -p "$AMSTER_SOFTWARE_DIR"

    # Unpack Amster
    info "Unpacking Amster from $AMSTER_ZIP..."
    if unzip -q -o "$AMSTER_ZIP" -d "$AMSTER_SOFTWARE_DIR"; then
        success "Amster unpacked to $AMSTER_DIR"
        INSTALLED_COMPONENTS+=("AMSTER")
    else
        error "Failed to unpack Amster from $AMSTER_ZIP"
        return 1
    fi

    # Verify Amster executable
    if [[ ! -x "$AMSTER_DIR/amster" ]]; then
        error "Amster executable not found or not executable: $AMSTER_DIR/amster"
        return 1
    fi

    success "Amster setup completed"
}

# ========================================
# Function: Run Amster for AM setup
# ========================================
function run_amster() {
    info "Running Amster install ..."
    
    # Ensure JAVA_HOME is set for Amster
    ensure_java_home || return 1
    
"${AMSTER_DIR}/amster" <<EOF
install-openam \
  --serverUrl ${AM_URL} \
  --adminPwd ${DEFAULT_PASSWORD} \
  --acceptLicense \
  --pwdEncKey ${DS_DEPLOYMENT_ID} \
  --cfgStoreDirMgr 'uid=am-config,ou=admins,ou=am-config' \
  --cfgStoreDirMgrPwd ${DEFAULT_PASSWORD} \
  --cfgStore dirServer \
  --cfgStoreHost ${DS_AMCONFIG_SERVER} \
  --cfgStoreAdminPort ${DS_AMCONFIG_SERVER_ADMIN_CONNECTOR_PORT} \
  --cfgStorePort ${DS_AMCONFIG_SERVER_LDAPS_PORT} \
  --cfgStoreRootSuffix ou=am-config \
  --cfgStoreSsl SSL \
  --userStoreDirMgr 'uid=am-identity-bind-account,ou=admins,${DS_IDREPO_DN}' \
  --userStoreDirMgrPwd ${DEFAULT_PASSWORD} \
  --userStoreHost ${DS_IDREPO_SERVER} \
  --userStoreType LDAPv3ForOpenDS \
  --userStorePort ${DS_IDREPO_SERVER_LDAPS_PORT} \
  --userStoreSsl SSL \
  --userStoreRootSuffix ${DS_IDREPO_DN}

:exit
EOF
}

# ========================================
# Function: Configure CTS via Amster (inline JSON)
# ========================================
function configure_cts() {
    info "Configuring CTS data store via Amster..."
    
    # Ensure JAVA_HOME is set for Amster
    ensure_java_home || return 1

"${AMSTER_DIR}/amster" <<EOF
connect -k ${AM_DIR}/security/keys/amster/amster_rsa ${AM_URL}
update DefaultCtsDataStoreProperties --global --body '{"amconfig.org.forgerock.services.cts.store.common.section":{"org.forgerock.services.cts.store.location":"external","org.forgerock.services.cts.store.root.suffix":"ou=famrecords,ou=openam-session,ou=tokens","org.forgerock.services.cts.store.max.connections":"65","org.forgerock.services.cts.store.page.size":"0","org.forgerock.services.cts.store.vlv.page.size":"1000"},"amconfig.org.forgerock.services.cts.store.external.section":{"org.forgerock.services.cts.store.password":"${DEFAULT_PASSWORD}","org.forgerock.services.cts.store.loginid":"uid=openam_cts,ou=admins,ou=famrecords,ou=openam-session,ou=tokens","org.forgerock.services.cts.store.heartbeat":"10","org.forgerock.services.cts.store.ssl.enabled":"true","org.forgerock.services.cts.store.directory.name":"${DS_CTS_SERVER}:${DS_CTS_SERVER_LDAPS_PORT}","org.forgerock.services.cts.store.affinity.enabled":true}}'
:exit
EOF

    if [ $? -eq 0 ]; then
        success "CTS configuration complete."
    else
        error "CTS configuration failed; check Amster output."
    fi
}

# ========================================
# Function: Restart Tomcat
# ========================================
function restart_am() {
    info "Restarting Tomcat..."
    stop_tomcat
    start_tomcat
}

# ========================================
# Function: stop_tomcat
# Description: Stop Tomcat via systemd, then kill any stragglers
# ========================================
function stop_tomcat() {
    info "Stopping Tomcat via systemctl..."
    if sudo systemctl stop tomcat; then
        success "Tomcat stopped via systemctl."
    else
        warning "systemctl stop tomcat failed; will attempt to kill processes."
    fi
    sleep 5

    info "Checking for any remaining Tomcat processes..."
    local pids
    pids=$(ps -ef | grep '[t]omcat' | awk '{print $2}') || pids=""
    if [[ -n "$pids" ]]; then
        info "Killing stray Tomcat processes: $pids"
        if kill -9 $pids; then
            success "Straggler Tomcat processes terminated."
        else
            error "Failed to kill some Tomcat processes: $pids"
        fi
    else
        success "No leftover Tomcat processes found."
    fi

    info "Tomcat shutdown procedure complete."
}

# ========================================
# Function: start_tomcat
# Description: Start Tomcat via systemd and wait up to ~35 seconds for it to come online
# ========================================
function start_tomcat() {
    info "Starting Tomcat via systemctl..."
    if sudo systemctl start tomcat; then
        success "systemctl start tomcat invoked."
    else
        error "systemctl start tomcat failed."
        return 1
    fi

    # Initial wait before checking
    sleep 20

    local retries=12
    for i in $(seq 1 $retries); do
        if netstat -tuln | grep -q ":${TOMCAT_HTTP_PORT}"; then
            success "Tomcat is listening on port ${TOMCAT_HTTP_PORT}."
            return 0
        else
            warning "Tomcat not started yet, waiting 10 more seconds (attempt ${i}/${retries})..."
            sleep 10
        fi
    done

    error "Tomcat failed to start after $((20 + retries*10)) seconds."
    return 1
}

# ========================================
# Function: Create Alpha Realm
# ========================================
function create_alpha_realm() {
    info "Starting creation of Alpha realm..."
    
    # Ensure JAVA_HOME is set for Amster
    ensure_java_home || return 1

    "${AMSTER_DIR}/amster" <<EOF
connect -k ${AM_DIR}/security/keys/amster/amster_rsa ${AM_URL}
create Realms --global --body '{"_id": "L2FscGhh", "parentPath": "/", "active": true, "name": "alpha", "aliases": []}'
:exit
EOF

    if [ $? -eq 0 ]; then
        success "Alpha realm creation complete."
    else
        error "Alpha realm creation failed; check Amster output."
    fi
}

# ========================================
# Function: Import sample journeys
# ========================================
function import_journeys() {
    info "Starting Amster Import of Journeys located ${AM_JOURNEYS_DIR}"
    
    # Ensure JAVA_HOME is set for Amster
    ensure_java_home || return 1

  "${AMSTER_DIR}/amster" <<EOF
connect -k ${AM_DIR}/security/keys/amster/amster_rsa ${AM_URL}
import-config \
  --path ${AM_JOURNEYS_DIR}

:exit
EOF

    if [ $? -eq 0 ]; then
        success "Journey Import complete."
    else
        error "Journey Import failed; check Amster output."
    fi
}

# -----------------------------------------------------------------------------
# Main installation function
# -----------------------------------------------------------------------------
function main() {
    info "===== Starting AM Installation ====="
    info "AM WAR: $(basename "$AM_WAR")"
    info "Amster ZIP: $(basename "$AMSTER_ZIP")"
    info "Installation time: $(date)"
    echo

    # Validate prerequisites
    validate_prerequisites

    # Stop Tomcat for clean installation
    info "Stopping Tomcat for clean installation..."
    stop_tomcat

    # Deploy AM environment file
    deploy_am_envfile

    # Start Tomcat
    info "Starting Tomcat..."
    start_tomcat

    # Clear previous installation and deploy AM
    clear_am

    # Wait for AM to be ready
    wait_for_am_ready

    # Setup Amster tooling
    setup_amster

    # Run Amster installation
    info "Running AM installation via Amster..."
    run_amster

    # Configure CTS
    info "Configuring CTS data store..."
    configure_cts

    # Create Alpha realm
    info "Creating Alpha realm..."
    create_alpha_realm

    # Import journeys
    info "Importing authentication journeys..."
    import_journeys

    # Restart AM for clean state
    info "Performing final restart..."
    restart_am

    # Clear trap - we succeeded
    trap - ERR

    # Clean up temp files
    rm -f "$AMSTER_OUTPUT_LOG"

    # Final summary
    echo
    success "===== AM Installation Complete ====="
    info "Configuration mode: DS-based Configuration"
    info "AM Directory: $AM_DIR"
    echo
    info "Access points:"
    echo "  - AM Console: $AM_URL/console"
    echo "  - Admin: amadmin / [HIDDEN]"
    echo "  - Alpha Realm: $AM_URL/console/?realm=/alpha"
    echo "  - REST API: $AM_URL/json"
    echo

    return 0
}

# Execute main function
main "$@"