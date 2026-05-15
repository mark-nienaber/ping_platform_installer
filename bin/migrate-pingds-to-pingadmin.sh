#!/bin/bash
################################################################################
# migrate-pingds-to-pingadmin.sh
#
# Idempotent migration of PingDS from any current owner to a dedicated service
# account (pingadmin). Implements the verified runbook in
# docs/migrate-user-pingds.md. Re-running the script on an already-migrated
# install is a no-op for each step.
#
# Usage:
#     sudo ./bin/migrate-pingds-to-pingadmin.sh           # default: migrate to pingadmin
#     sudo ./bin/migrate-pingds-to-pingadmin.sh --revert  # roll back to fradmin (for installer prep)
#     sudo ./bin/migrate-pingds-to-pingadmin.sh --status  # show current state, do nothing
#
################################################################################

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────
NEW_USER="${PING_SERVICE_USER:-pingadmin}"
NEW_GROUP="${PING_SERVICE_GROUP:-$NEW_USER}"
NEW_HOME="${PING_SERVICE_HOME:-/home/$NEW_USER}"
OLD_USER="${PING_OLD_OWNER:-fradmin}"
DS_PARENT="${DS_PARENT:-/ping/ds}"
DS_INSTANCES=(${DS_INSTANCES:-cts idrepo config})
NOFILE="${PING_SERVICE_NOFILE:-524288}"
NPROC="${PING_SERVICE_NPROC:-32768}"
INOTIFY_MAX="${PING_SERVICE_INOTIFY_MAX:-524288}"

# ── Logging ───────────────────────────────────────────────────────────────
log()  { echo "[$(date +%H:%M:%S)] $*"; }
info() { echo "[$(date +%H:%M:%S)] [INFO]  $*"; }
ok()   { echo "[$(date +%H:%M:%S)] [OK]    $*"; }
warn() { echo "[$(date +%H:%M:%S)] [WARN]  $*"; }
err()  { echo "[$(date +%H:%M:%S)] [ERROR] $*" >&2; }

require_root() {
    if [[ $EUID -ne 0 ]]; then
        err "This script must be run as root (use sudo)."
        exit 1
    fi
}

# ── Helpers ───────────────────────────────────────────────────────────────
ensure_user() {
    if id "$NEW_USER" >/dev/null 2>&1; then
        info "user $NEW_USER already exists"
    else
        info "creating service user $NEW_USER"
        useradd -r -m -d "$NEW_HOME" -s /bin/bash \
            -c "Ping Identity service account" "$NEW_USER"
        passwd -l "$NEW_USER" >/dev/null
        ok "user $NEW_USER created (system, password locked)"
    fi
}

ensure_limits() {
    local f="/etc/security/limits.d/30-${NEW_USER}.conf"
    if [[ -f "$f" ]] && grep -q "^${NEW_USER}.*nofile" "$f"; then
        info "limits already configured at $f"
    else
        cat > "$f" <<EOF
# PingDS / Ping platform service account limits.
${NEW_USER}    soft    nofile     ${NOFILE}
${NEW_USER}    hard    nofile     ${NOFILE}
${NEW_USER}    soft    nproc      ${NPROC}
${NEW_USER}    hard    nproc      ${NPROC}
EOF
        ok "limits written to $f"
    fi
}

ensure_inotify() {
    local current; current=$(sysctl -n fs.inotify.max_user_watches)
    if (( current >= INOTIFY_MAX )); then
        info "fs.inotify.max_user_watches=$current already meets target ($INOTIFY_MAX)"
    else
        cat > /etc/sysctl.d/30-pingds.conf <<EOF
# Required by PingDS — see pingds/operations.md
fs.inotify.max_user_watches=${INOTIFY_MAX}
EOF
        sysctl --load=/etc/sysctl.d/30-pingds.conf >/dev/null
        ok "fs.inotify.max_user_watches set to $INOTIFY_MAX"
    fi
}

