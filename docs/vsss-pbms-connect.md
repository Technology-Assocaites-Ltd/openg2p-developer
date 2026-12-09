# Connect local VSSS to PBMS and test it

This is for a machine where `make docker-vsss-up` and `make vsss-pbms-connector-up` have already finished, and the social registry is the Village Social Security System (VSSS).

PBMS does not read the registry through the connector on port 8070. That process sends data into the registry. PBMS reads the registry database directly. The script already points the PBMS workers at the database `vsss_registry_db`. What is still missing is the household connection string, a program whose Base Registry is Household, and one eligibility rule.

VSSS also has Individual and Village registers. PBMS, as installed by the script, can only read Household, Farmer, and Disability. Household is the one that matches VSSS. Use that for this test.

Ports below are the defaults in `.env.example`. If a check from the script printed a different port, use that port. The values live in `.env` in `openg2p-developer`.

| What | Default |
| --- | --- |
| VSSS staff UI | http://127.0.0.1:3020 |
| VSSS partner API | http://127.0.0.1:8022/ping |
| PBMS | http://127.0.0.1:8069 |
| PBMS staff API | http://127.0.0.1:8050/docs |

| Sign-in | User | Password |
| --- | --- | --- |
| VSSS staff UI | staff | staff |
| PBMS | admin | admin |

The PBMS master password is `admin`.

## 1. Confirm both sides are up

From `openg2p-developer`:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8022/ping
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8069/web/login
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8050/docs
```

Each line should print `200`. Partner and PBMS ports come from `VSSS_REGISTRY_PARTNER_API_PORT` and `PBMS_HTTP_PORT` in `.env`.

If the partner check is not 200, start the registry once with `make docker-vsss-up` and wait until the ping returns 200. Do not run `make docker-vsss-up` again after that. It resets the registry databases.

If PBMS is not 200, and the registry is already up:

```bash
make vsss-pbms-connector-up
```

If that command already succeeded once and only the connector on port 8070 failed, leave PBMS as it is. This test does not need port 8070.

## 2. Confirm VSSS has households

Use the Postgres host, port, and password from `.env` (`POSTGRES_HOST`, `POSTGRES_PORT`, `POSTGRES_PASSWORD`).

```bash
PGPASSWORD=postgres psql -h localhost -p 5433 -U postgres -d vsss_registry_db \
  -c "SELECT count(*) FROM g2p_register_households;"
```

Change `5433` if `.env` uses another `POSTGRES_PORT`.

A count above 0 means the sample households are loaded. If the count is 0, open the VSSS staff UI, sign in as `staff` / `staff`, and confirm households exist there before continuing. PBMS cannot return people who are not in this table.

## 3. Give PBMS the household connection

Open these two files:

- `generated/pbms/celery-workers.env`
- `generated/pbms/staff-portal-api.env`

Copy the host, port, user, and password from the lines that start with `BG_TASK_CELERY_WORKERS_DB_` and end with `_SR`. Add the same two lines to both files:

```bash
REGISTRY_ADAPTERS_HOUSEHOLD_CONNECTOR=db
REGISTRY_ADAPTERS_HOUSEHOLD_CONNECTION_STRING=postgresql://postgres:postgres@localhost:5433/vsss_registry_db
```

Use the real user, password, host, and port from those `_SR` lines. The database name stays `vsss_registry_db`.

Restart the PBMS workers. This does not reinstall Odoo and does not touch the registry.

```bash
make start-pbms-bg-tasks
```

Wait until it prints `PBMS background tasks started.`

## 4. Create the program

Open http://127.0.0.1:8069 and sign in as `admin` / `admin`.

The user must be in Program Super Administration. The `admin` user from the script install is.

1. Open **PBMS**, then **Programs**.
2. Click **Create Program**. Do not use the pencil on an existing row. The pencil opens the form with Base Registry locked.
3. Fill in:
   - Program Mnemonic: a short name, for example `VSSS-HH`
   - Description: any short text
   - Program Status: Active
   - Base Registry: Household
4. Open the **Eligibility Rules** tab.
5. Click **Add Eligibility Rule**.
6. Fill in:
   - Rule Mnemonic: `all-households`
   - Description: `Every household in VSSS`
   - Target Registry: Household
   - Set Operator: NONE
   - Domain: `[]`
7. Save the program.

`[]` is an empty filter. It selects every row in `g2p_register_households`. A domain is required. With no rule, the worker builds an empty list.

## 5. Build a list and read it back

1. Open **PBMS**, then **Enrolment Cycles**.
2. Click **Create New**.
3. Pick the program from step 4. Leave the cycle name as the suggested value if one is filled in. Save.
4. Open that cycle with **View**.
5. Click **Create New Enrolment List**.
6. Enter a short brief and click **Create**.

The list is built by the PBMS Celery worker. Refresh the cycle. **# of Beneficiaries** should become the same count as step 2, or close to it if some rows have no id.

When Eligibility Process Status is complete, click **View Beneficiary List**. The rows are households read from `vsss_registry_db`.

That is the PBMS to SR test. PBMS asked the VSSS household table for registrants and stored the result on the enrolment list.

## If the list stays empty

Look at the worker log:

```bash
tail -80 generated/run/pbms-celery-worker.log
```

| Log text | What to fix |
| --- | --- |
| `Register 'household' is not configured` | The two `REGISTRY_ADAPTERS_HOUSEHOLD_` lines are missing, or the workers were not restarted after they were added. |
| `connection refused` or `password authentication failed` | The connection string host, port, user, or password does not match `.env`. |
| `relation "g2p_register_households" does not exist` | The connection string database is not `vsss_registry_db`. |
| No error, and the count in step 2 was 0 | Load households in the VSSS staff UI first. |
| Eligibility Process Status stays pending | `make start-pbms-bg-tasks` again, then create a new enrolment list. |

## If the register is not Household

Individual and Village exist in VSSS. They do not exist in PBMS. Farmer and Disability exist in PBMS and do not match the VSSS tables. Pointing those at `vsss_registry_db` returns no VSSS people.

A new Base Registry value has to be added in `openg2p-workspace/pbms-connectors` before PBMS can list it. Use one lower-case name in all of these places:

1. `G2PRegistryType` in `extensions/registry-adapters/src/openg2p_bg_task_registry_adapters/models/enum.py`
2. `G2PRegistryType` and `G2PTargetModelMapping.MODEL_MAPPING` in `odoo/g2p_registry_type_addon/models/registry_type.py`
3. A SQLAlchemy model, a payload, `computations/<register>.py`, a summaries mixin, and the `(DB, DCI)` pair in `registers.py`. Copy `computations/farmer.py`.
4. An Odoo model under `odoo/g2p_registry_addon/models` with `_auto = False`, imported from `models/__init__.py` after `registry.py`. The `_name` must be the model name in `MODEL_MAPPING`.

Then set `REGISTRY_ADAPTERS_<NAME>_CONNECTOR=db` and `REGISTRY_ADAPTERS_<NAME>_CONNECTION_STRING` in the same two env files, using the upper-case name. Restart with `make start-pbms-bg-tasks`, restart PBMS Odoo, and upgrade `g2p_registry_type_addon` and `g2p_registry_addon`.

Create a new program with **Create Program** and set Base Registry to the new value. An existing program cannot be switched.
