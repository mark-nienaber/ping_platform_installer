
# 🛠️ Ping Identity Platform 8 — Installation Guide

This guide documents how to install the **Ping Identity Platform 8** using the provided automated scripts.

Components installed:

- **Ping Directory Server (DS)**
- **Ping Access Management (AM)**
- **Ping Identity Management (IDM)**
- **Ping Identity Gateway (IG)**
- **Platform UI**

The full environment is orchestrated using `install_platform8.sh`, run from the project root directory.

---

## ✅ Step 1: Review Environment Configuration

The installation relies on settings defined in `platformconfig.env` located in the root directory.

> ❗ **This file must be reviewed and updated before proceeding.**

Ensure the following:
- Fully qualified hostnames and ports are correctly defined
- LDAP root suffixes, realm names, and passwords are appropriate for your environment
- Certificates, DS bind accounts, and paths reflect your intended layout

---

## 📂 Step 2: Review Preconfigured IDM Files

The `idm/` directory includes configuration files that will be injected during install:

- `repo.ds.json` — DS connection and repo setup
- `authentication.json`, `managed.json` — object model and auth flow definitions
- `servletfilter-cors.json` — CORS policies
- `ui-configuration.json`, `ui-themerealm.json` — branding and theming

> 🧩 Modify these to suit your directory structure, realm naming, and business logic.

---

## ⚙️ Step 3: Deploy and Validate `setenv.sh`

Tomcat’s environment configuration is managed using `setenv.sh`.

Steps:
1. Copy from `misc/setenv.sh` to `$TOMCAT_HOME/bin/setenv.sh`
2. Confirm and edit:
   ```bash
   -Djavax.net.ssl.trustStore=/home/fradmin/secure/security/keystores/truststore
   -Djavax.net.ssl.trustStorePassword=changeit
   -Djavax.net.ssl.trustStoreType=jks
   ```
3. Ensure this file is **executable** and **present before any AM deployment** to Tomcat.

---

## 📦 Step 4: Place Required Software Files

Manually place platform packages under `software/`:

| Product | Directory | Required Files |
|---------|-----------|----------------|
| DS      | `software/ds/` | `DS-8.0.0.zip` |
| AM      | `software/am/` | `AM-8.0.1.war`, extracted `Amster-8.0.1/` directory |
| IDM     | `software/idm/` | `IDM-8.0.0.zip` |
| IG      | `software/ig/` | Optional config files |
| UI      | `software/ui/` | Optional static files or UI zip |

> 📁 Installation will fail if software artifacts are missing or incorrectly located.

---

## 🧰 Step 5: Ensure Prerequisites Are Met

### 🖥️ Operating System

- **CentOS 9** or a compatible Linux distribution

### ☕ Java

- **Java 21** must be installed
  - Use `misc/updatejava21.sh` to install and configure
  - `java` and `javac` should be available in `PATH`

### 🐱 Tomcat

- **Apache Tomcat 10** is required
  - Use `misc/updatetomcat10.sh` to download and configure
  - Ensure `$TOMCAT_HOME` is defined correctly

### 📛 Hostname Resolution

Add all hostnames used in your `platformconfig.env` to your `/etc/hosts` file.  
For example:

```bash
127.0.0.1  am.example.com
127.0.0.1  openidm.example.com
127.0.0.1  idrepo1.example.com
127.0.0.1  amconfig1.example.com
127.0.0.1  cts1.example.com
127.0.0.1  platform.example.com


```

> ⚠️ Failing to configure `/etc/hosts` may result in certificate and hostname mismatch errors.

---

## 🚀 Step 6: Run the Platform Installer

From the root of the install project, execute:

```bash
chmod +x install_platform8.sh ds/ds8.sh am/am8.sh idm/idm8.sh ig/ig8.sh ui/platformui.sh
./install_platform8.sh
```

This orchestrates the following:

1. **Directory Server (DS)** setup: config, CTS, and IDRepo stores
2. **Access Management (AM)** deployment with Amster config
3. **Identity Management (IDM)** setup and repo linkage
4. **Identity Gateway (IG)** routing and protection
5. **Platform UI** (if configured)

---

## 🤖 Claude Code Skills

This project includes bundled Ping Identity product skills for Claude Code, located in `.claude/ping-skills/`. These give Claude deep context about each platform component when you ask questions or request code generation.

| Skill | Coverage |
|-------|----------|
| `pingam/` | Auth trees, OAuth2/OIDC, sessions, realms, secret stores, scripting, SAML2, MFA |
| `pingidm/` | Managed objects, sync, connectors, scripting, scheduler, REST API |
| `pingds/` | LDAP/HDAP, replication, configuration, schema, operations |
| `pinggateway/` | Routes, filters, authentication, security & secrets, operations |
| `pingauthorize/` | Policies, SCIM, PDP/PEP, gateway integration |
| `ping-platform/` | Platform architecture, Kubernetes deployment, operations |
| `pingone-aic/` | AIC tenants, ESVs, journeys, governance, applications |
| `ping-sdks/` | Android, iOS, and JavaScript SDK usage |

Claude will automatically use these skills when working in this project. No setup required.

---

## 📎 Summary

| Step | Action |
|------|--------|
| 1 | Review and complete `platformconfig.env` |
| 2 | Review IDM config files |
| 3 | Copy and verify `setenv.sh` in Tomcat |
| 4 | Place software under `software/` directories |
| 5 | Confirm Java 21, Tomcat 10, and CentOS 9 |
| 6 | Update `/etc/hosts` with service names |
| 7 | Run `install_platform8.sh` to deploy platform |

---
