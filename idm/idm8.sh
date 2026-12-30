#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: idm8-improved.sh
# Description: Enhanced IDM installation with validation, port checking,
#              and proper certificate management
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
IDM_ZIP=$(find "${IDM_SOFTWARE_DIR}" -name "IDM*.zip" -type f | sort -V | tail -n 1)
if [[ -z "$IDM_ZIP" || ! -f "$IDM_ZIP" ]]; then
    error "No IDM*.zip file found in ${IDM_SOFTWARE_DIR}"
    exit 1
fi
info "Using IDM ZIP file: $IDM_ZIP"

# Installation state tracking
INSTALLATION_COMPLETE=false

# -----------------------------------------------------------------------------
# Cleanup on failure
# -----------------------------------------------------------------------------
function cleanup_on_failure() {
    if [[ "$INSTALLATION_COMPLETE" == "false" ]]; then
        error "Installation failed. Cleaning up..."
        
        # Stop IDM if it's running
        stop_idm_if_running
        
        # Remove IDM directory if it was created
        if [[ -d "$IDM_EXTRACT_DIR" ]] && [[ -f "$IDM_EXTRACT_DIR/.new_installation" ]]; then
            rm -rf "$IDM_EXTRACT_DIR"
            info "Removed incomplete IDM installation"
        fi
    fi
}

trap cleanup_on_failure EXIT

# -----------------------------------------------------------------------------
# Pre-installation checks
# -----------------------------------------------------------------------------
function validate_prerequisites() {
    info "Validating prerequisites..."
    
    # Check IDM ZIP
    if [[ ! -f "$IDM_ZIP" ]]; then
        error "IDM ZIP file not found: $IDM_ZIP"
        return 1
    fi
    
    # Validate ZIP integrity
    if ! unzip -t "$IDM_ZIP" >/dev/null 2>&1; then
        error "IDM ZIP file is corrupted"
        return 1
    fi
    
    # Check DS is running
    if ! netstat -tuln 2>/dev/null | grep -q ":${DS_IDREPO_SERVER_LDAPS_PORT} "; then
        error "DS IDRepo is not running on port ${DS_IDREPO_SERVER_LDAPS_PORT}"
        error "Please ensure DS is installed and running: bash $DS_SCRIPT"
        return 1
    fi
    
    # Check DS certificate exists
    if [[ ! -f "$IDM_CERT_FILE" ]]; then
        error "DS certificate not found: $IDM_CERT_FILE"
        error "Please run DS installation to generate certificates"
        return 1
    fi
    
    # Check Java version
    local java_version
    java_version=$("${IDM_JAVA_HOME}/bin/java" -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1) || java_version=0
    if [[ "${java_version:-0}" -ne 21 ]]; then
        error "PingIDM 8.1 requires Java 21 at IDM_JAVA_HOME=${IDM_JAVA_HOME} (found: ${java_version:-none})"
        return 1
    fi
    success "IDM will run on Java ${java_version} (${IDM_JAVA_HOME})"
    
    # Check for required commands
    local required_commands=("keytool" "curl" "netstat")
    for cmd in "${required_commands[@]}"; do
        if ! command -v "$cmd" &> /dev/null; then
            error "Required command not found: $cmd"
            return 1
        fi
    done
    
    success "All prerequisites validated"
}

