#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: platform8-monitor.sh
# Description: Real-time monitoring dashboard for Platform 8 services
#              Shows service status, resource usage, and recent errors
################################################################################

# Load configuration
source ./platformconfig.env

# Terminal colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color
BOLD='\033[1m'

# Dashboard settings
REFRESH_INTERVAL=${1:-5}  # Default 5 seconds
SHOW_LOGS=true
SHOW_METRICS=true

# -----------------------------------------------------------------------------
# Helper functions
# -----------------------------------------------------------------------------
function clear_screen() {
    clear
    tput cup 0 0
}

function print_header() {
    echo -e "${BOLD}${BLUE}╔══════════════════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}${BLUE}║                        Platform 8 Monitoring Dashboard                       ║${NC}"
    echo -e "${BOLD}${BLUE}╚══════════════════════════════════════════════════════════════════════════════╝${NC}"
    echo
}

function get_service_status() {
    local service=$1
    local check_command=$2
    
    if eval "$check_command" >/dev/null 2>&1; then
        echo -e "${GREEN}●${NC} Running"
    else
        echo -e "${RED}●${NC} Stopped"
    fi
}

function get_http_status() {
    local url=$1
    local timeout=${2:-3}
    
    local code=$(curl -s -o /dev/null -w "%{http_code}" --max-time $timeout "$url" 2>/dev/null || echo "000")
    
    case $code in
        200|302|401) echo -e "${GREEN}●${NC} HTTP $code" ;;
        000) echo -e "${RED}●${NC} Unreachable" ;;
        *) echo -e "${YELLOW}●${NC} HTTP $code" ;;
    esac
}

function format_bytes() {
    local bytes=$1
    if [[ $bytes -lt 1024 ]]; then
        echo "${bytes}B"
    elif [[ $bytes -lt 1048576 ]]; then
        echo "$((bytes/1024))KB"
    elif [[ $bytes -lt 1073741824 ]]; then
        echo "$((bytes/1048576))MB"
    else
        echo "$((bytes/1073741824))GB"
    fi
}

function get_process_info() {
    local pattern=$1
    local info=$(ps aux | grep -E "$pattern" | grep -v grep | head -1)
    
    if [[ -n "$info" ]]; then
        local pid=$(echo "$info" | awk '{print $2}')
        local cpu=$(echo "$info" | awk '{print $3}')
        local mem=$(echo "$info" | awk '{print $4}')
        local vsz=$(echo "$info" | awk '{print $5}')
        local rss=$(echo "$info" | awk '{print $6}')
        
        echo "PID: $pid | CPU: ${cpu}% | MEM: ${mem}% | RSS: $(format_bytes $((rss*1024)))"
    else
        echo "Not running"
    fi
}

# -----------------------------------------------------------------------------
# Service monitoring functions
# -----------------------------------------------------------------------------
function monitor_ds() {
    echo -e "${BOLD}${CYAN}Directory Services:${NC}"
    
    for instance in config cts idrepo; do
        local port_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER_LDAPS_PORT"
        if [[ "$instance" == "config" ]]; then
            port_var="DS_AMCONFIG_SERVER_LDAPS_PORT"
        fi
        local port="${!port_var:-}"
        local status=$(get_service_status "DS $instance" "netstat -tuln 2>/dev/null | grep -q ':$port '")
        
        printf "  %-12s %s" "DS-$instance:" "$status"
        
        if [[ "$status" == *"Running"* ]]; then
            local ds_info=$(get_process_info "ds-$instance.*DirectoryServer")
            echo " | $ds_info"
        else
            echo
        fi
    done
    echo
}

function monitor_am() {
    echo -e "${BOLD}${CYAN}Access Management (AM):${NC}"
    
    local status=$(get_http_status "$AM_URL/json/serverinfo/*")
    printf "  %-12s %s" "Status:" "$status"
    
    if [[ "$status" == *"200"* ]] || [[ "$status" == *"302"* ]]; then
        # Get Tomcat process info
        local tomcat_info=$(get_process_info "catalina.*tomcat")
        echo " | $tomcat_info"
        
        # Check AM specific endpoints
        echo -n "  Endpoints:   "
        echo -n "Console: $(get_http_status "$AM_URL/console") | "
        echo -n "REST: $(get_http_status "$AM_URL/json") | "
        echo "OAuth2: $(get_http_status "$AM_URL/oauth2")"
    else
        echo
    fi
    echo
}

function monitor_idm() {
    echo -e "${BOLD}${CYAN}Identity Management (IDM):${NC}"
    
    local status=$(get_http_status "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/info/ping")
    printf "  %-12s %s" "Status:" "$status"
    
    if [[ "$status" == *"200"* ]]; then
        local idm_info=$(get_process_info "openidm.*felix")
        echo " | $idm_info"
        
        # Check IDM endpoints
        echo -n "  Endpoints:   "
        echo -n "Admin: $(get_http_status "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/admin") | "
        echo -n "API: $(get_http_status "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/config") | "
        echo "Managed: $(get_http_status "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/managed/user?_queryFilter=true&_pageSize=1")"
    else
        echo
    fi
    echo
}

