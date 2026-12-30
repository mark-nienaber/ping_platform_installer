#!/usr/bin/env bash
################################################################################
# Start, stop and back up the installed platform.
#
# Usage: bin/platform8-control.sh <command> [component]
#
#   start   [component]   Start everything in the right order, or one component
#   stop    [component]   Stop everything in reverse order, or one component
#   restart [component]   Stop, then start
#   status                Show what is running
#   backup  [directory]   Back up DS data and all configuration while running
#                         (default directory: /opt/platform8/backups)
#
# Components: ds-config ds-cts ds-idrepo am idm gateway
#             lb, paz and pap if installed; "ds" means all three DS instances
#
# Run "start" after a reboot: only Tomcat (AM) starts by itself.
################################################################################
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"

function tomcat_is_a_service() { has systemctl && systemctl cat tomcat.service >/dev/null 2>&1; }

# Run a long-lived program detached from this terminal, logging to a file
function run_detached() {
    local log="${LOG_DIR}/$1-start.log"; shift
    sudo install -d -o "$(id -un)" "$LOG_DIR"
    setsid nohup "$@" > "$log" 2>&1 < /dev/null &
}

function launch() {
    case "$1" in
        ds-*) "${DS_DIR}/${1#ds-}/opendj/bin/start-ds" --quiet ;;
        am)   if tomcat_is_a_service; then sudo systemctl start tomcat
              else "${TOMCAT_DIR}/bin/startup.sh" >/dev/null; fi ;;
        idm)  ( cd "$IDM_EXTRACT_DIR"
                export JAVA_HOME="$IDM_JAVA_HOME" PATH="${IDM_JAVA_HOME}/bin:${PATH}"
                run_detached idm ./startup.sh ) ;;
        gateway)
              ( export IG_INSTANCE_DIR="$IG_CFG_DIR"
                # Holds the agent secrets that the routes need
                if [[ -f "${IG_CFG_DIR}/bin/env.sh" ]]; then source "${IG_CFG_DIR}/bin/env.sh"; fi
                mkdir -p "$IG_TMP_DIR"; rm -f "${IG_TMP_DIR}/ig.pid"
                cd "$IG_DIR"
                run_detached gateway ./bin/start.sh "$IG_CFG_DIR" ) ;;
        lb)   sudo systemctl start nginx ;;
        paz)  "${PAZ_DIR}/bin/start-server" --quiet ;;
        pap)  "${PAP_DIR}/bin/start-server" >/dev/null ;;
    esac
}

function shut_down() {
    case "$1" in
        ds-*) "${DS_DIR}/${1#ds-}/opendj/bin/stop-ds" --quiet ;;
        am)   if tomcat_is_a_service; then sudo systemctl stop tomcat
              else "${TOMCAT_DIR}/bin/shutdown.sh"; fi ;;
        idm)  ( cd "$IDM_EXTRACT_DIR" && ./shutdown.sh ) ;;
        gateway) IG_INSTANCE_DIR="$IG_CFG_DIR" "${IG_DIR}/bin/stop.sh" "$IG_CFG_DIR" ;;
        lb)   sudo systemctl stop nginx ;;
        paz)  "${PAZ_DIR}/bin/stop-server" --quiet ;;
        pap)  "${PAP_DIR}/bin/stop-server" ;;
    esac
}

function start_one() {
    local name=$1 label
    label=$(component_label "$name")
    case "$(component_check "$name")" in
        up*)       row ok "$label" "already running"; return 0 ;;
        starting*) info "Waiting for ${label}..." ;;
        *)         info "Starting ${label}..."; launch "$name" || true ;;
    esac
    if component_wait "$name" 150; then
        row ok "$label" "running"
    else
        row fail "$label" "did not start; see: bin/platform8-logs.sh ${name} --errors"
        return 1
    fi
}

function stop_one() {
    local name=$1 label pid i
    label=$(component_label "$name")
    pid=$(component_pid "$name")
    if [[ -z "$pid" ]]; then row skip "$label" "not running"; return 0; fi
    info "Stopping ${label}..."
    shut_down "$name" >/dev/null 2>&1 || true
    for i in $(seq 1 30); do
        if ! sudo kill -0 "$pid" 2>/dev/null; then row ok "$label" "stopped"; return 0; fi
        # The product's own stop script does not always work, so ask the process
        if (( i == 10 )); then sudo kill "$pid" 2>/dev/null || true; fi
        if (( i == 25 )); then sudo kill -9 "$pid" 2>/dev/null || true; fi
        sleep 1
    done
    row fail "$label" "still running (pid ${pid})"
    return 1
}