selinux_relabel() {
    if [[ "$(getenforce 2>/dev/null)" != "Enforcing" ]]; then
        info "SELinux not enforcing — skipping relabel"
        return 0
    fi
    if ! command -v semanage >/dev/null 2>&1; then
        warn "semanage not found — install policycoreutils-python-utils for SELinux support"
        return 0
    fi
    info "applying bin_t/lib_t SELinux contexts under $DS_PARENT"
    semanage fcontext -a -t bin_t "${DS_PARENT}(/.*)?/opendj/bin(/.*)?" 2>/dev/null \
      || semanage fcontext -m -t bin_t "${DS_PARENT}(/.*)?/opendj/bin(/.*)?"
    semanage fcontext -a -t lib_t "${DS_PARENT}(/.*)?/opendj/lib(/.*)?" 2>/dev/null \
      || semanage fcontext -m -t lib_t "${DS_PARENT}(/.*)?/opendj/lib(/.*)?"
    restorecon -R "$DS_PARENT"
    ok "SELinux contexts applied"
}

selinux_unrelabel() {
    if [[ "$(getenforce 2>/dev/null)" != "Enforcing" ]]; then
        return 0
    fi
    if ! command -v semanage >/dev/null 2>&1; then
        return 0
    fi
    info "removing bin_t/lib_t SELinux contexts under $DS_PARENT (best-effort)"
    semanage fcontext -d "${DS_PARENT}(/.*)?/opendj/bin(/.*)?" 2>/dev/null || true
    semanage fcontext -d "${DS_PARENT}(/.*)?/opendj/lib(/.*)?" 2>/dev/null || true
    restorecon -R "$DS_PARENT" 2>/dev/null || true
}

stop_ds() {
    # Prefer systemd if units exist; otherwise stop via product scripts as the
    # owner detected on disk.
    local ran_via_systemd=false
    for inst in "${DS_INSTANCES[@]}"; do
        if systemctl list-unit-files "pingds-${inst}.service" 2>/dev/null | grep -q "pingds-${inst}"; then
            info "stopping pingds-${inst} via systemd"
            systemctl stop "pingds-${inst}" 2>/dev/null || true
            ran_via_systemd=true
        fi
    done
    if [[ "$ran_via_systemd" != "true" ]]; then
        for inst in "${DS_INSTANCES[@]}"; do
            local d="${DS_PARENT}/${inst}/opendj"
            local owner; owner=$(stat -c '%U' "$d" 2>/dev/null || echo "")
            if [[ -x "${d}/bin/stop-ds" && -n "$owner" ]]; then
                info "stopping ${inst} via stop-ds (as $owner)"
                sudo -u "$owner" "${d}/bin/stop-ds" --quiet 2>/dev/null || true
            fi
        done
    fi

    for i in $(seq 1 20); do
        if ! ss -tln 2>/dev/null | grep -qE ":(1389|2389|3389|1636|2636|3636|14444|24444|34444) "; then
            ok "all DS ports closed after ${i}s"
            return 0
        fi
        sleep 1
    done
    warn "some DS ports still listening — proceeding anyway"
}

remove_systemd_units() {
    for inst in "${DS_INSTANCES[@]}"; do
        local unit="pingds-${inst}.service"
        if systemctl list-unit-files "$unit" 2>/dev/null | grep -q "$unit"; then
            info "disabling + removing $unit"
            systemctl disable "$unit" 2>/dev/null || true
            rm -f "/etc/systemd/system/$unit"
        fi
    done
    systemctl daemon-reload
}

generate_systemd_units() {
    info "generating systemd units (one per instance)"
    for inst in "${DS_INSTANCES[@]}"; do
        local unit_path="/etc/systemd/system/pingds-${inst}.service"
        local rc_script="${DS_PARENT}/${inst}/opendj/bin/create-rc-script"
        if [[ ! -x "$rc_script" ]]; then
            err "missing $rc_script — has DS been installed for instance $inst?"
            return 1
        fi
        "$rc_script" \
            --systemdService "$unit_path" \
            --userName "$NEW_USER" >/dev/null
    done
    systemctl daemon-reload
    ok "units generated for: ${DS_INSTANCES[*]}"
}

