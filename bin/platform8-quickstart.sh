#!/bin/bash
set -euo pipefail

################################################################################
# Script Name: platform8-quickstart.sh
# Description: Quick setup and common administrative tasks for Platform 8
#              Provides shortcuts for frequent operations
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

# -----------------------------------------------------------------------------
# Menu system
# -----------------------------------------------------------------------------
function show_menu() {
    clear
    echo -e "\033[1;34m╔══════════════════════════════════════════════════════════════════════════════╗\033[0m"
    echo -e "\033[1;34m║                     Platform 8 Quick Setup & Administration                  ║\033[0m"
    echo -e "\033[1;34m╚══════════════════════════════════════════════════════════════════════════════╝\033[0m"
    echo
    echo "Installation & Setup:"
    echo "  1) Full Platform Installation"
    echo "  2) Validate Configuration"
    echo "  3) Install Individual Component"
    echo
    echo "Service Management:"
    echo "  4) Start All Services"
    echo "  5) Stop All Services"
    echo "  6) Restart All Services"
    echo "  7) Service Status"
    echo
    echo "Maintenance:"
    echo "  8) Create Backup"
    echo "  9) View Logs"
    echo "  10) Clear Logs"
    echo "  11) Update Passwords"
    echo
    echo "Troubleshooting:"
    echo "  12) Run Diagnostics"
    echo "  13) Monitor Services (Live)"
    echo "  14) Check Certificates"
    echo "  15) Test Connectivity"
    echo
    echo "User Management:"
    echo "  16) Create Test User"
    echo "  17) Reset Admin Password"
    echo "  18) Export/Import Users"
    echo
    echo "Development:"
    echo "  19) Enable Debug Logging"
    echo "  20) Create Development Realm"
    echo "  21) Start IG Sample Application"
    echo "  22) Stop IG Sample Application"
    echo
    echo "  0) Exit"
    echo
}

# -----------------------------------------------------------------------------
# Installation functions
# -----------------------------------------------------------------------------
function full_installation() {
    info "Starting full Platform 8 installation..."
    echo "This will install all Platform 8 components including DS, AM, IDM, IG, and UI."
    echo
    read -p "Have you placed all software files in the correct directories? (y/N): " response
    
    if [[ ! "$response" =~ ^[Yy]$ ]]; then
        info "Please ensure all software files are in place before installation."
        read -p "Press Enter to continue..."
        return
    fi
    
    # Run validation first
    info "Running pre-installation validation..."
    if ! bash bin/validate-platform8.sh; then
        error "Validation failed. Please fix issues before proceeding."
        read -p "Press Enter to continue..."
       # return
    fi
    
    # Run main installation
    info "Starting installation process..."
    bash bin/install_platform8.sh
    
    echo
    info "Installation completed!"
    read -p "Press Enter to continue..."
}

function install_component() {
    echo "Select component to install:"
    echo "  1) Directory Services (DS)"
    echo "  2) Access Management (AM)"
    echo "  3) Identity Management (IDM)"
    echo "  4) PingGateway (IG)"
    echo "  5) Platform UI"
    echo "  6) PingAuthorize (PAZ)"
    echo
    read -p "Enter choice (1-6): " choice

    case $choice in
        1)
            bash "$DS_SCRIPT"
            read -p "Press Enter to continue..."
            ;;
        2)
            read -p "Install AM with FBC (1) or DS-based config (2)? " am_type
            if [[ "$am_type" == "1" ]]; then
                bash "$AM_FBC_SCRIPT"
            else
                bash "$AM_SCRIPT"
            fi
            read -p "Press Enter to continue..."
            ;;
        3)
            bash "$IDM_SCRIPT"
            read -p "Press Enter to continue..."
            ;;
        4)
            bash "$IG_SCRIPT"
            read -p "Press Enter to continue..."
            ;;
        5)
            bash "$UI_SCRIPT"
            read -p "Press Enter to continue..."
            ;;
        6)
            bash "$PAZ_SCRIPT"
            read -p "Press Enter to continue..."
            ;;
        *)
            error "Invalid choice"
            sleep 2
            ;;
    esac
}