# -----------------------------------------------------------------------------
# Check port availability
# -----------------------------------------------------------------------------
function check_idm_ports() {
    info "Checking IDM port availability..."
    
    local ports=(
        "$BOOT_PORT_HTTP"
        "$BOOT_PORT_HTTPS"
        "$BOOT_PORT_MUTUALAUTH"
    )
    
    local port_names=(
        "HTTP ($BOOT_PORT_HTTP)"
        "HTTPS ($BOOT_PORT_HTTPS)"
        "Mutual Auth ($BOOT_PORT_MUTUALAUTH)"
    )
    
    local conflicts=()
    local i=0
    
    for port in "${ports[@]}"; do
        info "Checking port $port..."
        if netstat -tuln 2>/dev/null | grep -q ":$port "; then
            local port_name="${port_names[$i]:-Port $port}"
            conflicts+=("$port_name")
            
            # Try to identify what's using the port
            local process
            process=$(lsof -i :$port 2>/dev/null | grep LISTEN | awk '{print $1}' | head -1) || process="unknown"
            warning "Port $port is in use by: $process"
        else
            info "Port $port is available"
        fi
        i=$((i + 1))
    done
    
    if [[ ${#conflicts[@]} -gt 0 ]]; then
        error "The following IDM ports are already in use:"
        for conflict in "${conflicts[@]}"; do
            echo "  - $conflict"
        done
        return 1
    fi
    
    success "All IDM ports are available"
}

# -----------------------------------------------------------------------------
# Enhanced IDM process management
# -----------------------------------------------------------------------------
function stop_idm_if_running() {
    info "Checking for running IDM process..."
    
    # Multiple methods to find IDM process
    local pid=""
    
    # Method 1: pgrep
    pid=$(pgrep -f 'openidm.*start' || true)
    
    # Method 2: ps with specific pattern
    if [[ -z "$pid" ]]; then
        pid=$(ps aux | grep -E 'java.*openidm.*felix' | grep -v grep | awk '{print $2}' | head -1 || true)
    fi
    
    if [[ -n "$pid" ]]; then
        info "Found IDM running (PID: $pid)"
        
        # Try graceful shutdown first
        if [[ -x "${IDM_EXTRACT_DIR}/shutdown.sh" ]]; then
            info "Attempting graceful shutdown..."
            if "${IDM_EXTRACT_DIR}/shutdown.sh"; then
                success "IDM stopped gracefully"
                
                # Wait for process to actually stop
                local count=0
                while [[ $count -lt 30 ]] && kill -0 "$pid" 2>/dev/null; do
                    sleep 1
                    count=$((count + 1))
                done
                
                if kill -0 "$pid" 2>/dev/null; then
                    warning "IDM still running after shutdown script"
                fi
            else
                warning "Graceful shutdown script failed"
            fi
        fi
        
        # Force kill if still running
        if kill -0 "$pid" 2>/dev/null; then
            warning "Force stopping IDM (PID: $pid)"
            kill -9 "$pid" 2>/dev/null || true
            sleep 2
        fi
        
        success "IDM process stopped"
    else
        info "No running IDM process found"
    fi
    
    # Additional cleanup - remove PID file if exists
    if [[ -f "$IDM_EXTRACT_DIR/felix.pid" ]]; then
        rm -f "$IDM_EXTRACT_DIR/felix.pid"
    fi
    
    # Give system time to release resources
    sleep 5
}

# -----------------------------------------------------------------------------
# Extract and prepare IDM
# -----------------------------------------------------------------------------
function extract_idm() {
    info "Extracting IDM..."
    
    # Remove old installation
    if [[ -d "$IDM_EXTRACT_DIR" ]]; then
        warning "Removing existing IDM installation"
        rm -rf "$IDM_EXTRACT_DIR"
    fi
    
    # Create base directory if needed
    mkdir -p "$IDM_DIR"
    
    # Extract IDM
    info "Unzipping IDM package..."
    if ! unzip -q "$IDM_ZIP" -d "$IDM_DIR"; then
        error "Failed to extract IDM"
        return 1
    fi
    
    # Mark as new installation
    touch "$IDM_EXTRACT_DIR/.new_installation"
    
    # Verify extraction
    if [[ ! -f "$IDM_EXTRACT_DIR/startup.sh" ]]; then
        error "IDM extraction incomplete - startup.sh not found"
        return 1
    fi
    
    # Make scripts executable
    chmod +x "$IDM_EXTRACT_DIR"/*.sh
    
    success "IDM extracted to $IDM_EXTRACT_DIR"
}

# -----------------------------------------------------------------------------
# Configure repository
# -----------------------------------------------------------------------------
function configure_repository() {
    info "Configuring IDM repository..."
    
    # Remove default embedded repo config
    if [[ -f "$IDM_CONFIG_DIR/repo.ds.json" ]]; then
        rm -f "$IDM_CONFIG_DIR/repo.ds.json"
        success "Removed default embedded repo.ds.json"
    fi
    
    # Check if we have external DS repository config to deploy
    if [[ -f "${SCRIPT_DIR}/idm/repo.ds.json" ]]; then
        info "External DS repository configuration will be deployed from script directory"
        info "  Source: ${SCRIPT_DIR}/idm/repo.ds.json"
        info "  Target: $IDM_CONFIG_DIR/repo.ds.json"
        info "  IDM will use external DS repository at $DS_IDREPO_SERVER"
    else
        warning "No external repository configuration found in ${SCRIPT_DIR}/idm/"
        warning "IDM will use embedded repository"
    fi
}

# -----------------------------------------------------------------------------
# Import DS certificate with validation
# -----------------------------------------------------------------------------
function import_ds_certificate() {
    info "Importing DS certificate into IDM truststore..."
    
    # Verify certificate file
    if [[ ! -f "$IDM_CERT_FILE" ]]; then
        error "Certificate file not found: $IDM_CERT_FILE"
        return 1
    fi
    
    # Display certificate info
    info "Certificate details:"
    openssl x509 -in "$IDM_CERT_FILE" -noout -subject -dates | sed 's/^/  /'
    
    # Check certificate validity
    if ! openssl x509 -checkend 86400 -noout -in "$IDM_CERT_FILE"; then
        warning "Certificate expires within 24 hours!"
    fi
    
    # Remove existing certificate if present
    keytool -delete \
        -alias ds-idrepo-ca-cert \
        -keystore "$IDM_TRUSTSTORE" \
        -storepass:file "$IDM_STOREPASS_FILE" \
        2>/dev/null || true
    
    # Import certificate
    if keytool -importcert -noprompt \
        -alias ds-idrepo-ca-cert \
        -keystore "$IDM_TRUSTSTORE" \
        -storepass:file "$IDM_STOREPASS_FILE" \
        -file "$IDM_CERT_FILE"; then
        success "Certificate imported successfully"
    else
        error "Failed to import certificate"
        return 1
    fi
    
    # Verify import
    info "Verifying certificate in truststore..."
    if keytool -list \
        -keystore "$IDM_TRUSTSTORE" \
        -storepass:file "$IDM_STOREPASS_FILE" \
        -alias ds-idrepo-ca-cert >/dev/null 2>&1; then
        success "Certificate verified in truststore"
        
        # Show certificate fingerprint
        local fingerprint=$(keytool -list -v \
            -keystore "$IDM_TRUSTSTORE" \
            -storepass:file "$IDM_STOREPASS_FILE" \
            -alias ds-idrepo-ca-cert 2>/dev/null | grep "SHA256:" | head -1)
        info "Certificate fingerprint: $fingerprint"
    else
        error "Certificate not found in truststore after import"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Update boot properties
# -----------------------------------------------------------------------------
function update_boot_properties() {
    info "Updating boot.properties..."
    
    # Backup original
    cp "$BOOT_FILE" "$BOOT_FILE.backup"
    
    # Properties to set
    declare -A boot_props=(
        ["openidm.port.http"]="$BOOT_PORT_HTTP"
        ["openidm.port.https"]="$BOOT_PORT_HTTPS"
        ["openidm.port.mutualauth"]="$BOOT_PORT_MUTUALAUTH"
        ["openidm.host"]="$BOOT_HOST"
    )
    
    # Update properties
    for key in "${!boot_props[@]}"; do
        local value="${boot_props[$key]}"
        
        if grep -q "^${key}=" "$BOOT_FILE"; then
            # Update existing property
            sed -i "s|^${key}=.*|${key}=${value}|" "$BOOT_FILE"
            info "Updated: ${key}=${value}"
        else
            # Add new property
            echo "${key}=${value}" >> "$BOOT_FILE"
            info "Added: ${key}=${value}"
        fi
    done
    
    
    success "boot.properties updated"
}

# -----------------------------------------------------------------------------
# Copy configuration files with variable substitution
# -----------------------------------------------------------------------------
function copy_idm_config_files() {
    info "Copying IDM configuration files with variable substitution..."
    
    local src_dir="${SCRIPT_DIR}/idm"
    
    if [[ ! -d "$src_dir" ]]; then
        warning "No IDM configuration directory found at: $src_dir"
        return 0
    fi
    
    # Find all JSON files
    local config_files=($(find "$src_dir" -name "*.json" -type f 2>/dev/null))
    
    if [[ ${#config_files[@]} -eq 0 ]]; then
        warning "No JSON configuration files found in $src_dir"
    else
        info "Found ${#config_files[@]} JSON configuration files to process"
        
        # Process each JSON file with variable substitution
        for file in "${config_files[@]}"; do
            local filename=$(basename "$file")
            local dest_file="$IDM_CONFIG_DIR/$filename"
            
            info "Processing JSON file: $filename with variable substitution..."
            
            # Backup existing file if it exists
            if [[ -f "$dest_file" ]]; then
                cp "$dest_file" "$dest_file.backup"
            fi
            
            # Apply variable substitution and copy to destination
            sed -e "s|{{IG_HOSTNAME}}|${IG_HOSTNAME}|g" \
                -e "s|{{IG_HTTPS_PORT}}|${IG_HTTPS_PORT}|g" \
                -e "s|{{AM_CONTEXT}}|${AM_CONTEXT}|g" \
                -e "s|{{AM_URL}}|${AM_URL}|g" \
                -e "s|{{REALM_NAME}}|${REALM_NAME}|g" \
                -e "s|{{DS_IDREPO_SERVER}}|${DS_IDREPO_SERVER}|g" \
                -e "s|{{DS_IDREPO_SERVER_LDAP_PORT}}|${DS_IDREPO_SERVER_LDAP_PORT}|g" \
                -e "s|{{DS_ADMIN_DN}}|${DS_ADMIN_DN}|g" \
                -e "s|{{LDAP_BIND_PASSWORD}}|${LDAP_BIND_PASSWORD}|g" \
                "$file" > "$dest_file"
            
            if [[ $? -eq 0 ]]; then
                success "Processed and copied: $filename"
                
                # Validate JSON syntax
                if python3 -m json.tool "$dest_file" >/dev/null 2>&1; then
                    info "  ✓ Valid JSON after substitution"
                else
                    warning "  ⚠ Invalid JSON syntax in $filename after substitution"
                fi
            else
                error "Failed to process: $filename"
                return 1
            fi
        done
    fi
    
    # Process boot.properties file if it exists
    local boot_props_src="$src_dir/resolver/boot.properties"
    if [[ -f "$boot_props_src" ]]; then
        local boot_props_dest="$IDM_EXTRACT_DIR/resolver/boot.properties"
        info "Processing boot.properties with variable substitution..."
        
        # Create resolver directory if it doesn't exist
        mkdir -p "$(dirname "$boot_props_dest")"
        
        # Backup existing file if it exists
        if [[ -f "$boot_props_dest" ]]; then
            cp "$boot_props_dest" "$boot_props_dest.backup"
        fi
        
        # Apply variable substitution to boot.properties
        sed -e "s|{{BOOT_PORT_HTTP}}|${BOOT_PORT_HTTP}|g" \
            -e "s|{{BOOT_PORT_HTTPS}}|${BOOT_PORT_HTTPS}|g" \
            -e "s|{{BOOT_PORT_MUTUALAUTH}}|${BOOT_PORT_MUTUALAUTH}|g" \
            -e "s|{{BOOT_HOST}}|${BOOT_HOST}|g" \
            "$boot_props_src" > "$boot_props_dest"
        
        if [[ $? -eq 0 ]]; then
            success "Processed and copied: boot.properties"
        else
            error "Failed to process: boot.properties"
            return 1
        fi
    else
        info "No boot.properties found in $src_dir/resolver/"
    fi
    
    # Copy system.properties if it exists
    local system_properties="$src_dir/system.properties"
    if [[ -f "$system_properties" ]]; then
        info "Copying system.properties..."
        
        # Backup existing system.properties if it exists
        if [[ -f "$IDM_CONFIG_DIR/system.properties" ]]; then
            cp "$IDM_CONFIG_DIR/system.properties" "$IDM_CONFIG_DIR/system.properties.backup"
        fi
        
        # Copy system.properties to conf directory
        if cp "$system_properties" "$IDM_CONFIG_DIR/"; then
            success "Copied: system.properties"
        else
            error "Failed to copy: system.properties"
        fi
    else
        info "No system.properties file found in $src_dir"
    fi
    
    success "Configuration files deployed"
}

# -----------------------------------------------------------------------------
# Start IDM with monitoring
# -----------------------------------------------------------------------------
function start_idm() {
    info "Starting IDM..."
    
    cd "$IDM_EXTRACT_DIR"
    
    # Start IDM in background
    info "Executing startup.sh..."
    JAVA_HOME="$IDM_JAVA_HOME" PATH="$IDM_JAVA_HOME/bin:$PATH" nohup ./startup.sh > /tmp/idm-startup.log 2>&1 &
    local idm_pid=$!
    
    info "IDM starting with PID: $idm_pid"
    
    # Monitor startup
    info "Monitoring IDM startup..."
    
    local max_wait=120
    local count=0
    local started=false
    
    while [[ $count -lt $max_wait ]]; do
        # Check if process is still running
        if ! kill -0 $idm_pid 2>/dev/null; then
            error "IDM process died during startup"
            cat /tmp/idm-startup.log
            return 1
        fi
        
        # Check if IDM is responding
        if curl -s -o /dev/null "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/info/ping" 2>/dev/null; then
            started=true
            break
        fi
        
        # Check logs for startup progress - try both log file names
        local log_files=("$IDM_LOGS_DIR/openidm.log" "$IDM_LOGS_DIR/idm0.log" "$IDM_LOGS_DIR/openidm0.log")
        for log_file in "${log_files[@]}"; do
            if [[ -f "$log_file" ]]; then
                if grep -q "OpenIDM ready" "$log_file"; then
                    info "Found 'OpenIDM ready' in $log_file"
                    started=true
                    break 2
                elif grep -q "ERROR\|SEVERE" "$log_file"; then
                    warning "Errors detected in $log_file during startup"
                fi
            fi
        done
        
        sleep 5
        ((count+=5))
        
        if [[ $((count % 20)) -eq 0 ]]; then
            info "Still waiting for IDM... ($count/$max_wait seconds)"
            
            # Debug information
            info "  Checking ping: http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/info/ping"
            info "  Available log files in $IDM_LOGS_DIR:"
            ls -la "$IDM_LOGS_DIR"/*.log 2>/dev/null | sed 's/^/    /' || echo "    No log files found"
        fi
    done
    
    if [[ "$started" == "true" ]]; then
        success "IDM started successfully"
        info "IDM is ready - endpoint verification skipped"
    else
        error "IDM failed to start after $max_wait seconds"
        
        # Show recent logs
        if [[ -f "$IDM_LOGS_DIR/idm0.log" ]]; then
            error "Recent log entries:"
            tail -50 "$IDM_LOGS_DIR/idm0.log" | grep -E "ERROR|WARN|SEVERE" || true
        fi
        
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Verify IDM endpoints
# -----------------------------------------------------------------------------
function verify_idm_endpoints() {
    info "Verifying IDM endpoints..."
    
    local endpoints=(
        "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/admin/index.html|Admin UI"
    )
    
    local all_good=true
    
    for endpoint in "${endpoints[@]}"; do
        IFS='|' read -r url name <<< "$endpoint"
        
        local status=$(curl -s -o /dev/null -w "%{http_code}" \
            -u "openidm-admin:$DEFAULT_PASSWORD" \
            --connect-timeout 10 \
            "$url" 2>/dev/null || echo "000")
        
        if [[ "$status" =~ ^(200|302)$ ]]; then
            success "$name: OK (HTTP $status)"
        else
            error "$name: Failed (HTTP $status)"
            info "  URL tested: $url"
            info "  Troubleshooting steps:"
            info "    1. Check if IDM is running: netstat -tuln | grep :$BOOT_PORT_HTTP"
            info "    2. Test basic connectivity: curl http://localhost:$BOOT_PORT_HTTP/openidm/info/ping"
            info "    3. Check hostname resolution: ping $IDM_HOSTNAME"
            all_good=false
        fi
    done
    
    # Test DS connectivity
    info "Testing DS connectivity from IDM..."
    local test_url="http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/managed/user?_queryFilter=true&_pageSize=1"
    
    if curl -s -u "openidm-admin:$DEFAULT_PASSWORD" "$test_url" 2>/dev/null | grep -q "result"; then
        success "DS connectivity: OK"
    else
        warning "DS connectivity: Unable to verify"
    fi
    
    if [[ "$all_good" == "true" ]]; then
        success "All IDM endpoints verified"
    else
        warning "Some IDM endpoints are not accessible"
    fi
}

# -----------------------------------------------------------------------------
# Main installation function
# -----------------------------------------------------------------------------
function main() {
    banner "PingIDM Installation"
    info "IDM URL: http://$IDM_HOSTNAME:$BOOT_PORT_HTTP"
    info "Installation time: $(date)"
    
    # Pre-installation checks
    validate_prerequisites
    check_idm_ports
    
    # Stop any running IDM
    stop_idm_if_running
    
    # Extract IDM
    extract_idm
    
    # Configure IDM
    configure_repository
    import_ds_certificate
    update_boot_properties
    copy_idm_config_files
    
    # Start IDM
    start_idm
    
    # Mark installation as complete
    INSTALLATION_COMPLETE=true
    rm -f "$IDM_EXTRACT_DIR/.new_installation"
    
    # Summary
    echo
    banner "PingIDM Installation Complete"
    info "Access points:"
    echo "  - Admin UI: http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/admin/"
    echo "  - Self Service: http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/ui/"
    echo "  - REST API: http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/"
    echo "  - Admin credentials: openidm-admin / [HIDDEN]"
    echo
}

# Execute main function
main "$@"