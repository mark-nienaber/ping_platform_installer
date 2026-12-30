#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: install_platform8.sh
# Description: Orchestration script for Platform 8 installation.
#
#   Usage:
#     ./bin/install_platform8.sh [OPTIONS]
#
#   With no options it installs everything, or carries on from the last finished
#   stage if an earlier run failed. On an installed platform it changes nothing.
#
#   Options:
#     --force       Wipe the current platform and reinstall it
#     --lb=yes|no   With or without the nginx load balancer
#     --with-paz    Include PingAuthorize (--no-paz skips the question)
#     --help        Show this help
#
#   Stages, recorded in .install-state as they finish:
#     1 Infrastructure (DS, AM bootstrap, IDM, IG, load balancer)
#     2 Configuration  (AM over REST, PingAuthorize, UIs)
#     3 Sample content (journeys, test users)
################################################################################

# Load central configuration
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

# Setup logging directory and file
LOG_DIR="/var/log/platform8"
LOG_FILE="$LOG_DIR/install-$(date +%Y%m%d-%H%M%S).log"
SCRIPT_STATE_FILE="/tmp/.platform8_install_state"

# Phase state file — tracks which phases have completed (persists across runs)
INSTALL_STATE_FILE="${SCRIPT_DIR}/.install-state"

_FORCE=false

# PingAuthorize is an optional component. Decision is made at the start of
# the install: explicit flag (--with-paz/--no-paz) or env (INSTALL_PAZ=true|
# false) win; otherwise the user is prompted when running interactively;
# otherwise it defaults to NOT installed. "" = undecided until decide_paz().
_INSTALL_PAZ="${INSTALL_PAZ:-}"
# Load balancer: "" = keep whatever this host has now
_LB_CHOICE=""
_LB_APPLIED=false

function setup_logging() {
    sudo mkdir -p "$LOG_DIR"
    sudo chown "$USER:$USER" "$LOG_DIR"
    exec > >(tee -a "$LOG_FILE")
    exec 2>&1
    info "Logging to $LOG_FILE"
}

# -----------------------------------------------------------------------------
# State management for rollback
# -----------------------------------------------------------------------------
function save_state() {
    echo "$1:$(date +%s)" >> "$SCRIPT_STATE_FILE"
}

# -----------------------------------------------------------------------------
# Phase state helpers — track completed phases across runs
# -----------------------------------------------------------------------------
function phase_mark_done() {
    local phase=$1
    echo "${phase}:$(date +%s)" >> "$INSTALL_STATE_FILE"
}

function phase_is_done() {
    local phase=$1
    [[ "$_FORCE" == "true" ]] && return 1
    [[ -f "$INSTALL_STATE_FILE" ]] && grep -q "^${phase}:" "$INSTALL_STATE_FILE"
}

function platform_installed() {
    phase_is_done "PHASE1" && phase_is_done "PHASE2" && phase_is_done "PHASE3"
}

function _usage() {
    echo ""
    echo "Usage: $0 [--force] [--lb=yes|no] [--with-paz|--no-paz]"
    echo ""
    echo "  With no options, installs the whole platform. If an earlier run failed,"
    echo "  it carries on from the last finished stage."
    echo ""
    echo "  --force       Wipe the current platform and reinstall it"
    echo "  --lb=yes      Put an nginx load balancer in front of PingGateway"
    echo "  --lb=no       Clients reach PingGateway directly (new-install default)"
    echo "  --with-paz    Include PingAuthorize"
    echo "  --no-paz      Leave PingAuthorize out without asking"
    echo "  --help        Show this help"
    echo ""
    echo "  On an installed platform, --lb and --with-paz change only that part."
    echo ""
}

function parse_args() {
    for arg in "$@"; do
        case "$arg" in
            --all)      ;;  # the default; still accepted for existing scripts
            --force)    _FORCE=true ;;
            --with-paz) _INSTALL_PAZ=true ;;
            --no-paz)   _INSTALL_PAZ=false ;;
            --lb=yes)   _LB_CHOICE=true ;;
            --lb=no)    _LB_CHOICE=false ;;
            --help|-h)
                _usage
                exit 0
                ;;
            *)
                echo ""
                echo "Error: unknown argument '$arg'."
                _usage
                exit 1
                ;;
        esac
    done
}

function decide_lb() {
    if [[ -n "$_LB_CHOICE" ]]; then
        # Exported so the component scripts resolve the same PingGateway port
        export INSTALL_LB="$_LB_CHOICE"
        source ./platformconfig.env
    fi
}

function configure_lb() {
    _LB_APPLIED=true
    if [[ "$INSTALL_LB" == "true" ]]; then
        bash "$LB_SCRIPT" up
    else
        bash "$LB_SCRIPT" down
    fi
}

function decide_paz() {
    # Resolve the PingAuthorize install decision once, at the start.
    # Precedence: explicit flag/env (_INSTALL_PAZ already true/false) >
    # interactive prompt (stdin is a TTY) > non-interactive default (false).
    if [[ "$_INSTALL_PAZ" == "true" || "$_INSTALL_PAZ" == "false" ]]; then
        info "PingAuthorize: ${_INSTALL_PAZ} (from flag/env)"
        return 0
    fi

    if [[ -t 0 ]]; then
        echo ""
        echo "──────────────────────────────────────────────────────────────"
        echo "  PingAuthorize is an OPTIONAL component of this platform."
        echo "  It adds fine-grained authorization (PAZ server + policy"
        echo "  editor). DS, AM, IDM, IG and the UIs are installed either way."
        echo "──────────────────────────────────────────────────────────────"
        local reply=""
        read -r -p "  Install PingAuthorize? [y/N]: " reply
        case "${reply}" in
            [Yy]|[Yy][Ee][Ss]) _INSTALL_PAZ=true ;;
            *)                  _INSTALL_PAZ=false ;;
        esac
        echo ""
    else
        # Non-interactive (e.g. nohup/CI) and no flag given → safe default
        _INSTALL_PAZ=false
        info "PingAuthorize: false (non-interactive default; use --with-paz to include)"
    fi
}

