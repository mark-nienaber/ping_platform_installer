# Ping Platform 8 installer

Bash scripts that install the self-managed Ping Identity Platform on a single Linux VM and wire the products together, with one command.

![Platform](https://img.shields.io/badge/Ping%20Platform-8-blue)
![PingDS](https://img.shields.io/badge/PingDS-8.1.3-green)
![PingAM](https://img.shields.io/badge/PingAM-8.1.2-green)
![PingIDM](https://img.shields.io/badge/PingIDM-8.1.3-green)
![PingGateway](https://img.shields.io/badge/PingGateway-2026.11.0-green)
![PingAuthorize](https://img.shields.io/badge/PingAuthorize-11.x%20(optional)-lightgrey)
![Shell](https://img.shields.io/badge/built%20with-bash-lightgrey)
![OS](https://img.shields.io/badge/target-RHEL%2FCentOS%209-red)

> This is for labs, demos and development. The credentials in `platformconfig.env` are well-known defaults, TLS uses self-signed certificates, and services run as a local user. Do not use it in production.

## Contents

- [What gets installed](#what-gets-installed)
- [Architecture](#architecture)
- [Quick start](#quick-start)
- [Install options](#install-options)
- [Operations scripts](#operations-scripts)
- [URLs and credentials](#urls-and-credentials)
- [Load balancer (optional)](#load-balancer-optional)
- [PingAuthorize (optional)](#pingauthorize-optional)
- [Ports and hostnames](#ports-and-hostnames)
- [Repository layout](#repository-layout)

## What gets installed

| Component | Version | Role | Location |
|-----------|---------|------|----------|
| PingDS (three instances) | 8.1.3 | `config` (AM config store), `cts` (session tokens), `idrepo` (identities) | `/ping/ds/{config,cts,idrepo}/opendj` |
| PingAM | 8.1.2 | Access management, file-based config, bootstrapped with Amster | Tomcat 10.1 (`/opt/tomcat`) and `/ping/am` |
| PingIDM | 8.1.3 | Identity management, with DS as its repository | `/ping/openidm` |
| PingGateway | 2026.11.0 | Entry point: TLS termination, routing, platform UI hosting | `/ping/identity-gateway` |
| Platform UI | 8.1.2 | Login, admin and end-user single-page apps | Tomcat webapps |
| PingAuthorize and Policy Editor (optional) | 11.x | Fine-grained authorization (PDP) and a GUI for writing policies | `/ping/pingauthorize`, `/ping/pingauthorize-pap` |

All settings live in `platformconfig.env`: hostnames, ports, paths, versions and credentials. The base install directory is `/ping` unless you change `BASE_INSTALL_DIR`.

## Architecture

```mermaid
graph TB
    B["🌐 Browser"] -->|"HTTPS :9443"| IG["PingGateway<br/>platform.example.com"]

    subgraph "Routed by PingGateway"
        IG -->|"/am"| AM["PingAM 8.1.2<br/>Tomcat :8081"]
        IG -->|"/openidm"| IDM["PingIDM 8.1.3<br/>:8080"]
        IG -->|"/platform /enduser /login"| UI["Platform UI"]
    end

    subgraph "PingDS 8.1.3"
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

`platform8-control.sh` starts and stops services in the right order:
`DS → Tomcat/AM → IDM → PAZ/PAP (optional) → PingGateway`

## Quick start

### 1. Prerequisites

You need a RHEL/CentOS 9 (or compatible) host with `sudo`. Download the product zips from [Ping Identity downloads](https://backstage.forgerock.com/downloads) and put them under `software/`, which git ignores:

```
software/
├── ds/DS-8.1.3.zip
├── am/AM-8.1.2.war
├── am/Amster-8.1.2.zip
├── idm/IDM-8.1.3.zip
├── ig/PingGateway-2026.11.0.zip
├── ui/PlatformUI-*.zip
└── paz/                              # optional
    ├── PingAuthorize-11.*.zip
    ├── PingAuthorize-PAP-11.*.zip
    └── PingAuthorize.lic
```

### 2. Prepare the host

```bash
./bin/platform8-setup.sh        # JDK 21, Tomcat 10, /etc/hosts entries
sudo dnf install java-25-openjdk-devel   # DS 8.1 needs Java 25 (IDM stays on 21)
```

### 3. Install

```bash
./bin/install_platform8.sh      # asks whether to include PingAuthorize
```

When it finishes, the installer prints a status summary with every URL.

## Install options

With no options, the installer sets up the whole platform.

```bash
./bin/install_platform8.sh              # install everything
./bin/install_platform8.sh --force      # wipe the current platform and reinstall
./bin/install_platform8.sh --lb=yes     # with the nginx load balancer (--lb=no removes it)
./bin/install_platform8.sh --with-paz   # with PingAuthorize (--no-paz skips the question)
```

You can combine them, for example `--force --lb=yes --no-paz`. On an installed platform, `--lb` and `--with-paz` change only that part and leave the rest alone. Running it with no options changes nothing and prints the status.

`--force` deletes all AM, DS and IDM data, including users.

### What it does

The installer works through three stages and records each one in `.install-state` when it finishes:

| Stage | Name | What happens |
|-------|------|--------------|
| 1 | Infrastructure | Stops stale services, removes the previous AM, installs the three DS instances, bootstraps AM with Amster, then installs IDM, IG and the optional load balancer |
| 2 | Configuration | Sets up the AM realm, identity store and OAuth2 clients over REST, configures IDM and the IG routes, deploys PAZ (if chosen) and the Platform UI, then checks the endpoints |
| 3 | Sample content | Creates AM journeys over REST, sample IG routes and test users |

Stage 3 creates the journeys `PlatformLogin`, `PlatformRegistration`, `PlatformResetPassword`, `PlatformUpdatePassword` and `Agent`, plus `PlatformForgottenUsername` when `INSTALL_SELF_SERVICE=true`.

If stage 2 or 3 fails, run the same command again without `--force` and it carries on from there. If stage 1 fails, start again with `--force`. Logs go to `/var/log/platform8/`.

## Operations scripts

These are all in `bin/`:

| Script | Purpose | Usage |
|--------|---------|-------|
| `platform8-control.sh` | Starts and stops services in dependency order | `{start\|stop\|restart\|restart-ig\|status\|health\|backup\|install-tomcat}` |
| `platform8-monitor.sh` | Live dashboard: component health, host metrics, recent errors | `[seconds]` `--once` `--interval N` `--no-logs` `--no-metrics` |
| `validate-platform8.sh` | Checks before and after install: env vars, software zips, JSON syntax, hostname resolution, Java version, connectivity | `[--verbose]` |
| `platform8-troubleshoot.sh` | Diagnoses common faults and performance problems, and suggests fixes | (no args) |
| `platform8-logs.sh` | Tails logs with color coding and highlighted errors | `[ds\|am\|idm\|ig\|ui\|tomcat]` |
| `platform8-quickstart.sh` | Menu with 22 shortcuts for install, services, backups, diagnostics, users and debugging | (interactive) |

### Common commands

```bash
./bin/platform8-control.sh status       # component status table + endpoint checks
./bin/platform8-control.sh restart      # full ordered restart
./bin/platform8-monitor.sh --once       # one-shot health snapshot (great for cron/CI)
./bin/platform8-logs.sh am              # tail AM logs with errors highlighted
./bin/platform8-control.sh backup       # config/data backup → /opt/platform8/backups/
```

## URLs and credentials

Everything goes through `https://platform.example.com:9443`. Its front page links to the end-user and admin sign-in.

| Service | URL |
|---------|-----|
| Platform admin UI | `https://platform.example.com:9443/platform/` |
| End-user UI | `https://platform.example.com:9443/enduser/` |
| AM console | `https://platform.example.com:9443/am/console` |
| PAZ console (optional) | `https://paz.example.com:7443/console/login` |
| Policy Editor (optional) | `https://pap.example.com:8445` |

The default lab accounts are set in `platformconfig.env`:

| Account | Username | Used for |
|---------|----------|----------|
| Platform, AM and IDM admin | `amadmin` | AM console, Platform UI, IDM |
| DS directory manager | `cn=Directory Manager` | All DS instances and PAZ |
| Policy Editor admin | `admin` | PAP UI |

## Load balancer (optional)

`--lb=yes` puts nginx in front of PingGateway. The public URL stays the same, so AM, IDM and the UIs need no change.

| Mode | Path |
|------|------|
| `--lb=no` (default for a new install) | client → PingGateway `:9443` → AM / IDM / UI |
| `--lb=yes` | client → nginx `:9443` → PingGateway `:9446` → AM / IDM / UI |

Switching restarts PingGateway, so expect a few seconds of downtime. If you leave `--lb` out, a re-run keeps the current mode.

While the load balancer is on, ports `9446`, `7080`, `8080`, `8081`, `8443`, `8553` and `7444` accept local connections only, so clients cannot bypass nginx. The rules are in nftables, loaded by `ping-lb-ports.service`. DS ports are not affected.

nginx uses PingGateway's certificate. To balance across several gateways, add servers to `lb/platform-lb.conf.template` and run `lb/lb8.sh up`. Client-certificate (mTLS) logins are not supported.

To check it, run `lb/lb8.sh status` or `lb/lb8.sh validate`. The front page also says whether you came in through the load balancer, based on the `X-Load-Balancer` header that nginx adds.

## PingAuthorize (optional)

You choose PingAuthorize when the install starts, with `--with-paz`, `--no-paz`, `INSTALL_PAZ` or the prompt. If you choose it, `paz/paz.sh`:

- installs the PDP server (`/ping/pingauthorize`, HTTPS `:7443`) and the Policy Editor (`/ping/pingauthorize-pap`, HTTPS `:8445`)
- sets up the Sideband API, with a shared secret and the `PDG-TOKEN` header, so IG can ask PAZ for authorization decisions
- applies the license from `software/paz/PingAuthorize.lic`

### Renewing the license

```bash
# PDP server — offline (server stopped):
/ping/pingauthorize/bin/dsconfig --offline --no-prompt set-license-prop \
    --set "governance-license-key</path/to/PingAuthorize-11.x-Development.lic"

# Policy Editor — replace the file, then restart:
cp /path/to/new.lic /ping/pingauthorize-pap/PingAuthorize.lic
```

A running server keeps going after its license expires, but it will not start again. Renew before the expiry date.

## Ports and hostnames

<details>
<summary>Full port map</summary>

| Component | Port | Protocol / Purpose |
|-----------|------|--------------------|
| DS cts | 1389 / **1636** / 14444 | LDAP / LDAPS / admin |
| DS idrepo | 2389 / **2636** / 24444 | LDAP / LDAPS / admin |
| DS config | 3389 / **3636** / 34444 | LDAP / LDAPS / admin |
| DS HTTP APIs | 18081/18443 · 28081/28443 · 38081/38443 | HTTP/HTTPS per instance |
| Tomcat (AM) | **8081** | HTTP, `/am` context |
| IDM | **8080** / 8553 / 7444 | HTTP / HTTPS / mutual-auth |
| PingGateway | 7080 / **9443** | HTTP / HTTPS (platform entry point); HTTPS moves to 9446 behind the load balancer |
| IG sample app | 4001 / 4443 | HTTP / HTTPS |
| Platform UI (dev) | 8082 / 8083 / 8888 | admin / login / enduser |
| PingAuthorize | **7443** / 7389 / 7636 | HTTPS console+API / LDAP / LDAPS |
| Policy Editor | **8445** / 8446 | HTTPS UI / admin |

</details>

<details>
<summary>Hostname map (all resolve to this host via <code>/etc/hosts</code>)</summary>

| Hostname | Used by |
|----------|---------|
| `platform.example.com` | PingGateway (main entry point) |
| `am.example.com` | PingAM / Tomcat |
| `openidm.example.com` | PingIDM |
| `login.example.com` / `admin.example.com` / `enduser.example.com` | Platform UIs |
| `amconfig1.example.com` / `cts1.example.com` / `idrepo1.example.com` | DS instances |
| `paz.example.com` / `pap.example.com` | PingAuthorize / Policy Editor |
| `app.example.com` | IG sample application |

</details>

## Repository layout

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
├── lb/                                # optional nginx load balancer (lb8.sh)
├── ui/                                # Platform UI deployment (platformui.sh)
├── lib/                               # shared logging.sh + rest_helpers.sh
├── misc/                              # one-off helpers: DS mgmt, Java/Tomcat updates, test LDIFs
└── software/                          # (git-ignored) product zips go here
```

The IG routes included are `01-am`, `02-idm`, `03-platform`, `04-enduser` and `05-login`.
