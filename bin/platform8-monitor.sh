#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: platform8-monitor.sh
# Description: Monitoring dashboard and one-shot health snapshot for Platform 8.
################################################################################

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${BIN_DIR}/.." && pwd)"
cd "$PROJECT_ROOT"

# platformconfig.env uses $(pwd) for SCRIPT_DIR, so source it from repo root.
source "$PROJECT_ROOT/platformconfig.env"

DS_INSTANCES=(config cts idrepo)
REFRESH_INTERVAL=5
SHOW_LOGS=true
SHOW_METRICS=true
ONCE=false
SHOW_HELP=false
OVERALL_STATUS=0
ALERTS=()

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    NC='\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    CYAN=''
    BOLD=''
    NC=''
fi

function show_usage() {
    cat <<EOF
Platform 8 Monitoring Dashboard
Usage: $0 [seconds] [--once] [--interval N] [--no-logs] [--no-metrics]

Options:
  --once, -1       Print one health snapshot and exit
  --interval, -i   Refresh interval in seconds for dashboard mode
  --no-logs        Hide recent log summary
  --no-metrics     Hide host metrics
  --help, -h       Show this help

Required runtime platform:
  DS config, DS CTS, DS idrepo, PingAM/Tomcat, PingIDM, PingGateway

Endpoint layer:
  Platform Admin UI, End User UI, and AM XUI through PingGateway

Optional runtime platform:
  PingAuthorize Server and Policy Editor when installed under /ping
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --once|-1)
            ONCE=true
            ;;
        --interval|-i)
            shift
            REFRESH_INTERVAL="${1:-5}"
            ;;
        --no-logs)
            SHOW_LOGS=false
            ;;
        --no-metrics)
            SHOW_METRICS=false
            ;;
        --help|-h)
            SHOW_HELP=true
            ;;
        ''|*[!0-9]*)
            echo "Unknown option: $1" >&2
            show_usage
            exit 1
            ;;
        *)
            REFRESH_INTERVAL="$1"
            ;;
    esac
    shift || true
done

if [[ "$SHOW_HELP" == "true" ]]; then
    show_usage
    exit 0
fi

if [[ ! "$REFRESH_INTERVAL" =~ ^[0-9]+$ ]] || [[ "$REFRESH_INTERVAL" -lt 1 ]]; then
    echo "Refresh interval must be a positive integer" >&2
    exit 1
fi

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

function pids_for() {
    local pattern=$1
    pgrep -f "$pattern" 2>/dev/null || true
}

function first_pid_for() {
    local pattern=$1
    pids_for "$pattern" | head -n 1
}

function http_code() {
    local url=$1
    local timeout=${2:-4}
    local code

    code=$(curl -ksS -o /dev/null -w "%{http_code}" --max-time "$timeout" "$url" 2>/dev/null) || code="000"
    printf "%s" "${code:-000}"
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

function mark_status() {
    local status=$1

    case "$status" in
        FAIL)
            OVERALL_STATUS=2
            ;;
        WARN)
            if [[ "$OVERALL_STATUS" -lt 2 ]]; then
                OVERALL_STATUS=1
            fi
            ;;
    esac
}

function status_text() {
    local status=$1
    case "$status" in
        OK)   printf "%bOK%b" "$GREEN" "$NC" ;;
        WARN) printf "%bWARN%b" "$YELLOW" "$NC" ;;
        FAIL) printf "%bFAIL%b" "$RED" "$NC" ;;
        SKIP) printf "%bSKIP%b" "$CYAN" "$NC" ;;
        INFO) printf "%bINFO%b" "$BLUE" "$NC" ;;
        *)    printf "%s" "$status" ;;
    esac
}

function print_check() {
    local name=$1
    local status=$2
    local detail=${3:-}

    mark_status "$status"
    printf "  %-28s %-8b %s\n" "$name" "$(status_text "$status")" "$detail"
}

function add_alert() {
    ALERTS+=("$1")
}

function format_bytes() {
    local bytes=${1:-0}
    if [[ "$bytes" -lt 1024 ]]; then
        echo "${bytes}B"
    elif [[ "$bytes" -lt 1048576 ]]; then
        echo "$((bytes / 1024))KB"
    elif [[ "$bytes" -lt 1073741824 ]]; then
        echo "$((bytes / 1048576))MB"
    else
        echo "$((bytes / 1073741824))GB"
    fi
}

