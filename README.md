# Ping Platform 8 Installer

Scripted, single-host installation of the self-managed Ping Identity Platform:

| Component | Version | Where it lands |
|---|---|---|
| PingDS (3 instances: `config`, `cts`, `idrepo`) | 8.0.2 | `/ping/ds/{config,cts,idrepo}/opendj` |
| PingAM (on Tomcat 10 / JDK 21) | 8.0.2 | `/opt/tomcat` + `/ping/am` (FBC) |
| PingIDM | 8.0.1 | `/ping/openidm` |
| PingGateway (IG, platform front door) | 2026.3.0 | `/ping/identity-gateway` |
| Platform UI (login / admin / enduser) | 8.0.1 | Tomcat webapps |
| PingAuthorize + Policy Editor (optional) | 11.x | `/ping/pingauthorize`, `/ping/pingauthorize-pap` |

All hostnames (`am.example.com`, `openidm.example.com`, `platform.example.com`, …),
ports, paths, and passwords are centralised in `platformconfig.env`.
The base install directory defaults to `/ping` (`BASE_INSTALL_DIR`).

## Prerequisites

- Linux host (developed on RHEL/CentOS 9) with `sudo`
- Product zips placed under `software/` (not tracked in git):

```
software/ds/DS-8.0.2.zip
software/am/AM-8.0.2.war        software/am/Amster-8.0.2.zip
software/idm/IDM-8.0.1.zip
software/ig/PingGateway-2026.3.0.zip
software/ui/PlatformUI-*.zip
software/paz/PingAuthorize-11.*.zip   (optional)
software/paz/PingAuthorize-PAP-11.*.zip + PingAuthorize.lic
```

## Install

```bash
# 1. Prep a fresh host: JDK 21, Tomcat 10, /etc/hosts entries
./bin/platform8-setup.sh

# 2. Run the installer (all phases by default)
./bin/install_platform8.sh
```

`install_platform8.sh` is a three-phase orchestrator:

1. **Phase 1 — Infrastructure**: DS instances (parallelised) → AM bootstrap via Amster → IDM/IG extract
2. **Phase 2 — Configuration**: AM realm/identity store/OAuth2 via REST → IDM → IG routes
3. **Phase 3 — Sample content**: journeys, sample routes, test users

Options: `--phase1|--phase2|--phase3`, `--force` (re-run completed phases),
`--with-paz`/`--no-paz` (or `INSTALL_PAZ=true|false`) to decide PingAuthorize up front.
Phase completion is tracked in `.install-state`; install logs go to `/var/log/platform8/`.

## Operate

```bash
./bin/platform8-control.sh {start|stop|restart|status|health|backup}
./bin/platform8-monitor.sh            # live dashboard (--once for a snapshot)
./bin/validate-platform8.sh           # config/environment/connectivity checks
./bin/platform8-troubleshoot.sh       # automated diagnostics with suggested fixes
./bin/platform8-logs.sh [ds|am|idm|ig|ui|tomcat]
./bin/platform8-quickstart.sh         # interactive menu over the above
```

Startup/shutdown order handled by `platform8-control.sh`:
`DS → Tomcat/AM → IDM → PAZ/PAP (optional) → PingGateway`.

## Access URLs

Everything fronts through PingGateway on `https://platform.example.com:9443`:

| | |
|---|---|
| AM console | `https://platform.example.com:9443/am/console` |
| IDM admin | `https://platform.example.com:9443/admin` |
| Platform admin UI | `https://platform.example.com:9443/platform/` |
| End user UI | `https://platform.example.com:9443/enduser/` |
| PAZ console (optional) | `https://paz.example.com:7443/console/login` |
| Policy Editor (optional) | `https://pap.example.com:8445` |

## Repo layout

- `bin/` — orchestrator + operator scripts (see above)
- `platformconfig.env` — central configuration (hosts, ports, paths, credentials)
- `ds/`, `am/`, `idm/`, `ig/`, `paz/`, `ui/` — per-component install/config scripts and config payloads
- `lib/` — shared `logging.sh` and `rest_helpers.sh`
- `noninteractive-install.properties` — AM non-interactive configurator properties
- `misc/` — one-off helpers (DS management, Java/Tomcat updates, test LDIFs)

> Passwords and secrets in `platformconfig.env` are development defaults —
> this repo targets lab/demo environments, not production.