function monitor_ig() {
    echo -e "${BOLD}${CYAN}PingGateway (IG):${NC}"
    
    local status=$(get_http_status "http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/ping")
    printf "  %-12s %s" "Status:" "$status"
    
    if [[ "$status" == *"200"* ]]; then
        local ig_info=$(get_process_info "openig")
        echo " | $ig_info"
        
        # Check key routes
        echo -n "  Routes:      "
        echo -n "Platform: $(get_http_status "https://$IG_HOSTNAME:$IG_HTTPS_PORT/platform/") | "
        echo -n "Login: $(get_http_status "https://$IG_HOSTNAME:$IG_HTTPS_PORT/am/") | "
        echo "API: $(get_http_status "https://$IG_HOSTNAME:$IG_HTTPS_PORT/openidm/")"
    else
        echo
    fi
    echo
}

# -----------------------------------------------------------------------------
# System metrics
# -----------------------------------------------------------------------------
function show_system_metrics() {
    echo -e "${BOLD}${CYAN}System Metrics:${NC}"
    
    # CPU and Load
    local cpu_usage=$(top -bn1 | grep "Cpu(s)" | awk '{print $2}' | cut -d'%' -f1)
    local load_avg=$(uptime | awk -F'load average:' '{print $2}')
    echo "  CPU Usage:   ${cpu_usage}% | Load Average:${load_avg}"
    
    # Memory
    local mem_info=$(free -h | grep Mem)
    local mem_total=$(echo "$mem_info" | awk '{print $2}')
    local mem_used=$(echo "$mem_info" | awk '{print $3}')
    local mem_free=$(echo "$mem_info" | awk '{print $4}')
    local mem_percent=$(free | grep Mem | awk '{print int($3/$2 * 100)}')
    
    echo -n "  Memory:      ${mem_used} / ${mem_total} (${mem_percent}%)"
    if [[ $mem_percent -gt 90 ]]; then
        echo -e " ${RED}[HIGH]${NC}"
    elif [[ $mem_percent -gt 75 ]]; then
        echo -e " ${YELLOW}[WARN]${NC}"
    else
        echo
    fi
    
    # Disk
    local disk_info=$(df -h "$BASE_INSTALL_DIR" | tail -1)
    local disk_used=$(echo "$disk_info" | awk '{print $3}')
    local disk_total=$(echo "$disk_info" | awk '{print $2}')
    local disk_percent=$(echo "$disk_info" | awk '{print $5}' | sed 's/%//')
    
    echo -n "  Disk Usage:  ${disk_used} / ${disk_total} (${disk_percent}%)"
    if [[ $disk_percent -gt 90 ]]; then
        echo -e " ${RED}[HIGH]${NC}"
    elif [[ $disk_percent -gt 80 ]]; then
        echo -e " ${YELLOW}[WARN]${NC}"
    else
        echo
    fi
    
    # Network connections
    local established=$(netstat -an 2>/dev/null | grep -c ESTABLISHED || echo 0)
    local listening=$(netstat -an 2>/dev/null | grep -c LISTEN || echo 0)
    echo "  Network:     $established established, $listening listening"
    
    echo
}

# -----------------------------------------------------------------------------
# Recent log entries
# -----------------------------------------------------------------------------
function show_recent_logs() {
    echo -e "${BOLD}${CYAN}Recent Log Activity:${NC}"
    
    # AM/Tomcat logs
    if [[ -f "$TOMCAT_DIR/logs/catalina.out" ]]; then
        local am_errors=$(tail -1000 "$TOMCAT_DIR/logs/catalina.out" 2>/dev/null | grep -c "ERROR\|SEVERE" || echo 0)
        local am_warns=$(tail -1000 "$TOMCAT_DIR/logs/catalina.out" 2>/dev/null | grep -c "WARN" || echo 0)
        
        echo -n "  AM/Tomcat:   "
        if [[ $am_errors -gt 0 ]]; then
            echo -e "${RED}$am_errors errors${NC}, ${YELLOW}$am_warns warnings${NC} (last 1000 lines)"
        elif [[ $am_warns -gt 0 ]]; then
            echo -e "${GREEN}0 errors${NC}, ${YELLOW}$am_warns warnings${NC} (last 1000 lines)"
        else
            echo -e "${GREEN}No recent errors or warnings${NC}"
        fi
        
        # Show last error if any
        if [[ $am_errors -gt 0 ]]; then
            local last_error=$(tail -1000 "$TOMCAT_DIR/logs/catalina.out" 2>/dev/null | grep -E "ERROR|SEVERE" | tail -1)
            if [[ -n "$last_error" ]]; then
                echo "    Last: $(echo "$last_error" | cut -c1-70)..."
            fi
        fi
    fi
    
    # IDM logs
    if [[ -f "$IDM_LOGS_DIR/idm0.log" ]]; then
        local idm_errors=$(tail -1000 "$IDM_LOGS_DIR/idm0.log" 2>/dev/null | grep -c "ERROR\|SEVERE" || echo 0)
        
        echo -n "  IDM:         "
        if [[ $idm_errors -gt 0 ]]; then
            echo -e "${RED}$idm_errors errors${NC} (last 1000 lines)"
        else
            echo -e "${GREEN}No recent errors${NC}"
        fi
    fi
    
    echo
}

