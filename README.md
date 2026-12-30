# Ping Platform 8 installer

Scripts that install the self-managed Ping Identity Platform on one Linux machine and connect the products to each other. You supply the product zips; two commands prepare the machine and install everything.

![Platform](https://img.shields.io/badge/Ping%20Platform-8-blue)
![PingAuthorize](https://img.shields.io/badge/PingAuthorize-optional-lightgrey)
![Shell](https://img.shields.io/badge/built%20with-bash-lightgrey)
![OS](https://img.shields.io/badge/runs%20on-Linux-red)

> This is for labs, demos and development. The credentials in `platformconfig.env` are well-known defaults, TLS uses self-signed certificates, and services run as a local user. Do not use it in production.

![The front page, with End user access and Admin access](images/landing.png)

## Contents

- [What gets installed](#what-gets-installed)
- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Install options](#install-options)
- [Operations scripts](#operations-scripts)
- [URLs and credentials](#urls-and-credentials)
- [Load balancer](#load-balancer)
- [PingAuthorize (optional)](#pingauthorize-optional)
- [Ports and hostnames](#ports-and-hostnames)
- [Repository layout](#repository-layout)

## What gets installed

| Component | Role | Location |
|-----------|------|----------|
| PingDS (three instances) | `config` (AM config store), `cts` (session tokens), `idrepo` (identities) | `/ping/ds/{config,cts,idrepo}/opendj` |
| PingAM | Access management, with its configuration in DS, bootstrapped with Amster | Tomcat 10.1 (`/opt/tomcat`) and `/ping/openam` |
| PingIDM | Identity management, with DS as its repository | `/ping/openidm` |
| PingGateway | Entry point: TLS termination, routing, platform UI hosting | `/ping/identity-gateway` |
| Platform UI | Login, admin and end-user single-page apps | Tomcat webapps |
| nginx | Load balancer in front of PingGateway, on by default | `/etc/nginx` |
| PingAuthorize and Policy Editor (optional) | Fine-grained authorization (PDP) and a GUI for writing policies | `/ping/pingauthorize`, `/ping/pingauthorize-pap` |

Use the latest release of each Ping product. The scripts install whichever version is in `software/`, and the newest one if there are several.

All settings live in `platformconfig.env`: hostnames, ports, paths, versions and credentials. The base install directory is `/ping` unless you change `BASE_INSTALL_DIR`.

## Architecture

```mermaid
graph TB
    B["Browser"] -->|"HTTPS :9443"| LB["Load balancer<br/>nginx, platform.example.com:9443"]
    LB -->|"HTTPS :9446"| IG["PingGateway"]
    B -.->|"HTTPS :9443, only with --lb=no"| IG

    subgraph "Routed by PingGateway"
        IG -->|"/am"| AM["PingAM<br/>Tomcat :8081"]
        IG -->|"/openidm"| IDM["PingIDM<br/>:8080"]
        IG -->|"/platform-ui /enduser-ui"| UI["Platform UI<br/>same Tomcat as AM"]
    end

    subgraph "PingDS"
        CFG[("config<br/>LDAPS :3636")]
        CTS[("cts<br/>LDAPS :1636")]
        REPO[("idrepo<br/>LDAPS :2636")]
    end

    AM --> CFG
    AM --> CTS
    AM --> REPO
    IDM --> REPO
    IDM -->|"checks access tokens"| AM
    AM -->|"self-service journeys"| IDM

    subgraph "Authorization (only with --with-paz)"
        PAZ["PingAuthorize PDP<br/>HTTPS :7443"]
        PAP["Policy Editor<br/>HTTPS :8445"]
        PAZ -.->|"asks for each decision"| PAP
    end

    IG -.->|"Sideband API"| PAZ
```

Every request enters on port 9443. nginx takes that port and passes traffic to PingGateway on 9446. With `--lb=no` there is no nginx and PingGateway listens on 9443 itself. The public address is the same in both cases.

AM and IDM share the users in `idrepo`: IDM creates and changes them, and AM signs them in. IDM accepts the access tokens that AM issues, and checks each one with AM.

PingAuthorize is separate from the rest. PingGateway only asks it for a decision on routes that use it, such as the examples in `ig/Samples/`.

`platform8-control.sh` starts the services in this order, and stops them in reverse:
`DS → Tomcat/AM → IDM → PAZ/PAP (optional) → PingGateway → load balancer`

## Prerequisites

### The machine

| You need | Details |
|----------|---------|
| Linux with systemd | Installed from empty on CentOS Stream 9 and Ubuntu 24.04. An earlier `platform8-setup.sh` also ran on Debian, Rocky, Fedora, Amazon Linux and openSUSE, without the full install |
| Memory | 8 GB |
| Free disk | 10 GB |
| A normal user with `sudo` | The platform runs as this user. Do not use root |
| Internet access | To download packages and Tomcat |
| Ports | 9443 open to your browser, plus 7443 and 8445 for PingAuthorize |

`platform8-setup.sh` installs the rest: Java 21 for IDM, Java 25 for the other products, Tomcat 10.1 and the command line tools. It also adds the hostnames to `/etc/hosts`. If a firewall is running, it opens ports 9443, 7443 and 8445 and leaves the rest closed. You can run it again at any time; it only changes what is missing.

The platform runs as whoever runs the scripts. To use another user, set `INSTALL_USER` in `platformconfig.env`. Setup creates that user if needed, and it must be able to read the project directory.

### The software

Download these from [Ping Identity downloads](https://backstage.forgerock.com/downloads), which needs an account, and put them under `software/`. Git ignores that directory.

```
software/
├── ds/DS-<version>.zip
├── am/AM-<version>.war
├── am/Amster-<version>.zip
├── idm/IDM-<version>.zip
├── ig/PingGateway-<version>.zip
├── ui/PlatformUI-<version>.zip
└── paz/                              # only for PingAuthorize
    ├── PingAuthorize-<version>.zip
    ├── PingAuthorize-PAP-<version>.zip
    └── <any name>.lic
```

If there are several PingAuthorize licenses, the installer uses the one that is valid longest. It stops before changing anything if that one has expired.

## Quick start

Run these from the project directory, as the user who will own the platform:

```bash
git clone https://github.com/mark-nienaber/ping_platform_installer.git
cd ping_platform_installer
# copy the product zips into software/ first

./bin/platform8-setup.sh        # prepare the machine
./bin/validate-platform8.sh     # check that nothing is missing
./bin/install_platform8.sh      # install
```

![Output of validate-platform8.sh](images/validate.png)

The installer runs the same checks first and stops before changing anything if one fails.

### Open it in your browser

The hostnames only exist in `/etc/hosts` on the server. If your browser is on another computer, add the server's address to the hosts file there:

```
192.0.2.10  platform.example.com
```

Then open `https://platform.example.com:9443`. The browser warns about the certificate because it is self-signed. To avoid the warning, import `/ping/ig_security/ca-cert.pem` as a trusted authority.

![The admin console](images/admin.png)

![The end-user dashboard](images/enduser.png)

## Install options

With no options, the installer sets up the whole platform:

| Component | Default | To change it |
|-----------|---------|--------------|
| Load balancer (nginx) | On | `--lb=no` |
| PingAuthorize | Off | `--with-paz` |

```bash
./bin/install_platform8.sh              # install everything
./bin/install_platform8.sh --force      # wipe the current platform and reinstall
./bin/install_platform8.sh --lb=no      # without the nginx load balancer (--lb=yes adds it)
./bin/install_platform8.sh --with-paz   # with PingAuthorize
```

You can combine them, for example `--force --lb=no --with-paz`. On an installed platform, `--lb` and `--with-paz` change only that part and leave the rest alone. Running it with no options changes nothing and prints the status.

`--force` deletes all AM, DS and IDM data, including users.

### What it does

The installer works through three stages and records each one in `.install-state` when it finishes:

| Stage | Name | What happens |
|-------|------|--------------|
| 1 | Infrastructure | Stops stale services, removes the previous AM, installs the three DS instances, bootstraps AM with Amster, then installs IDM, IG and the load balancer |
| 2 | Configuration | Sets up the AM realm, identity store and OAuth2 clients over REST, configures IDM and the IG routes, deploys PAZ (if chosen) and the Platform UI, then checks the endpoints |
| 3 | Sample content | Creates AM journeys over REST, sample IG routes and test users |

Stage 3 creates the journeys `PlatformLogin`, `PlatformRegistration`, `PlatformResetPassword`, `PlatformUpdatePassword` and `Agent`, plus `PlatformForgottenUsername` when `INSTALL_SELF_SERVICE=true`.

If stage 2 or 3 fails, run the same command again without `--force` and it carries on from there. If stage 1 fails, start again with `--force`. Logs go to `/var/log/platform8/`.

## Operations scripts

These are all in `bin/`, and each one has `--help`:

| Script | Purpose |
|--------|---------|
| `platform8-setup.sh` | Prepares the host before the install |
| `validate-platform8.sh` | Checks that the host is ready for the install |
| `platform8-control.sh` | Starts, stops, restarts and backs up the platform, or one part of it |
| `platform8-monitor.sh` | Live dashboard |
| `platform8-logs.sh` | Every product's log as one timeline |
| `platform8-troubleshoot.sh` | Finds what is wrong, why, and how to fix it |

### Starting and stopping

```bash
./bin/platform8-control.sh start             # everything, in the right order
./bin/platform8-control.sh restart idm       # one component
./bin/platform8-control.sh status
./bin/platform8-control.sh backup            # to /opt/platform8/backups
```

Run `start` after a reboot, because only Tomcat (AM) starts by itself. A backup is made while the platform runs. It holds the DS data and the configuration of every product, including passwords and keys, so keep it somewhere safe. There is no restore command.

### Monitoring

![The live dashboard](images/monitor.png)

```bash
./bin/platform8-monitor.sh                   # live dashboard
./bin/platform8-monitor.sh --once            # one snapshot; exit code 1 if something is down
./bin/platform8-monitor.sh --json            # the same, for scripts
```

The dashboard shows health, response time, CPU and memory for each component, along with requests, sign-ins and problems. Choose a component with the arrow keys, then press `l` for its logs or `r` to restart it. Press `t` to troubleshoot.

### Reading the logs

![Recent sign-ins, and requests to AM and IDM with status and time](images/logs.png)

```bash
./bin/platform8-logs.sh                      # follow everything
./bin/platform8-logs.sh am idm --since 10m
./bin/platform8-logs.sh --errors             # errors, grouped and explained
./bin/platform8-logs.sh --logins             # who signed in, and where refused sign-ins stopped
./bin/platform8-logs.sh --requests           # requests to AM and IDM, with status and time
./bin/platform8-logs.sh --trace ID           # one request through AM, IDM and DS
```

`--errors` prints the trace ID to use with `--trace`. Errors that are known to be harmless are hidden unless you add `--all`.

### Troubleshooting

![Troubleshoot finds a stopped DS store and names the fix](images/troubleshoot.png)

```bash
./bin/platform8-troubleshoot.sh              # changes nothing
./bin/platform8-troubleshoot.sh --fix        # offers to apply the safe fixes
./bin/platform8-troubleshoot.sh --report platform.txt
```

It checks the host and every product, then signs in to the admin console the way a user would. If one product is down because of another, it points to the one to fix first.

## URLs and credentials

Everything goes through `https://platform.example.com:9443`. Its front page links to the end-user and admin sign-in.

| Service | URL |
|---------|-----|
| Platform admin UI | `https://platform.example.com:9443/platform-ui/` |
| End-user UI | `https://platform.example.com:9443/enduser-ui/` |
| AM console | `https://platform.example.com:9443/am/console` |
| PAZ console (optional) | `https://paz.example.com:7443/console/` |
| Policy Editor (optional) | `https://pap.example.com:8445` |

The default lab accounts are set in `platformconfig.env`:

| Account | Username | Used for |
|---------|----------|----------|
| Platform, AM and IDM admin | `amadmin` | AM console, Platform UI, IDM |
| DS directory manager | `cn=Directory Manager` | All DS instances and PAZ |
| Policy Editor admin | `admin` | PAP UI |
| Test users | `testuser1` to `testuser5` | End-user UI |

The passwords are in the same file; the test users' password is in the comment above `TEST_USER_COUNT`.

Keep `DEFAULT_PASSWORD` as it is for now. The gateway agent's secret is fixed in `ig/env.sh`, so changing the password alone breaks the gateway routes that use that agent.

IDM does not accept calls from browser pages on other websites. If your own app calls IDM from the browser, add its address to `allowedOrigins` in `/ping/openidm/conf/servletfilter-cors.json`.

### Deployment ID

Each install generates its own DS deployment ID and saves it on the server in `/ping/.deployment-id`. To see it, run this as the user who installed the platform:

```bash
cat /ping/.deployment-id
```

You need it, together with `DS_ADMIN_PASSWORD`, to add another DS server, renew certificates or restore DS on another machine. The two can also recreate the platform's certificate authority, so do not share or commit the ID.

Keep a copy somewhere safe, because it cannot be recovered if you lose it. `platform8-control.sh backup` includes it. `--force` replaces it with a new one, so save the old ID first if you still need backups from before.

A platform installed before this change keeps its old ID, and has no such file, until you reinstall it with `--force`.

## Load balancer

New installs put nginx in front of PingGateway. Use `--lb=no` to leave it out. The public URL stays the same, so AM, IDM and the UIs need no change.

| Mode | Path |
|------|------|
| `--lb=no` | client → PingGateway `:9443` → AM / IDM / UI |
| `--lb=yes` (default for a new install) | client → nginx `:9443` → PingGateway `:9446` → AM / IDM / UI |

Switching restarts PingGateway, so expect a few seconds of downtime. On an installed platform, running without `--lb` keeps the current mode. `--force` without `--lb` turns it on.

While the load balancer is on, ports `9446`, `7080`, `8080`, `8081`, `8443`, `8553` and `7444` accept local connections only, so clients cannot bypass nginx. The rules are in nftables, loaded by `ping-lb-ports.service`. DS ports are not affected.

nginx uses PingGateway's certificate. To balance across several gateways, add servers to `lb/platform-lb.conf.template` and run `lb/lb8.sh up`. Client-certificate (mTLS) logins are not supported.

To check it, run `lb/lb8.sh status` or `lb/lb8.sh validate`. The front page also says whether you came in through the load balancer, based on the `X-Load-Balancer` header that nginx adds.

## PingAuthorize (optional)

PingAuthorize is left out unless you install with `--with-paz`. That runs `paz/paz.sh`, which:

- installs the PDP server (`/ping/pingauthorize`, HTTPS `:7443`) and the Policy Editor (`/ping/pingauthorize-pap`, HTTPS `:8445`)
- sets up the Sideband API, with a shared secret and the `PDG-TOKEN` header, so IG can ask PAZ for authorization decisions
- applies the license from `software/paz/`

To add PingAuthorize later, or to wipe and reinstall only that part, run `./paz/paz.sh`. The Policy Editor starts empty, and PingAuthorize answers with an error until it has policies. Sign in to the Policy Editor and import a snapshot as a branch named `Default Policies`. You can start with `/ping/pingauthorize-pap/resource/policies/defaultPolicies.SNAPSHOT`.

### Renewing the license

```bash
# PDP server, while it is stopped:
/ping/pingauthorize/bin/dsconfig --offline --no-prompt set-license-prop \
    --set "governance-license-key</path/to/PingAuthorize.lic"

# Policy Editor: replace the file, then restart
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
├── platformconfig.env                 # central config: hosts, ports, paths, credentials
├── bin/                               # installer and operations scripts
├── ds/                                # DS install (ds8.sh) and disk space thresholds
├── am/                                # AM install, REST config, journeys
├── idm/                               # IDM install (idm8.sh) and its settings (configure.py)
├── ig/                                # IG install (ig8.sh), routes/, and example routes in Samples/
├── paz/                               # PingAuthorize + Policy Editor installer (paz.sh)
├── lb/                                # nginx load balancer (lb8.sh)
├── ui/                                # Platform UI deployment (platformui.sh)
├── images/                            # screenshots for this README
├── lib/                               # shared by the scripts; lib/ops has the monitor, logs and troubleshoot tools
└── software/                          # (git-ignored) product zips go here
```

The IG routes included are `01-am`, `02-idm`, `03-platform`, `04-enduser` and `05-login`.