function cleanup_on_failure() {
    if [[ -f "$SCRIPT_STATE_FILE" ]]; then
        error "Installation failed. Initiating rollback..."
        while IFS=: read -r state timestamp; do
            case $state in
                "DS_INSTALLED") 
                    warning "Rolling back DS installation..."
                    rollback_ds 
                    ;;
                "AM_INSTALLED") 
                    warning "Rolling back AM installation..."
                    rollback_am 
                    ;;
                "IDM_INSTALLED") 
                    warning "Rolling back IDM installation..."
                    rollback_idm 
                    ;;
                "IG_INSTALLED")
                    warning "Rolling back IG installation..."
                    rollback_ig
                    ;;
                "PAZ_INSTALLED")
                    warning "Rolling back PAZ installation..."
                    rollback_paz
                    ;;
                "UI_INSTALLED")
                    warning "Rolling back UI installation..."
                    rollback_ui
                    ;;
            esac
        done < <(tac "$SCRIPT_STATE_FILE")
        rm -f "$SCRIPT_STATE_FILE"
    fi
}

# -----------------------------------------------------------------------------
# Tomcat management functions
# -----------------------------------------------------------------------------
function ensure_am_running() {
    # Start Tomcat if not already running (needed for Phase 2/3 REST calls)
    local tomcat_pids
    tomcat_pids=$(ps -ef | grep -E "[j]ava.*tomcat|[j]ava.*catalina" | grep -v grep | awk '{print $2}' || true)
    if [[ -n "$tomcat_pids" ]]; then
        info "AM (Tomcat) is already running"
        return 0
    fi

    local startup_script="${TOMCAT_BIN_DIR:-/opt/tomcat/bin}/startup.sh"
    if [[ ! -f "$startup_script" ]]; then
        error "Tomcat startup script not found: $startup_script"
        return 1
    fi
    info "Starting AM (Tomcat)..."
    "$startup_script" 2>&1 | tail -1
    # Wait up to 60s for AM to respond
    local retries=12
    while (( retries-- > 0 )); do
        sleep 5
        if curl -sk --max-time 5 "${AM_URL}/isAlive.jsp" 2>/dev/null | grep -q "ALIVE"; then
            success "AM is running"
            return 0
        fi
    done
    error "AM did not become ready after startup"
    return 1
}

function stop_tomcat() {
    info "Stopping Tomcat..."
    
    # Try systemctl first
    if command -v systemctl >/dev/null 2>&1; then
        sudo systemctl stop tomcat 2>/dev/null || sudo systemctl stop tomcat10 2>/dev/null || true
    fi
    
    # Try traditional service command
    if command -v service >/dev/null 2>&1; then
        sudo service tomcat stop 2>/dev/null || sudo service tomcat10 stop 2>/dev/null || true
    fi
    
    # Find and kill tomcat processes
    local tomcat_pids=$(ps -ef | grep -E "[j]ava.*tomcat|[j]ava.*catalina" | awk '{print $2}' || true)
    if [[ -n "$tomcat_pids" ]]; then
        warning "Stopping Tomcat processes: $tomcat_pids"
        for pid in $tomcat_pids; do
            kill -TERM "$pid" 2>/dev/null || true
        done
        sleep 5
        
        # Force kill if still running
        tomcat_pids=$(ps -ef | grep -E "[j]ava.*tomcat|[j]ava.*catalina" | awk '{print $2}' || true)
        if [[ -n "$tomcat_pids" ]]; then
            for pid in $tomcat_pids; do
                kill -9 "$pid" 2>/dev/null || true
            done
        fi
    fi
    
    success "Tomcat stopped"
}

# -----------------------------------------------------------------------------
# Rollback functions
# -----------------------------------------------------------------------------
function rollback_ds() {
    stop_all_ds_instances
    rm -rf "$DS_DIR"
}

function rollback_am() {
    stop_tomcat
    rm -rf "$AM_DIR" "$AM_CFG_DIR" "$TOMCAT_WEBAPPS_DIR/am*"
}

function rollback_idm() {
    stop_idm_if_running
    rm -rf "$IDM_EXTRACT_DIR"
}

function rollback_ig() {
    shutdown_ig
    rm -rf "$IG_DIR" "$IG_CFG_DIR"
}

function rollback_paz() {
    # Stop PAZ processes
    if [[ -x "${PAZ_DIR:-}/bin/stop-server" ]]; then
        "${PAZ_DIR}/bin/stop-server" --quiet 2>/dev/null || true
    fi
    if [[ -x "${PAP_DIR:-}/bin/stop-server" ]]; then
        "${PAP_DIR}/bin/stop-server" --quiet 2>/dev/null || true
    fi
    local paz_pids=$(pgrep -f "pingauthorize|PingAuthorize" 2>/dev/null || true)
    if [[ -n "$paz_pids" ]]; then
        kill -9 $paz_pids 2>/dev/null || true
    fi
    rm -rf "${PAZ_DIR:-}" "${PAP_DIR:-}"
}

function rollback_ui() {
    rm -rf "$WEBAPPS_DIR/platform" "$WEBAPPS_DIR/enduser"
}

