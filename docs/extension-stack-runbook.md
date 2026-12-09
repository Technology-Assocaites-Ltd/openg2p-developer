# Extension stack — how to run (whole and each piece)

Work from the developer repo:

```bash
cd openg2p-developer
```

Set `EXT` every time (short token or full slug):

| `EXT=` | Extension |
|---|---|
| `vsss` | Village Social Security Registry |
| `farmer` | Farmer Registry |
| `nsr` | National Social Registry |
| *your token* | any product with `.openg2p-extension.yaml` (see **Another extension** below) |

Examples below use `vsss`. Swap the token for another extension.

---

## Whole stack (all three pieces)

Starts registry (SR) → connector (API + worker + beat + Vite UI + sample ODK) → PBMS, then runs verify.

```bash
cd openg2p-developer
EXT=vsss make ext-up
```

When it finishes, open:

| Piece | URL |
|---|---|
| SR staff UI | http://127.0.0.1:3020 |
| SR partner API | http://127.0.0.1:8022/ping |
| Connector admin UI | http://127.0.0.1:5173 |
| Connector API health | http://127.0.0.1:8070/health |
| PBMS Odoo | http://127.0.0.1:8069 |
| Mock ODK | http://127.0.0.1:8071/health |

Re-check anytime (read-only, starts nothing):

```bash
EXT=vsss make ext-verify
```

Stop native PBMS / connector / ODK mock (SR Docker stack stays up):

```bash
make ext-down
```

---

## Each piece on its own

Order matters for first bring-up: **registry first**, then connector and/or PBMS.

### 1. Registry (SR) only

```bash
cd openg2p-developer
EXT=vsss make ext-registry-up
```

What you get: staff API, partner API, Celery, staff UI, master-data, infra as needed.

| Check | URL / expect |
|---|---|
| Staff UI | http://127.0.0.1:3020 |
| Staff API docs | http://127.0.0.1:8021/docs |
| Partner ping | http://127.0.0.1:8022/ping → 200 |

Already healthy → script is a no-op. Force rebuild:

```bash
FORCE_RECREATE=1 EXT=vsss make ext-registry-up
```

Schema migrate only (no full up):

```bash
EXT=vsss make vsss-registry-migrate
```

### 2. Connector only

Needs a reachable SR partner API (unless you override).

```bash
cd openg2p-developer
EXT=vsss make ext-connector-up
```

What you get: connector API + Celery worker + beat, Vite admin UI on :5173, mock ODK + sample pipeline (default).

| Check | URL / expect |
|---|---|
| Health | http://127.0.0.1:8070/health → 200 |
| Admin UI | http://127.0.0.1:5173/ → 200 (not `:8070/`) |
| OpenAPI | http://127.0.0.1:8070/docs |

Useful flags:

```bash
# API/worker/beat + UI, skip mock ODK and sample pipeline seed
WITH_ODK_SAMPLE=0 EXT=vsss make ext-connector-up

# API/worker/beat only (no Vite UI)
SKIP_CONNECTOR_UI=1 EXT=vsss make ext-connector-up

# SR is elsewhere / you know partner is reachable under another host
SKIP_SR_CHECK=1 EXT=vsss make ext-connector-up
```

ODK pieces alone (after connector API is up):

```bash
EXT=vsss make ext-odk-mock-up
EXT=vsss make ext-odk-pipeline
```

Stop only connector + ODK mock:

```bash
PIECES="connector odk" make ext-down
```

### 3. PBMS only

Needs a reachable SR partner API. Installs missing Odoo apps from the script defaults (`g2p_pbms`, registry addon, program access, theme, …) and starts Odoo + PBMS background workers with the SR adapter DSN.

```bash
cd openg2p-developer
EXT=vsss make ext-pbms-up
```

Point at a specific register mnemonic when wiring adapters:

```bash
PBMS_REGISTER=household EXT=vsss make ext-pbms-up
```

| Check | URL / expect |
|---|---|
| Odoo login | http://127.0.0.1:8069/web/login → 200 |
| PBMS staff API | http://127.0.0.1:8050 (when started) |

Stop PBMS native processes:

```bash
PIECES="pbms" make ext-down
```

---

## Typical sequences

### First time on a machine

```bash
cd openg2p-developer
EXT=vsss make ext-up
EXT=vsss make ext-verify
```

### Only SR + connector (no PBMS)

```bash
EXT=vsss make ext-registry-up
EXT=vsss make ext-connector-up
EXT=vsss make ext-verify
```

### Only SR + PBMS (no connector)

