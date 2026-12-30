#!/usr/bin/env bash
################################################################################
# Check that this host is ready for bin/install_platform8.sh. Changes nothing.
#
# Usage: bin/validate-platform8.sh [--with-paz]
#
#   --with-paz   Also check what PingAuthorize needs
#
# bin/install_platform8.sh runs this first.
# The exit code is 1 if anything would stop the install.
# For a platform that is already running, use bin/platform8-troubleshoot.sh.
################################################################################
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"
paz=false
case "${1:-}" in
    -h|--help)  show_help "$0"; exit 0 ;;
    --with-paz) paz=true ;;
    "")         ;;
    *)          die "Unknown option '$1'. Try --help" ;;
esac

fails=0 warns=0
function pass() { row ok "$@"; }
function warn() { row warn "$@"; warns=$((warns + 1)); }
function fail() { row fail "$@"; fails=$((fails + 1)); }

function check_tools() {
    local tool missing=()
    for tool in curl unzip tar openssl python3 netstat ps awk envsubst systemctl; do has "$tool" || missing+=("$tool"); done
    if [[ ${#missing[@]} -eq 0 ]]; then pass "Tools" "all present"
    else fail "Tools" "missing: ${missing[*]}. Run: bin/platform8-setup.sh packages"; fi
    if sudo -n true 2>/dev/null; then pass "sudo" "works without a password"
    else warn "sudo" "asks for a password, so the install will stop to ask you"; fi
}

function check_java() {
    local v
    v=$(java_major "$DS_JAVA_HOME")
    if (( v >= 25 )); then pass "Java 25 (DS, AM, gateway)" "$DS_JAVA_HOME"
    else fail "Java 25 (DS, AM, gateway)" "not at ${DS_JAVA_HOME}. Run: bin/platform8-setup.sh java"; fi
    v=$(java_major "$IDM_JAVA_HOME")
    if (( v == 21 )); then pass "Java 21 (IDM)" "$IDM_JAVA_HOME"
    else fail "Java 21 (IDM)" "not at ${IDM_JAVA_HOME}. Run: bin/platform8-setup.sh java"; fi
    if [[ ! -x "${TOMCAT_DIR}/bin/catalina.sh" ]]; then fail "Tomcat" "not usable in ${TOMCAT_DIR}. Run: bin/platform8-setup.sh tomcat"
    elif ! systemctl cat tomcat.service >/dev/null 2>&1; then fail "Tomcat" "no tomcat service. Run: bin/platform8-setup.sh tomcat"
    elif [[ ! -w "${TOMCAT_DIR}/webapps" ]]; then fail "Tomcat" "$(id -un) cannot write to ${TOMCAT_DIR}/webapps"
    else pass "Tomcat" "$TOMCAT_DIR"; fi
}

# check_archive <label> <directory> <name pattern>...
function check_archive() {
    local label=$1 dir=$2 pattern file=""; shift 2
    for pattern in "$@"; do
        if [[ -z "$file" ]]; then file=$(find "$dir" -maxdepth 1 -type f -name "$pattern" 2>/dev/null | sort -V | tail -n 1); fi
    done
    if [[ -z "$file" ]]; then fail "$label" "no $1 in ${dir#"$PWD"/}/"
    elif ! unzip -l "$file" >/dev/null 2>&1; then fail "$label" "${file##*/} is damaged; download it again"
    else pass "$label" "${file##*/}"; fi
}

function check_software() {
    check_archive "PingDS" "$DS_SOFTWARE_DIR" 'DS*.zip'
    check_archive "PingAM" "$AM_SOFTWARE_DIR" 'AM*.war'
    check_archive "Amster" "$AMSTER_SOFTWARE_DIR" 'Amster-*.zip'
    check_archive "PingIDM" "$IDM_SOFTWARE_DIR" 'IDM*.zip' 'openidm*.zip'
    check_archive "PingGateway" "$IG_SOFTWARE_DIR" 'PingGateway-[0-9]*.zip'
    check_archive "Platform UI" "$UI_SOFTWARE_DIR" '*.zip'
    if [[ "$paz" == true ]]; then
        check_archive "PingAuthorize" "$PAZ_SOFTWARE_DIR" 'PingAuthorize-[0-9]*.zip'
        check_archive "Policy Editor" "$PAZ_SOFTWARE_DIR" 'PingAuthorize-PAP-*.zip'
        local expiry
        expiry=$(paz_license_expiry "$PAZ_LICENSE_FILE")
        if [[ ! -s "$PAZ_LICENSE_FILE" ]]; then fail "PingAuthorize license" "no .lic file in ${PAZ_SOFTWARE_DIR#"$PWD"/}/"
        elif [[ -n "$expiry" && ! "$expiry" > "$(date +%F)" ]]; then fail "PingAuthorize license" "${PAZ_LICENSE_FILE##*/} expired on ${expiry}"
        else pass "PingAuthorize license" "${PAZ_LICENSE_FILE##*/}, valid until ${expiry:-unknown}"; fi
    fi
}

function check_config() {
    local name var bad=() file
    for var in BASE_INSTALL_DIR INSTALL_USER DEFAULT_PASSWORD DS_ADMIN_PASSWORD; do
        if [[ -z "${!var:-}" ]]; then bad+=("$var"); fi
    done
    if [[ ${#bad[@]} -eq 0 ]]; then pass "platformconfig.env" "required settings are set"
    else fail "platformconfig.env" "not set: ${bad[*]}"; fi
    if [[ "${DEFAULT_PASSWORD:-}" == password ]]; then warn "Password" "still the default; fine for a lab only"; fi
    if ! id "$INSTALL_USER" >/dev/null 2>&1; then fail "Install user" "${INSTALL_USER} does not exist. Run: bin/platform8-setup.sh user"
    elif [[ "$INSTALL_USER" == root ]]; then fail "Install user" "is root. Use a normal user with sudo rights"
    elif [[ "$(id -un)" != "$INSTALL_USER" ]]; then fail "Install user" "you are $(id -un); run this and the install as ${INSTALL_USER}"
    elif [[ -e "$BASE_INSTALL_DIR" && ! -w "$BASE_INSTALL_DIR" ]]; then fail "Install user" "${INSTALL_USER} cannot write to ${BASE_INSTALL_DIR}. Run: bin/platform8-setup.sh user"
    else pass "Install user" "$INSTALL_USER"; fi

    bad=()
    for name in "$AM_HOSTNAME" "$IDM_HOSTNAME" "$PLATFORM_HOSTNAME" "$CTS_HOSTNAME" "$AMCONFIG_HOSTNAME" "$AMIDMREPO_HOSTNAME"; do
        getent hosts "$name" >/dev/null || bad+=("$name")
    done
    # Without this, every DS command waits half a minute for DNS
    timeout 3 getent ahosts "$(uname -n)" >/dev/null || bad+=("$(uname -n)")
    if [[ ${#bad[@]} -eq 0 ]]; then pass "Hostnames" "all resolve"
    else fail "Hostnames" "do not resolve: ${bad[*]}. Run: bin/platform8-setup.sh hosts"; fi

    bad=()
    while IFS= read -r file; do
        # Numbers are templated as bare {{NAME}}, which is not JSON yet
        sed -E 's/\{\{[A-Za-z_]+\}\}/0/g' "$file" | python3 -m json.tool >/dev/null 2>&1 || bad+=("$file")
    done < <(find idm ig -name '*.json' -not -path '*/node_modules/*')
    if [[ ${#bad[@]} -eq 0 ]]; then pass "JSON templates" "all valid"
    else warn "JSON templates" "not valid JSON: ${bad[*]}"; fi
}

function check_host() {
    local dir=$BASE_INSTALL_DIR gb mb port busy=()
    while [[ ! -d "$dir" ]]; do dir=$(dirname "$dir"); done
    gb=$(df -P -k "$dir" | awk 'NR==2 {print int($4 / 1048576)}')
    if (( gb >= 10 )); then pass "Disk" "${gb} GB free"; else fail "Disk" "${gb} GB free in ${dir}; the install needs 10"; fi
    mb=$(awk '/^MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
    # An 8 GB machine reports a little less than 8192
    if (( mb >= 7500 )); then pass "Memory" "${mb} MB"; else warn "Memory" "${mb} MB; 8 GB or more is recommended"; fi

    if [[ -d "$IDM_EXTRACT_DIR" ]]; then
        row skip "Ports" "not checked: a platform is already installed in ${BASE_INSTALL_DIR}"
        return 0
    fi
    for port in "$TOMCAT_HTTP_PORT" "$BOOT_PORT_HTTP" "$BOOT_PORT_HTTPS" "$IG_HTTP_PORT" "$IG_HTTPS_PORT" "$IG_LISTEN_PORT" \
                "$DS_AMCONFIG_SERVER_LDAPS_PORT" "$DS_CTS_SERVER_LDAPS_PORT" "$DS_IDREPO_SERVER_LDAPS_PORT"; do
        if port_open "$port"; then busy+=("$port"); fi
    done
    # The installer stops Tomcat itself
    if [[ ${#busy[@]} -eq 0 || "${busy[*]}" == "$TOMCAT_HTTP_PORT" ]]; then pass "Ports" "free"
    else fail "Ports" "in use: ${busy[*]}. See who has them: sudo ss -ltnp"; fi
}

section "This host"; check_tools; check_java; check_host
section "Software";  check_software
section "Settings";  check_config
echo
if (( fails )); then die "Not ready: ${fails} to fix, ${warns} to note"; fi
success "Ready to install (${warns} to note). Next: bin/install_platform8.sh"