# -----------------------------------------------------------------------------
# Pre-flight validation
# -----------------------------------------------------------------------------
function preflight_checks() {
    info "Running pre-flight checks..."
    
    # Check required tools
    local required_tools=("java" "keytool" "unzip" "curl" "netstat" "systemctl" "python3")
    for tool in "${required_tools[@]}"; do
        if ! command -v "$tool" &> /dev/null; then
            error "Required tool '$tool' not found. Run: bin/platform8-setup.sh packages"
            return 1
        fi
    done
    success "All required tools are available"
    
    # Check Java version
    local java_version=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1)
    if [[ "$java_version" -lt 11 ]]; then
        error "Java 11 or higher required (found: $java_version)"
        return 1
    fi
    success "Java version check passed (version: $java_version)"

    # PingDS 8.1 needs Java 25 or later; it uses its own JDK (DS_JAVA_HOME)
    local ds_java_version
    ds_java_version=$("${DS_JAVA_HOME}/bin/java" -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1) || ds_java_version=0
    if [[ "${ds_java_version:-0}" -lt 25 ]]; then
        error "PingDS requires Java 25 or higher at DS_JAVA_HOME=${DS_JAVA_HOME}"
        error "Run: bin/platform8-setup.sh java, or set PLATFORM_JAVA_HOME in platformconfig.env"
        return 1
    fi
    success "DS Java version check passed (version: $ds_java_version)"

    # PingIDM 8.1 supports Java 21 only
    local idm_java_version
    idm_java_version=$("${IDM_JAVA_HOME}/bin/java" -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1) || idm_java_version=0
    if [[ "${idm_java_version:-0}" -ne 21 ]]; then
        error "PingIDM requires Java 21 at IDM_JAVA_HOME=${IDM_JAVA_HOME}"
        return 1
    fi
    success "IDM Java version check passed (version: $idm_java_version)"
    
    # Check disk space
    local required_space_gb=10
    local _df_target="${BASE_INSTALL_DIR}"
    # If BASE_INSTALL_DIR doesn't exist yet, check its parent (or root)
    while [[ -n "$_df_target" && ! -d "$_df_target" ]]; do
        _df_target="${_df_target%/*}"
    done
    [[ -z "$_df_target" ]] && _df_target="/"
    local available_space_gb=$(df -BG "$_df_target" 2>/dev/null | awk 'NR==2 {print $4}' | tr -d 'G' || echo 0)
    if [[ "$available_space_gb" -lt "$required_space_gb" ]]; then
        error "Insufficient disk space. Required: ${required_space_gb}GB, Available: ${available_space_gb}GB"
        return 1
    fi
    success "Disk space check passed (available: ${available_space_gb}GB)"
    
    # Port check and software verification only needed for Phase 1
    # (Phase 2/3 configure already-running services via REST)
    if ! phase_is_done "PHASE1"; then
        check_ports_availability
        verify_software_files
    fi
    
    # Validate configuration
    validate_config
    
    success "All pre-flight checks passed"
}

