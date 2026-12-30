#!/usr/bin/env bash
# =============================================================================
# lib/platform.sh - what the bin/ and lb/ scripts share: configuration, the list
# of components, how to tell whether each is healthy, and package installation.
#
# Usage:  source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"
# =============================================================================

# platformconfig.env builds its paths from the current directory
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
source ./platformconfig.env
source ./lib/logging.sh

LOG_DIR="/var/log/platform8"
PUBLIC_URL="https://${PLATFORM_HOSTNAME}:${IG_HTTPS_PORT}"
# Lines in any product log that point to a problem
ERROR_PATTERN='(^|[^A-Za-z_])(ERROR|SEVERE|FATAL|CRITICAL)([^A-Za-z_]|$)|Exception:|OutOfMemoryError'

function die() { error "$*"; exit 1; }
function has() { command -v "$1" >/dev/null 2>&1; }

# Print the comment block at the top of a script as its help text
function show_help() { awk 'NR>1 && !/^#/ {exit} NR>1 && !/^##/ {sub(/^# ?/,""); print}' "$1"; }

# -----------------------------------------------------------------------------
# Packages: works with apt, dnf, yum, zypper and pacman
# -----------------------------------------------------------------------------
function pkg_manager() {
    local m
    for m in apt-get dnf yum zypper pacman; do
        if has "$m"; then echo "$m"; return 0; fi
    done
    return 1
}

function pkg_install() {
    local manager
    manager=$(pkg_manager) || die "No supported package manager found. Install by hand: $*"
    case "$manager" in
        apt-get) sudo apt-get update -qq && sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
        dnf|yum) sudo "$manager" install -y -q "$@" ;;
        zypper)  sudo zypper --non-interactive --quiet install "$@" ;;
        pacman)  sudo pacman -Sy --noconfirm --needed "$@" ;;
    esac
}

function java_major() {
    local v
    v=$("$1/bin/java" -version 2>&1 | awk -F '"' '/version/ {split($2,a,"."); print a[1]; exit}') || true
    if [[ "$v" =~ ^[0-9]+$ ]]; then echo "$v"; else echo 0; fi
}

# -----------------------------------------------------------------------------
# Components
# -----------------------------------------------------------------------------
COMPONENTS=(ds-config ds-cts ds-idrepo am idm)
if [[ -d "$PAZ_DIR" ]]; then COMPONENTS+=(paz); fi
if [[ -d "$PAP_DIR" ]]; then COMPONENTS+=(pap); fi
COMPONENTS+=(gateway)
if [[ "$INSTALL_LB" == "true" ]]; then COMPONENTS+=(lb); fi

function component_label() {
    case "$1" in
        ds-config) echo "DS config" ;;
        ds-cts)    echo "DS cts" ;;
        ds-idrepo) echo "DS idrepo" ;;
        am)        echo "PingAM" ;;
        idm)       echo "PingIDM" ;;
        gateway)   echo "PingGateway" ;;
        lb)        echo "Load balancer" ;;
        paz)       echo "PingAuthorize" ;;
        pap)       echo "Policy Editor" ;;
    esac
}

function component_port() {
    case "$1" in
        ds-config) echo "$DS_AMCONFIG_SERVER_LDAPS_PORT" ;;
        ds-cts)    echo "$DS_CTS_SERVER_LDAPS_PORT" ;;
        ds-idrepo) echo "$DS_IDREPO_SERVER_LDAPS_PORT" ;;
        am)        echo "$TOMCAT_HTTP_PORT" ;;
        idm)       echo "$BOOT_PORT_HTTP" ;;
        gateway)   echo "$IG_LISTEN_PORT" ;;
        lb)        echo "$IG_HTTPS_PORT" ;;
        paz)       echo "$PAZ_HTTPS_PORT" ;;
        pap)       echo "$PAP_PORT" ;;
    esac
}

# Health URL; empty means that a listening port is the check
function component_url() {
    case "$1" in
        am)      echo "${AM_URL}/json/serverinfo/*" ;;
        idm)     echo "http://${IDM_HOSTNAME}:${BOOT_PORT_HTTP}/openidm/info/ping" ;;
        gateway) echo "http://${IG_HOSTNAME}:${IG_HTTP_PORT}/openig/ping" ;;
        lb)      echo "${PUBLIC_URL}/lb-health" ;;
    esac
}

function component_pid() {
    local pattern
    case "$1" in
        ds-*)    pattern="DirectoryServer.*${DS_DIR}/${1#ds-}/opendj" ;;
        am)      pattern="org.apache.catalina.startup.Bootstrap" ;;
        idm)     pattern="org.forgerock.openidm.launcher.Main" ;;
        gateway) pattern="org.forgerock.openig.standalone.Start" ;;
        lb)      pattern="nginx: master" ;;
        paz)     pattern="java.*${PAZ_DIR}/" ;;
        pap)     pattern="java.*${PAP_DIR}/" ;;
    esac
    pgrep -f "$pattern" | head -n 1 || true
}

function component_logs() {
    local newest
    case "$1" in
        ds-*)    echo "${DS_DIR}/${1#ds-}/opendj/logs/errors" ;;
        am)      echo "${TOMCAT_DIR}/logs/catalina.out"
                 find "${AM_DIR}/var/debug" "${AM_FBC}/var/debug" -type f 2>/dev/null || true ;;
        idm)     echo "${IDM_LOGS_DIR}/openidm.log" ;;
        gateway) echo "${IG_CFG_DIR}/logs/route-system.log" ;;
        lb)      echo "/var/log/nginx/error.log" ;;
        paz)     echo "${PAZ_DIR}/logs/errors" ;;
        pap)     echo "${PAP_DIR}/logs/errors" ;;
        install) newest=$(ls -1t "$LOG_DIR"/install-*.log 2>/dev/null | head -n 1 || true)
                 if [[ -n "$newest" ]]; then echo "$newest"; fi ;;
    esac
}

