#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: ig8-improved.sh
# Description: Enhanced PingGateway installation with proper process tracking,
#              route validation, and comprehensive health checks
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
# Match only the product ZIP (PingGateway-<version>.zip), not the sample,
# dashboard and MCP ZIPs that ship alongside it.
IG_ZIP=$(find "${IG_SOFTWARE_DIR}" -name "PingGateway-[0-9]*.zip" -type f | sort -V | tail -n 1)
if [[ -z "$IG_ZIP" || ! -f "$IG_ZIP" ]]; then
    error "No PingGateway-<version>.zip file found in ${IG_SOFTWARE_DIR}"
    exit 1
fi
info "Using IG ZIP file: $IG_ZIP"

# Note: IG_DIR will be set dynamically after extraction when we know the actual directory name

# Process tracking
IG_PID_FILE="/tmp/platform8-ig.pid"
INSTALLATION_STATE=""

# -----------------------------------------------------------------------------
# Cleanup on failure
# -----------------------------------------------------------------------------
function cleanup_on_failure() {
    error "Installation failed at state: ${INSTALLATION_STATE:-UNKNOWN}"
    
    case "$INSTALLATION_STATE" in
        "IG_INSTALLED")
            warning "Removing incomplete IG installation..."
            rm -rf "$IG_DIR"
            ;;
        "KEYS_CREATED")
            warning "Removing IG security directory..."
            rm -rf "$IG_KEY_DIR"
            ;;
        "IG_RUNNING")
            warning "Stopping IG process..."
            shutdown_ig
            ;;
    esac
    
    rm -f "$IG_PID_FILE"
}

trap cleanup_on_failure ERR