# -----------------------------------------------------------------------------
# Service management
# -----------------------------------------------------------------------------
function manage_services() {
    local action=$1
    bash bin/platform8-control.sh "$action"
}

# -----------------------------------------------------------------------------
# Maintenance functions
# -----------------------------------------------------------------------------
function view_logs() {
    echo "Select log to view:"
    echo "  1) AM/Tomcat logs"
    echo "  2) IDM logs"
    echo "  3) DS Config logs"
    echo "  4) DS CTS logs"
    echo "  5) DS IDRepo logs"
    echo "  6) IG logs"
    echo "  7) All recent errors"
    echo
    read -p "Enter choice (1-7): " choice
    
    case $choice in
        1) less +F "$TOMCAT_DIR/logs/catalina.out" ;;
        2) less +F "$IDM_LOGS_DIR/idm0.log" ;;
        3) less +F "${DS_DIR}/config/opendj/logs/server.out" ;;
        4) less +F "${DS_DIR}/cts/opendj/logs/server.out" ;;
        5) less +F "${DS_DIR}/idrepo/opendj/logs/server.out" ;;
        6) less +F "${IG_DIR}/logs/route-system.log" ;;
        7) show_all_errors ;;
        *) error "Invalid choice" ;;
    esac
}

function show_all_errors() {
    info "Recent errors from all components:"
    echo
    
    # Define log files
    local logs=(
        "$TOMCAT_DIR/logs/catalina.out:AM/Tomcat"
        "$IDM_LOGS_DIR/idm0.log:IDM"
        "${DS_DIR}/config/opendj/logs/errors:DS-Config"
        "${DS_DIR}/cts/opendj/logs/errors:DS-CTS"
        "${DS_DIR}/idrepo/opendj/logs/errors:DS-IDRepo"
    )
    
    for log_entry in "${logs[@]}"; do
        IFS=':' read -r log_file component <<< "$log_entry"
        if [[ -f "$log_file" ]]; then
            echo "=== $component ==="
            tail -20 "$log_file" | grep -i -E "error|exception|severe|fatal" || echo "No recent errors"
            echo
        fi
    done
    
    read -p "Press Enter to continue..."
}

function clear_logs() {
    warning "This will clear all Platform 8 logs. Are you sure? (y/N) "
    read -n 1 -r
    echo
    
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        return
    fi
    
    # Stop services first
    info "Stopping services..."
    bash bin/platform8-control.sh stop
    
    # Clear logs
    info "Clearing logs..."
    
    # Tomcat logs
    sudo truncate -s 0 "$TOMCAT_DIR/logs/"*.log 2>/dev/null || true
    sudo truncate -s 0 "$TOMCAT_DIR/logs/catalina.out" 2>/dev/null || true
    
    # IDM logs
    rm -f "$IDM_LOGS_DIR/"*.log* 2>/dev/null || true
    
    # DS logs
    for instance in config cts idrepo; do
        rm -f "${DS_DIR}/${instance}/opendj/logs/"*.log* 2>/dev/null || true
    done
    
    # IG logs
    rm -f "${IG_DIR}/logs/"*.log* 2>/dev/null || true
    
    success "Logs cleared"
    
    # Restart services
    info "Restarting services..."
    bash bin/platform8-control.sh start
}