start_via_systemd() {
    for inst in "${DS_INSTANCES[@]}"; do
        info "enabling + starting pingds-${inst}"
        systemctl enable --now "pingds-${inst}" 2>&1 | grep -v "^$" | head -2
    done
    for i in $(seq 1 60); do
        if ss -tln 2>/dev/null | grep -cE ":(1389|2389|3389) " | grep -q 3; then
            ok "all 3 LDAP ports up after ${i}s"
            return 0
        fi
        sleep 1
    done
    warn "DS LDAP ports not all up yet — check 'systemctl status pingds-*'"
}

# ── Modes ─────────────────────────────────────────────────────────────────
do_status() {
    echo
    echo "PingDS service-account migration status"
    echo "========================================"
    if id "$NEW_USER" >/dev/null 2>&1; then
        echo "  service user '$NEW_USER':       exists (uid=$(id -u "$NEW_USER"))"
    else
        echo "  service user '$NEW_USER':       MISSING"
    fi
    [[ -f "/etc/security/limits.d/30-${NEW_USER}.conf" ]] \
        && echo "  per-user nofile/nproc limits:  configured" \
        || echo "  per-user nofile/nproc limits:  NOT configured"
    echo "  /ping/ds owner:                $(stat -c '%U:%G' "$DS_PARENT" 2>/dev/null || echo missing)"
    echo "  fs.inotify.max_user_watches:   $(sysctl -n fs.inotify.max_user_watches 2>/dev/null)"
    echo "  SELinux:                       $(getenforce 2>/dev/null)"
    echo "  systemd units:"
    for inst in "${DS_INSTANCES[@]}"; do
        local state="not present"
        if systemctl list-unit-files "pingds-${inst}.service" 2>/dev/null | grep -q "pingds-${inst}"; then
            state="$(systemctl is-active "pingds-${inst}" 2>/dev/null) ($(systemctl is-enabled "pingds-${inst}" 2>/dev/null))"
        fi
        printf "    %-22s %s\n" "pingds-${inst}:" "$state"
    done
    echo "  process owners:"
    pgrep -af "DirectoryServer.*--configFile" 2>/dev/null | grep -v grep | while read line; do
        local pid; pid=$(echo "$line" | awk '{print $1}')
        local user; user=$(ps -o user= -p "$pid" 2>/dev/null)
        local inst; inst=$(echo "$line" | grep -oE "ds/[a-z]+/opendj")
        printf "    PID %-8s user=%-12s instance=%s\n" "$pid" "$user" "$inst"
    done
    echo
}

do_up() {
    require_root
    info "MIGRATING PingDS to service account: $NEW_USER"
    ensure_user
    ensure_limits
    ensure_inotify
    stop_ds
    info "chown -R $NEW_USER:$NEW_GROUP $DS_PARENT"
    chown -R "$NEW_USER:$NEW_GROUP" "$DS_PARENT"
    selinux_relabel
    remove_systemd_units      # idempotent: rebuild from scratch
    generate_systemd_units
    start_via_systemd
    ok "PingDS now runs as $NEW_USER under systemd"
    do_status
}

do_down() {
    require_root
    info "REVERTING PingDS to $OLD_USER (e.g. for re-running the installer)"
    stop_ds
    remove_systemd_units
    info "chown -R $OLD_USER:$OLD_USER $DS_PARENT"
    chown -R "$OLD_USER:$OLD_USER" "$DS_PARENT"
    selinux_unrelabel
    ok "PingDS reverted to $OLD_USER ownership; DS is stopped (the installer will start it)"
    do_status
}

# ── Entrypoint ────────────────────────────────────────────────────────────
case "${1:-up}" in
    up|--up|migrate)   do_up ;;
    down|--down|--revert|revert) do_down ;;
    status|--status)   do_status ;;
    -h|--help|help)
        sed -n '2,12p' "$0"
        exit 0 ;;
    *) err "Unknown mode: $1"; sed -n '2,12p' "$0"; exit 2 ;;
esac