function process_info() {
    local pattern=$1
    local pid

    pid=$(first_pid_for "$pattern")
    if [[ -z "$pid" ]]; then
        echo "process not found"
        return 1
    fi

    ps -p "$pid" -o pid=,pcpu=,pmem=,rss=,etime= 2>/dev/null | awk '{
        rss=$4 * 1024;
        unit="B";
        if (rss >= 1073741824) { rss=sprintf("%.1fGB", rss/1073741824); }
        else if (rss >= 1048576) { rss=sprintf("%.0fMB", rss/1048576); }
        else if (rss >= 1024) { rss=sprintf("%.0fKB", rss/1024); }
        else { rss=sprintf("%.0fB", rss); }
        printf "pid=%s cpu=%s%% mem=%s%% rss=%s uptime=%s", $1, $2, $3, rss, $5
    }'
}

function print_section() {
    echo
    echo -e "${BOLD}${CYAN}$1${NC}"
    printf '%*s\n' 78 '' | tr ' ' '-'
}

function show_header() {
    echo -e "${BOLD}${BLUE}Platform 8 Monitor${NC}"
    echo "Time: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "Root: $PROJECT_ROOT"
}

function show_inventory() {
    print_section "Platform Inventory"
    print_check "DS config store" "INFO" "Required, LDAPS ${DS_AMCONFIG_SERVER_LDAPS_PORT}"
    print_check "DS CTS store" "INFO" "Required, LDAPS ${DS_CTS_SERVER_LDAPS_PORT}"
    print_check "DS idrepo store" "INFO" "Required, LDAPS ${DS_IDREPO_SERVER_LDAPS_PORT}"
    print_check "PingAM" "INFO" "Required, Tomcat webapp at $AM_URL"
    print_check "PingIDM" "INFO" "Required, http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/openidm"
    print_check "PingGateway" "INFO" "Required, HTTPS ${IG_HTTPS_PORT}, config $IG_CFG_DIR"
    print_check "Platform UI" "INFO" "Endpoint layer through PingGateway"

    if [[ -d "${PAZ_DIR:-}" ]]; then
        print_check "PingAuthorize" "INFO" "Optional, installed at $PAZ_DIR"
    else
        print_check "PingAuthorize" "SKIP" "Optional component not installed"
    fi

    if [[ -d "${PAP_DIR:-}" ]]; then
        print_check "Policy Editor" "INFO" "Optional, installed at $PAP_DIR"
    else
        print_check "Policy Editor" "SKIP" "Optional component not installed"
    fi
}

function show_install_state() {
    print_section "Install State"

    if [[ -f "$PROJECT_ROOT/.install-state" ]]; then
        local state
        state=$(tr '\n' ' ' < "$PROJECT_ROOT/.install-state")
        print_check ".install-state" "OK" "$state"
    else
        print_check ".install-state" "WARN" "No install state file found"
    fi

    local latest_log
    latest_log=$(ls -1t /var/log/platform8/install-*.log 2>/dev/null | head -n 1 || true)
    if [[ -n "$latest_log" ]]; then
        print_check "latest install log" "INFO" "$latest_log"
    else
        print_check "latest install log" "WARN" "No /var/log/platform8/install-*.log found"
    fi
}

function monitor_ds() {
    print_section "Directory Services"

    local instance
    for instance in "${DS_INSTANCES[@]}"; do
        local port_var
        local port
        local pattern
        local info

        port_var=$(ds_port_var "$instance")
        port="${!port_var:-}"
        pattern=$(ds_process_pattern "$instance")
        info=$(process_info "$pattern" || true)

        if [[ -n "$port" ]] && port_listening "$port"; then
            print_check "DS $instance" "OK" "LDAPS :$port, $info"
        else
            print_check "DS $instance" "FAIL" "LDAPS :${port:-unknown} not listening, $info"
            add_alert "DS $instance is not listening on LDAPS port ${port:-unknown}"
        fi
    done
}

function monitor_am() {
    print_section "Access Management"

    local code
    local info

    code=$(http_code "$AM_URL/json/serverinfo/*")
    info=$(process_info "org.apache.catalina.startup.Bootstrap.*start" || true)
    if [[ "$code" == "200" ]]; then
        print_check "AM serverinfo" "OK" "$AM_URL/json/serverinfo/* HTTP $code, $info"
    else
        print_check "AM serverinfo" "FAIL" "HTTP $code, $info"
        add_alert "AM serverinfo is not healthy (HTTP $code)"
    fi

    code=$(http_code "$AM_URL/console")
    if [[ "$code" =~ ^(200|302|401)$ ]]; then
        print_check "AM console direct" "OK" "HTTP $code"
    else
        print_check "AM console direct" "WARN" "HTTP $code"
    fi
}