function port_open() { timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" 2>/dev/null; }

# Print "<http code> <milliseconds>"; the code is 000 if nothing answered
function http_probe() {
    local out
    out=$(curl -ks -o /dev/null -m "${2:-5}" -w '%{http_code} %{time_total}' "$1" 2>/dev/null) || true
    awk '{sub(",", ".", $2); printf "%s %d\n", ($1 == "" ? "000" : $1), $2 * 1000}' <<< "${out:-000 0}"
}

# Print "state|detail": state is up, starting (process there, no answer) or down
function component_check() {
    local name=$1 url port code ms pid
    url=$(component_url "$name"); port=$(component_port "$name")
    if [[ -n "$url" ]]; then
        read -r code ms <<< "$(http_probe "$url")"
        if [[ "$code" == "200" ]]; then echo "up|port ${port}, ${ms} ms"; return 0; fi
    elif port_open "$port"; then
        echo "up|port ${port}"; return 0
    fi
    pid=$(component_pid "$name")
    if [[ -n "$pid" ]]; then
        echo "starting|running (pid ${pid}) but not answering on port ${port}${code:+, HTTP ${code}}"
    else
        echo "down|not running"
    fi
}

function component_wait() {
    local name=$1 deadline=$(( SECONDS + ${2:-120} ))
    until [[ "$(component_check "$name")" == up* ]]; do
        if (( SECONDS >= deadline )); then return 1; fi
        sleep 2
    done
}

# Check everything at the same time. Prints "name|state|detail" lines, in order.
function check_all() {
    local dir name pids=()
    dir=$(mktemp -d)
    for name in "${COMPONENTS[@]}"; do
        component_check "$name" > "$dir/$name" & pids+=($!)
    done
    for name in admin-ui:platform-ui enduser-ui:enduser-ui; do
        { read -r code ms <<< "$(http_probe "${PUBLIC_URL}/${name#*:}/")"
          if [[ "$code" =~ ^(200|302)$ ]]; then echo "up|${PUBLIC_URL}/${name#*:}/"
          else echo "down|${PUBLIC_URL}/${name#*:}/ gives HTTP ${code}"; fi
        } > "$dir/${name%:*}" & pids+=($!)
    done
    wait "${pids[@]}" || true
    for name in "${COMPONENTS[@]}" admin-ui enduser-ui; do echo "${name}|$(cat "$dir/$name")"; done
    rm -rf "$dir"
}

# One aligned line with a coloured mark: ok, warn, fail or skip
function row() {
    local mark
    case "$1" in
        ok)   mark="${_C_GREEN}${_SYM_CHECK}${_C_RESET}" ;;
        warn) mark="${_C_YELLOW}${_SYM_WARN}${_C_RESET}" ;;
        fail) mark="${_C_RED}${_SYM_CROSS}${_C_RESET}" ;;
        *)    mark="${_C_DIM}-${_C_RESET}" ;;
    esac
    printf '  %s  %-26s %s\n' "$mark" "$2" "${3:-}"
}

# Print the health table; returns 1 if anything is not up
function print_health() {
    local name state detail label rc=0
    while IFS='|' read -r name state detail; do
        case "$name" in
            admin-ui)   label="Platform admin UI" ;;
            enduser-ui) label="End-user UI" ;;
            *)          label=$(component_label "$name") ;;
        esac
        case "$state" in
            up)       row ok "$label" "$detail" ;;
            starting) row warn "$label" "$detail"; rc=1 ;;
            *)        row fail "$label" "$detail"; rc=1 ;;
        esac
    done <<< "$(check_all)"
    return "$rc"
}

# Run one of the Python tools in lib/ops, telling it what is installed here
function run_tool() {
    local tool=$1 name; shift
    has python3 || die "python3 is needed. Run: bin/platform8-setup.sh packages"
    PLATFORM_COMPONENTS=$(for name in "${COMPONENTS[@]}"; do
        printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$(component_label "$name")" "$(component_port "$name")" \
            "$(component_url "$name")" "$(component_logs "$name" | paste -sd: -)"
    done)
    export PLATFORM_COMPONENTS PUBLIC_URL LOG_DIR BASE_INSTALL_DIR INSTALL_USER DS_DIR AM_DIR AM_FBC IDM_EXTRACT_DIR \
        IG_CFG_DIR IG_DIR IG_KEY_DIR IG_CA_CERT_FILE TOMCAT_DIR PAZ_DIR PAP_DIR INSTALL_LB PLATFORM_HOSTNAME IG_HTTPS_PORT \
        AM_HOSTNAME IDM_HOSTNAME CTS_HOSTNAME AMCONFIG_HOSTNAME AMIDMREPO_HOSTNAME IDM_JAVA_HOME DS_JAVA_HOME \
        DEFAULT_PASSWORD DS_ADMIN_PASSWORD DS_ADMIN_DN REALM_NAME \
        DS_AMCONFIG_SERVER_LDAPS_PORT DS_CTS_SERVER_LDAPS_PORT DS_IDREPO_SERVER_LDAPS_PORT
    PYTHONDONTWRITEBYTECODE=1 exec python3 "lib/ops/${tool}.py" "$@"
}
