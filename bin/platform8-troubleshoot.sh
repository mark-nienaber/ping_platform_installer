#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: platform8-troubleshoot.sh
# Description: Automated troubleshooting script for Platform 8 issues
#              Diagnoses common problems and suggests solutions
################################################################################

# Load configuration
source ./platformconfig.env

# -----------------------------------------------------------------------------
# Logging functions
# -----------------------------------------------------------------------------
function info()    { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
function success() { echo -e "\033[1;32m[✔]\033[0m     $*"; }
function warning() { echo -e "\033[1;33m[⚠]\033[0m     $*"; }
function error()   { echo -e "\033[1;31m[✖]\033[0m     $*"; }
function fix()     { echo -e "\033[1;35m[FIX]\033[0m  $*"; }

# Problem tracking
declare -A PROBLEMS
declare -A SOLUTIONS
PROBLEM_COUNT=0

# -----------------------------------------------------------------------------
# Problem detection helpers
# -----------------------------------------------------------------------------
function add_problem() {
    local category=$1
    local issue=$2
    local solution=$3
    
    ((PROBLEM_COUNT++))
    PROBLEMS["$PROBLEM_COUNT"]="$category: $issue"
    SOLUTIONS["$PROBLEM_COUNT"]="$solution"
    
    error "$issue"
    fix "$solution"
    echo
}

# -----------------------------------------------------------------------------
# Service troubleshooting
# -----------------------------------------------------------------------------
function troubleshoot_ds() {
    info "Troubleshooting Directory Services..."
    
    for instance in config cts idrepo; do
        local ds_dir="${DS_DIR}/${instance}/opendj"
        local port_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER_LDAPS_PORT"
        if [[ "$instance" == "config" ]]; then
            port_var="DS_AMCONFIG_SERVER_LDAPS_PORT"
        fi
        local port="${!port_var:-}"
        
        info "Checking DS $instance..."
        
        # Check if directory exists
        if [[ ! -d "$ds_dir" ]]; then
            add_problem "DS-$instance" \
                "Installation directory not found: $ds_dir" \
                "Run the DS installation script: bash $DS_SCRIPT"
            continue
        fi
        
        # Check if process is running
        if ! pgrep -f "ds-$instance.*DirectoryServer" >/dev/null 2>&1; then
            # Try to start it
            if [[ -x "$ds_dir/bin/start-ds" ]]; then
                warning "DS $instance is not running. Attempting to start..."
                if "$ds_dir/bin/start-ds" 2>/dev/null; then
                    success "DS $instance started successfully"
                else
                    # Check logs for startup errors
                    local error_log="$ds_dir/logs/errors"
                    if [[ -f "$error_log" ]]; then
                        local last_error=$(tail -10 "$error_log" | grep -i error | tail -1)
                        add_problem "DS-$instance" \
                            "Failed to start. Last error: ${last_error:-Unknown}" \
                            "Check logs at $error_log and ensure ports are available"
                    else
                        add_problem "DS-$instance" \
                            "Failed to start and no error log found" \
                            "Check if DS is properly installed. Reinstall if necessary."
                    fi
                fi
            else
                add_problem "DS-$instance" \
                    "Start script not found or not executable" \
                    "Verify DS installation or reinstall DS"
            fi
        fi
        
        # Check port binding
        if ! netstat -tuln 2>/dev/null | grep -q ":$port "; then
            add_problem "DS-$instance" \
                "Not listening on expected port $port" \
                "Check DS configuration and ensure no other process is using port $port"
        fi
        
        # Check disk space for DS
        local ds_disk_usage=$(df "$ds_dir" 2>/dev/null | tail -1 | awk '{print $5}' | sed 's/%//')
        if [[ $ds_disk_usage -gt 90 ]]; then
            add_problem "DS-$instance" \
                "Disk space critical: ${ds_disk_usage}% used" \
                "Free up disk space or expand the filesystem"
        fi
    done
    echo
}

function troubleshoot_am() {
    info "Troubleshooting Access Management..."
    
    # Check if Tomcat is running
    if ! systemctl is-active tomcat >/dev/null 2>&1; then
        warning "Tomcat is not running. Attempting to start..."
        if sudo systemctl start tomcat 2>/dev/null; then
            success "Tomcat started successfully"
            sleep 10
        else
            add_problem "AM" \
                "Tomcat failed to start" \
                "Check: sudo journalctl -u tomcat -n 50"
        fi
    fi
    
    # Check if AM is deployed
    if [[ ! -d "$TOMCAT_WEBAPPS_DIR/am" ]]; then
        add_problem "AM" \
            "AM application not deployed in Tomcat" \
            "Run AM installation script: bash $AM_SCRIPT"
        return
    fi
    
    # Check AM accessibility
    local am_status=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$AM_URL" 2>/dev/null || echo "000")
    if [[ "$am_status" == "000" ]]; then
        add_problem "AM" \
            "AM is not responding at $AM_URL" \
            "Check Tomcat logs: tail -f $TOMCAT_DIR/logs/catalina.out"
        
        # Check for common AM startup errors
        if [[ -f "$TOMCAT_DIR/logs/catalina.out" ]]; then
            if grep -q "Invalid configuration" "$TOMCAT_DIR/logs/catalina.out"; then
                add_problem "AM" \
                    "Invalid AM configuration detected" \
                    "Check AM configuration files and connection to config DS"
            fi
            
            if grep -q "Unable to connect to configuration store" "$TOMCAT_DIR/logs/catalina.out"; then
                add_problem "AM" \
                    "Cannot connect to configuration DS" \
                    "Ensure DS config instance is running and accessible"
            fi
        fi
    elif [[ "$am_status" != "200" ]] && [[ "$am_status" != "302" ]]; then
        add_problem "AM" \
            "AM returning unexpected status: HTTP $am_status" \
            "Check AM logs for configuration or deployment issues"
    fi
    
    # Check memory settings
    if [[ -f "$TOMCAT_BIN_DIR/setenv.sh" ]]; then
        local heap_size=$(grep -oP 'Xmx\K[0-9]+' "$TOMCAT_BIN_DIR/setenv.sh" 2>/dev/null || echo "0")
        if [[ $heap_size -lt 2048 ]]; then
            add_problem "AM" \
                "Tomcat heap size too small: ${heap_size}m" \
                "Increase heap size in $TOMCAT_BIN_DIR/setenv.sh to at least -Xmx2048m"
        fi
    else
        warning "No setenv.sh found. Using default Tomcat memory settings."
    fi
    
    echo
}

function troubleshoot_idm() {
    info "Troubleshooting Identity Management..."
    
    # Check if IDM directory exists
    if [[ ! -d "$IDM_EXTRACT_DIR" ]]; then
        add_problem "IDM" \
            "IDM installation directory not found: $IDM_EXTRACT_DIR" \
            "Run IDM installation script: bash $IDM_SCRIPT"
        return
    fi
    
    # Check if IDM is running
    if ! pgrep -f "openidm.*felix" >/dev/null 2>&1; then
        warning "IDM is not running. Attempting to start..."
        if [[ -x "$IDM_EXTRACT_DIR/startup.sh" ]]; then
            cd "$IDM_EXTRACT_DIR"
            JAVA_HOME="$IDM_JAVA_HOME" PATH="$IDM_JAVA_HOME/bin:$PATH" ./startup.sh &
            sleep 20
            
            if ! pgrep -f "openidm.*felix" >/dev/null 2>&1; then
                # Check for startup errors
                if [[ -f "$IDM_LOGS_DIR/idm0.log" ]]; then
                    local startup_error=$(grep -i "error\|exception" "$IDM_LOGS_DIR/idm0.log" | tail -5)
                    add_problem "IDM" \
                        "Failed to start. Errors in log" \
                        "Check $IDM_LOGS_DIR/idm0.log for details"
                fi
            else
                success "IDM started successfully"
            fi
        else
            add_problem "IDM" \
                "Startup script not found or not executable" \
                "Verify IDM installation"
        fi
    fi
    
    # Check IDM connectivity
    local idm_status=$(curl -s -o /dev/null -w "%{http_code}" "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/info/ping" 2>/dev/null || echo "000")
    if [[ "$idm_status" != "200" ]]; then
        add_problem "IDM" \
            "IDM API not responding (HTTP $idm_status)" \
            "Check if IDM is binding to correct host/port in boot.properties"
    fi
    
    # Check repo connection
    if [[ -f "$IDM_CONFIG_DIR/datasource.jdbc-default.json" ]]; then
        if ! grep -q "$DS_IDREPO_SERVER" "$IDM_CONFIG_DIR/datasource.jdbc-default.json" 2>/dev/null; then
            warning "IDM may not be configured to use correct DS repository"
        fi
    fi
    
    echo
}

function troubleshoot_ig() {
    info "Troubleshooting PingGateway..."
    
    # Check if IG directory exists
    if [[ ! -d "$IG_DIR" ]]; then
        add_problem "IG" \
            "IG installation directory not found: $IG_DIR" \
            "Run IG installation script: bash $IG_SCRIPT"
        return
    fi
    
    # Check if IG is running
    if ! pgrep -f "openig" >/dev/null 2>&1; then
        warning "IG is not running. Attempting to start..."
        if [[ -x "$IG_DIR/bin/start.sh" ]]; then
            "$IG_DIR/bin/start.sh" &
            sleep 10
            
            if ! pgrep -f "openig" >/dev/null 2>&1; then
                add_problem "IG" \
                    "Failed to start IG" \
                    "Check IG logs in $IG_DIR/logs/"
            else
                success "IG started successfully"
            fi
        fi
    fi
    
    # Check IG routes
    if [[ -d "$IG_ROUTES" ]]; then
        local route_count=$(ls -1 "$IG_ROUTES"/*.json 2>/dev/null | wc -l)
        if [[ $route_count -eq 0 ]]; then
            add_problem "IG" \
                "No routes configured" \
                "Copy route files to $IG_ROUTES/"
        fi
    fi
    
    echo
}

# -----------------------------------------------------------------------------
# Common issues check
# -----------------------------------------------------------------------------
function check_common_issues() {
    info "Checking common issues..."
    
    # Check /etc/hosts
    for hostname in "$AM_HOSTNAME" "$IDM_HOSTNAME" "$IG_HOSTNAME" "$PLATFORM_HOSTNAME"; do
        if ! getent hosts "$hostname" >/dev/null 2>&1; then
            add_problem "Network" \
                "Hostname not resolvable: $hostname" \
                "Add to /etc/hosts: echo '127.0.0.1 $hostname' | sudo tee -a /etc/hosts"
        fi
    done
    
    # Check Java version
    local java_version=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1)
    if [[ "$java_version" -lt 11 ]]; then
        add_problem "Environment" \
            "Java version too old: $java_version" \
            "Install Java 11 or higher"
    fi
    
    # Check file permissions
    if [[ ! -w "$BASE_INSTALL_DIR" ]]; then
        add_problem "Permissions" \
            "Cannot write to installation directory: $BASE_INSTALL_DIR" \
            "Fix permissions: sudo chown -R $USER:$USER $BASE_INSTALL_DIR"
    fi
    
    # Check certificates
    for cert in "$AM_TRUSTSTORE_FOLDER"/*.pem; do
        [[ -f "$cert" ]] || continue
        
        if ! openssl x509 -checkend 86400 -noout -in "$cert" 2>/dev/null; then
            add_problem "Security" \
                "Certificate expiring soon or expired: $(basename "$cert")" \
                "Regenerate certificates and update truststores"
        fi
    done
    
    echo
}

# -----------------------------------------------------------------------------
# Log analysis
# -----------------------------------------------------------------------------
function analyze_error_logs() {
    info "Analyzing error logs..."
    
    local log_files=(
        "$TOMCAT_DIR/logs/catalina.out"
        "$IDM_LOGS_DIR/idm0.log"
        "${DS_DIR}/config/opendj/logs/errors"
        "${DS_DIR}/cts/opendj/logs/errors"
        "${DS_DIR}/idrepo/opendj/logs/errors"
    )
    
    for log in "${log_files[@]}"; do
        if [[ -f "$log" ]]; then
            local component=$(basename "$(dirname "$log")")
            local recent_errors=$(tail -1000 "$log" 2>/dev/null | grep -i -E "error|exception|failed|severe" | wc -l)
            
            if [[ $recent_errors -gt 0 ]]; then
                warning "Found $recent_errors errors in $component logs (last 1000 lines)"
                
                # Show most recent error
                local last_error=$(tail -1000 "$log" | grep -i -E "error|exception|failed|severe" | tail -1)
                if [[ -n "$last_error" ]]; then
                    echo "  Last error: ${last_error:0:100}..."
                fi
            fi
        fi
    done
    
    echo
}

# -----------------------------------------------------------------------------
# Performance checks
# -----------------------------------------------------------------------------
function check_performance() {
    info "Checking performance issues..."
    
    # Check system load
    local load_avg=$(uptime | awk -F'load average:' '{print $2}' | awk -F, '{print $1}' | xargs)
    local cpu_count=$(nproc)
    
    if (( $(echo "$load_avg > $cpu_count" | bc -l) )); then
        add_problem "Performance" \
            "High system load: $load_avg (CPU count: $cpu_count)" \
            "Identify resource-intensive processes: top -b -n 1 | head -20"
    fi
    
    # Check memory
    local mem_percent=$(free | grep Mem | awk '{print int($3/$2 * 100)}')
    if [[ $mem_percent -gt 90 ]]; then
        add_problem "Performance" \
            "Memory usage critical: ${mem_percent}%" \
            "Add more RAM or optimize Java heap sizes"
    fi
    
    # Check swap usage
    local swap_used=$(free | grep Swap | awk '{print $3}')
    local swap_total=$(free | grep Swap | awk '{print $2}')
    if [[ $swap_total -gt 0 ]] && [[ $swap_used -gt $((swap_total / 2)) ]]; then
        add_problem "Performance" \
            "High swap usage detected" \
            "System is memory constrained. Add more RAM."
    fi
    
    echo
}

# -----------------------------------------------------------------------------
# Connectivity tests
# -----------------------------------------------------------------------------
function test_connectivity() {
    info "Testing component connectivity..."
    
    # Test DS connections
    for instance in config cts idrepo; do
        local port_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER_LDAPS_PORT"
        if [[ "$instance" == "config" ]]; then
            port_var="DS_AMCONFIG_SERVER_LDAPS_PORT"
        fi
        local port="${!port_var:-}"
        local host_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER"
        if [[ "$instance" == "config" ]]; then
            host_var="DS_AMCONFIG_SERVER"
        fi
        local host="${!host_var:-}"
        
        if ! timeout 2 bash -c "echo > /dev/tcp/$host/$port" 2>/dev/null; then
            add_problem "Connectivity" \
                "Cannot connect to DS $instance on $host:$port" \
                "Ensure DS $instance is running and firewall allows connection"
        fi
    done
    
    # Test HTTP endpoints
    local endpoints=(
        "$AM_URL|AM"
        "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/info/ping|IDM"
        "http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/ping|IG"
    )
    
    for endpoint in "${endpoints[@]}"; do
        IFS='|' read -r url name <<< "$endpoint"
        if ! curl -s -f -o /dev/null --max-time 5 "$url" 2>/dev/null; then
            add_problem "Connectivity" \
                "Cannot reach $name at $url" \
                "Check if $name is running and accessible"
        fi
    done
    
    echo
}

# -----------------------------------------------------------------------------
# Solution automation
# -----------------------------------------------------------------------------
function attempt_fixes() {
    if [[ $PROBLEM_COUNT -eq 0 ]]; then
        return
    fi
    
    echo
    read -p "Attempt to automatically fix some issues? (y/N) " -n 1 -r
    echo
    
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        return
    fi
    
    info "Attempting automated fixes..."
    
    # Fix /etc/hosts entries
    local hosts_updated=false
    for hostname in "$AM_HOSTNAME" "$IDM_HOSTNAME" "$IG_HOSTNAME" "$PLATFORM_HOSTNAME"; do
        if ! grep -q "$hostname" /etc/hosts 2>/dev/null; then
            echo "127.0.0.1 $hostname" | sudo tee -a /etc/hosts >/dev/null
            success "Added $hostname to /etc/hosts"
            hosts_updated=true
        fi
    done
    
    # Fix permissions
    if [[ ! -w "$BASE_INSTALL_DIR" ]] && [[ -d "$BASE_INSTALL_DIR" ]]; then
        if sudo chown -R "$USER:$USER" "$BASE_INSTALL_DIR" 2>/dev/null; then
            success "Fixed permissions on $BASE_INSTALL_DIR"
        fi
    fi
    
    # Restart stopped services
    if ! pgrep -f tomcat >/dev/null 2>&1; then
        if sudo systemctl start tomcat 2>/dev/null; then
            success "Started Tomcat"
        fi
    fi
    
    echo
}

# -----------------------------------------------------------------------------
# Generate diagnostic report
# -----------------------------------------------------------------------------
function generate_report() {
    local report_file="/tmp/platform8-diagnostic-$(date +%Y%m%d-%H%M%S).txt"
    
    {
        echo "Platform 8 Diagnostic Report"
        echo "Generated: $(date)"
        echo "Hostname: $(hostname)"
        echo "User: $USER"
        echo
        
        echo "System Information:"
        echo "  OS: $(cat /etc/os-release | grep PRETTY_NAME | cut -d'"' -f2)"
        echo "  Kernel: $(uname -r)"
        echo "  Java: $(java -version 2>&1 | head -1)"
        echo "  CPU: $(nproc) cores"
        echo "  Memory: $(free -h | grep Mem | awk '{print $2}')"
        echo
        
        echo "Problems Found: $PROBLEM_COUNT"
        if [[ $PROBLEM_COUNT -gt 0 ]]; then
            echo
            for i in $(seq 1 $PROBLEM_COUNT); do
                echo "Problem $i: ${PROBLEMS[$i]}"
                echo "Solution: ${SOLUTIONS[$i]}"
                echo
            done
        fi
        
        echo "Service Status:"
        bash "$0" --status-only 2>&1 || true
        
        echo
        echo "Recent Errors:"
        analyze_error_logs 2>&1 || true
        
    } > "$report_file"
    
    info "Diagnostic report saved to: $report_file"
}

# -----------------------------------------------------------------------------
# Quick status check
# -----------------------------------------------------------------------------
function quick_status() {
    # DS Status
    for instance in config cts idrepo; do
        local port_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER_LDAPS_PORT"
        if [[ "$instance" == "config" ]]; then
            port_var="DS_AMCONFIG_SERVER_LDAPS_PORT"
        fi
        local port="${!port_var:-}"
        
        echo -n "DS-$instance: "
        if netstat -tuln 2>/dev/null | grep -q ":$port "; then
            success "Running"
        else
            error "Stopped"
        fi
    done
    
    # AM Status
    echo -n "AM: "
    if curl -s -o /dev/null "$AM_URL" 2>/dev/null; then
        success "Running"
    else
        error "Not accessible"
    fi
    
    # IDM Status
    echo -n "IDM: "
    if curl -s -o /dev/null "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/info/ping" 2>/dev/null; then
        success "Running"
    else
        error "Not accessible"
    fi
    
    # IG Status
    echo -n "IG: "
    if curl -s -o /dev/null "http://$IG_HOSTNAME:$IG_HTTP_PORT/openig/ping" 2>/dev/null; then
        success "Running"
    else
        error "Not accessible"
    fi
}

# -----------------------------------------------------------------------------
# Main execution
# -----------------------------------------------------------------------------
if [[ "${1:-}" == "--status-only" ]]; then
    quick_status
    exit 0
fi

clear
info "===== Platform 8 Troubleshooting ====="
info "Starting diagnostic scan..."
echo

# Run all checks
troubleshoot_ds
troubleshoot_am
troubleshoot_idm
troubleshoot_ig
check_common_issues
check_performance
test_connectivity
analyze_error_logs

# Summary
echo
info "===== Troubleshooting Summary ====="
if [[ $PROBLEM_COUNT -eq 0 ]]; then
    success "No problems detected! All systems appear to be functioning normally."
else
    error "Found $PROBLEM_COUNT problem(s) that need attention."
    echo
    
    # List all problems
    for i in $(seq 1 $PROBLEM_COUNT); do
        echo "$i. ${PROBLEMS[$i]}"
    done
fi

# Offer automated fixes
attempt_fixes

# Generate report
echo
read -p "Generate detailed diagnostic report? (y/N) " -n 1 -r
echo
if [[ $REPLY =~ ^[Yy]$ ]]; then
    generate_report
fi

echo
info "Troubleshooting completed."

# Exit with error if problems found
[[ $PROBLEM_COUNT -gt 0 ]] && exit 1 || exit 0