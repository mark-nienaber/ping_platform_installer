#!/usr/bin/env bash
################################################################################
# Prepare a Linux host for the Ping platform. Safe to run again: each step checks
# what is there and changes only what is missing.
#
# Usage: bin/platform8-setup.sh [step] [--yes]
#
#   (nothing)   Run every step below, in order
#   packages    Command line tools the installer needs
#   java        JDK 21 (for IDM) and JDK 25 (for everything else)
#   user        The install user, its sudo rights and the install directories
#   hosts       Platform hostnames in /etc/hosts
#   tomcat      Tomcat 10 as a systemd service (hosts AM and the UIs)
#   firewall    Open the public ports, if firewalld or ufw is running
#
#   -y, --yes   Do not ask before starting
#
# Works on RHEL, CentOS, Rocky, Alma, Fedora, Amazon Linux, Debian, Ubuntu,
# openSUSE and Arch. Settings come from platformconfig.env.
################################################################################
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"

# sudo and Java look up the machine's own name; if that fails, every sudo and DS command waits for DNS
function setup_own_name() {
    if ! timeout 3 getent ahosts "$(uname -n)" >/dev/null; then
        printf '127.0.0.1  %s\n' "$(uname -n)" | sudo tee -a /etc/hosts >/dev/null
        row ok "Machine name" "$(uname -n) added to /etc/hosts"
    fi
}

function setup_packages() {
    local tool missing=() manager
    manager=$(pkg_manager) || die "No supported package manager found (apt, dnf, yum, zypper or pacman)"
    # tool:package, where the package name differs by distribution
    local ip=iproute ps=procps-ng net=net-tools env=/usr/bin/envsubst
    case "$manager" in
        apt-get) ip=iproute2 ps=procps env=gettext-base ;;
        zypper)  ip=iproute2 ps=procps net=net-tools-deprecated env=envsubst ;;
        pacman)  ip=iproute2 env=gettext ;;
    esac
    for tool in curl:curl unzip:unzip tar:tar gzip:gzip openssl:openssl python3:python3 jq:jq rsync:rsync \
                netstat:$net lsof:lsof ss:$ip ps:$ps awk:gawk find:findutils envsubst:$env; do
        # Arch calls it python
        if [[ "$manager" == pacman && "$tool" == python3:* ]]; then tool=python3:python; fi
        if ! has "${tool%%:*}"; then missing+=("${tool#*:}"); fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        info "Installing: ${missing[*]}"
        pkg_install "${missing[@]}"
        hash -r
        for tool in netstat python3 curl unzip envsubst; do has "$tool" || die "${tool} is still missing after installing the packages"; done
    fi
    row ok "Tools" "all present"
}

function setup_jdk() {
    local version=$1 var=$2 home package
    home=${!var}
    if [[ "$(java_major "$home")" != "$version" || ! -x "$home/bin/keytool" ]]; then
        case "$(pkg_manager)" in
            apt-get) package="openjdk-${version}-jdk-headless" ;;
            pacman)  package="jdk${version}-openjdk" ;;
            *)       package="java-${version}-openjdk-devel"
                     if grep -q '^ID="\?amzn' /etc/os-release; then package="java-${version}-amazon-corretto-devel"; fi ;;
        esac
        info "Installing ${package}"
        pkg_install "$package" || die "Could not install ${package}. Install JDK ${version} by hand and set ${var} in platformconfig.env"
        home=$(find_jdk "$version")
    fi
    [[ "$(java_major "$home")" == "$version" ]] || die "JDK ${version} was not found after installing it. Set ${var} in platformconfig.env"
    printf -v "$var" '%s' "$home"
    row ok "JDK ${version}" "$home"
}

function setup_java() {
    setup_jdk 21 IDM_JAVA_HOME
    setup_jdk 25 PLATFORM_JAVA_HOME
}