function monitor_idm() {
    print_section "Identity Management"

    local code
    local info

    code=$(http_code "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/openidm/info/ping")
    info=$(process_info "org.forgerock.openidm.launcher.Main" || true)
    if [[ "$code" == "200" ]]; then
        print_check "IDM ping" "OK" "HTTP $code, $info"
    else
        print_check "IDM ping" "FAIL" "HTTP $code, $info"
        add_alert "IDM ping is not healthy (HTTP $code)"
    fi

    code=$(http_code "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/admin/")
    if [[ "$code" =~ ^(200|302|401)$ ]]; then
        print_check "IDM admin direct" "OK" "HTTP $code"
    else
        print_check "IDM admin direct" "WARN" "HTTP $code"
    fi
}

function monitor_ig() {
    print_section "PingGateway"

    local code
    local info

    code=$(http_code "http://${IG_HOSTNAME}:${IG_HTTP_PORT}/openig/ping")
    info=$(process_info "org.forgerock.openig.standalone.Start.*${IG_CFG_DIR}" || true)
    if [[ "$code" == "200" ]]; then
        print_check "IG HTTP ping" "OK" "HTTP $code, $info"
    elif port_listening "$IG_HTTPS_PORT"; then
        print_check "IG HTTP ping" "WARN" "HTTP $code, HTTPS :$IG_HTTPS_PORT listening, $info"
    else
        print_check "IG HTTP ping" "FAIL" "HTTP $code, $info"
        add_alert "PingGateway ping is not healthy (HTTP $code)"
    fi

    code=$(http_code "https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/")
    if [[ "$code" =~ ^(200|302|401|403)$ ]]; then
        print_check "IG HTTPS root" "OK" "HTTP $code"
    else
        print_check "IG HTTPS root" "FAIL" "HTTP $code"
        add_alert "PingGateway HTTPS root is not healthy (HTTP $code)"
    fi
}

function monitor_ui_routes() {
    print_section "Platform Routes"

    local code
    local route
    local label
    local routes=(
        "AM Console|https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/am/console"
        "AM XUI|https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/am/XUI/"
        "IDM Admin|https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/admin"
        "Platform Admin UI|https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/platform/"
        "End User UI|https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}/enduser/"
    )

    for route in "${routes[@]}"; do
        IFS='|' read -r label url <<< "$route"
        code=$(http_code "$url")
        if [[ "$code" =~ ^(200|302|401|403)$ ]]; then
            print_check "$label" "OK" "$url HTTP $code"
        else
            print_check "$label" "WARN" "$url HTTP $code"
        fi
    done
}

function monitor_paz_optional() {
    if [[ ! -d "${PAZ_DIR:-}" && ! -d "${PAP_DIR:-}" ]]; then
        return 0
    fi

    print_section "PingAuthorize Optional Components"

    local code
    if [[ -d "${PAZ_DIR:-}" ]]; then
        code=$(http_code "https://${PAZ_HOSTNAME}:${PAZ_HTTPS_PORT}/")
        if [[ "$code" =~ ^(200|302|401|403)$ ]] || port_listening "${PAZ_HTTPS_PORT:-7443}"; then
            print_check "PingAuthorize" "OK" "HTTPS :${PAZ_HTTPS_PORT:-7443}, HTTP $code"
        else
            print_check "PingAuthorize" "WARN" "Optional component installed but not reachable; HTTPS :${PAZ_HTTPS_PORT:-7443}, HTTP $code"
        fi
    fi

    if [[ -d "${PAP_DIR:-}" ]]; then
        code=$(http_code "https://${PAP_HOSTNAME}:${PAP_PORT}/")
        if [[ "$code" =~ ^(200|302|401|403)$ ]] || port_listening "${PAP_PORT:-8445}"; then
            print_check "Policy Editor" "OK" "HTTPS :${PAP_PORT:-8445}, HTTP $code"
        else
            print_check "Policy Editor" "WARN" "Optional component installed but not reachable; HTTPS :${PAP_PORT:-8445}, HTTP $code"
        fi
    fi
}

