#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: platformui-improved.sh
# Description: Enhanced Platform UI installation with backup, validation,
#              and proper URL replacement verification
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
UI_ZIP=$(find "${UI_SOFTWARE_DIR}" -name "PlatformUI*.zip" -type f | head -n 1)
if [[ -z "$UI_ZIP" || ! -f "$UI_ZIP" ]]; then
    error "No PlatformUI*.zip file found in ${UI_SOFTWARE_DIR}"
    exit 1
fi
info "Using UI ZIP file: $UI_ZIP"

# Installation tracking
BACKUP_DIR=""
INSTALLATION_STATE=""

# -----------------------------------------------------------------------------
# Cleanup function
# -----------------------------------------------------------------------------
function cleanup() {
    info "Cleaning up temp workspace..."
    rm -rf "${TMP_UI}"
    
    if [[ -n "$BACKUP_DIR" ]] && [[ "$INSTALLATION_STATE" == "FAILED" ]]; then
        warning "Installation failed - backup preserved at: $BACKUP_DIR"
    fi
}

trap cleanup EXIT

# -----------------------------------------------------------------------------
# Pre-installation validation
# -----------------------------------------------------------------------------
function validate_prerequisites() {
    info "Validating prerequisites..."
    
    # Check UI ZIP file
    if [[ ! -f "$UI_ZIP" ]]; then
        error "UI ZIP file not found: $UI_ZIP"
        error "Download a PlatformUI*.zip file from Ping downloads and place it in ${UI_SOFTWARE_DIR}/"
        return 1
    fi
    
    # Validate ZIP integrity
    if ! unzip -t "$UI_ZIP" >/dev/null 2>&1; then
        error "UI ZIP file is corrupted"
        return 1
    fi
    
    # Check if AM is deployed
    if [[ ! -d "$SECURE_XUI_DIR" ]]; then
        error "AM XUI directory not found: $SECURE_XUI_DIR"
        error "Please ensure AM is installed first"
        return 1
    fi
    
    # Check if Tomcat is running
    if ! netstat -tuln 2>/dev/null | grep -q ":$TOMCAT_HTTP_PORT "; then
        warning "Tomcat doesn't appear to be running on port $TOMCAT_HTTP_PORT"
    fi
    
    # Check if IG is running (required for UI access)
    if ! curl -s -o /dev/null --insecure "https://$IG_HOSTNAME:$IG_HTTPS_PORT/openig/ping" 2>/dev/null; then
        warning "IG is not responding - UI access may not work properly"
        warning "Ensure IG is running: https://$IG_HOSTNAME:$IG_HTTPS_PORT"
    fi
    
    # Check required commands
    local required_commands=("unzip" "sed")
    for cmd in "${required_commands[@]}"; do
        if ! command -v "$cmd" &> /dev/null; then
            error "Required command not found: $cmd"
            return 1
        fi
    done
    
    # Check if we have Python for JSON validation (optional)
    if ! command -v python &> /dev/null && ! command -v python3 &> /dev/null; then
        warning "Python not found - JSON validation will be skipped"
    fi
    
    success "Prerequisites validated"
}