function setup_user() {
    local dir sudoers rule
    if ! id "$INSTALL_USER" >/dev/null 2>&1; then
        info "Creating user ${INSTALL_USER}"
        sudo useradd -m -s /bin/bash "$INSTALL_USER"
    fi
    if ! sudo -u "$INSTALL_USER" sudo -n true 2>/dev/null; then
        info "Letting ${INSTALL_USER} use sudo without a password, which the installer needs"
        sudoers="/etc/sudoers.d/${INSTALL_USER}"
        rule=$(mktemp)
        echo "${INSTALL_USER} ALL=(ALL) NOPASSWD: ALL" > "$rule"
        sudo visudo -cqf "$rule" || die "Refusing to install an invalid sudo rule"
        sudo install -m 0440 -o root -g root "$rule" "$sudoers"
        rm -f "$rule"
    fi
    for dir in "$BASE_INSTALL_DIR" "$LOG_DIR"; do
        if [[ "$(stat -c %U "$dir" 2>/dev/null)" != "$INSTALL_USER" ]]; then
            sudo install -d -m 0755 -o "$INSTALL_USER" -g "$(id -gn "$INSTALL_USER")" "$dir"
        fi
    done
    row ok "User and directories" "${INSTALL_USER}, ${BASE_INSTALL_DIR}, ${LOG_DIR}"
}