function show_system_metrics() {
    print_section "Host Metrics"

    local load_avg
    local mem_percent
    local disk_percent
    local disk_target="$BASE_INSTALL_DIR"

    load_avg=$(uptime | awk -F'load average:' '{gsub(/^ /, "", $2); print $2}')
    print_check "load average" "INFO" "$load_avg"

    mem_percent=$(free | awk '/^Mem:/ {print int($3/$2 * 100)}')
    if [[ "$mem_percent" -ge 90 ]]; then
        print_check "memory" "FAIL" "$(free -h | awk '/^Mem:/ {print $3 " / " $2}') (${mem_percent}%)"
        add_alert "Memory usage critical: ${mem_percent}%"
    elif [[ "$mem_percent" -ge 75 ]]; then
        print_check "memory" "WARN" "$(free -h | awk '/^Mem:/ {print $3 " / " $2}') (${mem_percent}%)"
    else
        print_check "memory" "OK" "$(free -h | awk '/^Mem:/ {print $3 " / " $2}') (${mem_percent}%)"
    fi

    [[ -e "$disk_target" ]] || disk_target=$(dirname "$disk_target")
    [[ -n "$disk_target" ]] || disk_target="/"
    disk_percent=$(df "$disk_target" | awk 'NR==2 {gsub(/%/, "", $5); print $5}')
    if [[ "$disk_percent" -ge 90 ]]; then
        print_check "disk $disk_target" "FAIL" "$(df -h "$disk_target" | awk 'NR==2 {print $3 " / " $2 " (" $5 ")"}')"
        add_alert "Disk usage critical on $disk_target: ${disk_percent}%"
    elif [[ "$disk_percent" -ge 80 ]]; then
        print_check "disk $disk_target" "WARN" "$(df -h "$disk_target" | awk 'NR==2 {print $3 " / " $2 " (" $5 ")"}')"
    else
        print_check "disk $disk_target" "OK" "$(df -h "$disk_target" | awk 'NR==2 {print $3 " / " $2 " (" $5 ")"}')"
    fi

    if command_exists ss; then
        print_check "network sockets" "INFO" "$(ss -tan 2>/dev/null | awk 'NR>1 {count[$1]++} END {for (state in count) printf "%s=%s ", state, count[state]}')"
    elif command_exists netstat; then
        print_check "network sockets" "INFO" "$(netstat -an 2>/dev/null | awk '/tcp/ {count[$6]++} END {for (state in count) printf "%s=%s ", state, count[state]}')"
    fi
}

function count_log_matches() {
    local file=$1
    local pattern=$2
    tail -1000 "$file" 2>/dev/null | grep -Eic "$pattern" || true
}

function show_log_summary() {
    print_section "Recent Log Summary"

    local file
    local errors
    local warns

    if [[ -f "$TOMCAT_DIR/logs/catalina.out" ]]; then
        file="$TOMCAT_DIR/logs/catalina.out"
        errors=$(count_log_matches "$file" 'ERROR|SEVERE|Exception')
        warns=$(count_log_matches "$file" 'WARN')
        if [[ "$errors" -gt 0 ]]; then
            print_check "Tomcat/AM log" "WARN" "$errors errors, $warns warnings in last 1000 lines"
        else
            print_check "Tomcat/AM log" "OK" "$errors errors, $warns warnings in last 1000 lines"
        fi
    else
        print_check "Tomcat/AM log" "SKIP" "$TOMCAT_DIR/logs/catalina.out not found"
    fi

    file=""
    for candidate in "$IDM_LOGS_DIR/idm0.log" "$IDM_LOGS_DIR/openidm.log" "$IDM_LOGS_DIR/openidm0.log"; do
        if [[ -f "$candidate" ]]; then
            file="$candidate"
            break
        fi
    done
    if [[ -n "$file" ]]; then
        errors=$(count_log_matches "$file" 'ERROR|SEVERE|Exception')
        warns=$(count_log_matches "$file" 'WARN')
        if [[ "$errors" -gt 0 ]]; then
            print_check "IDM log" "WARN" "$errors errors, $warns warnings in last 1000 lines ($file)"
        else
            print_check "IDM log" "OK" "$errors errors, $warns warnings in last 1000 lines ($file)"
        fi
    else
        print_check "IDM log" "SKIP" "No IDM log found under $IDM_LOGS_DIR"
    fi

    file=""
    for candidate in "$IG_CFG_DIR/logs/route-system.log" "$IG_CFG_DIR/logs/console.log" "$IG_CFG_DIR/logs/ig.log" "/var/log/platform8/ig-start.log"; do
        if [[ -f "$candidate" ]]; then
            file="$candidate"
            break
        fi
    done
    if [[ -n "$file" ]]; then
        errors=$(count_log_matches "$file" 'ERROR|SEVERE|Exception')
        warns=$(count_log_matches "$file" 'WARN')
        if [[ "$errors" -gt 0 ]]; then
            print_check "PingGateway log" "WARN" "$errors errors, $warns warnings in last 1000 lines ($file)"
        else
            print_check "PingGateway log" "OK" "$errors errors, $warns warnings in last 1000 lines ($file)"
        fi
    else
        print_check "PingGateway log" "SKIP" "No IG log found"
    fi

    file=$(ls -1t /var/log/platform8/install-*.log 2>/dev/null | head -n 1 || true)
    if [[ -n "$file" ]]; then
        errors=$(count_log_matches "$file" 'FAIL|ERROR|Failed|failed')
        warns=$(count_log_matches "$file" 'WARN|WARNING')
        if grep -q "Platform 8 installation completed successfully" "$file" 2>/dev/null; then
            print_check "latest install log" "OK" "completed successfully; $errors failure-like lines, $warns warnings ($file)"
        elif [[ "$errors" -gt 0 ]]; then
            print_check "latest install log" "WARN" "$errors failure-like lines, $warns warnings ($file)"
        else
            print_check "latest install log" "OK" "$errors failure-like lines, $warns warnings ($file)"
        fi
    fi
}