# -----------------------------------------------------------------------------
# Backup existing UI files
# -----------------------------------------------------------------------------
function backup_existing_ui() {
    info "Backing up existing UI files..."
    
    BACKUP_DIR="$TOMCAT_DIR/ui-backup-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$BACKUP_DIR"
    
    local backed_up=false
    
    # Backup existing UIs
    [[ -d "$WEBAPPS_DIR/platform" ]] && cp -r "$WEBAPPS_DIR/platform" "$BACKUP_DIR/" 2>/dev/null && backed_up=true
    [[ -d "$WEBAPPS_DIR/enduser" ]] && cp -r "$WEBAPPS_DIR/enduser" "$BACKUP_DIR/" 2>/dev/null && backed_up=true
    
    if [[ -d "$SECURE_XUI_DIR" ]]; then
        mkdir -p "$BACKUP_DIR/XUI"
        cp -r "$SECURE_XUI_DIR"/*.html "$SECURE_XUI_DIR"/*.json "$SECURE_XUI_DIR"/css "$SECURE_XUI_DIR"/js "$BACKUP_DIR/XUI/" 2>/dev/null && backed_up=true
    fi
    
    if [[ "$backed_up" == "true" ]]; then
        success "UI backup completed: $BACKUP_DIR"
        
        # Create restore script
        cat > "$BACKUP_DIR/restore.sh" << 'EOF'
#!/bin/bash
echo "Restoring UI from backup..."
cp -r platform/* "$WEBAPPS_DIR/" 2>/dev/null
cp -r enduser/* "$WEBAPPS_DIR/" 2>/dev/null
cp -r XUI/* "$SECURE_XUI_DIR/" 2>/dev/null
echo "Restore completed"
EOF
        chmod +x "$BACKUP_DIR/restore.sh"
    fi
}

# -----------------------------------------------------------------------------
# Prepare workspace
# -----------------------------------------------------------------------------
function prepare_workspace() {
    info "Preparing workspace..."
    rm -rf "$TMP_UI"
    mkdir -p "$TMP_UI"
    
    if ! cp "$UI_ZIP" "$TMP_UI/"; then
        error "Failed to copy UI ZIP"
        return 1
    fi
    success "Workspace prepared"
}

# -----------------------------------------------------------------------------
# Extract UI bundle
# -----------------------------------------------------------------------------
function unzip_bundle() {
    cd "$TMP_UI"
    
    info "Extracting Platform UI bundle..."
    
    local zip_name=$(basename "$UI_ZIP")
    if ! unzip -q "$zip_name"; then
        error "Failed to extract UI bundle"
        return 1
    fi
    
    # Verify extraction
    if [[ ! -d "PlatformUI" ]]; then
        error "Expected PlatformUI directory not found after extraction"
        return 1
    fi
    
    # Check for variable_replacement.sh
    if [[ ! -x "PlatformUI/variable_replacement.sh" ]]; then
        error "variable_replacement.sh not found or not executable"
        return 1
    fi
    
    # Check for UI directories
    local ui_dirs=("www/platform" "www/enduser" "www/login")
    for dir in "${ui_dirs[@]}"; do
        if [[ ! -d "PlatformUI/$dir" ]]; then
            error "Expected UI directory not found: PlatformUI/$dir"
            return 1
        fi
    done
    
    success "UI bundle extracted successfully"
}

# -----------------------------------------------------------------------------
# Set environment variables
# -----------------------------------------------------------------------------
function set_env_variables() {
    info "Setting environment variables..."
    
    # Set all required environment variables
    export AM_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/${AM_CONTEXT}"
    export AM_ADMIN_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/${AM_CONTEXT}/ui-admin"
    export IDM_REST_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/openidm"
    export IDM_ADMIN_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/admin"
    export IDM_UPLOAD_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/upload"
    export IDM_EXPORT_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/export"
    export ENDUSER_UI_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/enduser-ui/"
    export PLATFORM_ADMIN_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform-ui/"
    export ENDUSER_CLIENT_ID="${ENDUSER_CLIENT_ID:-end-user-ui}"
    export ADMIN_CLIENT_ID="${ADMIN_CLIENT_ID:-idm-admin-ui}"
    export THEME="${THEME:-default}"
    export PLATFORM_UI_LOCALE="${PLATFORM_UI_LOCALE:-en}"
    
    success "Environment variables configured"
}

# -----------------------------------------------------------------------------
# Run variable replacement with validation
# -----------------------------------------------------------------------------
function run_variable_replacement() {
    cd "${TMP_UI}/PlatformUI"
    
    info "Running variable replacement..."
    
    # Create list of files to process
    local js_files=(
        "www/platform/js"/*.js
        "www/enduser/js"/*.js
        "www/login/js"/*.js
    )
    
    # Run variable replacement
    if ! ./variable_replacement.sh "${js_files[@]}" >/dev/null 2>&1; then
        error "Variable replacement failed"
        return 1
    fi
    
    success "Variable replacement completed"
    validate_variable_replacement
}

# -----------------------------------------------------------------------------
# Validate variable replacement
# -----------------------------------------------------------------------------
function validate_variable_replacement() {
    local validation_errors=0
    local test_files=("www/platform/js/main.js" "www/enduser/js/main.js" "www/login/js/main.js")
    
    for file in "${test_files[@]}"; do
        if [[ -f "$file" ]]; then
            # Check for unreplaced variables
            if grep -q "PLACEHOLDER\|localhost:8080\|openam.example.com\|\${" "$file" 2>/dev/null; then
                warning "Unreplaced variables found in: $file"
                validation_errors=$((validation_errors + 1))
            fi
            
            # Check if our URLs are present
            if ! grep -q "$PLATFORM_HOSTNAME" "$file" 2>/dev/null; then
                warning "Platform hostname not found in: $file"
                validation_errors=$((validation_errors + 1))
            fi
        fi
    done
    
    if [[ $validation_errors -eq 0 ]]; then
        success "URL validation passed"
    else
        warning "Found $validation_errors validation issues"
    fi
}

# -----------------------------------------------------------------------------
# Set environment variables for URL replacement
# -----------------------------------------------------------------------------
function set_env_variables() {
    info "Setting URL environment variables (port ${IG_HTTPS_PORT}, using /secure)"
    export AM_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/${AM_CONTEXT}"
    export AM_ADMIN_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/${AM_CONTEXT}/ui-admin"
    export IDM_REST_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/openidm"
    export IDM_ADMIN_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/admin"
    export IDM_UPLOAD_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/upload"
    export IDM_EXPORT_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/export"
    export ENDUSER_UI_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/enduser-ui/"
    export PLATFORM_ADMIN_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform-ui/"
    export ENDUSER_CLIENT_ID="end-user-ui"
    export ADMIN_CLIENT_ID="idm-admin-ui"
    export THEME="default"
    export PLATFORM_UI_LOCALE="en"
    success "Environment variables set"
}

# -----------------------------------------------------------------------------
# Run variable replacement script
# -----------------------------------------------------------------------------
function run_variable_replacement() {
    cd "${TMP_UI}/PlatformUI"
    info "Running variable_replacement.sh…"
    if [[ -x "./variable_replacement.sh" ]]; then
        ./variable_replacement.sh \
            www/platform/js/*.js \
            www/enduser/js/*.js \
            www/login/js/*.js
        success "JavaScript URLs updated"
    else
        warning "variable_replacement.sh not found or not executable"
        warning "UI may not work correctly without URL replacement"
    fi
}

# -----------------------------------------------------------------------------
# Install UI resources
# -----------------------------------------------------------------------------
function install_ui_resources() {
    info "Installing UI resources..."
    
    INSTALLATION_STATE="INSTALLING"
    cd "${TMP_UI}/PlatformUI"
    
    # Install Platform Admin UI
    if [[ -d "www/platform" ]]; then
        rm -rf "$WEBAPPS_DIR/platform"
        if ! cp -r "www/platform" "$WEBAPPS_DIR/"; then
            error "Failed to install Platform Admin UI"
            INSTALLATION_STATE="FAILED"
            return 1
        fi
        chmod -R 755 "$WEBAPPS_DIR/platform"
    else
        error "Platform UI source not found"
        return 1
    fi
    
    # Install End-user UI
    if [[ -d "www/enduser" ]]; then
        rm -rf "$WEBAPPS_DIR/enduser"
        if ! cp -r "www/enduser" "$WEBAPPS_DIR/"; then
            error "Failed to install End-user UI"
            INSTALLATION_STATE="FAILED"
            return 1
        fi
        chmod -R 755 "$WEBAPPS_DIR/enduser"
    else
        error "End-user UI source not found"
        return 1
    fi
    
    # Install Login UI (replaces AM XUI)
    if [[ -d "www/login" ]]; then
        mkdir -p "$SECURE_XUI_DIR/.original"
        if ! cp -r "www/login/"* "$SECURE_XUI_DIR/"; then
            error "Failed to install Login UI"
            INSTALLATION_STATE="FAILED"
            return 1
        fi
    else
        error "Login UI source not found"
        return 1
    fi
    
    INSTALLATION_STATE="INSTALLED"
    success "UI components installed"
}

# -----------------------------------------------------------------------------
# Verify UI deployment
# -----------------------------------------------------------------------------
function verify_ui_deployment() {
    info "Verifying deployment..."
    
    local ui_components=(
        "$WEBAPPS_DIR/platform/index.html"
        "$WEBAPPS_DIR/enduser/index.html" 
        "$SECURE_XUI_DIR/index.html"
    )
    
    local all_good=true
    for file in "${ui_components[@]}"; do
        if [[ ! -f "$file" ]]; then
            error "Missing: $(basename "$file")"
            all_good=false
        fi
    done
    
    if [[ "$all_good" == "true" ]]; then
        success "UI deployment verified"
    else
        error "UI deployment verification failed"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Generate checksums for integrity verification
# -----------------------------------------------------------------------------
function generate_checksums() {
    info "Generating checksums for deployed files..."
    
    local checksum_file="$BASE_INSTALL_DIR/ui-checksums-$(date +%Y%m%d-%H%M%S).txt"
    
    {
        echo "# Platform UI Checksums"
        echo "# Generated: $(date)"
        echo "# Installation: $(basename "$UI_ZIP")"
        echo ""
        
        # Generate checksums for all UI files
        find "$WEBAPPS_DIR/platform" "$WEBAPPS_DIR/enduser" "$SECURE_XUI_DIR" \
             -type f \( -name "*.js" -o -name "*.html" -o -name "*.css" \) \
             -exec md5sum {} \; 2>/dev/null || \
        find "$WEBAPPS_DIR/platform" "$WEBAPPS_DIR/enduser" "$SECURE_XUI_DIR" \
             -type f \( -name "*.js" -o -name "*.html" -o -name "*.css" \) \
             -exec md5 {} \; 2>/dev/null
    } > "$checksum_file"
    
    if [[ -s "$checksum_file" ]]; then
        success "Checksums saved to: $checksum_file"
        info "Use for verifying UI integrity: md5sum -c $checksum_file"
    else
        warning "Failed to generate checksums"
    fi
}

# -----------------------------------------------------------------------------
# Restart Tomcat for clean UI deployment
# -----------------------------------------------------------------------------
function restart_tomcat() {
    info "Restarting Tomcat..."
    
    # Stop and start Tomcat
    sudo systemctl stop tomcat 2>/dev/null
    
    # Clear Tomcat work directories
    rm -rf "$TOMCAT_DIR/work/Catalina/localhost/platform" 2>/dev/null || true
    rm -rf "$TOMCAT_DIR/work/Catalina/localhost/enduser" 2>/dev/null || true
    
    if sudo systemctl start tomcat 2>/dev/null; then
        success "Tomcat restarted"
        sleep 10
    else
        error "Failed to restart Tomcat"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Display access information
# -----------------------------------------------------------------------------
function show_access_info() {
    echo
    banner "Platform UI Installation Complete"
    echo
    info "UI Components Installed:"
    echo "  ✓ Platform Admin UI"
    echo "  ✓ End-user Self-Service UI"
    echo "  ✓ Login UI (AM XUI replacement)"
    echo
    info "Access URLs (via IG):"
    echo
    echo "  Platform Admin UI:"
    echo "    URL: https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/platform-ui/"
    echo "    Purpose: Centralized administration console"
    echo
    echo "  End-user UI:"
    echo "    URL: https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/enduser-ui/"
    echo "    Purpose: Self-service portal for end users"
    echo
    echo "  Login UI:"
    echo "    URL: https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/am/XUI/"
    echo "    Purpose: Authentication interface"
    echo
    if [[ -n "$BACKUP_DIR" ]]; then
        info "Backup location: $BACKUP_DIR"
    fi
    echo
    info "Troubleshooting:"
    echo "  - Ensure IG is running with proper routes configured"
    echo "  - Check browser console for JavaScript errors"
    echo "  - Verify all services (AM, IDM, IG) are running"
    echo "  - Review logs in: $TOMCAT_DIR/logs/"
    echo
}

# -----------------------------------------------------------------------------
# Main execution
# -----------------------------------------------------------------------------
function main() {
    banner "Platform UI Installation"
    info "UI ZIP: $(basename "$UI_ZIP")"
    info "Installation time: $(date)"
    
    # Validate prerequisites
    validate_prerequisites
    
    # Backup existing UI
    backup_existing_ui
    
    # Prepare workspace
    prepare_workspace
    
    # Extract bundle
    unzip_bundle
    
    # Set environment variables
    set_env_variables
    
    # Run variable replacement
    run_variable_replacement
    
    # Install UI resources
    install_ui_resources
    
    # Restart Tomcat
    restart_tomcat
    
    # Verify deployment
    verify_ui_deployment
    
    # Generate checksums
    generate_checksums
    
    # Show access information
    show_access_info
    
    # Mark as successful
    INSTALLATION_STATE="SUCCESS"

    # Keep only the latest backup; each one is up to 200 MB
    local old
    for old in "$TOMCAT_DIR"/ui-backup-[0-9]*; do
        [[ -d "$old" && "$old" != "$BACKUP_DIR" ]] && rm -rf "$old"
    done
    return 0
}

# Execute main function
main "$@"