# -----------------------------------------------------------------------------
# Connection statistics
# -----------------------------------------------------------------------------
function show_connections() {
    echo -e "${BOLD}${CYAN}Active Connections:${NC}"
    
    # Count connections per service
    local am_conn=$(netstat -an 2>/dev/null | grep -c ":$TOMCAT_HTTP_PORT " || echo 0)
    local idm_conn=$(netstat -an 2>/dev/null | grep -c ":$BOOT_PORT_HTTP " || echo 0)
    local ig_conn=$(netstat -an 2>/dev/null | grep -c ":$IG_HTTP_PORT " || echo 0)
    
    echo "  AM:  $am_conn | IDM: $idm_conn | IG: $ig_conn"
    echo
}

# -----------------------------------------------------------------------------
# Alert checks
# -----------------------------------------------------------------------------
function check_alerts() {
    local alerts=()
    
    # Check service health
    if ! curl -s -o /dev/null "$AM_URL" 2>/dev/null; then
        alerts+=("AM is not responding")
    fi
    
    if ! curl -s -o /dev/null "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/info/ping" 2>/dev/null; then
        alerts+=("IDM is not responding")
    fi
    
    # Check resources
    local mem_percent=$(free | grep Mem | awk '{print int($3/$2 * 100)}')
    if [[ $mem_percent -gt 90 ]]; then
        alerts+=("Memory usage critical: ${mem_percent}%")
    fi
    
    local disk_percent=$(df "$BASE_INSTALL_DIR" | tail -1 | awk '{print $5}' | sed 's/%//')
    if [[ $disk_percent -gt 90 ]]; then
        alerts+=("Disk usage critical: ${disk_percent}%")
    fi
    
    # Display alerts
    if [[ ${#alerts[@]} -gt 0 ]]; then
        echo -e "${BOLD}${RED}⚠ ALERTS:${NC}"
        for alert in "${alerts[@]}"; do
            echo -e "  ${RED}• $alert${NC}"
        done
        echo
    fi
}

# -----------------------------------------------------------------------------
# Main monitoring loop
# -----------------------------------------------------------------------------
function show_dashboard() {
    while true; do
        clear_screen
        print_header
        
        echo -e "${BOLD}Last Update:${NC} $(date '+%Y-%m-%d %H:%M:%S') | ${BOLD}Refresh:${NC} ${REFRESH_INTERVAL}s | ${BOLD}Press Ctrl+C to exit${NC}"
        echo
        
        # Check for alerts first
        check_alerts
        
        # Service status
        monitor_ds
        monitor_am
        monitor_idm
        monitor_ig
        
        # System metrics
        if [[ "$SHOW_METRICS" == "true" ]]; then
            show_system_metrics
        fi
        
        # Connections
        show_connections
        
        # Recent logs
        if [[ "$SHOW_LOGS" == "true" ]]; then
            show_recent_logs
        fi
        
        # Footer
        echo -e "${BOLD}${BLUE}════════════════════════════════════════════════════════════════════════════════${NC}"
        echo -e "Commands: ${BOLD}q${NC} - quit | ${BOLD}l${NC} - toggle logs | ${BOLD}m${NC} - toggle metrics | ${BOLD}+/-${NC} - change refresh"
        
        # Wait for input or timeout
        read -t $REFRESH_INTERVAL -n 1 key || true
        
        case ${key:-} in
            q|Q) break ;;
            l|L) [[ "$SHOW_LOGS" == "true" ]] && SHOW_LOGS=false || SHOW_LOGS=true ;;
            m|M) [[ "$SHOW_METRICS" == "true" ]] && SHOW_METRICS=false || SHOW_METRICS=true ;;
            +) ((REFRESH_INTERVAL++)) ;;
            -) [[ $REFRESH_INTERVAL -gt 1 ]] && ((REFRESH_INTERVAL--)) ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# Script execution
# -----------------------------------------------------------------------------
# Handle Ctrl+C gracefully
trap 'echo -e "\n${BOLD}Monitoring stopped.${NC}"; exit 0' INT TERM

# Check if running in compatible terminal
if [[ ! -t 1 ]]; then
    echo "This script requires an interactive terminal."
    exit 1
fi

# Start dashboard
show_dashboard