# -----------------------------------------------------------------------------
# Port availability checking
# -----------------------------------------------------------------------------
function check_ports_availability() {
    info "Checking port availability..."
    local ports=(
        "$TOMCAT_HTTP_PORT"
        "$DS_IDREPO_SERVER_LDAP_PORT"
        "$DS_IDREPO_SERVER_LDAPS_PORT"
        "$DS_AMCONFIG_SERVER_LDAP_PORT"
        "$DS_AMCONFIG_SERVER_LDAPS_PORT"
        "$DS_CTS_SERVER_LDAP_PORT"
        "$DS_CTS_SERVER_LDAPS_PORT"
        "$BOOT_PORT_HTTP"
        "$BOOT_PORT_HTTPS"
        "$IG_HTTP_PORT"
        "$IG_HTTPS_PORT"
        "$IG_LISTEN_PORT"
    )
    
    local ports_in_use=()
    for port in "${ports[@]}"; do
        if netstat -tuln 2>/dev/null | grep -q ":$port "; then
            ports_in_use+=("$port")
        fi
    done
    
    if [[ ${#ports_in_use[@]} -gt 0 ]]; then
        error "The following ports are already in use: ${ports_in_use[*]}"
        return 1
    fi
    success "All required ports are available"
}

# -----------------------------------------------------------------------------
# Software files verification
# -----------------------------------------------------------------------------
function verify_software_files() {
    info "Verifying software files..."
    local missing=()

    find "${DS_SOFTWARE_DIR}"     -name "DS*.zip"       -type f 2>/dev/null | grep -q . || missing+=("DS ZIP in ${DS_SOFTWARE_DIR}")
    find "${AM_SOFTWARE_DIR}"     -name "AM*.war"       -type f 2>/dev/null | grep -q . || missing+=("AM WAR in ${AM_SOFTWARE_DIR}")
    find "${AMSTER_SOFTWARE_DIR}" -name "Amster-*.zip"  -type f 2>/dev/null | grep -q . || missing+=("Amster ZIP in ${AMSTER_SOFTWARE_DIR}")
    find "${IDM_SOFTWARE_DIR}"    \( -name "IDM*.zip" -o -name "openidm*.zip" \) -type f 2>/dev/null | grep -q . || \
        missing+=("IDM ZIP in ${IDM_SOFTWARE_DIR}")
    find "${IG_SOFTWARE_DIR}"     -name "*.zip"         -type f 2>/dev/null | grep -q . || missing+=("IG ZIP in ${IG_SOFTWARE_DIR}")

    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Missing software files:"
        for f in "${missing[@]}"; do error "  - $f"; done
        return 1
    fi
    success "All required software files found"
}

# -----------------------------------------------------------------------------
# Configuration validation
# -----------------------------------------------------------------------------
function validate_config() {
    info "Validating configuration..."
    
    # Check required variables
    local required_vars=(
        "BASE_INSTALL_DIR"
        "DEFAULT_PASSWORD"
        "DS_DEPLOYMENT_ID"
        "AM_HOSTNAME"
        "IDM_HOSTNAME"
        "IG_HOSTNAME"
        "PLATFORM_HOSTNAME"
    )
    
    local missing_vars=()
    for var in "${required_vars[@]}"; do
        if [[ -z "${!var:-}" ]]; then
            missing_vars+=("$var")
        fi
    done
    
    if [[ ${#missing_vars[@]} -gt 0 ]]; then
        error "Missing required configuration variables: ${missing_vars[*]}"
        return 1
    fi
    
    # Validate hostnames
    for hostname in "$AM_HOSTNAME" "$IDM_HOSTNAME" "$IG_HOSTNAME" "$PLATFORM_HOSTNAME" "$APP_HOSTNAME" "${PAZ_HOSTNAME:-}" "${PAP_HOSTNAME:-}"; do
        [[ -z "$hostname" ]] && continue
        if ! getent hosts "$hostname" &>/dev/null && ! grep -q "$hostname" /etc/hosts; then
            warning "Hostname $hostname is not resolvable. Adding to /etc/hosts..."
            echo "127.0.0.1 $hostname" | sudo tee -a /etc/hosts >/dev/null
        fi
    done
    
    success "Configuration validated"
}

# -----------------------------------------------------------------------------
# Generic service health check
# -----------------------------------------------------------------------------
function wait_for_service() {
    local service_name=$1
    local url=$2
    local max_attempts=${3:-30}
    local sleep_time=${4:-5}
    
    info "Waiting for $service_name to be ready..."
    info "Checking URL: $url"
    
    for i in $(seq 1 $max_attempts); do
        local http_code=$(curl -s -o /dev/null -w "%{http_code}" "$url" 2>/dev/null || echo "000")
        
        if [[ "$http_code" =~ ^(200|302|401)$ ]]; then
            success "$service_name is ready (HTTP $http_code)"
            return 0
        fi
        
        # Additional debugging for connection failures
        if [[ "$http_code" == "000" ]]; then
            # Try basic connectivity test
            local hostname=$(echo "$url" | sed 's|http[s]*://||' | cut -d'/' -f1 | cut -d':' -f1)
            local port=$(echo "$url" | sed 's|http[s]*://||' | cut -d'/' -f1 | cut -d':' -f2)
            if [[ "$port" == "$hostname" ]]; then
                # No port specified in URL, determine from protocol
                if [[ "$url" =~ ^https:// ]]; then
                    port="443"
                else
                    port="80"
                fi
            fi
            
            if timeout 3 bash -c "echo > /dev/tcp/$hostname/$port" 2>/dev/null; then
                info "Port $port is open on $hostname, but HTTP request failed"
            else
                info "Cannot connect to $hostname:$port"
            fi
        fi
        
        if [[ $i -lt $max_attempts ]]; then
            info "Waiting for $service_name... (attempt $i/$max_attempts, HTTP $http_code)"
            sleep $sleep_time
        fi
    done
    
    error "$service_name failed to start after $((max_attempts * sleep_time)) seconds"
    return 1
}

# -----------------------------------------------------------------------------
# DS specific readiness validation 
# -----------------------------------------------------------------------------
function validate_ds_readiness() {
    info "Validating DS instances are fully ready..."
    
    local instances=("config" "cts" "idrepo")
    local ready_instances=0
    
    # First check if any DS processes are actually running
    local ds_process_count=$(ps -ef | grep "[j]ava.*opendj" | wc -l | tr -d ' ')
    if [[ "$ds_process_count" -eq 0 ]]; then
        error "No DS processes are running at all"
        return 1
    fi
    
    info "Found $ds_process_count DS processes running"
    
    for instance in "${instances[@]}"; do
        # Check if DS instance directory exists
        local ds_dir="${DS_DIR}/${instance}/opendj"
        if [[ ! -d "$ds_dir" ]]; then
            error "DS $instance directory not found: $ds_dir"
            continue
        fi
        
        # Check if DS executable exists and is accessible
        if [[ ! -x "$ds_dir/bin/status" ]]; then
            error "DS $instance status command not found or not executable"
            continue
        fi
        
        # Check if this specific instance process is running
        if ! ps -ef | grep -q "[j]ava.*${ds_dir}/config"; then
            error "DS $instance process is not running"
            continue
        fi
        
        # Get admin port for status check
        local instance_upper=$(echo $instance | tr '[:lower:]' '[:upper:]')
        if [[ "$instance" == "config" ]]; then
            instance_upper="AMCONFIG"
        fi
        local admin_port_var="DS_${instance_upper}_SERVER_ADMIN_CONNECTOR_PORT"
        local admin_port="${!admin_port_var:-}"
        
        # Check DS instance status using proper authentication
        info "Checking DS $instance status..."
        local status_output
        if [[ -n "$admin_port" ]] && status_output=$("$ds_dir/bin/status" \
            --bindDN "$DS_ADMIN_DN" \
            --bindPassword "$DEFAULT_PASSWORD" \
            --hostname localhost \
            --port "$admin_port" \
            --trustAll \
            --no-prompt 2>&1); then
            
            if echo "$status_output" | grep -q -E "(Server )?Run [Ss]tatus.*:.*Started"; then
                success "DS $instance is running and responding"
                ready_instances=$((ready_instances + 1))
            else
                warning "DS $instance admin connection succeeded but status unclear"
                info "Status output: $(echo "$status_output" | head -2)"
                # Still count as running if we can connect
                ready_instances=$((ready_instances + 1))
            fi
        else
            error "DS $instance is not responding to admin status check"
            info "Admin port: $admin_port, Status output: $(echo "$status_output" | head -1)"
            
            # Try to restart this instance if it's not responding
            info "Attempting to restart DS $instance..."
            if [[ -x "$ds_dir/bin/start-ds" ]]; then
                "$ds_dir/bin/start-ds" &>/dev/null &
                sleep 5
                
                # Try status check again
                if status_output=$("$ds_dir/bin/status" \
                    --bindDN "$DS_ADMIN_DN" \
                    --bindPassword "$DEFAULT_PASSWORD" \
                    --hostname localhost \
                    --port "$admin_port" \
                    --trustAll \
                    --no-prompt 2>&1); then
                    success "DS $instance restarted successfully"
                    ready_instances=$((ready_instances + 1))
                else
                    error "DS $instance restart failed"
                fi
            fi
        fi
        
        # Verify LDAPS port is listening (critical for AM connectivity)
        local ldaps_port_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER_LDAPS_PORT"
        if [[ "$instance" == "config" ]]; then
            ldaps_port_var="DS_AMCONFIG_SERVER_LDAPS_PORT"
        fi
        local ldaps_port="${!ldaps_port_var:-}"
        if [[ -n "$ldaps_port" ]] && netstat -tuln 2>/dev/null | grep -q ":$ldaps_port "; then
            success "DS $instance LDAPS port $ldaps_port is listening - AM will be able to connect"
        else
            error "DS $instance LDAPS port $ldaps_port is not listening - AM will not be able to connect"
            # Try to wait a bit longer for the port to come up
            info "Waiting 10 seconds for LDAPS port to become available..."
            sleep 10
            if netstat -tuln 2>/dev/null | grep -q ":$ldaps_port "; then
                success "DS $instance LDAPS port $ldaps_port is now listening"
            else
                ((ready_instances--)) # Decrement if LDAPS port fails
            fi
        fi
    done
    
    if [[ $ready_instances -eq 3 ]]; then
        success "All DS instances (3/3) are ready for AM deployment"
        return 0
    else
        error "Only $ready_instances/3 DS instances are ready. Cannot proceed to AM deployment."
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Enhanced process management
# -----------------------------------------------------------------------------
function stop_process_gracefully() {
    local process_name=$1
    local process_pattern=$2
    local shutdown_script=${3:-}
    local timeout=${4:-30}
    
    info "Stopping $process_name..."
    
    # Try graceful shutdown first
    if [[ -n "$shutdown_script" && -x "$shutdown_script" ]]; then
        if timeout $timeout "$shutdown_script" 2>/dev/null; then
            success "$process_name stopped gracefully"
            sleep 5
            return 0
        else
            warning "Graceful shutdown of $process_name timed out or failed"
        fi
    fi
    
    # Fall back to process termination
    local pids=$(pgrep -f "$process_pattern" 2>/dev/null || true)
    if [[ -n "$pids" ]]; then
        warning "Terminating $process_name processes: $pids"
        kill -TERM $pids 2>/dev/null || true
        
        # Wait for processes to terminate
        local count=0
        while [[ $count -lt 10 ]] && pgrep -f "$process_pattern" >/dev/null 2>&1; do
            sleep 1
            count=$((count + 1))
        done
        
        # Force kill if still running
        pids=$(pgrep -f "$process_pattern" 2>/dev/null || true)
        if [[ -n "$pids" ]]; then
            warning "Force killing $process_name processes: $pids"
            kill -KILL $pids 2>/dev/null || true
        fi
    fi
    
    success "$process_name stopped"
}

# -----------------------------------------------------------------------------
# Component-specific functions (enhanced versions)
# -----------------------------------------------------------------------------
function stop_idm_if_running() {
    stop_process_gracefully "IDM" "openidm" "${IDM_EXTRACT_DIR}/shutdown.sh"
}

function cleanup_am() {
    info "Cleaning up existing AM installation"
    local files_to_remove=(
        "$AM_DIR"
        "$AM_CFG_DIR" 
        "${TOMCAT_AM_WAR:-}"
        "${TOMCAT_WEBAPPS_DIR}/am"
    )
    
    for file in "${files_to_remove[@]}"; do
        if [[ -n "$file" && -e "$file" ]]; then
            rm -rf "$file"
        fi
    done
    success "Old AM files removed"
}

function stop_all_ds_instances() {
    for instance in config cts idrepo; do
        local ds_dir="${DS_DIR}/${instance}/opendj"
        if [[ -d "$ds_dir" && -x "$ds_dir/bin/stop-ds" ]]; then
            info "Stopping DS $instance..."
            "$ds_dir/bin/stop-ds" 2>/dev/null || true
        fi
    done
}

function shutdown_ig() {
    stop_process_gracefully "IG" "openig" "${IG_DIR}/bin/stop.sh"
    
    # Clean up PID files
    info "Cleaning up IG PID files..."
    rm -f /tmp/platform8-ig.pid /tmp/*ig*.pid 2>/dev/null || true
}


# -----------------------------------------------------------------------------
# Installation wrapper functions with error handling
# -----------------------------------------------------------------------------
function configure_ds() {
    info "Configuring Directory Services (DS)"
    local ds_result=0
    
    # First kill any existing DS processes
    info "Ensuring clean DS environment..."
    local ds_pids=$(ps -ef | grep 'org.opends.server.core.DirectoryServer' | grep -v grep | awk '{print $2}') || true
    if [[ -n "$ds_pids" ]]; then
        warning "Found existing DS processes, terminating them..."
        for pid in $ds_pids; do
            kill -9 $pid 2>/dev/null || true
        done
        sleep 5
    fi
    
    # Run DS installation script
    bash "$DS_SCRIPT" || ds_result=$?
    
    # Always perform comprehensive DS readiness validation regardless of script result
    info "Performing comprehensive DS readiness validation..."
    local validation_attempts=0
    while [[ $validation_attempts -lt 3 ]]; do
        if validate_ds_readiness; then
            save_state "DS_INSTALLED"
            success "DS configuration completed and validated"
            return 0
        else
            validation_attempts=$((validation_attempts + 1))
            if [[ $validation_attempts -lt 3 ]]; then
                warning "DS validation failed (attempt $validation_attempts/3), retrying in 10 seconds..."
                sleep 10
            fi
        fi
    done
    
    # If we get here, all validation attempts failed
    error "DS configuration failed - instances are not ready for AM deployment after 3 validation attempts"
    if [[ $ds_result -eq 0 ]]; then
        warning "DS script completed successfully but validation failed"
    else
        warning "DS script failed (exit code: $ds_result) and validation failed"
    fi
    
    # Try to get detailed status for debugging
    info "Debugging information:"
    for instance in config cts idrepo; do
        local ds_dir="${DS_DIR}/${instance}/opendj"
        if [[ -d "$ds_dir" ]]; then
            info "DS $instance directory exists"
            if ps -ef | grep -q "[j]ava.*${ds_dir}/config"; then
                info "DS $instance process is running"
            else
                warning "DS $instance process is NOT running"
            fi
        else
            warning "DS $instance directory does NOT exist: $ds_dir"
        fi
    done
    
    return 1
}

function configure_am() {
    info "Configuring Access Management (AM)"
    if bash "$AM_SCRIPT"; then
        save_state "AM_INSTALLED"
        success "AM configuration completed"
        
        # Wait for AM to be ready
        info "AM Variables: AM_HOSTNAME=${AM_HOSTNAME}, TOMCAT_HTTP_PORT=${TOMCAT_HTTP_PORT}, AM_CONTEXT=${AM_CONTEXT}"
        wait_for_service "AM" "$AM_URL/json/serverinfo/*" 60 5
        
    else
        error "AM configuration failed"
        return 1
    fi
}

function configure_am_fbc() {
    info "Configuring Access Management (AM) - FBC mode"
    local am_result=0
    bash "$AM_FBC_SCRIPT" || am_result=$?
    
    if [[ $am_result -eq 0 ]]; then
        save_state "AM_INSTALLED"
        success "AM FBC configuration completed"
        
        # Wait for AM to be ready
        info "AM Variables: AM_HOSTNAME=${AM_HOSTNAME}, TOMCAT_HTTP_PORT=${TOMCAT_HTTP_PORT}, AM_CONTEXT=${AM_CONTEXT}"
        wait_for_service "AM" "$AM_URL/json/serverinfo/*" 60 5
        
        return 0
    else
        # Check if AM is actually working despite script issues
        if curl -s -o /dev/null -w "%{http_code}" "$AM_URL/json/serverinfo/*" 2>/dev/null | grep -q "200"; then
            warning "AM FBC script had issues but AM is responding - proceeding"
            save_state "AM_INSTALLED"
            return 0
        else
            error "AM FBC configuration failed and AM is not responding"
            return 1
        fi
    fi
}

function configure_idm() {
    info "Configuring Identity Management (IDM)"
    if bash "$IDM_SCRIPT"; then
        save_state "IDM_INSTALLED"
        success "IDM configuration completed"
        info "IDM readiness confirmed by installation script - skipping additional health check"
    else
        error "IDM configuration failed"
        return 1
    fi
}

function create_test_users() {
    local count="${TEST_USER_COUNT:-0}"
    if [[ "$count" -le 0 ]]; then
        info "TEST_USER_COUNT is 0 - skipping test user creation"
        return 0
    fi

    info "Creating ${count} test users via IDM REST API"
    local am_token_url="${AM_URL}/oauth2/realms/root/realms/${REALM_NAME:-alpha}/access_token"
    local idm_url="http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/openidm/managed/user?_action=create"
    local users_created=0
    local users_failed=0

    # Obtain OAuth2 access token via idm-provisioning client credentials
    task_begin "Obtain IDM provisioning token"
    local token_response
    token_response=$(curl -sk -X POST \
        -d "grant_type=client_credentials&client_id=idm-provisioning&client_secret=${DEFAULT_PASSWORD}&scope=fr:idm:*" \
        "$am_token_url" 2>/dev/null) || true
    local access_token
    access_token=$(echo "$token_response" | python3 -c "import sys,json; print(json.load(sys.stdin).get('access_token',''))" 2>/dev/null) || true

    if [[ -z "$access_token" ]]; then
        task_end "fail"
        warning "Failed to obtain IDM provisioning token — skipping test user creation"
        warning "Response: $token_response"
        return 0
    fi
    task_end "ok"

    for i in $(seq 1 "$count"); do
        task_begin "Create testuser${i}"
        local tmpf
        tmpf=$(mktemp)
        cat > "$tmpf" <<'EOJSON'
{"userName":"testuserNUM","givenName":"Test","sn":"UserNUM","mail":"testuserNUM@email.com","password":"!@34QWer","accountStatus":"active","preferences":{"updates":false,"marketing":false}}
EOJSON
        sed -i "s/NUM/$i/g" "$tmpf"
        local response
        response=$(curl -sk -o - -w "\n%{http_code}" -X POST \
            -H "Content-Type: application/json" \
            -H "Authorization: Bearer ${access_token}" \
            -d @"$tmpf" \
            "$idm_url" 2>/dev/null) || true
        rm -f "$tmpf"
        local http_code
        http_code=$(echo "$response" | tail -1)
        local body
        body=$(echo "$response" | sed '$d')

        if [[ "$http_code" == "201" ]] && echo "$body" | grep -q '"_id"'; then
            task_end "ok"
            ((users_created++)) || true
        elif echo "$body" | grep -qi "conflict\|already exists\|VALID_USERNAME"; then
            task_end "ok"
            info "testuser${i} already exists - skipping"
            ((users_created++)) || true
        else
            task_end "fail"
            warning "Failed to create testuser${i} (HTTP ${http_code})"
            ((users_failed++)) || true
        fi
    done

    if [[ $users_failed -eq 0 ]]; then
        success "All ${users_created} test users ready"
    else
        warning "${users_created} test users created, ${users_failed} failed"
    fi
}

function configure_ig() {
    info "Configuring PingGateway (IG) with UI"
    if bash "$IG_SCRIPT"; then
        save_state "IG_INSTALLED"
        success "IG configuration completed"
        
        # Wait for IG to be ready
        wait_for_service "IG" "http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/ping" 30 5
    else
        error "IG configuration failed"
        return 1
    fi
}

function configure_am_via_rest() {
    info "Configuring AM via REST"
    if bash "$AM_REST_SCRIPT"; then
        success "AM REST configuration completed"
    else
        error "AM REST configuration failed"
        return 1
    fi
}

function configure_paz() {
    info "Configuring PingAuthorize (PAZ)"

    # Check if PAZ software is available
    if [[ ! -d "${PAZ_SOFTWARE_DIR:-}" ]] || [[ -z "$(find "${PAZ_SOFTWARE_DIR}" -name 'PingAuthorize-*.zip' -type f 2>/dev/null | head -n 1)" ]]; then
        warning "PingAuthorize software not found in ${PAZ_SOFTWARE_DIR:-software/paz} - skipping PAZ installation"
        info "To install PAZ later, place the software in ${PAZ_SOFTWARE_DIR:-software/paz} and run: bash ${PAZ_SCRIPT:-./paz/paz.sh}"
        return 0
    fi

    if bash "$PAZ_SCRIPT"; then
        save_state "PAZ_INSTALLED"
        success "PingAuthorize configuration completed"
    else
        warning "PingAuthorize configuration failed - continuing with remaining steps"
        info "PAZ can be installed later by running: bash ${PAZ_SCRIPT}"
    fi
}

function configure_ui() {
    info "Configuring Platform UI"
    if bash "$UI_SCRIPT"; then
        save_state "UI_INSTALLED"
        success "Platform UI configuration completed"
    else
        error "Platform UI configuration failed"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Service status display
# -----------------------------------------------------------------------------
function show_final_status() {
    summary_init

    # DS Status
    for instance in config cts idrepo; do
        local port_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER_LDAPS_PORT"
        if [[ "$instance" == "config" ]]; then
            port_var="DS_AMCONFIG_SERVER_LDAPS_PORT"
        fi
        local port="${!port_var:-}"
        if [[ -n "$port" ]] && netstat -tuln 2>/dev/null | grep -q ":$port "; then
            summary_add "DS $instance" "Running" "ok"
        else
            summary_add "DS $instance" "Not running" "fail"
        fi
    done

    # AM Status
    if curl -s -o /dev/null --insecure "https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/am" 2>/dev/null; then
        summary_add "PingAM" "Running" "ok"
    else
        summary_add "PingAM" "Not accessible" "fail"
    fi

    # IDM Status
    if curl -sf -o /dev/null --insecure "https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/openidm/info/ping" 2>/dev/null; then
        summary_add "PingIDM" "Running" "ok"
    else
        summary_add "PingIDM" "Not accessible" "fail"
    fi

    # IG Status
    if curl -s -o /dev/null --insecure "https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT" 2>/dev/null; then
        summary_add "PingGateway" "Running" "ok"
    else
        summary_add "PingGateway" "Not accessible" "fail"
    fi

    # PAZ Status
    if [[ -d "${PAZ_DIR:-}" ]]; then
        if curl -s -o /dev/null --insecure "https://${PAZ_HOSTNAME}:${PAZ_HTTPS_PORT}" 2>/dev/null; then
            summary_add "PingAuthorize" "Running" "ok"
        else
            summary_add "PingAuthorize" "Not accessible" "fail"
        fi
        if curl -s -o /dev/null --insecure "https://${PAP_HOSTNAME}:${PAP_PORT}" 2>/dev/null; then
            summary_add "Policy Editor" "Running" "ok"
        else
            summary_add "Policy Editor" "Not accessible" "fail"
        fi
    fi

    summary_print

    # Access URLs
    local urls=(
        "AM Console" "https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/am/console"
        "End User UI" "https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/enduser/"
        "Platform Admin" "https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT/platform/"
        "PingGateway" "https://$PLATFORM_HOSTNAME:$IG_HTTPS_PORT"
    )
    if [[ -d "${PAZ_DIR:-}" ]]; then
        urls+=("PAZ Console" "https://$PAZ_HOSTNAME:$PAZ_HTTPS_PORT/console/login")
        urls+=("Policy Editor" "https://$PAP_HOSTNAME:$PAP_PORT")
    fi
    summary_urls "${urls[@]}"

    info "Installation log: $LOG_FILE"
}

# =============================================================================
# Phase functions
# =============================================================================

# -----------------------------------------------------------------------------
# Phase 1 — Core Infrastructure
#   DS instances (parallelised) → AM Amster bootstrap → IDM/IG extract
# -----------------------------------------------------------------------------
function run_phase1() {
    if phase_is_done "PHASE1"; then
        info "Phase 1 already complete — skipping"
        return 0
    fi

    banner "Phase 1 — Core Infrastructure"
    step_init 6

    step_begin "Stop existing services"
    stop_idm_if_running
    step_end

    step_begin "Clean up previous AM installation"
    cleanup_am
    step_end

    step_begin "Install PingDS (parallelised per type)"
    configure_ds
    if [[ -x "${SCRIPT_DIR}/ds/configure_disk_thresholds.sh" ]]; then
        "${SCRIPT_DIR}/ds/configure_disk_thresholds.sh" || \
            warning "Disk threshold config had issues — continuing"
    fi
    step_end

    step_begin "Bootstrap PingAM via Amster"
    configure_am
    step_end

    step_begin "Extract PingIDM + PingGateway"
    configure_idm
    configure_ig
    step_end

    step_begin "Load balancer (optional)"
    if [[ "$INSTALL_LB" == "true" || -f "$LB_STATE_FILE" ]]; then
        LB_SKIP_APPS=true configure_lb
    else
        info "Load balancer not selected - skipping (add it any time with --lb=yes)"
    fi
    step_end

    phase_mark_done "PHASE1"
    success "Phase 1 complete"
}

# -----------------------------------------------------------------------------
# Phase 2 — Platform Configuration (all REST, idempotent)
#   AM realm + identity store + OAuth2 → IDM config → IG routes
# -----------------------------------------------------------------------------
function run_phase2() {
    if phase_is_done "PHASE2"; then
        info "Phase 2 already complete — skipping"
        return 0
    fi

    banner "Phase 2 — Platform Configuration"

    # Ensure AM is running before REST calls
    ensure_am_running || { error "Cannot proceed with Phase 2: AM is not accessible"; return 1; }

    step_init 4

    step_begin "Configure AM realm + identity store + OAuth2 (REST)"
    configure_am_via_rest
    step_end

    step_begin "Deploy PingAuthorize (optional)"
    if [[ "${_INSTALL_PAZ}" == "true" ]]; then
        configure_paz
    else
        info "PingAuthorize not selected — skipping (re-run with --with-paz to add it)"
    fi
    step_end

    step_begin "Deploy Platform UI"
    configure_ui
    step_end

    step_begin "Validate platform endpoints"
    wait_for_service "AM"  "$AM_URL/json/serverinfo/*"          30 5 || \
        warning "AM health check returned unexpected status — check manually"
    wait_for_service "IDM" "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/openidm/info/ping" 30 5 || \
        warning "IDM health check returned unexpected status — check manually"
    step_end

    phase_mark_done "PHASE2"
    success "Phase 2 complete"
}

# -----------------------------------------------------------------------------
# Phase 3 — Optional Sample Content
#   Journeys (AM REST API) → test users
# -----------------------------------------------------------------------------
function run_phase3() {
    if phase_is_done "PHASE3"; then
        info "Phase 3 already complete — skipping"
        return 0
    fi

    banner "Phase 3 — Sample Content"
    step_init 2

    if [[ "${INSTALL_SAMPLE_JOURNEYS:-true}" == "true" ]]; then
        step_begin "Create AM journeys via REST"
        if bash "$AM_JOURNEYS_SCRIPT"; then
            success "Journeys created"
        else
            error "Journey creation failed"
            return 1
        fi
        step_end
    else
        info "INSTALL_SAMPLE_JOURNEYS=false — skipping journey creation"
    fi

    if [[ "${INSTALL_TEST_USERS:-true}" == "true" ]]; then
        step_begin "Create test users"
        create_test_users
        step_end
    else
        info "INSTALL_TEST_USERS=false — skipping test user creation"
    fi

    phase_mark_done "PHASE3"
    success "Phase 3 complete"
}

# ========================
# Main execution sequence
# ========================

# Setup error handling
trap 'error "Script failed at line $LINENO"; exit 1' ERR
trap 'warning "Script interrupted"; exit 130' INT TERM

# Parse command-line arguments
parse_args "$@"

decide_lb

# Already installed: change only what was asked for, never reinstall
if platform_installed; then
    setup_logging
    if [[ -n "$_LB_CHOICE" ]]; then
        configure_lb
    fi
    if [[ "$_INSTALL_PAZ" == "true" && ! -d "$PAZ_DIR" ]]; then
        configure_paz
    fi
    if [[ -z "$_LB_CHOICE" ]]; then
        info "The platform is already installed. Use --force to wipe and reinstall it."
        show_final_status
    fi
    rm -f "$SCRIPT_STATE_FILE"
    exit 0
fi

# Data that no finished install accounts for is only replaced with --force
if [[ "$_FORCE" != "true" ]] && ! phase_is_done "PHASE1"; then
    if [[ -d "$IDM_EXTRACT_DIR" ]] || compgen -G "${DS_DIR}/*/opendj" >/dev/null; then
        error "Found existing platform data in ${BASE_INSTALL_DIR}, but no record of a finished install."
        error "Re-run with --force to wipe it and install again."
        exit 1
    fi
fi

# Decision point: PingAuthorize (optional) — resolved before any phase runs
if phase_is_done "PHASE2"; then
    _INSTALL_PAZ="${_INSTALL_PAZ:-false}"
fi
decide_paz

# Initialize logging
setup_logging

banner "Platform 8 Installation"
info "Started at $(date)"
info "Log file: $LOG_FILE"
info "Force:    ${_FORCE}"
info "PingAuthorize: ${_INSTALL_PAZ}"
info "Load balancer: ${INSTALL_LB}"
info "Realm:    ${REALM_NAME:-alpha}"
info "DS instances: config=${DS_CONFIG_COUNT:-1} cts=${DS_CTS_COUNT:-1} idrepo=${DS_IDREPO_COUNT:-1}"

# Check everything we can before touching what is running now
if ! phase_is_done "PHASE1"; then
    validate_args=()
    if [[ "$_INSTALL_PAZ" == "true" ]]; then validate_args=(--with-paz); fi
    if ! bash bin/validate-platform8.sh ${validate_args[@]+"${validate_args[@]}"}; then
        error "Nothing was changed. Fix the points above and run this again."
        exit 1
    fi
fi

# Stop ALL existing services before port availability checks (Phase 1 only)
# Phase 2/3 require services to be running for REST API calls
if ! phase_is_done "PHASE1"; then
    info "Stopping any existing services before pre-flight checks..."
    stop_tomcat || true
    stop_idm_if_running || true
    stop_all_ds_instances || true
    shutdown_ig || true
    # Free the public port; configure_lb puts the load balancer back
    bash "$LB_SCRIPT" pause || true
    # Stop PAZ and PAP if installed
    [[ -x "${PAZ_DIR:-}/bin/stop-server" ]] && "${PAZ_DIR}/bin/stop-server" --quiet 2>/dev/null || true
    [[ -x "${PAP_DIR:-}/bin/stop-server" ]] && "${PAP_DIR}/bin/stop-server" --quiet 2>/dev/null || true
    sleep 3
fi

# Pre-flight checks (always run)
preflight_checks

# A wipe makes the old stage records wrong; drop them so a failed run resumes properly
if [[ "$_FORCE" == "true" ]]; then
    rm -f "$INSTALL_STATE_FILE"
fi

# Each phase skips itself if it has already finished
run_phase1
run_phase2
run_phase3

# Resumed after Phase 1, so the load balancer step did not run
if [[ -n "$_LB_CHOICE" && "$_LB_APPLIED" == "false" ]]; then
    configure_lb
fi

# Clean up temp state file
rm -f "$SCRIPT_STATE_FILE"

# Show final status
show_final_status

success "Platform 8 installation completed successfully!"