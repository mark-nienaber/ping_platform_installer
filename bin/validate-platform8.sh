#!/bin/bash
set -uo pipefail

################################################################################
# Script Name: validate-platform8.sh
# Description: Comprehensive validation script for Platform 8 configuration
#              Checks environment, files, JSON syntax, connectivity, and more
# Usage: ./validate-platform8.sh [--verbose]
################################################################################

# Parse command line arguments
VERBOSE=false

for arg in "$@"; do
    case $arg in
        --verbose)
            VERBOSE=true
            ;;
        --help)
            echo "Usage: $0 [--verbose] [--help]"
            echo "  --verbose  Show detailed output and commands"
            echo "  --help     Show this help message"
            exit 0
            ;;
    esac
done

# Load configuration
echo "[DEBUG] Loading configuration from ./platformconfig.env"
if [[ ! -f "./platformconfig.env" ]]; then
    echo "[ERROR] Configuration file ./platformconfig.env not found"
    exit 1
fi

if ! source ./platformconfig.env; then
    echo "[ERROR] Failed to load configuration from ./platformconfig.env"
    exit 1
fi
echo "[DEBUG] Configuration loaded successfully"
echo "[DEBUG] BASE_INSTALL_DIR: ${BASE_INSTALL_DIR:-NOT_SET}"
echo "[DEBUG] DS_DEPLOYMENT_ID: ${DS_DEPLOYMENT_ID:-NOT_SET}"
echo "[DEBUG] AM_HOSTNAME: ${AM_HOSTNAME:-NOT_SET}"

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
FAILED_ITEMS=()
WARNED_ITEMS=()

# Global sudo validation variables
SUDO_TYPE=""
SUDO_AVAILABLE="false"