# -----------------------------------------------------------------------------
# Pre-installation validation
# -----------------------------------------------------------------------------
function validate_prerequisites() {
    info "Validating prerequisites..."
    
    # Check IG ZIP
    if [[ ! -f "$IG_ZIP" ]]; then
        error "IG ZIP file not found: $IG_ZIP"
        return 1
    fi
    
    # Validate ZIP integrity
    if ! unzip -t "$IG_ZIP" >/dev/null 2>&1; then
        error "IG ZIP file is corrupted"
        return 1
    fi
    
    # Check DS is running (for dskeymgr)
    if [[ ! -x "$DSKEYMGR" ]]; then
        error "dskeymgr not found at: $DSKEYMGR"
        error "Please ensure DS is installed first"
        return 1
    fi
    
    # Check route files exist
    local route_dir="${SCRIPT_DIR}/ig/routes"
    if [[ ! -d "$route_dir" ]]; then
        warning "Route directory not found: $route_dir"
        warning "IG will start without pre-configured routes"
    else
        local route_count=$(ls -1 "$route_dir"/*.json 2>/dev/null | wc -l || echo 0)
        info "Found $route_count route files to deploy"
    fi
    
    # Check if IG is already running and stop it
    local ig_pids=$(pgrep -f "openig|identity-gateway|\.openig" 2>/dev/null || true)
    if [[ -n "$ig_pids" ]]; then
        warning "Found running IG processes: $ig_pids - stopping them..."
        shutdown_ig
        sleep 2
    fi
    
    # Check ports availability after stopping existing processes
    local ports=("$IG_HTTP_PORT" "$IG_LISTEN_PORT")
    local ports_in_use=()
    
    for port in "${ports[@]}"; do
        if netstat -tuln 2>/dev/null | grep -q ":$port "; then
            ports_in_use+=("$port")
        fi
    done
    
    if [[ ${#ports_in_use[@]} -gt 0 ]]; then
        error "The following IG ports are still in use after stopping processes: ${ports_in_use[*]}"
        return 1
    fi
    
    # Check Java version
    local java_version=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1)
    if [[ "$java_version" -lt 11 ]]; then
        error "Java 11 or higher required (found: $java_version)"
        return 1
    fi
    
    # Verify we can create required directories
    if ! mkdir -p "$BASE_INSTALL_DIR" 2>/dev/null; then
        error "Cannot create base directory: $BASE_INSTALL_DIR"
        return 1
    fi
    
    success "All prerequisites validated"
}

# -----------------------------------------------------------------------------
# Enhanced IG shutdown with proper cleanup
# -----------------------------------------------------------------------------
function shutdown_ig() {
    info "Stopping PingGateway..."
    
    local ig_stopped=false
    
    # Method 1: Use PID file if exists
    if [[ -f "$IG_PID_FILE" ]]; then
        local pid=$(cat "$IG_PID_FILE" 2>/dev/null)
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            info "Stopping IG process (PID: $pid)"
            kill -TERM "$pid" 2>/dev/null || true
            
            # Wait for graceful shutdown
            local count=0
            while [[ $count -lt 10 ]] && kill -0 "$pid" 2>/dev/null; do
                sleep 1
                ((count++)) || true
            done
            
            if ! kill -0 "$pid" 2>/dev/null; then
                ig_stopped=true
                rm -f "$IG_PID_FILE"
            fi
        fi
    fi
    
    # Method 2: Use stop script (suppress error output since PID file issues are common)
    # Try both the configured IG_DIR and the symlink location
    local stop_script_paths=(
        "${IG_DIR:-}/bin/stop.sh"
        "${BASE_INSTALL_DIR}/identity-gateway/bin/stop.sh"
    )

    if [[ "$ig_stopped" == "false" ]]; then
        for stop_script in "${stop_script_paths[@]}"; do
            if [[ -n "$stop_script" && -x "$stop_script" ]]; then
                info "Attempting to use stop.sh script at: $stop_script"
                if "$stop_script" >/dev/null 2>&1; then
                    info "IG stopped using stop.sh script"
                    ig_stopped=true
                    sleep 3
                    break
                else
                    warning "stop.sh script failed (PID file issue) - will try next method"
                fi
            fi
        done
    fi
    
    # Method 3: Find and kill by process pattern (look for both openig and java processes running IG)
    if [[ "$ig_stopped" == "false" ]]; then
        local ig_pids=$(pgrep -f "openig|identity-gateway|\.openig" 2>/dev/null || true)
        if [[ -n "$ig_pids" ]]; then
            info "Found running IG processes: $ig_pids - terminating them..."
            for pid in $ig_pids; do
                ( kill -TERM "$pid" 2>/dev/null ) || true
            done
            
            # Wait for graceful termination
            sleep 5
            
            # Force kill if still running
            ig_pids=$(pgrep -f "openig|identity-gateway|\.openig" 2>/dev/null || true)
            if [[ -n "$ig_pids" ]]; then
                warning "Force killing remaining IG processes: $ig_pids"
                for pid in $ig_pids; do
                    ( kill -9 "$pid" 2>/dev/null ) || true
                done
            fi
            ig_stopped=true
        fi
    fi
    
    # Always clean up PID file regardless of shutdown method
    if [[ -f "$IG_PID_FILE" ]]; then
        info "Cleaning up IG PID file: $IG_PID_FILE"
        rm -f "$IG_PID_FILE"
    fi
    
    # Clean up any additional PID files that might exist
    rm -f /tmp/*ig*.pid /tmp/platform8-ig*.pid 2>/dev/null || true
    
    if [[ "$ig_stopped" == "true" ]]; then
        success "PingGateway stopped successfully"
    else
        warning "PingGateway may not have stopped completely, but PID files cleaned"
    fi
}

# -----------------------------------------------------------------------------
# Clear previous IG installation
# -----------------------------------------------------------------------------
function clear_ig() {
    info "Removing previous IG installation..."

    # Ensure IG is stopped
    shutdown_ig

    # Remove symlink if it exists
    local symlink_path="${BASE_INSTALL_DIR}/identity-gateway"
    if [[ -L "$symlink_path" ]]; then
        info "Removing IG symlink: $symlink_path"
        rm "$symlink_path"
    fi

    # Remove all versioned IG directories
    shopt -s nullglob
    local ig_patterns=("${BASE_INSTALL_DIR}"/identity-gateway-* "${BASE_INSTALL_DIR}"/PingGateway-*)
    for dir in "${ig_patterns[@]}"; do
        if [[ -d "$dir" && ! -L "$dir" ]]; then
            info "Removing versioned IG directory: $dir"
            rm -rf "$dir"
        fi
    done
    shopt -u nullglob

    # Remove configuration and security directories
    local dirs_to_remove=(
        "$IG_KEY_DIR"
        "$IG_CFG_DIR"
    )

    for dir in "${dirs_to_remove[@]}"; do
        if [[ -d "$dir" ]]; then
            rm -rf "$dir"
            info "Removed: $dir"
        fi
    done

    # Clean up any temp files
    rm -f /tmp/ig-*.log
    rm -f "$IG_PID_FILE"

    success "Previous IG installation cleaned up"
}

# -----------------------------------------------------------------------------
# Prepare TLS keys with validation
# -----------------------------------------------------------------------------
function prepare_keys() {
    info "Preparing TLS keys for IG..."
    
    INSTALLATION_STATE="KEYS_CREATION"
    
    # Create key directory with proper permissions
    mkdir -p "$IG_KEY_DIR"
    chmod 700 "$IG_KEY_DIR"
    
    # Create PIN file securely
    info "Creating keystore PIN file..."
    echo -n "$DEFAULT_PASSWORD" > "$IG_KEYSTORE_PIN_FILE"
    chmod 600 "$IG_KEYSTORE_PIN_FILE"
    
    # Validate PIN file
    if [[ ! -f "$IG_KEYSTORE_PIN_FILE" ]] || [[ ! -s "$IG_KEYSTORE_PIN_FILE" ]]; then
        error "Failed to create PIN file"
        return 1
    fi
    
    # Generate TLS key pair
    info "Generating TLS key pair..."
    if ! "$DSKEYMGR" create-tls-key-pair \
        --deploymentId "$DS_DEPLOYMENT_ID" \
        --deploymentIdPassword "$DS_ADMIN_PASSWORD" \
        --keyStoreFile "$IG_KEYSTORE_FILE" \
        --keyStorePassword:file "$IG_KEYSTORE_PIN_FILE" \
        --hostname "$IG_HOSTNAME" \
        --subjectDn "CN=$IG_HOSTNAME,O=ForgeRock"; then
        error "Failed to generate TLS key pair"
        return 1
    fi
    
    success "TLS key pair generated"
    
    # Verify keystore
    info "Verifying keystore contents..."
    if keytool -list -keystore "$IG_KEYSTORE_FILE" \
               -storepass:file "$IG_KEYSTORE_PIN_FILE" \
               -v 2>&1 | grep -q "Alias name:"; then
        success "Keystore verified"
        
        # Display key info
        keytool -list -keystore "$IG_KEYSTORE_FILE" \
                -storepass:file "$IG_KEYSTORE_PIN_FILE" | grep -E "Alias|Entry type|Certificate fingerprint"
    else
        error "Keystore verification failed"
        return 1
    fi
    
    # Export CA certificate
    info "Exporting CA certificate..."
    if ! "$DSKEYMGR" export-ca-cert \
        --deploymentId "$DS_DEPLOYMENT_ID" \
        --deploymentIdPassword "$DS_ADMIN_PASSWORD" \
        --outputFile "$IG_CA_CERT_FILE"; then
        error "Failed to export CA certificate"
        return 1
    fi
    
    # Verify CA cert
    if [[ -f "$IG_CA_CERT_FILE" ]]; then
        success "CA certificate exported"
        
        # Display cert info
        openssl x509 -in "$IG_CA_CERT_FILE" -noout -subject -dates | sed 's/^/  /'
    else
        error "CA certificate file not created"
        return 1
    fi
    
    INSTALLATION_STATE="KEYS_CREATED"
}

# -----------------------------------------------------------------------------
# Install IG with validation
# -----------------------------------------------------------------------------
function install_ig() {
    info "Installing PingGateway..."
    
    INSTALLATION_STATE="IG_INSTALLATION"
    
    # Create base directory
    mkdir -p "$BASE_INSTALL_DIR"
    
    # Extract IG
    info "Extracting IG package..."
    if ! unzip -q -o "$IG_ZIP" -d "$BASE_INSTALL_DIR"; then
        error "Failed to extract IG"
        return 1
    fi

    # Dynamically detect the extracted directory name.
    # PingGateway 2025.x ZIPs unpacked to "identity-gateway-<version>".
    # PingGateway 2026.x ZIPs unpack to "ping-gateway-<version>" (lowercase, hyphenated).
    # Take the name from the ZIP itself, so a directory left over from an older
    # version is never picked up by mistake.
    local ig_top_dir
    ig_top_dir=$(unzip -Z1 "$IG_ZIP" | awk -F/ '!seen {print $1; seen=1}')
    local EXTRACTED_IG_DIR="${BASE_INSTALL_DIR}/${ig_top_dir}"

    if [[ -z "$EXTRACTED_IG_DIR" || ! -d "$EXTRACTED_IG_DIR" ]]; then
        error "Could not find extracted IG directory in ${BASE_INSTALL_DIR}"
        return 1
    fi

    info "Found extracted IG directory: ${EXTRACTED_IG_DIR}"

    # Create symlink to consistent location for easier management
    local SYMLINK_PATH="${BASE_INSTALL_DIR}/identity-gateway"
    if [[ -L "$SYMLINK_PATH" ]]; then
        info "Removing existing symlink: $SYMLINK_PATH"
        rm "$SYMLINK_PATH"
    elif [[ -e "$SYMLINK_PATH" ]]; then
        warning "Found existing directory (not symlink) at $SYMLINK_PATH - removing"
        rm -rf "$SYMLINK_PATH"
    fi

    info "Creating symlink: $SYMLINK_PATH -> $EXTRACTED_IG_DIR"
    ln -s "$EXTRACTED_IG_DIR" "$SYMLINK_PATH"

    # Use symlink path for consistency
    IG_DIR="$SYMLINK_PATH"
    info "Using IG installation directory: ${IG_DIR} (symlink to ${EXTRACTED_IG_DIR})"

    # Verify extraction
    if [[ ! -x "${IG_DIR}/bin/start.sh" ]]; then
        error "IG extraction incomplete - start.sh not found at ${IG_DIR}/bin/start.sh"
        return 1
    fi
    
    # Make all scripts executable
    chmod +x "${IG_DIR}/bin/"*.sh
    
    # Create configuration directories
    mkdir -p "$IG_CONFIG" "$IG_ROUTES" "$IG_TMP_DIR"
    
    success "IG installed to: $IG_DIR"
    
    INSTALLATION_STATE="IG_INSTALLED"
}

# -----------------------------------------------------------------------------
# Function: replace_placeholders
# Description: Replace placeholders in configuration files with actual values
# -----------------------------------------------------------------------------
function replace_placeholders() {
    local file="$1"
    info "Replacing placeholders in $(basename "$file")"
    
    # Check if file exists and is writable
    if [[ ! -f "$file" ]]; then
        error "File not found: $file"
        return 1
    fi
    
    if [[ ! -w "$file" ]]; then
        error "File not writable: $file"
        return 1
    fi
    
    # Replace IG-specific placeholders
    sed -i "s|{{IG_KEY_DIR}}|${IG_KEY_DIR:-}|g" "$file" || { error "Failed to replace IG_KEY_DIR in $file"; return 1; }
    sed -i "s|{{IG_KEYSTORE_FILE}}|${IG_KEYSTORE_FILE:-}|g" "$file" || { error "Failed to replace IG_KEYSTORE_FILE in $file"; return 1; }
    sed -i "s|\"{{IG_HTTP_PORT}}\"|${IG_HTTP_PORT:-7080}|g" "$file" || { error "Failed to replace quoted IG_HTTP_PORT in $file"; return 1; }
    sed -i "s|\"{{IG_LISTEN_PORT}}\"|${IG_LISTEN_PORT}|g" "$file" || { error "Failed to replace IG_LISTEN_PORT in $file"; return 1; }
    sed -i "s|\"{{IG_HTTPS_PORT}}\"|${IG_HTTPS_PORT:-9443}|g" "$file" || { error "Failed to replace quoted IG_HTTPS_PORT in $file"; return 1; }
    sed -i "s|{{IG_HTTP_PORT}}|${IG_HTTP_PORT:-7080}|g" "$file" || { error "Failed to replace IG_HTTP_PORT in $file"; return 1; }
    sed -i "s|{{IG_HTTPS_PORT}}|${IG_HTTPS_PORT:-9443}|g" "$file" || { error "Failed to replace IG_HTTPS_PORT in $file"; return 1; }
    
    # Replace hostname placeholders
    sed -i "s|{{AM_HOSTNAME}}|${AM_HOSTNAME:-am.example.com}|g" "$file" || { error "Failed to replace AM_HOSTNAME in $file"; return 1; }
    sed -i "s|{{IDM_HOSTNAME}}|${IDM_HOSTNAME:-openidm.example.com}|g" "$file" || { error "Failed to replace IDM_HOSTNAME in $file"; return 1; }
    sed -i "s|{{PLATFORM_HOSTNAME}}|${PLATFORM_HOSTNAME:-platform.example.com}|g" "$file" || { error "Failed to replace PLATFORM_HOSTNAME in $file"; return 1; }
    
    # Replace port placeholders
    sed -i "s|{{TOMCAT_HTTP_PORT}}|${TOMCAT_HTTP_PORT:-8081}|g" "$file" || { error "Failed to replace TOMCAT_HTTP_PORT in $file"; return 1; }
    sed -i "s|{{IDM_HTTP_PORT}}|${BOOT_PORT_HTTP:-8080}|g" "$file" || { error "Failed to replace IDM_HTTP_PORT in $file"; return 1; }

    # Replace AM context placeholder
    sed -i "s|{{AM_CONTEXT}}|${AM_CONTEXT:-am}|g" "$file" || { error "Failed to replace AM_CONTEXT in $file"; return 1; }

    # Replace sample app placeholders
    sed -i "s|{{APP_HOSTNAME}}|${APP_HOSTNAME:-app.example.com}|g" "$file" || { error "Failed to replace APP_HOSTNAME in $file"; return 1; }
    sed -i "s|{{IG_SAMPLE_APP_HTTP_PORT}}|${IG_SAMPLE_APP_HTTP_PORT:-4001}|g" "$file" || { error "Failed to replace IG_SAMPLE_APP_HTTP_PORT in $file"; return 1; }

    # Replace PingAuthorize placeholders
    sed -i "s|{{PAZ_HOSTNAME}}|${PAZ_HOSTNAME:-paz.example.com}|g" "$file" || { error "Failed to replace PAZ_HOSTNAME in $file"; return 1; }
    sed -i "s|{{PAZ_HTTPS_PORT}}|${PAZ_HTTPS_PORT:-7443}|g" "$file" || { error "Failed to replace PAZ_HTTPS_PORT in $file"; return 1; }

    # Sideband header name — must match what paz.sh configured on the
    # PAZ Sideband API HTTP Servlet Extension (shared-secret-header-name).
    sed -i "s|{{PAZ_SIDEBAND_HEADER_NAME}}|${PAZ_SIDEBAND_HEADER_NAME:-CLIENT-TOKEN}|g" "$file" || { error "Failed to replace PAZ_SIDEBAND_HEADER_NAME in $file"; return 1; }

    # Replace PAZ Sideband shared secret (base64-encoded at install time for
    # SystemAndEnvSecretStore consumption by the native PingAuthorizeFilter).
    # PAZ_SIDEBAND_SECRET is the single source of truth — set in platformconfig.env.
    if [[ -z "${PAZ_SIDEBAND_SECRET:-}" ]]; then
        error "PAZ_SIDEBAND_SECRET is not set — add it to platformconfig.env"
        return 1
    fi
    local paz_sideband_b64
    paz_sideband_b64=$(printf '%s' "${PAZ_SIDEBAND_SECRET}" | base64 -w0)
    sed -i "s|{{PAZ_SIDEBAND_SECRET_B64}}|${paz_sideband_b64}|g" "$file" || { error "Failed to replace PAZ_SIDEBAND_SECRET_B64 in $file"; return 1; }

    success "Placeholders replaced in $(basename "$file")"
}

# -----------------------------------------------------------------------------
# Copy and validate configuration files
# -----------------------------------------------------------------------------
function copy_ig_files() {
    info "Deploying IG configuration files..."
    
    local src_dir="${SCRIPT_DIR}/ig"
    local files_copied=0
    
    # Copy main config
    if [[ -f "$src_dir/config.json" ]]; then
        if sed "s|{{IG_CONFIG}}|${IG_CONFIG}|g" "$src_dir/config.json" > "$IG_CONFIG/config.json" &&
           cp "$src_dir/landing.html" "$IG_CONFIG/landing.html"; then
            success "Main config deployed"
            files_copied=$((files_copied + 1))
        else
            error "Failed to copy main config"
        fi
    else
        error "Config file not found: $src_dir/config.json"
    fi

    
    # Copy admin.json
    info "Attempting to copy admin.json from $src_dir/admin.json to $IG_CONFIG/"
    if [[ -f "$src_dir/admin.json" ]]; then
        info "admin.json file exists, attempting copy..."
        if cp "$src_dir/admin.json" "$IG_CONFIG/"; then
            files_copied=$((files_copied + 1))
            success "Admin config deployed"
            
            # Replace placeholders in admin.json
            if [[ -f "${IG_CONFIG}/admin.json" ]]; then
                replace_placeholders "${IG_CONFIG}/admin.json"
            fi
        else
            error "Failed to copy admin.json"
        fi
    else
        warning "Admin config file not found: $src_dir/admin.json"
    fi
    
    # Copy logback.xml
    info "Attempting to copy logback.xml..."
    if [[ -f "$src_dir/logback.xml" ]]; then
        if cp "$src_dir/logback.xml" "$IG_CONFIG/"; then
            files_copied=$((files_copied + 1))
            success "Logging config deployed"
        else
            error "Failed to copy logback.xml"
        fi
    else
        warning "logback.xml not found: $src_dir/logback.xml"
    fi
    
    # Copy Groovy scripts
    local scripts_src="$src_dir/scripts/groovy"
    local scripts_dest="${IG_CFG_DIR}/scripts/groovy"
    info "Attempting to copy Groovy scripts from $scripts_src to $scripts_dest..."
    if [[ -d "$scripts_src" ]]; then
        mkdir -p "$scripts_dest"
        local script_count=0
        shopt -s nullglob
        for script_file in "$scripts_src"/*.groovy; do
            local script_name=$(basename "$script_file")
            if cp "$script_file" "$scripts_dest/"; then
                success "Groovy script deployed: $script_name"
                script_count=$((script_count + 1))
            else
                error "Failed to copy Groovy script: $script_name"
            fi
        done
        shopt -u nullglob
        if [[ $script_count -gt 0 ]]; then
            success "Deployed $script_count Groovy scripts"
        fi
    else
        warning "No Groovy scripts directory found: $scripts_src"
    fi

    # Deploy env.sh for IG agent secrets
    # IG start.sh looks for env.sh at ${INSTANCE_DIR}/bin/env.sh
    local env_src="$src_dir/env.sh"
    local env_dest="$IG_CFG_DIR/bin/env.sh"
    if [[ -f "$env_src" ]]; then
        mkdir -p "$IG_CFG_DIR/bin"
        if cp "$env_src" "$env_dest"; then
            # Template placeholders (PAZ_SIDEBAND_SECRET_B64 etc.)
            replace_placeholders "$env_dest"
            chmod 600 "$env_dest"
            success "env.sh deployed to $env_dest"
        else
            error "Failed to copy env.sh"
        fi
    else
        warning "env.sh not found: $env_src"
    fi

    # Copy routes
    local route_src="$src_dir/routes"
    info "Attempting to copy routes from $route_src to $IG_ROUTES..."
    if [[ -d "$route_src" ]]; then
        info "Deploying route definitions..."
        
        local route_count=0
        local invalid_routes=()
        
        shopt -s nullglob
        for file in "$route_src"/*.json; do
            local route_name=$(basename "$file")
            
            if cp "$file" "$IG_ROUTES/"; then
                success "Route deployed: $route_name"
                route_count=$((route_count + 1))
                
                # Replace placeholders in route files
                if [[ -f "${IG_ROUTES}/${route_name}" ]]; then
                    replace_placeholders "${IG_ROUTES}/${route_name}"
                fi
            else
                error "Failed to copy route: $route_name"
            fi
        done
        shopt -u nullglob
        
        if [[ $route_count -gt 0 ]]; then
            success "Deployed $route_count routes"
        fi
        
        if [[ ${#invalid_routes[@]} -gt 0 ]]; then
            error "Found ${#invalid_routes[@]} invalid route files:"
            for route in "${invalid_routes[@]}"; do
                echo "  - $route"
            done
        fi
    else
        warning "No routes directory found"
    fi
    
    if [[ $files_copied -eq 0 ]]; then
        error "No configuration files were deployed"
        return 1
    fi
    
    success "Configuration deployment complete"
}

# -----------------------------------------------------------------------------
# Start IG with proper tracking
# -----------------------------------------------------------------------------
function start_ig() {
    info "Starting PingGateway..."
    
    INSTALLATION_STATE="IG_STARTING"
    
    # Clean any stale PID file
    rm -f "$IG_PID_FILE"
    
    # Set IG environment variables
    export IG_INSTANCE_DIR="$IG_CFG_DIR"

    # Source env.sh for agent secrets (AGENT_SECRET_ID)
    # Note: IG start.sh also sources this automatically from ${INSTANCE_DIR}/bin/env.sh
    if [[ -f "$IG_CFG_DIR/bin/env.sh" ]]; then
        source "$IG_CFG_DIR/bin/env.sh"
        info "Loaded IG environment variables from bin/env.sh"
    elif [[ -f "$IG_CFG_DIR/env.sh" ]]; then
        source "$IG_CFG_DIR/env.sh"
        info "Loaded IG environment variables from env.sh"
    else
        warning "env.sh not found at $IG_CFG_DIR/bin/env.sh - agent auth may not work"
    fi

    # Start IG. PingGateway's start.sh reads the instance dir from argv[1]
    # (NOT from $IG_INSTANCE_DIR); without an arg it falls back to $HOME/.openig,
    # which is wrong when IG_CFG_DIR is anywhere else (e.g. /ping/openig).
    cd "$IG_DIR"
    info "Executing start.sh with instance dir: $IG_CFG_DIR"
    nohup ./bin/start.sh "$IG_CFG_DIR" > /tmp/ig-startup-$$.log 2>&1 &
    local ig_pid=$!
    
    # Save PID
    echo "$ig_pid" > "$IG_PID_FILE"
    
    info "IG starting with PID: $ig_pid"
    
    # Monitor startup
    local max_wait=30
    local count=0
    local started=false
    
    while [[ $count -lt $max_wait ]]; do
        # Check if process is still running
        if ! kill -0 "$ig_pid" 2>/dev/null; then
            error "IG process died during startup"
            cat /tmp/ig-startup-$.log
            rm -f "$IG_PID_FILE"
            return 1
        fi
        
        # Check both HTTP and HTTPS ports (IG might bind HTTP first)
        if netstat -tuln 2>/dev/null | grep -q ":${IG_HTTP_PORT} " || netstat -tuln 2>/dev/null | grep -q ":${IG_LISTEN_PORT} "; then
            started=true
            break
        fi
        
        sleep 1
        ((count+=1))

        if [[ $((count % 5)) -eq 0 ]]; then
            info "Waiting for IG to start... ($count/$max_wait seconds)"
        fi
    done
    
    if [[ "$started" == "true" ]]; then
        success "PingGateway started successfully"
        INSTALLATION_STATE="IG_RUNNING"
    else
        error "IG failed to start after $max_wait seconds"
        
        # Show startup log
        if [[ -f /tmp/ig-startup-$.log ]]; then
            error "Startup log:"
            tail -50 /tmp/ig-startup-$.log
        fi
        
        return 1
    fi
    
    # Clean up startup log
    rm -f /tmp/ig-startup-$.log
}

# -----------------------------------------------------------------------------
# Comprehensive health checks
# -----------------------------------------------------------------------------
function verify_ig_health() {
    info "Performing IG health checks..."
    
    local all_good=true
    
    # Basic connectivity checks
    info "Checking IG endpoints..."
    local endpoints=(
        "http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/ping|IG HTTP Ping"
        "https://$IG_HOSTNAME:$IG_LISTEN_PORT/openig/ping|IG HTTPS Ping"
        "http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/api/info|IG API Info"
    )
    
    for endpoint in "${endpoints[@]}"; do
        IFS='|' read -r url name <<< "$endpoint"
        
        local status=$(curl -s -o /dev/null -w "%{http_code}" \
                      --cacert "$IG_CA_CERT_FILE" \
                      --max-time 5 \
                      "$url" 2>/dev/null || echo "000")
        
        if [[ "$status" == "200" ]]; then
            success "$name: OK (HTTP $status)"
        else
            error "$name: Failed (HTTP $status)"
            all_good=false
        fi
    done
    
    # Check deployed routes
    info "Checking deployed routes..."
    if [[ -d "$IG_ROUTES" ]]; then
        local route_count=$(ls -1 "$IG_ROUTES"/*.json 2>/dev/null | wc -l)
        info "Routes configured: $route_count"
        
        # Test specific routes if they exist
        if [[ -f "$IG_ROUTES/99-default.json" ]]; then
            local default_status=$(curl -s -o /dev/null -w "%{http_code}" \
                                  "http://$IG_HOSTNAME:$IG_HTTP_PORT/" 2>/dev/null || echo "000")
            if [[ "$default_status" =~ ^(200|302)$ ]]; then
                success "Default route: Active"
            else
                warning "Default route: Not responding (HTTP $default_status)"
            fi
        fi
        
        # Platform UI route
        if [[ -f "$IG_ROUTES/20-platform.json" ]]; then
            local platform_status=$(curl -s -o /dev/null -w "%{http_code}" \
                                   "https://$IG_HOSTNAME:$IG_LISTEN_PORT/platform-ui/" 2>/dev/null || echo "000")
            if [[ "$platform_status" =~ ^(200|302)$ ]]; then
                success "Platform UI route: Active"
            else
                warning "Platform UI route: Not responding (HTTP $platform_status)"
            fi
        fi
    fi
    
    # Check process health
    if [[ -f "$IG_PID_FILE" ]]; then
        local pid=$(cat "$IG_PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            # Get process info
            local cpu=$(ps -p "$pid" -o %cpu= | tr -d ' ')
            local mem=$(ps -p "$pid" -o %mem= | tr -d ' ')
            local etime=$(ps -p "$pid" -o etime= | tr -d ' ')
            
            info "Process health (PID: $pid):"
            echo "  - CPU Usage: ${cpu}%"
            echo "  - Memory Usage: ${mem}%"
            echo "  - Uptime: $etime"
        fi
    fi
    
    # Check logs for errors
    local log_file="$IG_DIR/logs/route-system.log"
    if [[ -f "$log_file" ]]; then
        local recent_errors=$(tail -100 "$log_file" 2>/dev/null | grep -c "ERROR" || echo 0)
        if [[ $recent_errors -gt 0 ]]; then
            warning "Found $recent_errors errors in recent logs"
        else
            success "No recent errors in logs"
        fi
    fi
    
    if [[ "$all_good" == "true" ]]; then
        success "All health checks passed"
    else
        error "Some health checks failed"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Display ready message
# -----------------------------------------------------------------------------
function show_ready() {
    echo
    banner "PingGateway Installation Complete"
    info "IG is ready and listening on:"
    echo "  • HTTP:  http://$IG_HOSTNAME:$IG_HTTP_PORT"
    echo "  • HTTPS: https://$IG_HOSTNAME:$IG_LISTEN_PORT"
    echo
    info "Configuration:"
    echo "  • Config directory: $IG_CONFIG"
    echo "  • Routes directory: $IG_ROUTES"
    echo "  • Temp directory: $IG_TMP_DIR"
    echo
    info "Management:"
    echo "  • API Info: http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/api/info"
    echo "  • Health check: http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/ping"
    echo
    info "Next steps:"
    echo "  1. Deploy additional routes as needed"
    echo "  2. Configure handlers and filters"
    echo "  3. Set up monitoring and logging"
    echo "  4. Run platform UI installation: bash $UI_SCRIPT"
    echo
}

# -----------------------------------------------------------------------------
# Main execution
# -----------------------------------------------------------------------------
function main() {
    banner "PingGateway Installation"
    info "IG ZIP: $(basename "$IG_ZIP")"
    info "Installation time: $(date)"
    
    # Validate prerequisites
    validate_prerequisites

    # Clean up previous installation
    clear_ig

    # Prepare TLS keys
    prepare_keys

    # Install IG
    install_ig

    # Deploy configuration
    copy_ig_files
    
    # Start IG
    start_ig
    
    # Verify health
    verify_ig_health
    
    # Show ready message
    show_ready
    
    # Clear trap on success
    trap - ERR
}

# Execute main function
main "$@"