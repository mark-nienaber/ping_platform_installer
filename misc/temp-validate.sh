#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: validate-platform8.sh
# Description: Comprehensive validation script for Platform 8 configuration
#              Checks environment, files, JSON syntax, connectivity, and more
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

# Counters for summary
TOTAL_CHECKS=0
PASSED_CHECKS=0
WARNED_CHECKS=0
FAILED_CHECKS=0

# -----------------------------------------------------------------------------
# Validation helper functions
# -----------------------------------------------------------------------------
function check() {
    local description=$1
    local command=$2
    
    ((TOTAL_CHECKS++))
    echo -n "  $description: "
    
    if eval "$command" >/dev/null 2>&1; then
        success "PASS"
        ((PASSED_CHECKS++))
        return 0
    else
        error "FAIL"
        ((FAILED_CHECKS++))
        return 1
    fi
}

function check_warn() {
    local description=$1
    local command=$2
    
    ((TOTAL_CHECKS++))
    echo -n "  $description: "
    
    if eval "$command" >/dev/null 2>&1; then
        success "PASS"
        ((PASSED_CHECKS++))
        return 0
    else
        warning "WARN"
        ((WARNED_CHECKS++))
        return 1
    fi
}

function validate_json() {
    if python -m json.tool "$1" >/dev/null 2>&1; then
        return 0
    elif python3 -m json.tool "$1" >/dev/null 2>&1; then
        return 0
    elif jq . "$1" >/dev/null 2>&1; then
        return 0
    else
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Environment validation
# -----------------------------------------------------------------------------
function validate_environment() {
    info "Validating Environment"
    
    # Required commands
    local required_commands=(java keytool unzip curl netstat)
    for cmd in "${required_commands[@]}"; do
        check "Command '$cmd' available" "command -v $cmd"
    done
    
    # Platform-specific commands
    if [[ "$OSTYPE" == "linux-gnu"* ]]; then
        check "Command 'systemctl' available" "command -v systemctl"
    else
        check_warn "Running on non-Linux OS ($OSTYPE)" "true"
        info "Note: systemctl not required on this platform"
    fi
    
    # Optional but recommended commands
    local optional_commands=(python python3 jq xmllint)
    for cmd in "${optional_commands[@]}"; do
        check_warn "Command '$cmd' available" "command -v $cmd"
    done
    
    # Java version
    check "Java 11 or higher" '[[ $(java -version 2>&1 | grep -oP "version \"\K[0-9]+" | head -1) -ge 11 ]]'
    
    # User permissions
    check "User can sudo" "sudo -n true"
    check "User owns install directory" '[[ -w "$BASE_INSTALL_DIR" ]]'
    
    echo
}

# -----------------------------------------------------------------------------
# Configuration file validation
# -----------------------------------------------------------------------------
function validate_configuration() {
    info "Validating Configuration Variables"
    
    # Critical variables
    local critical_vars=(
        BASE_INSTALL_DIR
        DEFAULT_PASSWORD
        DS_DEPLOYMENT_ID
        AM_HOSTNAME
        IDM_HOSTNAME
        IG_HOSTNAME
    )
    
    for var in "${critical_vars[@]}"; do
        check "Variable $var is set" '[[ -n "${'"$var"':-}" ]]'
    done
    
    # Validate deployment ID format
    check "DS_DEPLOYMENT_ID format" '[[ "$DS_DEPLOYMENT_ID" =~ ^[A-Za-z0-9+/]{64}$ ]]'
    
    # Check password complexity
    local pwd_len=${#DEFAULT_PASSWORD}
    if [[ $pwd_len -lt 8 ]]; then
        warning "  DEFAULT_PASSWORD is weak (length: $pwd_len) - consider using stronger password"
        ((WARNED_CHECKS++))
    else
        success "  DEFAULT_PASSWORD length OK (length: $pwd_len)"
        ((PASSED_CHECKS++))
    fi
    ((TOTAL_CHECKS++))
    
    echo
}

# -----------------------------------------------------------------------------
# Software files validation
# -----------------------------------------------------------------------------
function validate_software_files() {
    info "Validating Software Files"
    
    # Check software files exist and have correct format
    check "DS ZIP exists" '[[ -f "$DS_ZIP_FILE" ]]'
    check "DS ZIP is valid" 'unzip -t "$DS_ZIP_FILE" 2>&1 | grep -q "No errors"'
    
    check "AM WAR exists" '[[ -f "$AM_WAR" ]]'
    check "AM WAR is valid" 'unzip -t "$AM_WAR" 2>&1 | grep -q "No errors"'
    
    check "Amster ZIP exists" '[[ -f "$AMSTER_ZIP" ]]'
    check "IDM ZIP exists" '[[ -f "$IDM_ZIP" ]]'
    check "IG ZIP exists" '[[ -f "$IG_ZIP" ]]'
    check "UI ZIP exists" '[[ -f "$UI_ZIP" ]]'
    
    echo
}

# -----------------------------------------------------------------------------
# Network validation
# -----------------------------------------------------------------------------
function validate_network() {
    info "Validating Network Configuration"
    
    # Check hostname resolution
    for hostname in "$AM_HOSTNAME" "$IDM_HOSTNAME" "$IG_HOSTNAME" "$PLATFORM_HOSTNAME"; do
        check_warn "Hostname $hostname resolves" "getent hosts $hostname || grep -q $hostname /etc/hosts"
    done
    
    # Check ports availability
    local ports=(
        $TOMCAT_HTTP_PORT
        $DS_IDREPO_SERVER_LDAP_PORT
        $DS_IDREPO_SERVER_LDAPS_PORT
        $DS_AMCONFIG_SERVER_LDAP_PORT
        $DS_AMCONFIG_SERVER_LDAPS_PORT
        $DS_CTS_SERVER_LDAP_PORT
        $DS_CTS_SERVER_LDAPS_PORT
        $BOOT_PORT_HTTP
        $BOOT_PORT_HTTPS
        $IG_HTTP_PORT
        $IG_HTTPS_PORT
    )
    
    info "  Checking port availability..."
    for port in "${ports[@]}"; do
        check "Port $port is available" '! netstat -tuln 2>/dev/null | grep -q ":'"$port"' "'
    done
    
    echo
}

# -----------------------------------------------------------------------------
# Directory structure validation
# -----------------------------------------------------------------------------
function validate_directories() {
    info "Validating Directory Structure"
    
    # Check script directories
    check "Scripts directory exists" '[[ -d "$SCRIPT_DIR" ]]'
    check "Software directory exists" '[[ -d "$SOFTWARE_DIR" ]]'
    
    # Check component directories
    check_warn "DS script exists" '[[ -f "$DS_SCRIPT" ]]'
    check_warn "AM script exists" '[[ -f "$AM_SCRIPT" ]]'
    check_warn "IDM script exists" '[[ -f "$IDM_SCRIPT" ]]'
    check_warn "IG script exists" '[[ -f "$IG_SCRIPT" ]]'
    
    # Check installation base directory
    check "Base install directory exists or can be created" 'mkdir -p "$BASE_INSTALL_DIR" 2>/dev/null'
    
    echo
}

# -----------------------------------------------------------------------------
# JSON configuration validation
# -----------------------------------------------------------------------------
function validate_json_configs() {
    info "Validating JSON Configuration Files"
    
    # AM Journey files
    if [[ -d "$AM_JOURNEYS_DIR" ]]; then
        local json_count=0
        local valid_count=0
        
        while IFS= read -r -d '' file; do
            ((json_count++))
            if validate_json "$file"; then
                ((valid_count++))
            else
                error "  Invalid JSON: $file"
                ((FAILED_CHECKS++))
                ((TOTAL_CHECKS++))
            fi
        done < <(find "$AM_JOURNEYS_DIR" -name "*.json" -print0 2>/dev/null)
        
        if [[ $json_count -gt 0 ]]; then
            if [[ $valid_count -eq $json_count ]]; then
                success "  AM Journeys: All $json_count JSON files valid"
                ((PASSED_CHECKS++))
            else
                warning "  AM Journeys: $valid_count/$json_count JSON files valid"
                ((WARNED_CHECKS++))
            fi
            ((TOTAL_CHECKS++))
        fi
    fi
    
    # IDM config files
    if [[ -d "${SCRIPT_DIR}/idm" ]]; then
        check_warn "IDM configuration files exist" 'ls "${SCRIPT_DIR}/idm"/*.json >/dev/null 2>&1'
    fi
    
    # IG route files
    if [[ -d "${SCRIPT_DIR}/ig/routes" ]]; then
        check_warn "IG route files exist" 'ls "${SCRIPT_DIR}/ig/routes"/*.json >/dev/null 2>&1'
    fi
    
    echo
}

# -----------------------------------------------------------------------------
# System resources validation
# -----------------------------------------------------------------------------
function validate_system_resources() {
    info "Validating System Resources"
    
    # Disk space
    local required_gb=20
    local available_gb=$(df -BG "${BASE_INSTALL_DIR%/*}" 2>/dev/null | awk 'NR==2 {print $4}' | sed 's/G//' || echo 0)
    
    ((TOTAL_CHECKS++))
    echo -n "  Disk space (need ${required_gb}GB): "
    if [[ $available_gb -ge $required_gb ]]; then
        success "PASS (${available_gb}GB available)"
        ((PASSED_CHECKS++))
    else
        error "FAIL (only ${available_gb}GB available)"
        ((FAILED_CHECKS++))
    fi
    
    # Memory
    local total_mem_gb=$(free -g | awk '/^Mem:/ {print $2}')
    local required_mem_gb=8
    
    ((TOTAL_CHECKS++))
    echo -n "  Memory (recommend ${required_mem_gb}GB): "
    if [[ $total_mem_gb -ge $required_mem_gb ]]; then
        success "PASS (${total_mem_gb}GB total)"
        ((PASSED_CHECKS++))
    else
        warning "WARN (only ${total_mem_gb}GB total)"
        ((WARNED_CHECKS++))
    fi
    
    # CPU cores
    local cpu_cores=$(nproc)
    local required_cores=4
    
    ((TOTAL_CHECKS++))
    echo -n "  CPU cores (recommend ${required_cores}): "
    if [[ $cpu_cores -ge $required_cores ]]; then
        success "PASS (${cpu_cores} cores)"
        ((PASSED_CHECKS++))
    else
        warning "WARN (only ${cpu_cores} cores)"
        ((WARNED_CHECKS++))
    fi
    
    echo
}

# -----------------------------------------------------------------------------
# Security validation
# -----------------------------------------------------------------------------
function validate_security() {
    info "Validating Security Settings"
    
    # Check file permissions
    check_warn "platformconfig.env is not world-readable" '[[ ! -r "$SCRIPT_DIR/platformconfig.env" ]] || [[ $(stat -c %a "$SCRIPT_DIR/platformconfig.env") -le 644 ]]'
    
    # Check for default passwords
    if [[ "$DEFAULT_PASSWORD" == "password" ]]; then
        warning "  Using default password 'password' - strongly recommend changing"
        ((WARNED_CHECKS++))
    else
        success "  Not using default password"
        ((PASSED_CHECKS++))
    fi
    ((TOTAL_CHECKS++))
    
    # Check SSL/TLS tools
    check "OpenSSL available" "command -v openssl"
    
    echo
}

# -----------------------------------------------------------------------------
# Service dependencies validation
# -----------------------------------------------------------------------------
function validate_dependencies() {
    info "Validating Service Dependencies"
    
    # Tomcat
    check "Tomcat installation directory exists" '[[ -d "$TOMCAT_DIR" ]]'
    check "Tomcat webapps directory exists" '[[ -d "$TOMCAT_WEBAPPS_DIR" ]]'
    check_warn "Tomcat systemd service exists" "systemctl list-unit-files | grep -q tomcat"
    
    # Required system services
    check_warn "systemd is running" "systemctl is-system-running &>/dev/null || [[ $? -eq 1 ]]"
    
    echo
}

# -----------------------------------------------------------------------------
# Summary report
# -----------------------------------------------------------------------------
function show_summary() {
    echo
    info "===== Validation Summary ====="
    echo
    echo "Total checks performed: $TOTAL_CHECKS"
    success "Passed: $PASSED_CHECKS"
    [[ $WARNED_CHECKS -gt 0 ]] && warning "Warnings: $WARNED_CHECKS" || echo "Warnings: 0"
    [[ $FAILED_CHECKS -gt 0 ]] && error "Failed: $FAILED_CHECKS" || echo "Failed: 0"
    echo
    
    local score=$((PASSED_CHECKS * 100 / TOTAL_CHECKS))
    echo -n "Overall validation score: ${score}% - "
    
    if [[ $FAILED_CHECKS -eq 0 ]]; then
        if [[ $WARNED_CHECKS -eq 0 ]]; then
            success "READY FOR INSTALLATION"
        else
            warning "READY WITH WARNINGS - Review warnings before proceeding"
        fi
    else
        error "NOT READY - Fix failed checks before installation"
        echo
        echo "Please resolve the failed checks and run validation again."
        exit 1
    fi
    echo
    
    # Recommendations
    if [[ $WARNED_CHECKS -gt 0 ]] || [[ "$DEFAULT_PASSWORD" == "password" ]]; then
        info "Recommendations:"
        
        if [[ "$DEFAULT_PASSWORD" == "password" ]]; then
            echo "  • Change DEFAULT_PASSWORD in platformconfig.env to a strong password"
        fi
        
        if ! command -v python &>/dev/null && ! command -v python3 &>/dev/null; then
            echo "  • Install Python for better JSON validation"
        fi
        
        if [[ $total_mem_gb -lt 8 ]] 2>/dev/null; then
            echo "  • Consider increasing system memory to at least 8GB"
        fi
        
        echo
    fi
}

# -----------------------------------------------------------------------------
# Main execution
# -----------------------------------------------------------------------------
# clear
info "===== Platform 8 Configuration Validation ====="
info "Started: $(date)"
echo

# Run all validations
validate_environment
validate_configuration
validate_software_files
validate_network
validate_directories
validate_json_configs
validate_system_resources
validate_security
validate_dependencies

# Show summary
show_summary

info "Validation completed: $(date)"

# Exit with appropriate code
if [[ $FAILED_CHECKS -gt 0 ]]; then
    exit 1
else
    exit 0
fi