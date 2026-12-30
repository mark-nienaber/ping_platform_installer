#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: platform8-control.sh
# Description: Service management for the locally installed Platform 8 stack.
#              Handles start, stop, restart, status, health, and backup.
################################################################################

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${BIN_DIR}/.." && pwd)"
cd "$PROJECT_ROOT"

# platformconfig.env uses $(pwd) for SCRIPT_DIR, so source it from repo root.
source "$PROJECT_ROOT/platformconfig.env"

DS_INSTANCES=(config cts idrepo)

# -----------------------------------------------------------------------------
# Logging functions
# -----------------------------------------------------------------------------
function info()    { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] \033[1;34m[INFO]\033[0m  $*"; }
function success() { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] \033[1;32m[OK]\033[0m    $*"; }
function warning() { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] \033[1;33m[WARN]\033[0m  $*"; }
function error()   { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] \033[1;31m[FAIL]\033[0m  $*"; }

function command_exists() {
    command -v "$1" >/dev/null 2>&1
}

function port_listening() {
    local port=$1

    if command_exists ss; then
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
    elif command_exists netstat; then
        netstat -tuln 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
    else
        return 1
    fi
}

function process_running() {
    local pattern=$1
    pgrep -f "$pattern" >/dev/null 2>&1
}

function http_code() {
    local url=$1
    local timeout=${2:-5}
    local code

    code=$(curl -ksS -o /dev/null -w "%{http_code}" --max-time "$timeout" "$url" 2>/dev/null) || code="000"
    printf "%s" "${code:-000}"
}

function wait_for_port() {
    local name=$1
    local port=$2
    local max_wait=${3:-60}
    local waited=0

    while [[ $waited -lt $max_wait ]]; do
        if port_listening "$port"; then
            success "$name is listening on port $port"
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done

    warning "$name did not listen on port $port within ${max_wait}s"
    return 1
}

function wait_for_http() {
    local name=$1
    local url=$2
    local expected=${3:-'^(200|302|401)$'}
    local max_wait=${4:-90}
    local waited=0
    local code="000"

    while [[ $waited -lt $max_wait ]]; do
        code=$(http_code "$url" 5)
        if [[ "$code" =~ $expected ]]; then
            success "$name is ready (HTTP $code)"
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done

    warning "$name did not become ready at $url (last HTTP $code)"
    return 1
}

function ds_port_var() {
    local instance=$1
    case "$instance" in
        config) echo "DS_AMCONFIG_SERVER_LDAPS_PORT" ;;
        cts)    echo "DS_CTS_SERVER_LDAPS_PORT" ;;
        idrepo) echo "DS_IDREPO_SERVER_LDAPS_PORT" ;;
    esac
}

function ds_process_pattern() {
    local instance=$1
    printf 'DirectoryServer.*%s/%s/opendj' "$DS_DIR" "$instance"
}

function start_ds_instance() {
    local instance=$1
    local ds_dir="${DS_DIR}/${instance}/opendj"
    local port_var
    local port

    port_var=$(ds_port_var "$instance")
    port="${!port_var:-}"

    if [[ ! -x "$ds_dir/bin/start-ds" ]]; then
        warning "DS $instance start script not found at $ds_dir/bin/start-ds"
        return 0
    fi

    if [[ -n "$port" ]] && port_listening "$port"; then
        success "DS $instance is already running on port $port"
        return 0
    fi

    info "Starting DS $instance..."
    (cd "$ds_dir" && ./bin/start-ds --quiet) || warning "Failed to start DS $instance"
    [[ -n "$port" ]] && wait_for_port "DS $instance" "$port" 60 || true
}

function stop_ds_instance() {
    local instance=$1
    local ds_dir="${DS_DIR}/${instance}/opendj"

    if [[ -x "$ds_dir/bin/stop-ds" ]]; then
        info "Stopping DS $instance..."
        (cd "$ds_dir" && ./bin/stop-ds --quiet) >/dev/null 2>&1 || true
    fi
}

function tomcat_service_exists() {
    command_exists systemctl && systemctl list-unit-files tomcat.service >/dev/null 2>&1
}

function start_tomcat() {
    if process_running "org.apache.catalina.startup.Bootstrap.*start"; then
        success "Tomcat is already running"
        return 0
    fi

    info "Starting Tomcat (AM)..."
    if tomcat_service_exists; then
        sudo systemctl start tomcat || warning "Failed to start Tomcat via systemctl"
    elif [[ -x "$TOMCAT_DIR/bin/startup.sh" ]]; then
        sudo "$TOMCAT_DIR/bin/startup.sh" || warning "Failed to start Tomcat directly"
    else
        warning "Tomcat startup script not found"
    fi

    wait_for_http "AM" "$AM_URL/json/serverinfo/*" '^200$' 120 || true
}

function stop_tomcat() {
    info "Stopping Tomcat (AM)..."
    if tomcat_service_exists; then
        sudo systemctl stop tomcat >/dev/null 2>&1 || true
    elif [[ -x "$TOMCAT_DIR/bin/shutdown.sh" ]]; then
        sudo "$TOMCAT_DIR/bin/shutdown.sh" >/dev/null 2>&1 || true
    fi

    pkill -f "org.apache.catalina.startup.Bootstrap.*start" 2>/dev/null || true
}

function start_idm() {
    if process_running "org.forgerock.openidm.launcher.Main"; then
        success "IDM is already running"
        return 0
    fi

    if [[ ! -x "$IDM_EXTRACT_DIR/startup.sh" ]]; then
        warning "IDM startup script not found at $IDM_EXTRACT_DIR/startup.sh"
        return 0
    fi

    info "Starting IDM..."
    (cd "$IDM_EXTRACT_DIR" && JAVA_HOME="$IDM_JAVA_HOME" PATH="$IDM_JAVA_HOME/bin:$PATH" exec nohup ./startup.sh) > /tmp/platform8-idm-startup.log 2>&1 < /dev/null &
    wait_for_http "IDM" "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/openidm/info/ping" '^200$' 120 || true
}

function stop_idm() {
    info "Stopping IDM..."
    if [[ -x "$IDM_EXTRACT_DIR/shutdown.sh" ]]; then
        (cd "$IDM_EXTRACT_DIR" && ./shutdown.sh) >/dev/null 2>&1 || true
    fi
    pkill -f "org.forgerock.openidm.launcher.Main|openidm" 2>/dev/null || true
}

function start_ig() {
    if process_running "org.forgerock.openig.standalone.Start.*${IG_CFG_DIR}"; then
        success "PingGateway is already running"
        return 0
    fi

    if [[ ! -x "$IG_DIR/bin/start.sh" ]]; then
        warning "PingGateway start script not found at $IG_DIR/bin/start.sh"
        return 0
    fi

    info "Starting PingGateway..."
    export IG_INSTANCE_DIR="$IG_CFG_DIR"
    if [[ -f "$IG_CFG_DIR/bin/env.sh" ]]; then
        # shellcheck disable=SC1090
        source "$IG_CFG_DIR/bin/env.sh"
    elif [[ -f "$IG_CFG_DIR/env.sh" ]]; then
        # shellcheck disable=SC1090
        source "$IG_CFG_DIR/env.sh"
    else
        warning "PingGateway env.sh not found; route agent secrets may be unavailable"
    fi

    mkdir -p "$IG_TMP_DIR"
    rm -f "$IG_TMP_DIR/ig.pid"
    # Redirect the whole subshell, or it holds the caller's output pipe open
    (cd "$IG_DIR" && exec nohup ./bin/start.sh "$IG_CFG_DIR") > /tmp/platform8-ig-startup.log 2>&1 < /dev/null &
    wait_for_http "PingGateway" "http://${IG_HOSTNAME}:${IG_HTTP_PORT}/openig/ping" '^200$' 60 || \
        wait_for_port "PingGateway HTTPS" "$IG_LISTEN_PORT" 30 || true
}

function stop_ig() {
    info "Stopping PingGateway..."
    if [[ -x "$IG_DIR/bin/stop.sh" ]]; then
        IG_INSTANCE_DIR="$IG_CFG_DIR" "$IG_DIR/bin/stop.sh" >/dev/null 2>&1 || true
    fi
    pkill -f "org.forgerock.openig.standalone.Start.*${IG_CFG_DIR}|openig|identity-gateway" 2>/dev/null || true
    rm -f "${IG_TMP_DIR:-$IG_CFG_DIR/tmp}/ig.pid"
}

function restart_ig() {
    stop_ig
    local i
    for i in $(seq 1 15); do
        process_running "org.forgerock.openig.standalone.Start.*${IG_CFG_DIR}" || break
        sleep 1
    done
    start_ig
}

# nginx may serve other sites too, so it is started here but never stopped
function start_lb_optional() {
    if [[ "$INSTALL_LB" == "true" ]]; then
        info "Starting load balancer (nginx)..."
        sudo systemctl start nginx || warning "Failed to start nginx"
        wait_for_port "Load balancer" "$IG_HTTPS_PORT" 15 || true
    fi
}

function start_paz_optional() {
    if [[ -d "${PAZ_DIR:-}" && -x "${PAZ_DIR}/bin/start-server" ]]; then
        info "Starting PingAuthorize Server..."
        "${PAZ_DIR}/bin/start-server" --quiet 2>/dev/null || warning "Failed to start PingAuthorize Server"
        wait_for_port "PingAuthorize Server" "${PAZ_HTTPS_PORT:-7443}" 60 || true
    fi

    if [[ -d "${PAP_DIR:-}" && -x "${PAP_DIR}/bin/start-server" ]]; then
        info "Starting PingAuthorize Policy Editor..."
        "${PAP_DIR}/bin/start-server" >/dev/null 2>&1 || warning "Failed to start PingAuthorize Policy Editor"
        wait_for_port "PingAuthorize Policy Editor" "${PAP_PORT:-8445}" 60 || true
    fi
}

function stop_paz_optional() {
    if [[ -d "${PAP_DIR:-}" && -x "${PAP_DIR}/bin/stop-server" ]]; then
        info "Stopping PingAuthorize Policy Editor..."
        "${PAP_DIR}/bin/stop-server" >/dev/null 2>&1 || true
    fi

    if [[ -d "${PAZ_DIR:-}" && -x "${PAZ_DIR}/bin/stop-server" ]]; then
        info "Stopping PingAuthorize Server..."
        "${PAZ_DIR}/bin/stop-server" --quiet 2>/dev/null || true
    fi

    pkill -f "pingauthorize|PingAuthorize" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# Service management
# -----------------------------------------------------------------------------
function start_all_services() {
    info "Starting Platform 8 services..."

    for instance in "${DS_INSTANCES[@]}"; do
        start_ds_instance "$instance"
    done

    start_tomcat
    start_idm
    start_paz_optional
    start_ig
    start_lb_optional

    success "Service startup sequence completed"
    show_service_status
}

function stop_all_services() {
    info "Stopping Platform 8 services..."

    stop_ig
    stop_paz_optional
    stop_idm
    stop_tomcat

    for instance in idrepo cts config; do
        stop_ds_instance "$instance"
    done

    success "Service shutdown sequence completed"
}

function restart_all_services() {
    info "Restarting Platform 8 services..."
    stop_all_services
    sleep 5
    start_all_services
}

function status_line() {
    local name=$1
    local status=$2
    local detail=${3:-}
    printf "  %-26s %-10s %s\n" "$name" "$status" "$detail"
}

function show_service_status() {
    local failures=0
    local optional_failures=0
    local code
    local port_var
    local port

    info "Platform 8 Service Status"
    echo "=============================================================================="
    printf "  %-26s %-10s %s\n" "Component" "Status" "Details"
    echo "------------------------------------------------------------------------------"

    for instance in "${DS_INSTANCES[@]}"; do
        port_var=$(ds_port_var "$instance")
        port="${!port_var:-}"
        if [[ -n "$port" ]] && port_listening "$port"; then
            status_line "DS $instance" "RUNNING" "LDAPS :$port"
        else
            status_line "DS $instance" "STOPPED" "LDAPS :${port:-unknown}"
            failures=$((failures + 1))
        fi
    done

    code=$(http_code "$AM_URL/json/serverinfo/*")
    if [[ "$code" == "200" ]]; then
        status_line "PingAM" "RUNNING" "$AM_URL (HTTP $code)"
    else
        status_line "PingAM" "WARN" "$AM_URL (HTTP $code)"
        failures=$((failures + 1))
    fi

    code=$(http_code "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/openidm/info/ping")
    if [[ "$code" == "200" ]]; then
        status_line "PingIDM" "RUNNING" "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP} (HTTP $code)"
    else
        status_line "PingIDM" "WARN" "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP} (HTTP $code)"
        failures=$((failures + 1))
    fi

    code=$(http_code "http://${IG_HOSTNAME}:${IG_HTTP_PORT}/openig/ping")
    if [[ "$code" == "200" ]]; then
        status_line "PingGateway" "RUNNING" "HTTP :$IG_HTTP_PORT ping OK"
    elif port_listening "$IG_LISTEN_PORT"; then
        status_line "PingGateway" "RUNNING" "HTTPS :$IG_LISTEN_PORT listening; ping HTTP $code"
    else
        status_line "PingGateway" "STOPPED" "HTTP ping $code, HTTPS :$IG_LISTEN_PORT not listening"
        failures=$((failures + 1))
    fi

    if [[ "$INSTALL_LB" == "true" ]]; then
        code=$(http_code "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/lb-health")
        if [[ "$code" == "200" ]]; then
            status_line "Load balancer" "RUNNING" "nginx :$IG_HTTPS_PORT -> PingGateway :$IG_LISTEN_PORT"
        else
            status_line "Load balancer" "STOPPED" "nginx :$IG_HTTPS_PORT (HTTP $code)"
            failures=$((failures + 1))
        fi
    fi

    code=$(http_code "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform/")
    if [[ "$code" =~ ^(200|302)$ ]]; then
        status_line "Platform Admin UI" "OK" "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform/ (HTTP $code)"
    else
        status_line "Platform Admin UI" "WARN" "HTTP $code"
    fi

    code=$(http_code "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/enduser/")
    if [[ "$code" =~ ^(200|302)$ ]]; then
        status_line "End User UI" "OK" "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/enduser/ (HTTP $code)"
    else
        status_line "End User UI" "WARN" "HTTP $code"
    fi

    if [[ -d "${PAZ_DIR:-}" ]]; then
        if port_listening "${PAZ_HTTPS_PORT:-7443}"; then
            status_line "PingAuthorize" "RUNNING" "HTTPS :${PAZ_HTTPS_PORT:-7443}"
        else
            status_line "PingAuthorize" "STOPPED" "HTTPS :${PAZ_HTTPS_PORT:-7443}"
            optional_failures=$((optional_failures + 1))
        fi
    else
        status_line "PingAuthorize" "SKIPPED" "Optional component not installed"
    fi

    if [[ -d "${PAP_DIR:-}" ]]; then
        if port_listening "${PAP_PORT:-8445}"; then
            status_line "Policy Editor" "RUNNING" "HTTPS :${PAP_PORT:-8445}"
        else
            status_line "Policy Editor" "STOPPED" "HTTPS :${PAP_PORT:-8445}"
            optional_failures=$((optional_failures + 1))
        fi
    else
        status_line "Policy Editor" "SKIPPED" "Optional component not installed"
    fi

    echo "=============================================================================="
    if [[ $failures -eq 0 ]]; then
        success "Required platform components are healthy"
    else
        warning "$failures required check(s) need attention"
    fi
    if [[ $optional_failures -gt 0 ]]; then
        warning "$optional_failures optional component check(s) need attention"
    fi
}

function show_health() {
    show_service_status
}

function create_backup() {
    local backup_dir="/opt/platform8/backups/backup-$(date +%Y%m%d-%H%M%S)"
    info "Creating backup in $backup_dir..."

    sudo mkdir -p "$backup_dir"

    sudo cp -a "$PROJECT_ROOT/platformconfig.env" "$backup_dir/platformconfig.env" 2>/dev/null || true
    [[ -f "$PROJECT_ROOT/.install-state" ]] && sudo cp -a "$PROJECT_ROOT/.install-state" "$backup_dir/install-state" 2>/dev/null || true

    for instance in "${DS_INSTANCES[@]}"; do
        if [[ -d "${DS_DIR}/${instance}" ]]; then
            info "Backing up DS $instance..."
            sudo cp -a "${DS_DIR}/${instance}" "$backup_dir/ds-${instance}" 2>/dev/null || true
        fi
    done

    if [[ -d "${AM_DIR:-}" ]]; then
        info "Backing up AM DS-mode configuration..."
        sudo cp -a "$AM_DIR" "$backup_dir/am-openam" 2>/dev/null || true
    fi
    if [[ -d "${AM_FBC:-}" && "${AM_FBC:-}" != "${AM_DIR:-}" ]]; then
        info "Backing up AM FBC directory..."
        sudo cp -a "$AM_FBC" "$backup_dir/am-fbc" 2>/dev/null || true
    fi
    if [[ -d "$IDM_CONFIG_DIR" ]]; then
        info "Backing up IDM configuration..."
        sudo cp -a "$IDM_CONFIG_DIR" "$backup_dir/idm-conf" 2>/dev/null || true
    fi
    if [[ -d "$IG_CONFIG" ]]; then
        info "Backing up PingGateway configuration..."
        sudo cp -a "$IG_CONFIG" "$backup_dir/ig-config" 2>/dev/null || true
    fi
    if [[ -d "$IG_KEY_DIR" ]]; then
        info "Backing up PingGateway TLS material..."
        sudo cp -a "$IG_KEY_DIR" "$backup_dir/ig-security" 2>/dev/null || true
    fi
    if [[ -d "${PAZ_DIR:-}/config" ]]; then
        info "Backing up PingAuthorize configuration..."
        sudo cp -a "${PAZ_DIR}/config" "$backup_dir/paz-config" 2>/dev/null || true
    fi
    if [[ -d "${PAP_DIR:-}/config" ]]; then
        info "Backing up Policy Editor configuration..."
        sudo cp -a "${PAP_DIR}/config" "$backup_dir/pap-config" 2>/dev/null || true
    fi

    success "Backup created at $backup_dir"
}

function install_tomcat() {
    local setup_script="$PROJECT_ROOT/bin/platform8-setup.sh"
    info "Installing Tomcat 10 using platform8-setup.sh..."

    if [[ ! -x "$setup_script" ]]; then
        error "Setup script not found or not executable: $setup_script"
        exit 1
    fi

    "$setup_script" tomcat
}

function show_usage() {
    cat <<EOF
Platform 8 Service Control Script
Usage: $0 {start|stop|restart|restart-ig|status|health|backup|install-tomcat|help}

Commands:
  start           Start required Platform 8 services and optional PAZ/PAP
  stop            Stop services in reverse dependency order
  restart         Restart the platform
  restart-ig      Restart PingGateway only
  status          Show component status and key endpoints
  health          Alias for status, intended for quick checks
  backup          Create a local configuration/data backup
  install-tomcat  Run platform8-setup.sh tomcat
  help            Show this help message

Required runtime platform:
  DS config, DS CTS, DS idrepo, PingAM/Tomcat, PingIDM, PingGateway

Endpoint layer:
  Platform Admin UI and End User UI run through Tomcat and PingGateway

Optional runtime platform:
  PingAuthorize Server and Policy Editor when installed under /ping

Startup order:
  DS -> Tomcat/PingAM -> PingIDM -> optional PAZ/PAP -> PingGateway
EOF
}

case "${1:-help}" in
    start)
        start_all_services
        ;;
    stop)
        stop_all_services
        ;;
    restart)
        restart_all_services
        ;;
    restart-ig)
        restart_ig
        ;;
    status)
        show_service_status
        ;;
    health)
        show_health
        ;;
    backup)
        create_backup
        ;;
    install-tomcat)
        install_tomcat
        ;;
    help|--help|-h)
        show_usage
        ;;
    *)
        error "Unknown command: $1"
        echo
        show_usage
        exit 1
        ;;
esac