function update_passwords() {
    warning "Password update functionality"
    echo "This will update the default password across all components."
    echo "Current password: [HIDDEN]"
    echo
    read -s -p "Enter new password: " new_password
    echo
    read -s -p "Confirm new password: " confirm_password
    echo
    
    if [[ "$new_password" != "$confirm_password" ]]; then
        error "Passwords do not match"
        return
    fi
    
    if [[ ${#new_password} -lt 8 ]]; then
        error "Password must be at least 8 characters"
        return
    fi
    
    # This is a placeholder - actual implementation would update passwords
    # across all components using appropriate APIs/commands
    warning "Password update not fully implemented in this demo"
    info "Would update passwords in:"
    echo "  - DS instances (admin passwords)"
    echo "  - AM admin password"
    echo "  - IDM admin password"
    echo "  - Service accounts"
    echo "  - Keystores and truststores"
    
    read -p "Press Enter to continue..."
}

# -----------------------------------------------------------------------------
# Certificate management
# -----------------------------------------------------------------------------
function check_certificates() {
    info "Checking all certificates..."
    echo
    
    # Check DS certificates
    for cert in "$AM_TRUSTSTORE_FOLDER"/*.pem; do
        [[ -f "$cert" ]] || continue
        
        local cert_name=$(basename "$cert")
        local subject=$(openssl x509 -subject -noout -in "$cert" 2>/dev/null | cut -d'=' -f2-)
        local expiry=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d'=' -f2)
        local days_left=$(( ($(date -d "$expiry" +%s) - $(date +%s)) / 86400 ))
        
        echo "Certificate: $cert_name"
        echo "  Subject: $subject"
        echo "  Expires: $expiry"
        
        if [[ $days_left -lt 0 ]]; then
            error "  Status: EXPIRED"
        elif [[ $days_left -lt 30 ]]; then
            warning "  Status: Expiring in $days_left days"
        else
            success "  Status: Valid for $days_left days"
        fi
        echo
    done
    
    read -p "Press Enter to continue..."
}

# -----------------------------------------------------------------------------
# User management
# -----------------------------------------------------------------------------
function create_test_user() {
    info "Creating test user..."
    read -p "Username: " username
    read -p "First name: " firstname
    read -p "Last name: " lastname
    read -p "Email: " email
    read -s -p "Password: " password
    echo
    
    # Create user via IDM REST API
    local user_json=$(cat <<EOF
{
    "userName": "$username",
    "givenName": "$firstname",
    "sn": "$lastname",
    "mail": "$email",
    "password": "$password",
    "accountStatus": "active"
}
EOF
)
    
    if curl -X POST \
        -H "Content-Type: application/json" \
        -H "X-OpenIDM-Username: openidm-admin" \
        -H "X-OpenIDM-Password: $DEFAULT_PASSWORD" \
        -d "$user_json" \
        "http://$IDM_HOSTNAME:$BOOT_PORT_HTTP/openidm/managed/user?_action=create" \
        2>/dev/null | grep -q '"_id"'; then
        success "User $username created successfully"
    else
        error "Failed to create user"
    fi
    
    read -p "Press Enter to continue..."
}

# -----------------------------------------------------------------------------
# Development features
# -----------------------------------------------------------------------------
function enable_debug_logging() {
    info "Enabling debug logging..."
    
    # Enable debug for AM
    warning "To enable AM debug logging:"
    echo "  1. Go to: $AM_URL/console"
    echo "  2. Navigate to: Configure > Global Services > Debug"
    echo "  3. Set debug level to: Message"
    echo
    
    # Enable debug for IDM
    if [[ -f "$IDM_CONFIG_DIR/logging.properties" ]]; then
        sed -i 's/.level=INFO/.level=FINE/g' "$IDM_CONFIG_DIR/logging.properties"
        success "IDM debug logging enabled (restart required)"
    fi
    
    read -p "Press Enter to continue..."
}

function start_ig_sample_app() {
    info "Starting PingGateway Sample Application..."

    # Dynamically detect the sample app JAR
    local sample_jar
    sample_jar=$(find "${IG_SOFTWARE_DIR}" -name "PingGateway-sample-application*.jar" -type f | head -n 1)
    if [[ -z "$sample_jar" || ! -f "$sample_jar" ]]; then
        error "No PingGateway-sample-application*.jar found in ${IG_SOFTWARE_DIR}"
        read -p "Press Enter to continue..."
        return
    fi
    info "Using: $(basename "$sample_jar")"

    # Check if already running
    if pgrep -f "PingGateway-sample-application" >/dev/null 2>&1; then
        warning "IG Sample Application is already running"
        local pid=$(pgrep -f "PingGateway-sample-application")
        info "PID: $pid"
        read -p "Press Enter to continue..."
        return
    fi

    # Check port availability
    for port in "$IG_SAMPLE_APP_HTTP_PORT" "$IG_SAMPLE_APP_HTTPS_PORT"; do
        if netstat -tuln 2>/dev/null | grep -q ":$port "; then
            error "Port $port is already in use"
            read -p "Press Enter to continue..."
            return
        fi
    done

    nohup java -jar "$sample_jar" \
        --http "$IG_SAMPLE_APP_HTTP_PORT" \
        --https "$IG_SAMPLE_APP_HTTPS_PORT" \
        > /var/log/platform8/ig-sample-app.log 2>&1 &

    local pid=$!
    sleep 3

    if kill -0 "$pid" 2>/dev/null; then
        success "IG Sample Application started (PID: $pid)"
        info "HTTP:  http://localhost:${IG_SAMPLE_APP_HTTP_PORT}"
        info "HTTPS: https://localhost:${IG_SAMPLE_APP_HTTPS_PORT}"
        info "Log:   /var/log/platform8/ig-sample-app.log"
    else
        error "IG Sample Application failed to start. Check /var/log/platform8/ig-sample-app.log"
    fi

    read -p "Press Enter to continue..."
}

function stop_ig_sample_app() {
    info "Stopping PingGateway Sample Application..."

    local pids=$(pgrep -f "PingGateway-sample-application" 2>/dev/null || true)
    if [[ -z "$pids" ]]; then
        warning "IG Sample Application is not running"
        read -p "Press Enter to continue..."
        return
    fi

    for pid in $pids; do
        kill -TERM "$pid" 2>/dev/null || true
    done

    sleep 3

    pids=$(pgrep -f "PingGateway-sample-application" 2>/dev/null || true)
    if [[ -n "$pids" ]]; then
        warning "Force killing remaining processes..."
        for pid in $pids; do
            kill -9 "$pid" 2>/dev/null || true
        done
    fi

    success "IG Sample Application stopped"
    read -p "Press Enter to continue..."
}

function create_dev_realm() {
    info "Creating development realm..."
    read -p "Realm name (default: development): " realm_name
    realm_name=${realm_name:-development}
    
    # Use Amster to create realm
    "${AMSTER_DIR}/amster" <<EOF
connect -k ${AM_DIR}/security/keys/amster/amster_rsa ${AM_URL}
create Realms --global --body '{"name": "$realm_name", "active": true, "parentPath": "/", "aliases": ["$realm_name.example.com"]}'
:exit
EOF
    
    if [[ $? -eq 0 ]]; then
        success "Development realm '$realm_name' created"
        info "Access at: $AM_URL/console/?realm=/$realm_name"
    else
        error "Failed to create realm"
    fi
    
    read -p "Press Enter to continue..."
}

# -----------------------------------------------------------------------------
# Main execution loop
# -----------------------------------------------------------------------------
while true; do
    show_menu
    read -p "Enter your choice (0-22): " choice
    echo
    
    case $choice in
        0) 
            info "Exiting..."
            exit 0
            ;;
        1) full_installation ;;
        2) bash bin/validate-platform8.sh; read -p "Press Enter to continue..." ;;
        3) install_component ;;
        4) 
            info "Stopping any running services first..."
            manage_services stop
            sleep 3
            manage_services start 
            read -p "Press Enter to continue..."
            ;;
        5) 
            manage_services stop
            read -p "Press Enter to continue..."
            ;;
        6) 
            manage_services restart
            read -p "Press Enter to continue..."
            ;;
        7) 
            manage_services status
            read -p "Press Enter to continue..."
            ;;
        8) 
            manage_services backup
            read -p "Press Enter to continue..."
            ;;
        9) view_logs ;;
        10) clear_logs ;;
        11) update_passwords ;;
        12) bash bin/platform8-troubleshoot.sh; read -p "Press Enter to continue..." ;;
        13) bash bin/platform8-monitor.sh ;;
        14) check_certificates ;;
        15) bash bin/platform8-troubleshoot.sh --status-only; read -p "Press Enter to continue..." ;;
        16) create_test_user ;;
        17) warning "Reset admin password not implemented"; read -p "Press Enter to continue..." ;;
        18) warning "User export/import not implemented"; read -p "Press Enter to continue..." ;;
        19) enable_debug_logging ;;
        20) create_dev_realm ;;
        21) start_ig_sample_app ;;
        22) stop_ig_sample_app ;;
        *)
            error "Invalid choice"
            sleep 2
            ;;
    esac
done