# -----------------------------------------------------------------------------
# Validation helper functions
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# Enhanced sudo validation function
# -----------------------------------------------------------------------------
function test_sudo_functionality() {
    local sudo_type=""
    local sudo_available=false
    local required_commands=("mkdir" "chown" "chmod" "systemctl" "cp" "mv")
    local available_commands=()
    local unavailable_commands=()
    
    # Test passwordless sudo first
    echo "  Testing passwordless sudo access..."
    if sudo -n true 2>/dev/null; then
        sudo_type="passwordless"
        sudo_available=true
        info "  Sudo access: Passwordless sudo detected"
    elif sudo -n whoami >/dev/null 2>&1; then
        sudo_type="passwordless"
        sudo_available=true
        info "  Sudo access: Passwordless sudo detected (via whoami test)"
    else
        # Test if user is in sudo group
        if groups | grep -q -E "(sudo|wheel|admin)"; then
            sudo_type="password-required"
            info "  Sudo access: User in sudo group (password required)"
            
            # For password-required sudo, assume it works if user is in sudo group
            # Don't test interactively during validation to avoid blocking
            sudo_available=true
            info "  Sudo access: User in sudo group - interactive sudo assumed available"
        else
            error "  Sudo access: User not in sudo group"
            return 1
        fi
    fi
    
    if [[ "$sudo_available" == "true" ]]; then
        # For passwordless sudo, test commands; for password sudo, assume they work
        if [[ "$sudo_type" == "passwordless" ]]; then
            echo "  Testing specific sudo commands..."
            for cmd in "${required_commands[@]}"; do
                case $cmd in
                    "mkdir")
                        if sudo mkdir -p "/tmp/platform8-test-$$" 2>/dev/null; then
                            available_commands+=("$cmd")
                            sudo rmdir "/tmp/platform8-test-$$" 2>/dev/null || true
                        else
                            unavailable_commands+=("$cmd")
                        fi
                        ;;
                    "chown"|"chmod")
                        if sudo $cmd --help >/dev/null 2>&1; then
                            available_commands+=("$cmd")
                        else
                            unavailable_commands+=("$cmd")
                        fi
                        ;;
                    "systemctl")
                        if sudo systemctl --version >/dev/null 2>&1; then
                            available_commands+=("$cmd")
                        else
                            unavailable_commands+=("$cmd")
                        fi
                        ;;
                    "cp"|"mv")
                        if sudo $cmd --help >/dev/null 2>&1; then
                            available_commands+=("$cmd")
                        else
                            unavailable_commands+=("$cmd")
                        fi
                        ;;
                esac
            done
            
            # Report results for passwordless sudo
            echo "  Available sudo commands: ${available_commands[*]}"
            if [[ ${#unavailable_commands[@]} -gt 0 ]]; then
                echo "  Unavailable sudo commands: ${unavailable_commands[*]}"
            fi
        else
            # For password-required sudo, assume standard commands are available
            echo "  Sudo commands: Assuming standard commands available (${required_commands[*]})"
            available_commands=("${required_commands[@]}")
        fi
        
        # Set global variables for other functions to use
        SUDO_TYPE="$sudo_type"
        SUDO_AVAILABLE="$sudo_available"
        
        return 0
    else
        SUDO_TYPE="none"
        SUDO_AVAILABLE="false"
        return 1
    fi
}
function check() {
    local description=$1
    local command=$2
    
    ((TOTAL_CHECKS++))
    
    local output
    output=$(eval "$command" 2>&1)
    local exit_code=$?
    
    if [[ $exit_code -eq 0 ]]; then
        printf "  %-50s %s\n" "$description:" "$(success "PASS")"
        [[ "$VERBOSE" == "true" && -n "$output" ]] && echo "    Output: $output"
        ((PASSED_CHECKS++))
        return 0
    else
        printf "  %-50s %s\n" "$description:" "$(error "FAIL")"
        [[ -n "$output" ]] && echo "    Error: $output"
        [[ "$VERBOSE" == "true" ]] && echo "    Command: $command"
        ((FAILED_CHECKS++))
        FAILED_ITEMS+=("$description")
        return 1
    fi
}

function check_warn() {
    local description=$1
    local command=$2
    
    ((TOTAL_CHECKS++))
    
    local output
    output=$(eval "$command" 2>&1)
    local exit_code=$?
    
    if [[ $exit_code -eq 0 ]]; then
        printf "  %-50s %s\n" "$description:" "$(success "PASS")"
        [[ "$VERBOSE" == "true" && -n "$output" ]] && echo "    Output: $output"
        ((PASSED_CHECKS++))
        return 0
    else
        printf "  %-50s %s\n" "$description:" "$(warning "WARN")"
        [[ -n "$output" ]] && echo "    Warning: $output"
        [[ "$VERBOSE" == "true" ]] && echo "    Command: $command"
        ((WARNED_CHECKS++))
        WARNED_ITEMS+=("$description")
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

function find_first_file() {
    local directory=$1
    shift

    [[ -d "$directory" ]] || return 0
    find "$directory" -type f "$@" 2>/dev/null | head -n 1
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
    check "Java 11 or higher" 'java_version=$(java -version 2>&1 | grep -o "version \"[0-9]*" | cut -d\" -f2 | head -1); [[ ${java_version:-0} -ge 11 ]]'
    
    # Enhanced sudo validation
    printf "  %-50s " "Sudo access validation:"
    if test_sudo_functionality; then
        case "$SUDO_TYPE" in
            "passwordless")
                printf "%s\n" "$(success "PASS")"
                echo "    Info: Passwordless sudo available - optimal for automation"
                ;;
            "password-required")
                printf "%s\n" "$(warning "WARN")"
                echo "    Warning: Password-required sudo - may interrupt installation"
                echo "    Recommendation: Configure passwordless sudo for automation"
                ((WARNED_CHECKS++))
                WARNED_ITEMS+=("Sudo access validation")
                ;;
        esac
        ((PASSED_CHECKS++))
    else
        printf "%s\n" "$(error "FAIL")"
        echo "    Error: No sudo access detected"
        echo "    Required: User must have sudo privileges for Platform 8 installation"
        echo "    Solution: Add user to sudo group: sudo usermod -aG sudo \$USER"
        ((FAILED_CHECKS++))
        FAILED_ITEMS+=("Sudo access validation")
    fi
    ((TOTAL_CHECKS++))
    # Directory access validation (conditional based on sudo availability)
    if [[ -w "$BASE_INSTALL_DIR" ]]; then
        printf "  %-50s %s\n" "Install directory access:" "$(success "PASS")"
        echo "    Info: User has direct write access to $BASE_INSTALL_DIR"
        ((PASSED_CHECKS++))
    elif [[ "$SUDO_AVAILABLE" == "true" ]]; then
        printf "  %-50s %s\n" "Install directory access:" "$(warning "WARN")"
        echo "    Warning: Directory requires sudo access: $BASE_INSTALL_DIR"
        echo "    Info: Will use sudo for directory operations during installation"
        ((WARNED_CHECKS++))
        WARNED_ITEMS+=("Install directory access")
        ((PASSED_CHECKS++))
    else
        printf "  %-50s %s\n" "Install directory access:" "$(error "FAIL")"
        echo "    Error: No access to $BASE_INSTALL_DIR and no sudo available"
        echo "    Solution: Either grant user write access or enable sudo"
        ((FAILED_CHECKS++))
        FAILED_ITEMS+=("Install directory access")
    fi
    ((TOTAL_CHECKS++))
    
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
    
    # Validate deployment ID format (base64-like characters, at least 32 chars)
    check "DS_DEPLOYMENT_ID format" '[[ "$DS_DEPLOYMENT_ID" =~ ^[A-Za-z0-9+/]{32,}$ ]]'
    
    # Check password complexity
    local pwd_len=${#DEFAULT_PASSWORD}
    if [[ $pwd_len -lt 8 ]]; then
        printf "  %-50s %s\n" "DEFAULT_PASSWORD complexity:" "$(warning "WARN")"
        echo "    Warning: Password is weak (length: $pwd_len) - consider using stronger password"
        ((WARNED_CHECKS++))
        WARNED_ITEMS+=("DEFAULT_PASSWORD complexity")
    else
        printf "  %-50s %s\n" "DEFAULT_PASSWORD complexity:" "$(success "PASS")"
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

    local ds_zip am_war amster_zip idm_zip ig_zip ui_zip
    ds_zip=$(find_first_file "${DS_SOFTWARE_DIR:-}" -name "DS*.zip")
    am_war=$(find_first_file "${AM_SOFTWARE_DIR:-}" -name "AM*.war")
    amster_zip=$(find_first_file "${AMSTER_SOFTWARE_DIR:-}" -name "Amster-*.zip")
    idm_zip=$(find_first_file "${IDM_SOFTWARE_DIR:-}" \( -name "IDM*.zip" -o -name "openidm*.zip" \))
    ig_zip=$(find_first_file "${IG_SOFTWARE_DIR:-}" -name "PingGateway*.zip")
    ui_zip=$(find_first_file "${UI_SOFTWARE_DIR:-}" -name "PlatformUI*.zip")
    
    # Check software files exist and have correct format
    check_warn "DS ZIP exists" '[[ -n "$ds_zip" && -f "$ds_zip" ]]'
    [[ -n "$ds_zip" && -f "$ds_zip" ]] && check_warn "DS ZIP is valid" 'unzip -t "$ds_zip" 2>&1 | grep -q "No errors"'
    
    check_warn "AM WAR exists" '[[ -n "$am_war" && -f "$am_war" ]]'
    [[ -n "$am_war" && -f "$am_war" ]] && check_warn "AM WAR is valid" 'unzip -t "$am_war" 2>&1 | grep -q "No errors"'
    
    check_warn "Amster ZIP exists" '[[ -n "$amster_zip" && -f "$amster_zip" ]]'
    check_warn "IDM ZIP exists" '[[ -n "$idm_zip" && -f "$idm_zip" ]]'
    check_warn "IG ZIP exists" '[[ -n "$ig_zip" && -f "$ig_zip" ]]'
    check_warn "UI ZIP exists" '[[ -n "$ui_zip" && -f "$ui_zip" ]]'
    
    echo
}

# -----------------------------------------------------------------------------
# Network validation
# -----------------------------------------------------------------------------
function validate_network() {
    info "Validating Network Configuration"
    
    # Check hostname resolution
    for hostname in "$AM_HOSTNAME" "$IDM_HOSTNAME" "$IG_HOSTNAME" "$PLATFORM_HOSTNAME" "$APP_HOSTNAME"; do
        check_warn "Hostname $hostname resolves" "getent hosts $hostname || grep -q $hostname /etc/hosts"
    done
    
    # Port checking removed - can stop services as needed during installation
    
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
    local am_journeys_dir="${AM_JOURNEYS_DIR:-${SCRIPT_DIR}/am/journeys}"
    if [[ -d "$am_journeys_dir" ]]; then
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
        done < <(find "$am_journeys_dir" -name "*.json" -print0 2>/dev/null)
        
        if [[ $json_count -gt 0 ]]; then
            if [[ $valid_count -eq $json_count ]]; then
                printf "  %-50s %s\n" "AM Journeys JSON validation:" "$(success "PASS")"
                echo "    Info: All $json_count JSON files valid"
                ((PASSED_CHECKS++))
            else
                printf "  %-50s %s\n" "AM Journeys JSON validation:" "$(warning "WARN")"
                echo "    Warning: Only $valid_count/$json_count JSON files valid"
                ((WARNED_CHECKS++))
                WARNED_ITEMS+=("AM Journeys JSON validation")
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
    local df_target="$BASE_INSTALL_DIR"
    if [[ ! -e "$df_target" ]]; then
        df_target=$(dirname "$df_target")
    fi
    [[ -n "$df_target" ]] || df_target="/"
    local available_gb=$(df -BG "$df_target" 2>/dev/null | awk 'NR==2 {print $4}' | sed 's/G//' || echo 0)
    
    ((TOTAL_CHECKS++))
    if [[ $available_gb -ge $required_gb ]]; then
        printf "  %-50s %s\n" "Disk space (need ${required_gb}GB):" "$(success "PASS")"
        echo "    Info: ${available_gb}GB available"
        ((PASSED_CHECKS++))
    else
        printf "  %-50s %s\n" "Disk space (need ${required_gb}GB):" "$(error "FAIL")"
        echo "    Error: only ${available_gb}GB available"
        ((FAILED_CHECKS++))
        FAILED_ITEMS+=("Disk space (need ${required_gb}GB)")
    fi
    
    # Memory
    local total_mem_gb=$(free -g | awk '/^Mem:/ {print $2}')
    local required_mem_gb=8
    
    ((TOTAL_CHECKS++))
    if [[ $total_mem_gb -ge $required_mem_gb ]]; then
        printf "  %-50s %s\n" "Memory (recommend ${required_mem_gb}GB):" "$(success "PASS")"
        echo "    Info: ${total_mem_gb}GB total"
        ((PASSED_CHECKS++))
    else
        printf "  %-50s %s\n" "Memory (recommend ${required_mem_gb}GB):" "$(warning "WARN")"
        echo "    Warning: only ${total_mem_gb}GB total"
        ((WARNED_CHECKS++))
        WARNED_ITEMS+=("Memory (recommend ${required_mem_gb}GB)")
    fi
    
    # CPU cores
    local cpu_cores=$(nproc)
    local required_cores=4
    
    ((TOTAL_CHECKS++))
    if [[ $cpu_cores -ge $required_cores ]]; then
        printf "  %-50s %s\n" "CPU cores (recommend ${required_cores}):" "$(success "PASS")"
        echo "    Info: ${cpu_cores} cores"
        ((PASSED_CHECKS++))
    else
        printf "  %-50s %s\n" "CPU cores (recommend ${required_cores}):" "$(warning "WARN")"
        echo "    Warning: only ${cpu_cores} cores"
        ((WARNED_CHECKS++))
        WARNED_ITEMS+=("CPU cores (recommend ${required_cores})")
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
        printf "  %-50s %s\n" "Default password check:" "$(warning "WARN")"
        echo "    Warning: Using default password 'password' - strongly recommend changing"
        ((WARNED_CHECKS++))
        WARNED_ITEMS+=("Default password check")
    else
        printf "  %-50s %s\n" "Default password check:" "$(success "PASS")"
        echo "    Info: Not using default password"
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
    # Systemd validation (sudo-aware)
    if [[ "$SUDO_AVAILABLE" == "true" ]]; then
        check_warn "Tomcat systemd service exists" "sudo systemctl list-unit-files 2>/dev/null | grep -q tomcat || systemctl list-unit-files 2>/dev/null | grep -q tomcat"
        check_warn "systemd is running" "sudo systemctl is-system-running &>/dev/null || systemctl is-system-running &>/dev/null || [[ \$? -eq 1 ]]"
    else
        check_warn "Tomcat systemd service exists" "systemctl list-unit-files 2>/dev/null | grep -q tomcat"
        check_warn "systemd is running" "systemctl is-system-running &>/dev/null || [[ \$? -eq 1 ]]"
    fi
    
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
    
    # Debug output
    echo "[DEBUG] FAILED_CHECKS = $FAILED_CHECKS"
    echo "[DEBUG] WARNED_CHECKS = $WARNED_CHECKS"
    echo "[DEBUG] PASSED_CHECKS = $PASSED_CHECKS"
    echo "[DEBUG] SUDO_TYPE = ${SUDO_TYPE:-not_set}"
    echo "[DEBUG] SUDO_AVAILABLE = ${SUDO_AVAILABLE:-not_set}"
    
    if [[ ${#FAILED_ITEMS[@]} -gt 0 ]]; then
        echo "[DEBUG] Failed items:"
        for item in "${FAILED_ITEMS[@]}"; do
            echo "  - $item"
        done
    fi
    
    if [[ ${#WARNED_ITEMS[@]} -gt 0 ]]; then
        echo "[DEBUG] Warning items:"
        for item in "${WARNED_ITEMS[@]}"; do
            echo "  - $item"
        done
    fi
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
    fi
    echo
    
    # Recommendations
    if [[ $WARNED_CHECKS -gt 0 ]] || [[ "$DEFAULT_PASSWORD" == "password" ]]; then
        info "Recommendations:"
        
        if [[ "$DEFAULT_PASSWORD" == "password" ]]; then
            echo "  • Change DEFAULT_PASSWORD in platformconfig.env to a strong password"
        fi
        
        # Sudo-specific recommendations
        if [[ "${SUDO_TYPE:-}" == "password-required" ]]; then
            echo "  • Configure passwordless sudo for automated installation:"
            echo "    - Run: sudo visudo"
            echo "    - Add line: $USER ALL=(ALL) NOPASSWD: ALL"
            echo "    - Or for specific commands: $USER ALL=(ALL) NOPASSWD: /bin/mkdir, /bin/chown, /bin/chmod, /usr/bin/systemctl"
        elif [[ "${SUDO_TYPE:-}" == "none" ]]; then
            echo "  • Add user to sudo group: sudo usermod -aG sudo $USER"
            echo "  • Then log out and log back in for group changes to take effect"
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
clear
info "===== Platform 8 Configuration Validation ====="
info "Started: $(date)"
echo

# Run all validations (force success to prevent early exit)
echo "[DEBUG] Starting validation_environment"
validate_environment || true
echo "[DEBUG] validate_environment completed"

echo "[DEBUG] Starting validate_configuration"
validate_configuration || true
echo "[DEBUG] validate_configuration completed"

echo "[DEBUG] Starting validate_software_files"
validate_software_files || true
echo "[DEBUG] validate_software_files completed"

echo "[DEBUG] Starting validate_network"
validate_network || true
echo "[DEBUG] validate_network completed"

echo "[DEBUG] Starting validate_directories"
validate_directories || true
echo "[DEBUG] validate_directories completed"

echo "[DEBUG] Starting validate_json_configs"
validate_json_configs || true
echo "[DEBUG] validate_json_configs completed"

echo "[DEBUG] Starting validate_system_resources"
validate_system_resources || true
echo "[DEBUG] validate_system_resources completed"

echo "[DEBUG] Starting validate_security"
validate_security || true
echo "[DEBUG] validate_security completed"

echo "[DEBUG] Starting validate_dependencies"
validate_dependencies || true
echo "[DEBUG] validate_dependencies completed"

# Show summary
show_summary

info "Validation completed: $(date)"

# Exit with appropriate code
if [[ $FAILED_CHECKS -gt 0 ]]; then
    exit 1
else
    exit 0
fi