function show_alerts() {
    print_section "Alerts"

    if [[ ${#ALERTS[@]} -eq 0 ]]; then
        print_check "active alerts" "OK" "none"
        return 0
    fi

    local alert
    for alert in "${ALERTS[@]}"; do
        print_check "active alert" "FAIL" "$alert"
    done
}

function render_snapshot() {
    OVERALL_STATUS=0
    ALERTS=()

    show_header
    show_inventory
    show_install_state
    monitor_ds
    monitor_am
    monitor_idm
    monitor_ig
    monitor_ui_routes
    monitor_paz_optional

    if [[ "$SHOW_METRICS" == "true" ]]; then
        show_system_metrics
    fi
    if [[ "$SHOW_LOGS" == "true" ]]; then
        show_log_summary
    fi

    show_alerts

    print_section "Overall"
    case "$OVERALL_STATUS" in
        0) print_check "platform health" "OK" "required checks passed" ;;
        1) print_check "platform health" "WARN" "warnings present" ;;
        2) print_check "platform health" "FAIL" "one or more required checks failed" ;;
    esac
}

function clear_screen() {
    if [[ -t 1 ]]; then
        clear
        tput cup 0 0 2>/dev/null || true
    fi
}

function show_dashboard() {
    if [[ ! -t 1 ]]; then
        echo "Interactive dashboard requires a terminal. Use --once for a snapshot." >&2
        exit 1
    fi

    while true; do
        clear_screen
        render_snapshot
        echo
        echo -e "${BOLD}${BLUE}Commands:${NC} q quit | l logs | m metrics | +/- refresh (${REFRESH_INTERVAL}s)"

        local key=""
        read -r -t "$REFRESH_INTERVAL" -n 1 key || true
        case "${key:-}" in
            q|Q) break ;;
            l|L)
                [[ "$SHOW_LOGS" == "true" ]] && SHOW_LOGS=false || SHOW_LOGS=true
                ;;
            m|M)
                [[ "$SHOW_METRICS" == "true" ]] && SHOW_METRICS=false || SHOW_METRICS=true
                ;;
            +)
                REFRESH_INTERVAL=$((REFRESH_INTERVAL + 1))
                ;;
            -)
                if [[ "$REFRESH_INTERVAL" -gt 1 ]]; then
                    REFRESH_INTERVAL=$((REFRESH_INTERVAL - 1))
                fi
                ;;
        esac
    done
}

trap 'echo; echo "Monitoring stopped."; exit 0' INT TERM

if [[ "$ONCE" == "true" ]]; then
    render_snapshot
    if [[ "$OVERALL_STATUS" -eq 2 ]]; then
        exit 2
    fi
    exit 0
fi

show_dashboard
