# 🚀 Ping Platform 8 Installer

**Scripted, repeatable, single-host installation of the self-managed Ping Identity Platform — from bare Linux VM to a fully integrated IAM stack in one command.**

![Platform](https://img.shields.io/badge/Ping%20Platform-8-blue)
![PingDS](https://img.shields.io/badge/PingDS-8.0.2-green)
![PingAM](https://img.shields.io/badge/PingAM-8.0.2-green)
![PingIDM](https://img.shields.io/badge/PingIDM-8.0.1-green)
![PingGateway](https://img.shields.io/badge/PingGateway-2026.3.0-green)
![PingAuthorize](https://img.shields.io/badge/PingAuthorize-11.x%20(optional)-lightgrey)
![Shell](https://img.shields.io/badge/built%20with-bash-lightgrey)
![OS](https://img.shields.io/badge/target-RHEL%2FCentOS%209-red)

---

## 📑 Table of Contents

- [What Gets Installed](#-what-gets-installed)
- [Architecture](#-architecture)
- [Quick Start](#-quick-start)
- [Installation Phases](#-installation-phases)
- [Operations Toolkit](#-operations-toolkit)
- [Access URLs & Credentials](#-access-urls--credentials)
- [PingAuthorize (Optional)](#-pingauthorize-optional)
- [Reference: Ports & Hostnames](#-reference-ports--hostnames)
- [Repository Layout](#-repository-layout)
- [Disclaimer](#%EF%B8%8F-disclaimer)

---

## 📦 What Gets Installed

| Component | Version | Role | Install Location |
|-----------|---------|------|------------------|
| **PingDS** ×3 | 8.0.2 | `config` (AM config store), `cts` (session tokens), `idrepo` (identities) | `/ping/ds/{config,cts,idrepo}/opendj` |
| **PingAM** | 8.0.2 | Access management — file-based config, bootstrapped via Amster | Tomcat 10.1 (`/opt/tomcat`) + `/ping/am` |
| **PingIDM** | 8.0.1 | Identity management — DS-backed repo, platform integration | `/ping/openidm` |
| **PingGateway** | 2026.3.0 | Front door — TLS termination, routing, platform UI hosting | `/ping/identity-gateway` |
| **Platform UI** | 8.0.1 | Login / Admin / End-User single-page apps | Tomcat webapps |
| **PingAuthorize** + **Policy Editor** | 11.x | Fine-grained authorization (PDP) + policy authoring GUI — *opt-in* | `/ping/pingauthorize`, `/ping/pingauthorize-pap` |

Everything is driven from **`platformconfig.env`** — a single central file holding all hostnames, ports, paths, versions, and credentials. Base install directory defaults to **`/ping`** (`BASE_INSTALL_DIR`).

---

## 🏗 Architecture

```mermaid
graph TB
    B["🌐 Browser"] -->|"HTTPS :9443"| IG["PingGateway<br/>platform.example.com"]

    subgraph "Routed by PingGateway"
        IG -->|"/am"| AM["PingAM 8.0.2<br/>Tomcat :8081"]
        IG -->|"/openidm, /admin"| IDM["PingIDM 8.0.1<br/>:8080"]
        IG -->|"/platform /enduser /login"| UI["Platform UI"]
    end

    subgraph "PingDS 8.0.2"
        CFG[("config<br/>LDAPS :3636")]
        CTS[("cts<br/>LDAPS :1636")]
        REPO[("idrepo<br/>LDAPS :2636")]
    end

    AM --> CFG
    AM --> CTS
    AM --> REPO
    IDM --> REPO

    subgraph "Optional — Authorization"
        PAZ["PingAuthorize PDP<br/>HTTPS :7443"]
        PAP["Policy Editor<br/>HTTPS :8445"]
        PAP -.->|"policies"| PAZ
    end

    IG -.->|"Sideband API"| PAZ
```

**Startup / shutdown order** (handled automatically by `platform8-control.sh`):
`DS → Tomcat/AM → IDM → PAZ/PAP (optional) → PingGateway`

---

## ⚡ Quick Start

### 1️⃣ Prerequisites

- RHEL/CentOS 9 (or compatible) host with `sudo`
- Product zips from [Ping Identity downloads](https://backstage.forgerock.com/downloads) placed under `software/` (git-ignored):

```
software/
├── ds/DS-8.0.2.zip
├── am/AM-8.0.2.war
├── am/Amster-8.0.2.zip
├── idm/IDM-8.0.1.zip
├── ig/PingGateway-2026.3.0.zip
├── ui/PlatformUI-*.zip
└── paz/                              # optional
    ├── PingAuthorize-11.*.zip
    ├── PingAuthorize-PAP-11.*.zip
    └── PingAuthorize.lic
```

### 2️⃣ Prepare the host

```bash
./bin/platform8-setup.sh        # JDK 21, Tomcat 10, /etc/hosts entries
```

### 3️⃣ Install

```bash
./bin/install_platform8.sh      # all three phases, prompts for PAZ
```

☕ Grab a coffee — DS instances install in parallel, and the installer prints a full status summary with every URL when it finishes.

---

## 🧩 Installation Phases

`install_platform8.sh` is a **three-phase orchestrator** with resumable state:

| Phase | Name | What happens |
|-------|------|--------------|
| **1** | 🏗 Infrastructure | Stop stale services → clean previous AM → install 3× DS (parallelised) → bootstrap AM via Amster → extract IDM + IG |
| **2** | ⚙️ Configuration | AM realm, identity store & OAuth2 clients via REST → IDM config → IG routes → deploy PAZ (if opted in) → deploy Platform UI → validate endpoints |
| **3** | 🎁 Sample Content | AM journeys via REST → sample IG routes → test users |

**Journeys created in Phase 3:** `PlatformLogin`, `PlatformRegistration`, `PlatformResetPassword`, `PlatformUpdatePassword`, `Agent` (+ `PlatformForgottenUsername` when `INSTALL_SELF_SERVICE=true`). All idempotent — recreated on each run.

### Flags

```bash
./bin/install_platform8.sh --all              # default: everything
./bin/install_platform8.sh --phase2           # single phase
./bin/install_platform8.sh --force            # re-run completed phases
./bin/install_platform8.sh --with-paz         # include PingAuthorize (or INSTALL_PAZ=true)
./bin/install_platform8.sh --no-paz           # skip PingAuthorize (or INSTALL_PAZ=false)
```

Phase completion is tracked in **`.install-state`** — re-runs skip finished phases unless `--force` is given. Install logs land in **`/var/log/platform8/`**.

---

## 🛠 Operations Toolkit

All operator tooling lives in `bin/`:

| Script | Purpose | Usage |
|--------|---------|-------|
| 🎛 `platform8-control.sh` | Service lifecycle in correct dependency order | `{start\|stop\|restart\|status\|health\|backup\|install-tomcat}` |
| 📊 `platform8-monitor.sh` | Live dashboard: component health, host metrics, recent errors | `[seconds]` `--once` `--interval N` `--no-logs` `--no-metrics` |
| ✅ `validate-platform8.sh` | Pre-flight & post-install checks: env vars, software zips, JSON syntax, hostname resolution, Java version, connectivity | `[--verbose]` |
| 🔧 `platform8-troubleshoot.sh` | Automated diagnostics for common issues & performance, with suggested fixes | *(no args)* |
| 📜 `platform8-logs.sh` | Colour-coded log tailing with error highlighting | `[ds\|am\|idm\|ig\|ui\|tomcat]` |
| 🧭 `platform8-quickstart.sh` | Interactive menu: install, service management, backups, diagnostics, user management, debug tooling — 22 shortcuts | *(interactive)* |

### Everyday examples

```bash
./bin/platform8-control.sh status       # component status table + endpoint checks
./bin/platform8-control.sh restart      # full ordered restart
./bin/platform8-monitor.sh --once       # one-shot health snapshot (great for cron/CI)
./bin/platform8-logs.sh am              # tail AM logs with errors highlighted
./bin/platform8-control.sh backup       # config/data backup → /opt/platform8/backups/
```

---

## 🔗 Access URLs & Credentials

Everything fronts through PingGateway at **`https://platform.example.com:9443`**:

| Service | URL |
|---------|-----|
| 🖥 Platform Admin UI | `https://platform.example.com:9443/platform/` |
| 👤 End-User UI | `https://platform.example.com:9443/enduser/` |
| 🔐 AM Console | `https://platform.example.com:9443/am/console` |
| ⚙️ IDM Admin | `https://platform.example.com:9443/admin` |
| 🛡 PAZ Console *(optional)* | `https://paz.example.com:7443/console/login` |
| 📝 Policy Editor *(optional)* | `https://pap.example.com:8445` |

**Default lab credentials** (all set in `platformconfig.env`):

| Account | Username | Where |
|---------|----------|-------|
| Platform / AM / IDM admin | `amadmin` | AM console, Platform UI, IDM |
| DS directory manager | `cn=Directory Manager` | All DS instances + PAZ |
| Policy Editor admin | `admin` | PAP UI |

---

## 🛡 PingAuthorize (Optional)

PingAuthorize is an **opt-in decision made at install start** (`--with-paz` / `--no-paz` / `INSTALL_PAZ` / interactive prompt). When enabled, `paz/paz.sh`:

- Installs the **PDP server** (`/ping/pingauthorize`, HTTPS `:7443`) and **Policy Editor** (`/ping/pingauthorize-pap`, HTTPS `:8445`)
- Configures the **Sideband API** for native PingGateway integration (shared secret + `PDG-TOKEN` header) so IG can delegate authorization decisions to PAZ
- Applies the license from `software/paz/PingAuthorize.lic`

### 🔑 Renewing the license

```bash
# PDP server — offline (server stopped):
/ping/pingauthorize/bin/dsconfig --offline --no-prompt set-license-prop \
    --set "governance-license-key</path/to/PingAuthorize-11.x-Development.lic"

# Policy Editor — replace the file, then restart:
cp /path/to/new.lic /ping/pingauthorize-pap/PingAuthorize.lic
```

> ⚠️ An **expired license doesn't stop a running server**, but it will **block the next start/restart**. Renew before expiry.

---

## 📚 Reference: Ports & Hostnames

<details>
<summary><b>🔌 Full port map</b> (click to expand)</summary>

| Component | Port | Protocol / Purpose |
|-----------|------|--------------------|
| DS cts | 1389 / **1636** / 14444 | LDAP / LDAPS / admin |
| DS idrepo | 2389 / **2636** / 24444 | LDAP / LDAPS / admin |
| DS config | 3389 / **3636** / 34444 | LDAP / LDAPS / admin |
| DS HTTP APIs | 18081/18443 · 28081/28443 · 38081/38443 | HTTP/HTTPS per instance |
| Tomcat (AM) | **8081** | HTTP — `/am` context |
| IDM | **8080** / 8553 / 7444 | HTTP / HTTPS / mutual-auth |
| PingGateway | 7080 / **9443** | HTTP / HTTPS (platform entry point) |
| IG sample app | 4001 / 4443 | HTTP / HTTPS |
| Platform UI (dev) | 8082 / 8083 / 8888 | admin / login / enduser |
| PingAuthorize | **7443** / 7389 / 7636 | HTTPS console+API / LDAP / LDAPS |
| Policy Editor | **8445** / 8446 | HTTPS UI / admin |

</details>

<details>
<summary><b>🌐 Hostname map</b> (click to expand — all resolve to this host via <code>/etc/hosts</code>)</summary>

| Hostname | Used by |
|----------|---------|
| `platform.example.com` | PingGateway — main entry point |
| `am.example.com` | PingAM / Tomcat |
| `openidm.example.com` | PingIDM |
| `login.example.com` / `admin.example.com` / `enduser.example.com` | Platform UIs |
| `amconfig1.example.com` / `cts1.example.com` / `idrepo1.example.com` | DS instances |
| `paz.example.com` / `pap.example.com` | PingAuthorize / Policy Editor |
| `app.example.com` | IG sample application |

</details>

---

## 📁 Repository Layout

```
ping_platform_installer/
├── platformconfig.env                 # ⭐ central config: hosts, ports, paths, credentials
├── noninteractive-install.properties  # AM non-interactive configurator properties
├── bin/                               # orchestrator + operator scripts (see toolkit above)
├── ds/                                # DS install (ds8.sh) + hardening helpers
├── am/                                # AM install, FBC setup, REST config, journeys
├── idm/                               # IDM install (idm8.sh) + JSON config payloads
├── ig/                                # IG install (ig8.sh), routes/, sample app, logback
├── paz/                               # PingAuthorize + Policy Editor installer (paz.sh)
├── ui/                                # Platform UI deployment (platformui.sh)
├── lib/                               # shared logging.sh + rest_helpers.sh
├── misc/                              # one-off helpers: DS mgmt, Java/Tomcat updates, test LDIFs
└── software/                          # (git-ignored) product zips go here
```

**IG routes shipped:** `01-am` · `02-idm` · `03-platform` · `04-enduser` · `05-login`

---

## ⚠️ Disclaimer

This project targets **lab, demo, and development environments**. Credentials in `platformconfig.env` are well-known defaults, TLS uses self-signed certificates, and services run as a local user — **do not point it at production**.