function setup_hosts() {
    local name added=()
    for name in "$AM_HOSTNAME" "$IDM_HOSTNAME" "$PLATFORM_HOSTNAME" "$IG_HOSTNAME" "$LOGIN_HOSTNAME" \
                "$ADMIN_HOSTNAME" "$ENDUSER_HOSTNAME" "$APP_HOSTNAME" "$CTS_HOSTNAME" "$AMCONFIG_HOSTNAME" \
                "$AMIDMREPO_HOSTNAME" "$PAZ_HOSTNAME" "$PAP_HOSTNAME"; do
        if ! awk -v n="$name" '!/^[ \t]*#/ {for (i=2; i<=NF; i++) if ($i == n) f=1} END {exit !f}' /etc/hosts; then
            added+=("$name")
        fi
    done
    if [[ ${#added[@]} -gt 0 ]]; then printf '127.0.0.1  %s\n' "${added[@]}" | sudo tee -a /etc/hosts >/dev/null; fi
    row ok "Hostnames" "${#added[@]} added to /etc/hosts"
}

function download_tomcat() {
    local path="tomcat/tomcat-10/v${TOMCAT_VERSION}/bin/$1" base
    # The main site keeps only current releases; older ones move to the archive
    for base in https://dlcdn.apache.org https://archive.apache.org/dist; do
        if curl -fsSL --retry 2 -o "$2/$1" "${base}/${path}" 2>/dev/null; then break; fi
    done
    curl -fsSL --retry 2 -o "$2/$1.sha512" "https://archive.apache.org/dist/${path}.sha512" \
        && ( cd "$2" && sha512sum -c --quiet "$1.sha512" )
}

function setup_tomcat() {
    local archive="apache-tomcat-${TOMCAT_VERSION}.tar.gz" tmp group heap
    if [[ ! -x "${TOMCAT_DIR}/bin/catalina.sh" ]]; then
        tmp=$(mktemp -d)
        info "Downloading Tomcat ${TOMCAT_VERSION}"
        download_tomcat "$archive" "$tmp" || die "Could not download Tomcat ${TOMCAT_VERSION}, or its checksum is wrong"
        group=$(id -gn "$INSTALL_USER")
        sudo install -d -o "$INSTALL_USER" -g "$group" "$TOMCAT_DIR"
        sudo tar -xzf "${tmp}/${archive}" -C "$TOMCAT_DIR" --strip-components=1
        # Tomcat's own sample and admin apps are not needed
        sudo rm -rf "${TOMCAT_DIR:?}"/webapps/{docs,examples,manager,host-manager}
        # Keep clear of the ports IDM and other Tomcats use
        sudo sed -i -e "s/port=\"8080\"/port=\"${TOMCAT_HTTP_PORT}\"/" -e 's/port="8005"/port="8006"/' "${TOMCAT_DIR}/conf/server.xml"
        sudo chown -R "${INSTALL_USER}:${group}" "$TOMCAT_DIR"
        rm -rf "$tmp"
    fi
    if [[ ! -f /etc/systemd/system/tomcat.service ]]; then
        # Half of the memory for AM, between 1 and 4 GB
        heap=$(awk '/^MemTotal/ {m=int($2/2048); print (m<1024 ? 1024 : (m>4096 ? 4096 : m))}' /proc/meminfo)
        sudo tee /etc/systemd/system/tomcat.service >/dev/null <<EOF
[Unit]
Description=Apache Tomcat for PingAM and the platform UIs
After=network.target

[Service]
Type=forking
User=${INSTALL_USER}
UMask=0007
LimitNOFILE=65536
Environment=JAVA_HOME=${PLATFORM_JAVA_HOME}
Environment=CATALINA_HOME=${TOMCAT_DIR}
Environment=CATALINA_BASE=${TOMCAT_DIR}
Environment=CATALINA_PID=${TOMCAT_DIR}/temp/tomcat.pid
Environment='JAVA_OPTS=-Djava.awt.headless=true -Xms1024m -Xmx${heap}m'
ExecStart=${TOMCAT_DIR}/bin/startup.sh
ExecStop=${TOMCAT_DIR}/bin/shutdown.sh
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
        sudo systemctl daemon-reload
        sudo systemctl enable tomcat >/dev/null 2>&1
    fi
    row ok "Tomcat" "${TOMCAT_DIR}, service enabled"
}

function setup_firewall() {
    local port
    if has firewall-cmd && systemctl is-active -q firewalld; then
        for port in "$IG_HTTPS_PORT" "$PAZ_HTTPS_PORT" "$PAP_PORT"; do
            sudo firewall-cmd -q --permanent --add-port="${port}/tcp"
        done
        sudo firewall-cmd -q --reload
        row ok "Firewall" "firewalld: opened ${IG_HTTPS_PORT}, ${PAZ_HTTPS_PORT} and ${PAP_PORT}"
    elif has ufw && sudo ufw status | grep -q 'Status: active'; then
        for port in "$IG_HTTPS_PORT" "$PAZ_HTTPS_PORT" "$PAP_PORT"; do sudo ufw allow "${port}/tcp" >/dev/null; done
        row ok "Firewall" "ufw: opened ${IG_HTTPS_PORT}, ${PAZ_HTTPS_PORT} and ${PAP_PORT}"
    else
        row skip "Firewall" "no active firewalld or ufw"
    fi
}

steps=(packages java user hosts tomcat firewall)
step="" yes=false
for arg in "$@"; do
    case "$arg" in
        -y|--yes)  yes=true ;;
        -h|--help) show_help "$0"; exit 0 ;;
        *) [[ " ${steps[*]} " == *" $arg "* ]] || die "Unknown step '$arg'. Choose from: ${steps[*]}"
           step=$arg ;;
    esac
done
has sudo || die "sudo is needed. Install it first, or run: su -c '<package manager> install sudo'"

if [[ "$INSTALL_USER" == root ]]; then die "Run this as a normal user with sudo rights, not as root: the platform runs as that user"; fi

if [[ -n "$step" ]]; then "setup_${step}"; exit 0; fi

if [[ "$yes" != true ]]; then
    echo "This prepares $(hostname 2>/dev/null || uname -n) for the Ping platform: ${steps[*]}."
    read -r -p "Continue? [y/N] " reply || reply=n
    [[ "$reply" =~ ^[Yy] ]] || { echo "Nothing changed."; exit 0; }
fi
setup_own_name
for step in "${steps[@]}"; do "setup_${step}"; done
success "Ready. Next: bin/validate-platform8.sh, then bin/install_platform8.sh"