```bash
EXT=vsss make ext-registry-up
EXT=vsss make ext-pbms-up
EXT=vsss make ext-verify
```

### Refresh connector pipeline after SR is already up

```bash
EXT=vsss make ext-connector-up
# or, if API already running:
EXT=vsss make ext-odk-pipeline
```

### Restart one piece after a crash

```bash
PIECES="connector" make ext-down
EXT=vsss make ext-connector-up
```

```bash
PIECES="pbms" make ext-down
EXT=vsss make ext-pbms-up
```

---

## Command cheat sheet

| Command | What it does |
|---|---|
| `EXT=vsss make ext-up` | All three pieces + verify |
| `EXT=vsss make ext-registry-up` | SR only |
| `EXT=vsss make ext-connector-up` | Connector API/worker/beat + UI + sample ODK (default) |
| `EXT=vsss make ext-pbms-up` | PBMS Odoo + apps + adapter env |
| `EXT=vsss make ext-odk-mock-up` | Mock ODK Central only |
| `EXT=vsss make ext-odk-pipeline` | Create/refresh sample pipeline + poll once |
| `EXT=vsss make ext-verify` | Read-only health / data-flow check |
| `make ext-down` | Stop PBMS + connector + ODK mock |
| `PIECES="connector odk" make ext-down` | Stop a subset |
| `EXT=vsss make vsss-registry-migrate` | SR schema migrate only |

---

## Logs

```bash
tail -f generated/run/ext-connector-api.log
tail -f generated/run/ext-connector-ui.log
tail -f generated/run/pbms-odoo.log
```

Pids and launchers live next to the logs under `generated/run/`.

---

## Another extension (not VSSS)

Two cases.

### A. Built-in: Farmer or NSR

Same scripts. Change `EXT` only. Ports and DBs are different per variant.

```bash
cd openg2p-developer

# stop whatever you had running for another EXT (PBMS/connector/ODK)
make ext-down

EXT=farmer make ext-up
# or
EXT=nsr make ext-up
```

| `EXT=` | Staff UI (typical) | Partner ping | Notes |
|---|---|---|---|
| `farmer` | :3001 | farmer partner port from env/manifest | PBMS register default `farmer` |
| `nsr` | :3002 | :8012 | PBMS register default `household` |
| `vsss` | :3020 | :8022 | PBMS register default `household` |

Do **not** run two `ext-connector-up` / two `ext-pbms-up` on the same default ports at once without changing ports in the manifests. One connector UI (:5173) and one Odoo (:8069) at a time unless you reconfigure.

### B. Brand-new custom extension

1. Scaffold the product repo + manifest into the workspace:

```bash
cd openg2p-developer
make extension-package NAME=my-registry
# optional: REPO_URL=https://github.com/you/my-registry.git SETUP=1
```

That creates something like `openg2p-workspace/my-registry/` with
`.openg2p-extension.yaml` (token, ports, DBs, `pbms_register`, …).

2. Edit the manifest if you need different ports / register / country pack
   (values you omit fall back to script defaults):

```yaml
# example fields — your scaffold fills real ones
variant_token: myreg
registry_db: myreg_registry_db
staff_api_port: 8025
partner_api_port: 8026
ui_port: 3025
pbms_register: household
odk_form_id: myreg_registration_v1
connector_port: 8070
```

3. Implement the extension package (registers, metadata SQL, templates) — see
   [adding-a-register-or-field.md](adding-a-register-or-field.md) Part A.

4. One-time setup (if you did not pass `SETUP=1`):

```bash
NAME=my-registry make extension-setup
# or migrate/seed only:
NAME=my-registry make extension-migrate
NAME=my-registry make extension-seed
```

5. Run like VSSS, using the **token** (or slug):

```bash
EXT=myreg make ext-registry-up
EXT=myreg make ext-connector-up
EXT=myreg make ext-pbms-up
# or all:
EXT=myreg make ext-up
EXT=myreg make ext-verify
```

`scripts/lib/ext-stack.sh` resolves `EXT` from built-ins **or** any
`.openg2p-extension.yaml` under the workspace. Unknown `EXT` → bootstrap with
`make extension-package NAME=…`.

More detail: [extension-stack-setup.md](extension-stack-setup.md) → **A new
extension**.

---

## Related docs

- Product how-to (registers, `.j2`, PBMS lists): [adding-a-register-or-field.md](adding-a-register-or-field.md)
- Deeper setup / inbound traps / ports: [extension-stack-setup.md](extension-stack-setup.md)