function each() {
    local action=$1 name rc=0; shift
    for name in "$@"; do "$action" "$name" || rc=1; done
    return "$rc"
}

function do_start() { each start_one "$@"; }

function do_stop() {
    local name reversed=()
    for name in "$@"; do
        # nginx may serve other sites, so "stop" leaves it alone unless named
        if [[ "$name" == lb && $# -gt 1 ]]; then continue; fi
        reversed=("$name" ${reversed[@]+"${reversed[@]}"})
    done
    each stop_one "${reversed[@]}"
}

function do_backup() {
    local dest name port_var pw files=() f rc=0
    dest="${1:-/opt/platform8/backups}/backup-$(date +%Y%m%d-%H%M%S)"
    # Only /opt and the like need root
    mkdir -p "$dest" 2>/dev/null || sudo install -d -o "$(id -un)" "$dest"
    chmod 0700 "$dest"
    dest=$(cd "$dest" && pwd)
    pw=$(mktemp); printf '%s' "$DS_ADMIN_PASSWORD" > "$pw"
    trap 'rm -f "$pw"' RETURN

    for name in config cts idrepo; do
        case "$name" in
            config) port_var=$DS_AMCONFIG_SERVER_ADMIN_CONNECTOR_PORT ;;
            cts)    port_var=$DS_CTS_SERVER_ADMIN_CONNECTOR_PORT ;;
            idrepo) port_var=$DS_IDREPO_SERVER_ADMIN_CONNECTOR_PORT ;;
        esac
        if "${DS_DIR}/${name}/opendj/bin/dsbackup" create --hostname localhost --port "$port_var" \
            --bindDn "$DS_ADMIN_DN" --bindPassword:file "$pw" --trustAll --no-prompt \
            --backupLocation "${dest}/ds-${name}" > "${dest}/ds-${name}.log" 2>&1; then
            row ok "DS ${name}" "data"
        else
            row fail "DS ${name}" "failed; see ${dest}/ds-${name}.log"; rc=1
        fi
    done

    # DS keys and settings are needed to read its data back
    for f in platformconfig.env "$DS_DEPLOYMENT_ID_FILE" "$DS_DIR"/*/opendj/config "$AM_DIR" "$AM_FBC" "$AM_CFG_DIR" "$IDM_CONFIG_DIR" \
             "$IDM_EXTRACT_DIR"/{resolver,security,script} "$IG_CFG_DIR" "$IG_KEY_DIR" "$PAZ_DIR/config" "$PAP_DIR/config"; do
        if [[ -e "$f" ]]; then files+=("$f"); fi
    done
    ( umask 077; tar -czf "${dest}/config.tar.gz" --exclude='*/logs/*' --exclude='*/var/debug/*' \
        --exclude='*/var/audit/*' --warning=no-file-changed "${files[@]}" 2> "${dest}/config.log" ) || {
        # 1 only means that a file changed while it was read
        [[ $? -eq 1 ]] || { row fail "Configuration" "failed; see ${dest}/config.log"; rc=1; }
    }
    if tar -tzf "${dest}/config.tar.gz" >/dev/null 2>&1; then row ok "Configuration" "AM, IDM, gateway, DS settings and keys"
    else row fail "Configuration" "the archive is not readable"; rc=1; fi

    if [[ $rc -eq 0 ]]; then success "Backup: ${dest} ($(du -sh "$dest" | cut -f1)). It contains passwords and keys."; fi
    return "$rc"
}

command=${1:-help}
if [[ "$command" =~ ^(start|stop|restart|backup)$ && "$(id -u)" -eq 0 && "$INSTALL_USER" != root ]]; then
    die "Run this as ${INSTALL_USER}, not root: files created by root would stop the services from starting"
fi

targets=("${COMPONENTS[@]}")
if [[ "$command" =~ ^(start|stop|restart)$ && -n "${2:-}" ]]; then
    if [[ "$2" == ds ]]; then targets=(ds-config ds-cts ds-idrepo)
    elif [[ " ${COMPONENTS[*]} " == *" $2 "* ]]; then targets=("$2")
    else die "Unknown component '$2'. Choose from: ds ${COMPONENTS[*]}"; fi
fi

case "$command" in
    start)   do_start "${targets[@]}" ;;
    stop)    do_stop "${targets[@]}" ;;
    restart) do_stop "${targets[@]}"; do_start "${targets[@]}" ;;
    status)  print_health ;;
    backup)  do_backup "${2:-}" ;;
    help|-h|--help) show_help "$0" ;;
    *) error "Unknown command '$command'"; show_help "$0"; exit 2 ;;
esac
