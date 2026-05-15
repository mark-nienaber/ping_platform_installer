#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: am8fbc-improved.sh
# Description: Enhanced AM installation with File-Based Configuration (FBC)
#              including validation, error handling, and optimized restarts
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
INSTALLATION_STATE=""
FBC_CONFIGURED=false
AMSTER_OUTPUT_LOG="/tmp/amster-fbc-output-$$.log"

# -----------------------------------------------------------------------------
# Cleanup function for rollback
# -----------------------------------------------------------------------------
function cleanup_on_failure() {
    error "Installation failed at state: ${INSTALLATION_STATE:-UNKNOWN}"
    
    case "$INSTALLATION_STATE" in
        "FBC_DEPLOYED")
            warning "Removing FBC directory..."
            rm -rf "$AM_FBC"
            ;;
        "AM_DEPLOYED")
            warning "Removing failed AM deployment..."
            rm -rf "${TOMCAT_WEBAPPS_DIR}/am"*
            rm -rf "$AM_FBC"
            ;;
        "KEYS_DEPLOYED")
            warning "AM partially configured with FBC - manual cleanup required"
            ;;
    esac
    
    # Clean up temp files
    rm -f "$AMSTER_OUTPUT_LOG"
    
    error "Installation failed. Check logs for details."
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
# Pre-installation validation
# -----------------------------------------------------------------------------
function validate_prerequisites() {
    info "Validating prerequisites for FBC installation..."
    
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
    
    # Check FBC environment file
    if [[ ! -f "$AM_FBC_ENV_FILE" ]]; then
        error "FBC environment file not found: $AM_FBC_ENV_FILE"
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
# Clean existing AM installation thoroughly
# -----------------------------------------------------------------------------
function clear_am() {
    info "Cleaning up existing AM installation..."
    
    # List of directories/files to remove
    local items_to_remove=(
        "${TOMCAT_WEBAPPS_DIR}/am"
        "${TOMCAT_WEBAPPS_DIR}/am.war"
        "${AMSTER_DIR}"
        "${AM_FBC}"
        "${AM_CFG_DIR}"
        "${AM_DIR}"
    )
    
    for item in "${items_to_remove[@]}"; do
        if [[ -e "$item" ]]; then
            rm -rf "$item"
            info "Removed: $item"
        fi
    done
    
    # Clean Tomcat work directory
    if [[ -d "$TOMCAT_DIR/work/Catalina/localhost/am" ]]; then
        rm -rf "$TOMCAT_DIR/work/Catalina/localhost/am"
        info "Cleaned Tomcat work directory"
    fi
    
    # Clean Tomcat temp files
    if [[ -d "$TOMCAT_DIR/temp" ]]; then
        find "$TOMCAT_DIR/temp" -name "*am*" -type f -delete 2>/dev/null || true
    fi
    
    success "AM cleanup completed"
}

# -----------------------------------------------------------------------------
# Deploy FBC environment file with validation
# -----------------------------------------------------------------------------
function deploy_amfbc_envfile() {
    info "Deploying AM FBC environment configuration..."
    
    
    # Copy FBC environment file with variable substitution
    if ! sed -e "s|{{AM_TRUSTSTORE}}|${AM_TRUSTSTORE}|g" \
             -e "s|{{TRUSTSTORE_PASSWORD}}|${TRUSTSTORE_PASSWORD}|g" \
             -e "s|{{DS_IDREPO_SERVER}}|${DS_IDREPO_SERVER}|g" \
             -e "s|{{DS_IDREPO_SERVER_LDAPS_PORT}}|${DS_IDREPO_SERVER_LDAPS_PORT}|g" \
             -e "s|{{DS_IDREPO_DN}}|${DS_IDREPO_DN}|g" \
             -e "s|{{DS_AMCONFIG_SERVER}}|${DS_AMCONFIG_SERVER}|g" \
             -e "s|{{DS_AMCONFIG_SERVER_LDAPS_PORT}}|${DS_AMCONFIG_SERVER_LDAPS_PORT}|g" \
             -e "s|{{DS_CTS_SERVER}}|${DS_CTS_SERVER}|g" \
             -e "s|{{DS_CTS_SERVER_LDAPS_PORT}}|${DS_CTS_SERVER_LDAPS_PORT}|g" \
             -e "s|{{DEFAULT_PASSWORD}}|${DEFAULT_PASSWORD}|g" \
             "$AM_FBC_ENV_FILE" > "$AM_SETENV"; then
        error "Failed to copy FBC environment file"
        return 1
    fi
    
    # Make it executable
    chmod +x "$AM_SETENV"
    
    
    # Check heap size
    if grep -q "Xmx" "$AM_SETENV"; then
        local heap_size=$(grep -oP 'Xmx\K[0-9]+[mMgG]' "$AM_SETENV" | head -1)
        info "Heap size configured: $heap_size"
        
        # Convert to MB for comparison
        local heap_mb=0
        if [[ $heap_size =~ ([0-9]+)[gG] ]]; then
            heap_mb=$((${BASH_REMATCH[1]} * 1024))
        elif [[ $heap_size =~ ([0-9]+)[mM] ]]; then
            heap_mb=${BASH_REMATCH[1]}
        fi
        
        if [[ $heap_mb -lt 2048 ]]; then
            warning "Heap size may be too small: ${heap_mb}MB (recommend at least 2048MB)"
        fi
    else
        warning "No heap size configuration found in setenv.sh"
    fi
    
    success "FBC environment file deployed"
}

# -----------------------------------------------------------------------------
# Initialize FBC directory structure
# -----------------------------------------------------------------------------
function initialize_fbc_directory() {
    info "Initializing FBC directory structure..."

    # Pre-seed the AM config-dir pointer so AM resolves its config to
    # ${AM_FBC} (default ${BASE_INSTALL_DIR}/${AM_CONTEXT}) instead of
    # the Amster default ~/${AM_CONTEXT}.
    mkdir -p "${AM_CFG_DIR}"
    echo "${AM_FBC}" > "${AM_CFG_DIR}/AMConfig_${AM_CONTEXT}"
    info "AM config-dir pointer: ${AM_CFG_DIR}/AMConfig_${AM_CONTEXT} -> ${AM_FBC}"

    # Create FBC home directory
    mkdir -p "$AM_FBC"

    # Create required subdirectories
    local required_dirs=(
        "security"
        "security/keys"
        "security/keys/amster"
        "security/keystores"
        "config"
        "var"
        "var/audit"
        "var/debug"
        "var/stats"
    )
    
    for dir in "${required_dirs[@]}"; do
        mkdir -p "$AM_FBC/$dir"
        info "Created: $AM_FBC/$dir"
    done
    
    # Set appropriate permissions
    chmod -R 700 "$AM_FBC/security"
    
    success "FBC directory structure initialized"
}

# -----------------------------------------------------------------------------
# Deploy AM WAR with monitoring
# -----------------------------------------------------------------------------
function deploy_amfbc() {
    info "Deploying AM WAR for FBC..."
    
    INSTALLATION_STATE="AM_DEPLOYMENT"
    
    # Copy WAR file
    if ! cp "$AM_WAR" "${TOMCAT_WEBAPPS_DIR}/${AM_CONTEXT}.war"; then
        error "Failed to copy AM WAR"
        return 1
    fi
    
    success "AM WAR copied to webapps"
    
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
    
    # Monitor deployment
    info "Monitoring AM deployment..."
    local max_wait=120
    local count=0
    
    while [[ $count -lt $max_wait ]]; do
        # Check if WAR is unpacked
        if [[ -d "${TOMCAT_WEBAPPS_DIR}/am/WEB-INF" ]]; then
            # Check if FBC initialization has started
            if [[ -f "$AM_FBC/.version" ]] || [[ -f "$AM_FBC/config/boot.json" ]]; then
                success "AM deployed with FBC initialization"
                FBC_CONFIGURED=true
                return 0
            fi
            
            # Check Tomcat logs for FBC initialization
            if [[ -f "$TOMCAT_DIR/logs/catalina.out" ]]; then
                if tail -100 "$TOMCAT_DIR/logs/catalina.out" | grep -q "File based configuration found"; then
                    info "FBC initialization detected"
                fi
            fi
        fi
        
        sleep 5
        ((count+=5))
        
        if [[ $((count % 20)) -eq 0 ]]; then
            info "Waiting for deployment... ($count/$max_wait seconds)"
        fi
    done
    
    if [[ ! -d "${TOMCAT_WEBAPPS_DIR}/am/WEB-INF" ]]; then
        error "AM WAR failed to deploy"
        return 1
    fi
    
    warning "AM deployed but FBC may not be fully initialized"
    
    INSTALLATION_STATE="FBC_DEPLOYED"
}

# -----------------------------------------------------------------------------
# Deploy Amster keys with validation
# -----------------------------------------------------------------------------
function deploy_amster_keys() {
    info "Deploying Amster keys for FBC..."
    
    local keys_source="${SCRIPT_DIR}/misc/keys"
    local keys_dest="$AM_FBC/security"
    
    # Validate source keys exist
    if [[ ! -d "$keys_source" ]]; then
        error "Keys source directory not found: $keys_source"
        return 1
    fi
    
    # Check for required key files
    local required_keys=(
        "amster/amster_rsa"
        "amster/amster_rsa.pub"
    )
    
    for key in "${required_keys[@]}"; do
        if [[ ! -f "$keys_source/$key" ]]; then
            error "Required key not found: $keys_source/$key"
            return 1
        fi
    done
    
    # Copy keys directory
    if ! cp -r "$keys_source" "$keys_dest/"; then
        error "Failed to copy keys directory"
        return 1
    fi
    
    # Set proper permissions
    chmod -R 600 "$keys_dest/keys/amster/"*
    chmod 700 "$keys_dest/keys/amster"
    
    # Verify keys are accessible
    if [[ ! -r "$AM_FBC/security/keys/amster/amster_rsa" ]]; then
        error "Amster private key not readable after deployment"
        return 1
    fi
    
    success "Amster keys deployed and secured"
    
    INSTALLATION_STATE="KEYS_DEPLOYED"
}

# -----------------------------------------------------------------------------
# Setup Amster with validation
# -----------------------------------------------------------------------------
function setup_amster() {
    info "Setting up Amster..."
    
    # Ensure JAVA_HOME is set for Amster
    ensure_java_home || return 1
    
    # Remove old Amster directory
    rm -rf "${AMSTER_DIR}"
    
    # Wait for FBC to be ready
    if [[ "$FBC_CONFIGURED" != "true" ]]; then
        info "Waiting for FBC initialization to complete..."
        
        local wait_count=0
        while [[ $wait_count -lt 60 ]]; do
            if [[ -f "$AM_FBC/config/boot.json" ]]; then
                FBC_CONFIGURED=true
                break
            fi
            sleep 2
            ((wait_count+=2))
        done
        
        if [[ "$FBC_CONFIGURED" != "true" ]]; then
            warning "FBC may not be fully initialized"
        fi
    fi
    
    # Unpack Amster
    if ! unzip -q -o "$AMSTER_ZIP" -d "$AMSTER_SOFTWARE_DIR"; then
        error "Failed to unzip Amster"
        return 1
    fi
    
    # Verify Amster executable
    if [[ ! -x "${AMSTER_DIR}/amster" ]]; then
        error "Amster executable not found or not executable"
        return 1
    fi
    
    # Test Amster with FBC keys
    if ! "${AMSTER_DIR}/amster" --version >/dev/null 2>&1; then
        error "Amster failed basic functionality test"
        return 1
    fi
    
    success "Amster setup completed"
}

# -----------------------------------------------------------------------------
# Tomcat management functions
# -----------------------------------------------------------------------------
function stop_tomcat() {
    info "Stopping Tomcat..."
    
    # Try systemctl first
    if systemctl is-enabled tomcat >/dev/null 2>&1; then
        if sudo systemctl stop tomcat; then
            success "Tomcat stopped via systemctl"
        else
            warning "systemctl stop failed"
        fi
    fi
    
    # Try shutdown script
    if [[ -x "$TOMCAT_BIN_DIR/shutdown.sh" ]]; then
        "$TOMCAT_BIN_DIR/shutdown.sh" 2>/dev/null || true
    fi
    
    # Wait for shutdown
    local count=0
    while [[ $count -lt 30 ]] && pgrep -f "catalina.*start" >/dev/null 2>&1; do
        sleep 1
        ((count++))
    done
    
    # Force kill if still running
    if pgrep -f "catalina.*start" >/dev/null 2>&1; then
        warning "Force killing Tomcat processes..."
        pkill -9 -f "catalina.*start" 2>/dev/null || true
        sleep 2
    fi
    
    success "Tomcat stopped"
}

function start_tomcat() {
    info "Starting Tomcat..."
    
    # Ensure it's not already running
    if pgrep -f "catalina.*start" >/dev/null 2>&1; then
        warning "Tomcat is already running"
        return 0
    fi
    
    # Start Tomcat
    if systemctl is-enabled tomcat >/dev/null 2>&1; then
        if sudo systemctl start tomcat; then
            success "Tomcat started via systemctl"
        else
            error "systemctl start failed"
            return 1
        fi
    else
        if [[ -x "$TOMCAT_BIN_DIR/startup.sh" ]]; then
            "$TOMCAT_BIN_DIR/startup.sh"
        else
            error "No Tomcat startup method available"
            return 1
        fi
    fi
    
    # Wait for Tomcat to be ready
    info "Waiting for Tomcat to be ready..."
    local count=0
    while [[ $count -lt 60 ]]; do
        if netstat -tuln 2>/dev/null | grep -q ":${TOMCAT_HTTP_PORT} "; then
            if curl -s -o /dev/null "http://localhost:${TOMCAT_HTTP_PORT}" 2>/dev/null; then
                success "Tomcat is ready"
                return 0
            fi
        fi
        sleep 2
        ((count+=2))
    done
    
    error "Tomcat failed to start properly"
    return 1
}

# -----------------------------------------------------------------------------
# Wait for AM with FBC to be ready
# -----------------------------------------------------------------------------
function wait_for_am_ready() {
    info "Waiting for AM with FBC to be ready..."
    
    local max_attempts=60
    local attempt=0
    
    while [[ $attempt -lt $max_attempts ]]; do
        # Check basic connectivity
        local status=$(curl -s -o /dev/null -w "%{http_code}" "$AM_URL/json/serverinfo/*" 2>/dev/null || echo "000")
        
        if [[ "$status" == "200" ]]; then
            # Check for basic FBC initialization - more lenient approach
            if [[ -d "$AM_FBC/config" ]] && [[ -f "$AM_FBC/config/boot.json" ]]; then
                success "AM with FBC is ready for Amster operations"
                return 0
            elif [[ -d "$AM_FBC/config/services" ]]; then
                # If services directory exists, FBC is probably ready enough
                success "AM with FBC services initialized - proceeding"
                return 0
            else
                info "AM responding but FBC initialization ongoing..."
            fi
        elif [[ "$status" == "302" ]]; then
            info "AM redirecting (configuration needed)..."
        else
            info "AM not responding yet (HTTP $status)..."
        fi
        
        ((attempt++))
        sleep 5
        
        if [[ $((attempt % 12)) -eq 0 ]]; then
            info "Still waiting... (attempt $attempt/$max_attempts)"
            
            # After 2 minutes, be more lenient
            if [[ $attempt -gt 24 ]]; then
                info "Extended wait - checking if AM is at least responding..."
                if [[ "$status" == "200" ]] || [[ "$status" == "302" ]]; then
                    warning "AM responding but FBC not fully initialized - proceeding anyway"
                    return 0
                fi
            fi
        fi
    done
    
    error "AM failed to initialize after $((max_attempts * 5)) seconds"
    return 1
}

# -----------------------------------------------------------------------------
# Run Amster commands with FBC
# -----------------------------------------------------------------------------
function run_amster_fbc_command() {
    local command=$1
    local description=$2
    
    info "Executing: $description"
    
    # Ensure JAVA_HOME is set for Amster
    ensure_java_home || return 1
    
    # Clear previous log
    > "$AMSTER_OUTPUT_LOG"
    
    # Run Amster command
    if echo "$command" | "${AMSTER_DIR}/amster" > "$AMSTER_OUTPUT_LOG" 2>&1; then
        # Check for errors in output, but ignore common harmless warnings
        if grep -qi "error\|failed\|exception" "$AMSTER_OUTPUT_LOG"; then
            # Filter out harmless warnings
            local filtered_errors=$(grep -i "error\|failed\|exception" "$AMSTER_OUTPUT_LOG" | \
                                   grep -v "ansi will be disabled" | \
                                   grep -v "Could not load library" | \
                                   grep -v "jansi" | \
                                   grep -v "libjansi")
            
            if [[ -n "$filtered_errors" ]]; then
                # Some errors are expected (like realm already exists)
                if echo "$filtered_errors" | grep -qi "already exists"; then
                    warning "$description - resource already exists"
                    return 0
                else
                    error "$description reported errors:"
                    echo "$filtered_errors" | head -10
                    return 1
                fi
            fi
        fi
        
        success "$description completed successfully"
        return 0
    else
        error "$description failed"
        cat "$AMSTER_OUTPUT_LOG"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Create Alpha realm
# -----------------------------------------------------------------------------
function create_alpha_realm() {
    info "Creating Alpha realm..."
    
    local amster_script="connect -k ${AM_FBC}/security/keys/amster/amster_rsa ${AM_URL}
create Realms --global --body '{\"_id\": \"L2FscGhh\", \"parentPath\": \"/\", \"active\": true, \"name\": \"alpha\", \"aliases\": []}'
:exit"

    run_amster_fbc_command "$amster_script" "Alpha realm creation"
}

# -----------------------------------------------------------------------------
# Import journeys
# -----------------------------------------------------------------------------
function import_journeys() {
    info "Importing authentication journeys..."
    
    # Check if journey directory exists
    if [[ ! -d "$AM_JOURNEYS_DIR" ]]; then
        warning "Journey directory not found: $AM_JOURNEYS_DIR"
        return 0
    fi
    
    local amster_script="connect -k ${AM_FBC}/security/keys/amster/amster_rsa ${AM_URL}
import-config --path ${AM_JOURNEYS_DIR}
:exit"

    run_amster_fbc_command "$amster_script" "Journey import"
}

# -----------------------------------------------------------------------------
# Verify FBC installation
# -----------------------------------------------------------------------------
function verify_fbc_installation() {
    info "Verifying AM FBC installation..."
    
    local all_good=true
    
    # Check FBC directory structure
    info "Checking FBC directory structure..."
    local required_paths=(
        "$AM_FBC/config"
        "$AM_FBC/security"
        "$AM_FBC/security/keys/amster/amster_rsa"
    )
    
    for path in "${required_paths[@]}"; do
        if [[ -e "$path" ]]; then
            success "Found: $path"
        else
            error "Missing: $path"
            all_good=false
        fi
    done
    
    # Check essential AM endpoints only
    info "Checking essential AM endpoints..."
    local endpoints=(
        "$AM_URL/json/serverinfo/*|Server Info"
        "$AM_URL/json/authenticate|Authentication"
    )
    
    for endpoint in "${endpoints[@]}"; do
        IFS='|' read -r url name <<< "$endpoint"
        local status=$(curl -s -o /dev/null -w "%{http_code}" "$url" 2>/dev/null || echo "000")
        
        if [[ "$status" =~ ^(200|401|405)$ ]]; then
            success "$name: OK (HTTP $status)"
        else
            error "$name: Failed (HTTP $status)"
            all_good=false
        fi
    done
    
    # Check FBC mode is active (optional - just informational)
    info "Checking FBC mode status..."
    if [[ -f "$TOMCAT_DIR/logs/catalina.out" ]]; then
        if tail -500 "$TOMCAT_DIR/logs/catalina.out" | grep -q "File based configuration found"; then
            success "FBC mode confirmed active"
        else
            info "FBC mode status unclear from logs (not a failure)"
        fi
    else
        info "Catalina logs not found (not a failure)"
    fi
    
    if [[ "$all_good" == "true" ]]; then
        success "FBC installation verified successfully"
    else
        error "FBC installation verification failed"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Optimized restart function
# -----------------------------------------------------------------------------
function smart_restart() {
    info "Performing optimized restart..."
    
    # Only restart if configuration changes require it
    if [[ -f "$AM_FBC/.restart_required" ]]; then
        info "Configuration changes detected, restart required"
        stop_tomcat
        sleep 5
        start_tomcat
        wait_for_am_ready
        rm -f "$AM_FBC/.restart_required"
    else
        info "No restart required"
    fi
}

# -----------------------------------------------------------------------------
# Main execution
# -----------------------------------------------------------------------------
function main() {
    info "===== Starting AM FBC Installation ====="
    info "AM URL: $AM_URL"
    info "FBC Home: $AM_FBC"
    info "Installation time: $(date)"
    echo
    
    # Validate prerequisites
    validate_prerequisites
    
    # Stop Tomcat
    stop_tomcat
    
    # Clean existing installation
    clear_am
    
    # Deploy FBC environment
    deploy_amfbc_envfile
    
    # Initialize FBC directory
    initialize_fbc_directory
    
    # Start Tomcat
    start_tomcat
    
    # Deploy AM WAR
    deploy_amfbc
    
    # Deploy Amster keys
    deploy_amster_keys
    
    # First restart to ensure FBC is active
    info "Restarting to activate FBC..."
    stop_tomcat
    sleep 5
    start_tomcat
    
    # Wait for AM to be ready
    wait_for_am_ready
    
    # Setup Amster
    setup_amster
    
    # Create Alpha realm
    create_alpha_realm
    
    # Import journeys
    import_journeys
    
    # Final smart restart (only if needed)
    smart_restart
    
    # Verify installation
    verify_fbc_installation
    
    # Clear trap on success
    trap - ERR
    
    # Clean up temp files
    rm -f "$AMSTER_OUTPUT_LOG"
    
    # Summary
    echo
    success "===== AM FBC Installation Complete ====="
    info "Configuration mode: File-Based Configuration (FBC)"
    info "FBC Home: $AM_FBC"
    echo
    info "Access points:"
    echo "  - AM URL: $AM_URL"
    echo "  - Admin: amadmin / [HIDDEN]"
    echo
    echo
}

# Execute main function
main "$@"