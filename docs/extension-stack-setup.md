# Running an extension's full stack locally

Step-by-step for the **whole stack** and for **each piece** (flags, URLs,
stop/restart): [extension-stack-runbook.md](extension-stack-runbook.md).

One extension, three pieces, each startable on its own:

| Piece | What it is | Command |
|---|---|---|
| **Registry (SR)** | staff API, partner API, Celery worker/beat, staff UI, master-data API, Postgres/Redis/MinIO/Keycloak | `EXT=vsss make ext-registry-up` |
| **PBMS** | Odoo 17 with the Gen2 PBMS apps (`g2p_pbms`, registry addon, program access, theme), the PBMS staff API, Celery workers, and the SR adapter | `EXT=vsss make ext-pbms-up` |
| **Connector** | the connector service (API + worker + beat), the Vite admin UI on :5173, a mock ODK Central, and a sample ODK pipeline wired into the SR | `EXT=vsss make ext-connector-up` |

All three at once, then a health check:

```bash
EXT=vsss make ext-up
```

`EXT` takes either a short token or the full slug, and the same scripts work for
every extension:

| `EXT=` | Extension |
|---|---|
| `farmer` | Farmer Registry |
| `nsr` | National Social Registry |
| `vsss` | Village Social Security Registry |
| *your slug* | any extension with an `.openg2p-extension.yaml` (see **A new extension** below) |

Stop the native pieces without touching the registry containers:

```bash
make ext-down
```

```bash
PIECES="connector odk" make ext-down
```

The Docker registry stack is deliberately separate — `make docker-down` stops
that.

---

## The pieces are independent

Each script checks its own prerequisites and leaves an already-healthy piece
alone, so these are all valid:

```bash
EXT=vsss make ext-registry-up && EXT=vsss make ext-connector-up
```

```bash
EXT=vsss make ext-pbms-up
```

`ext-registry-up` is a no-op when the staff API's `/docs` and the partner API's
`/ping` both answer 200. Pass `FORCE_RECREATE=1` to rebuild anyway.

`ext-pbms-up` and `ext-connector-up` both refuse to start without a reachable SR
partner API, because neither is useful without one. `SKIP_SR_CHECK=1` overrides
that if you are pointing at an SR somewhere else.

Check everything at any time — read-only, never starts anything:

```bash
EXT=vsss make ext-verify
```

A piece you never started reports `SKIP`, not a failure. A piece that is running
but broken reports `FAIL` and the command exits non-zero.

---

## What `ext-verify` actually proves

It is not a port scan. For each piece it checks something that only works if the
piece is really wired up:

- **Registry** — register definitions and geo values are present, and counts the
  register tables.
- **SR ↔ PBMS** — reads `REGISTRY_ADAPTERS_<REGISTER>_CONNECTION_STRING` out of
  `generated/pbms/celery-workers.env`, parses it with the adapter's own
  `RegistryConnection.parse`, and then **runs a query through that DSN** against
  `g2p_register_households`. It also asserts `base`, `queue_job`, `g2p_pbms` and
  `g2p_registry_addon` are `installed` in `ir_module_module` — Odoo starts
  perfectly well with none of them installed, which is the usual reason PBMS
  "runs" but does nothing.
- **Connector** — pipeline state, a status histogram over `/runs`, the DLQ, and
  the intake submissions those runs created in the SR, plus a check that the
  `<EXT>_ODK_V1` data model has its key paths, semantic patterns and templates.
  It also flags records stuck mid-pipeline, which matter because the connector
  reports `SUCCESS` as soon as the partner API accepts a record — acceptance is
  not ingestion.

---

## SR ↔ PBMS

PBMS reads the registry through `pbms-connectors/extensions/registry-adapters`.
Per register it needs exactly two settings:

```
REGISTRY_ADAPTERS_<REGISTER>_CONNECTOR="db"
REGISTRY_ADAPTERS_<REGISTER>_CONNECTION_STRING="postgresql://..."
```

`scripts/generate-config.sh` derives both and writes them into all three PBMS env
files (`celery-workers.env`, `staff-portal-api.env`, `celery-beat.env`). The
register name comes from `PBMS_REGISTER`, or from the variant default
(`farmer-registry` → `farmer`; NSR and VSSS → `household`), or from
`pbms_register` in a custom extension's manifest.

Two connector kinds:

- `db` (default) — PBMS reads the registry's Postgres directly. The DSN is built
  from `POSTGRES_*` plus the variant's registry database name.
- `dci` — PBMS calls the registry partner API's DCI search endpoint. Set
  `PBMS_REGISTRY_CONNECTOR=dci`, or give `PBMS_REGISTRY_CONNECTION_STRING` an
  explicit URL.

```bash
PBMS_REGISTRY_CONNECTOR=dci EXT=vsss make ext-pbms-up
```

`ext-pbms-up` asserts the generated files actually carry a non-empty connection
string before it installs anything, because `RegistryConnection.parse` raises
`RegistryConnectionError` on an empty one and the failure otherwise only shows up
later as an empty beneficiary list.

> **Historical note.** Before this, the PBMS env templates emitted
> `BG_TASK_CELERY_WORKERS_DB_*_SR` and `STAFF_PORTAL_API_DB_*_SR` variables. A
> grep across `pbms/` and `pbms-connectors/` finds **no** reader for any of them:
> they were dead, and nothing ever set the variables the adapters do read. If you
> see a stack where PBMS shows zero beneficiaries from a well-populated SR, this
> is the first thing to check.

---

## The sample ODK pipeline

`ext-connector-up` finishes by running `ext-odk-mock-up` and `ext-odk-pipeline`.
Skip that with `WITH_ODK_SAMPLE=0` and run them yourself later.

### The mock ODK Central

`scripts/lib/odk_mock_central.py` is a stdlib HTTP server that speaks just enough
ODK Central for the connector:

- `POST /v1/sessions` → a session token (so `auth_type: odk_session` is exercised
  for real)
- `GET /v1/projects/{pid}/forms/{form}.svc/Submissions` → an OData page honouring
  `$top`, `$skip` and `$filter` on `__system/submissionDate`
- any other `$filter` → **501**, which is what real ODK Central does, so the
  connector's `full_scan_on_incremental_unsupported` fallback gets tested
- `GET /health` → `{"status": "ok", "submissions": N}`

The fixture is `generated/odk/<form-id>.json`, generated by
`scripts/lib/make_odk_samples.py`. It reads three real root-to-leaf geo chains
out of the extension's master-data database, so the records resolve against
whatever country pack is loaded rather than against hardcoded names. An
extension can ship its own fixture at
`<product-repo>/docker/odk-samples/<form-id>.json` and that wins.

### Pointing at a real ODK Central

One field. Edit the pipeline's `source_config_json.base_url` and its
`auth_secret_json` credentials — through `PATCH /connectors/{id}` or the
connector admin UI — and nothing else changes. The mapping lives on the registry
side, not in the connector.

### Why there is no mapper expression

The pipeline is created with **no** `mapper_expression`. The connector forwards
the ODK submission as-is and the registry's incoming Jinja template owns the
mapping. That keeps one mapping in one place, versioned with the extension, and
editable without redeploying the connector.

---

## The registry side of an inbound pipeline

This is the part that is easy to get wrong, and the part `ext-odk-pipeline` and
`ext-verify` both warn about. A record posted to
`POST /partner/ingest_data?data_model=X` goes through six pieces of metadata.
All six are required.

### 1. `data_models`

```sql
INSERT INTO data_models (data_model_id, data_model_mnemonic,
                         pattern_for_data_model,
                         response_template_document_id, is_active)
VALUES ('vsss_odk_v1_data_model', 'VSSS_ODK_V1',
        '$.body.header.message_id=>^.+$',
        '<response template document id>', 'True');
```

Two traps here.

**The mnemonic must be UPPER CASE.** The connector upper-cases the `data_model`
query parameter, and the registry compares `data_model_mnemonic` exactly. A
mixed-case mnemonic such as `Import file (JSON-L)` can never be reached from a
connector.

**`response_template_document_id` must not be NULL.** With no response template
the partner API returns `JSONResponse(content=response.model_dump())`, whose
`response_timestamp` is still a `datetime`, and starlette cannot encode it:

```
TypeError: Object of type datetime is not JSON serializable
```

The request then fails with HTTP 500 `G2P-REQ-100 Unknown Error.` **even though
the record was ingested** — the error happens while building the reply, after the
commit. A connector marks the batch failed and retries records the registry
already has. See `templates/vsss_ingest_response.json.j2` in the VSSS extension
for a response template you can copy; the platform-side fix is
`model_dump(mode="json")` in
`RequestResponseHelper._construct_data_model_response`.

### 2. `incoming_model_key_paths`

One row per data model, and not optional — a data model without one rejects
every request with `INVALID_REQUEST`.

The partner API wraps the HTTP request as
`{"headers": <http headers>, "body": <posted JSON>}` before matching, so every
path starts at `$.body`. For the G2P envelope the connector sends:

```sql
key_path_for_message_id        '$.body.header.message_id'
key_path_for_sender            '$.body.header.sender_id'
key_path_for_signature         '$.body.header.signature'
key_path_for_signature_payload '$.body.message'
is_list                        'False'
key_path_for_list_elements     '$.body.message'
```

The sender, signature and signature payload must all resolve to **non-empty**
values or the request is rejected with "Ingest envelope missing required JSONPath
values for partner routing". The connector sends `"signature": "stub-sig"`; an
empty string fails.

Partner registration is **not** needed locally:
`PartnerManagementClient.lookup_active_partner` returns a synthetic partner when
no partner-management URL is configured, so no `g2p_partners` row is required and
no `PARTNER_NOT_REGISTERED` appears. A deployed stack does need the real partner.

### 3. `incoming_model_semantic_patterns`

Decides which register and intake form the payload belongs to, and where the
business data sits.

Pattern syntax is `<jsonpath>=>'<regex>'` without the quotes — a JSONPath, the
literal `=>`, then a regex the value must match. `NULL` always matches.

```sql
register_id                    '<register uuid>'
pattern_for_register           '$.body.message.payload.registration_type=>^individual$'
intake_form_id                 '<intake form uuid>'
pattern_for_intake_form        '$.body.message.payload.registration_type=>^individual$'
key_path_for_business_payload  '$.body.message.payload'
raw_payload_enricher_class     'G2PSpdciIndividualCreateEnricherService'
```

`raw_payload_enricher_class` is `NOT NULL`. It names a class in the extension's
`ingestion_pipeline.enricher_services`, imported at runtime through the
`openg2p_registry_extensions` alias the platform entrypoints install from
`REGISTRY_EXTENSION_MODULE`. The `G2PSpdci*CreateEnricherService` classes are
pass-throughs — use one unless the payload genuinely needs server-side
enrichment.

One ODK form can feed several registers: give it one pattern per register, each
keyed on a discriminator field the form carries. The connector reads the same
field, so the two sides agree without extra configuration.

### 4. `incoming_templates`

```sql
INSERT INTO incoming_templates (template_id, register_id, data_model_id,
                                template_document_id,
                                jsonld_expansion_required, created_at, updated_at)
VALUES (...);
```

The lookup is `(data_model_id, register_id)` via `scalar_one_or_none`, so there
must be **exactly one** row per pair. Every register a semantic pattern can
select needs its own row, or the transformation stage fails with
"Template not found".

Set `jsonld_expansion_required` to `False` for anything that is not JSON-LD. An
ODK submission has no `@context`, and `pyld`'s `expand()` reduces it to an empty
list.

### 5. `g2p_registry_documents`

The document catalog. The MinIO object key **is** the filename:
`docker/db-seed/upload_templates.py` uploads every `*.j2` under the extension's
`templates/` folder with the filename as the object key, so
`document_store_id` = `source_filename` = the file's name, in bucket `templates`.

### 6. The Jinja template itself

`<extension>/templates/<name>.json.j2`. The renderer is a plain
`jinja2.Environment()` with lenient `Undefined`; it is called as
`render(expanded=<business payload>)` and the output is parsed with
`json.loads`. So:

- `expanded` is the object at `key_path_for_business_payload`, after enrichment.
- The **top-level keys must be section mnemonics** from `g2p_register_sections`,
  for sections that are on that intake form. `ingest_data_worker` **raises** on
  an unknown mnemonic. (The transformation stage ahead of it only logs a
  warning, so the error surfaces one stage later than you would expect.)
- **Every section's value must be a list**, even for a section with
  `is_list = false`.
- A section whose `section_register_id` equals the record's `register_id` is the
  *subject* section: it must be `is_list = false` and carry exactly one record.
  At least one such section is required.
- A list section with no rows is better omitted than sent as `[]`.
- Enum columns need the exact enum member. ODK sends lowercase option names, so
  map them explicitly — `vsss_odk_individual.json.j2` carries a map per enum.
- `record_name` on a household is generated by the register and overwrites
  whatever the template sends.

Geography arrives as names and must be turned into master-data ids. The id of a
geo node is the slugged path from the country down to it
(`uganda/northern/apac/akokoro/abalokweri`), built exactly the way
`docker/db-seed/load_geo_data.py` builds it: lowercase, strip, spaces to
underscores, joined with `/`. Both templates also emit `geo_code_hierarchy_json`:

```json
{
  "hierarchy": [
    {"level": "district", "level_id": "l2", "level_mnemonic": "district",
     "level_value_id": "uganda/northern/apac", "level_value_mnemonic": "apac"}
  ],
  "lowest_level_value_id": "uganda/northern/apac/akokoro/abalokweri"
}
```

### Applying it

The SQL files live under the extension's `meta_data/`, and
`registry_variant_run_sql_tree` already applies them in dependency order
(`incoming_model_key_paths` 60, `incoming_model_semantic_patterns` 61,
`incoming_model_register_semantic_patterns` 62, `incoming_templates` 63). The
`.j2` files are uploaded by the db-seed job with `LOAD_TEMPLATES=true`.

To apply a change to a running stack without a full reseed, run the SQL file with
`psql` and upload the template to the MinIO `templates` bucket.

---

## Adding a register or a field

New registers and stored columns are **extension code + metadata SQL** (ORM,
migration, `meta_data/register-metadata/`), not Staff Portal “Add Register”.
The how-to also covers UI polish on existing registers, connector pipelines
(`.j2` + partner ingest), and PBMS list generation:

[adding-a-register-or-field.md](adding-a-register-or-field.md)

### Connector admin UI

`ext-connector-up` starts the Vite SPA on http://127.0.0.1:5173 (API stays on
`:${CONNECTOR_APP_PORT}`, usually 8070 — opening `/` on the API is not the
admin UI). Skip with `SKIP_CONNECTOR_UI=1`.

---

## A new extension

```bash
make extension-package EXT_NAME=my-registry
```

That scaffolds a product repo with an `.openg2p-extension.yaml`. Everything in
`scripts/lib/ext-stack.sh` is driven from it, so the manifest is the single place
that says where your extension lives:

```yaml
slug: my-registry
token: myreg
label: My Registry
registry_db: myreg_registry_db
master_data_db: myreg_master_data_db
staff_api_port: 8025
partner_api_port: 8026
ui_port: 3025
master_data_port: 8045
pbms_register: household
country_pack: UGA
odk_form_id: myreg_registration_v1
connector_port: 8070
```

Values the manifest omits fall back to built-in defaults. Then:

```bash
EXT=myreg make ext-up
```

---

## Known issues on a local stack

### The sample data load finds nothing

`docker/db-seed/load_sample_data.py` reads JSON from
`packs/<COUNTRY_PACK>/samples/`. In `openg2p-data` today:

- `packs/XKM/` has **no** `samples/` directory at all, so nothing loads.
- `packs/ETH/samples/` exists but its records carry `geo_pcode`, while the loader
  expects `geo_hierarchy_json`.

So the register tables stay empty after a seed. The ODK pipeline is a better
demo anyway — it creates real intake submissions you can watch arrive — but if
you need seeded register rows, fix the pack or the loader first.

### The country pack

`MASTER_DATA_COUNTRY_PACK=UGA` does not exist: `openg2p-data/packs` ships only
`ETH` and `XKM`. The db-seed image bakes its own `/openg2p-data`, and Compose
does not pass `OPENG2P_DATA_DIR`, `LOAD_ATTRIBUTES`, `MDS_BASE_URL` or
`SYNC_GEO_WIDGETS` — so a Docker reseed loads the synthetic XKM geography over
anything you put in the host workspace.

`make_odk_samples.py` reads whatever geography is actually loaded, so the sample
pipeline works either way. To load real Ugandan geography, add a `UGA` pack (or
mount your own `/openg2p-data` into the db-seed container) and pass
`OPENG2P_DATA_DIR` through Compose.

### Celery beat double-dispatch

Every variant's beat container runs `worker --beat -Q celery`. With a shared
Redis database they all consume one `celery` queue, so a producer task scheduled
by one variant's beat can be executed by another's. The producers claim rows
(`PENDING` → `PROCESSING`) but only commit **after** dispatching, so two
concurrent runs can dispatch the same row twice. The second worker run then hits

```
duplicate key value violates unique constraint "incoming_classified_data_pkey"
```

and its error path resets `classification_status` to `PENDING` — so the row is
re-dispatched on every tick forever, while the record itself is already ingested.

`scripts/generate-docker-config.sh` now gives each variant its own Redis logical
database (farmer 10, NSR 11, VSSS 12, others 13), which stops the cross-variant
half of this. The uncommitted claim is a platform-side race worth fixing in
`openg2p-registry-celery-beat`.

If you meet a row stuck in this loop:

```bash
psql "postgresql://postgres:postgres@localhost:5434/vsss_registry_db" -c "UPDATE incoming_raw_data SET classification_status='PROCESSED', classification_latest_error_code=NULL WHERE classification_status='PENDING' AND ingest_id IN (SELECT ingest_id FROM incoming_classified_data)"
```

### Connector `last_poll_at`

`connector_definitions.last_poll_at` is `TIMESTAMP WITHOUT TIME ZONE` and the
worker used to write a tz-aware `datetime` into it, which asyncpg rejects:

```
invalid input for query argument $1: ... (can't subtract offset-naive and offset-aware datetimes)
```

That failed **after** the records had been fetched and delivered, rolling back
the whole poll — so the checkpoint never advanced and every poll re-sent
everything. Fixed with `naive_utc_now()` in
`openg2p_connector_service/timeutil.py`; every `DateTime` column in that service
is naive, and the readers normalise back to UTC.

---

## Ports

| Service | Port |
|---|---|
| VSSS staff API / partner API / staff UI | 8021 / 8022 / 3020 |
| VSSS master-data API | 8044 |
| NSR staff API / partner API / staff UI | 8011 / 8012 / 3002 |
| Farmer staff API / staff UI | 8006 / 3001 |
| PBMS staff API / Odoo | 8050 / 8069 |
| Connector API | 8070 (`CONNECTOR_APP_PORT`) |
| Mock ODK Central | 8071 (`ODK_MOCK_PORT`) |
| Postgres / Redis / MinIO / Keycloak | 5434 / 6380 / 9000 / 8080 |

## Logs

Native services write to `generated/run/<name>.log`, with the pid in
`generated/run/<name>.pid` and the exact launch command in
`generated/run/<name>.sh`:

```bash
tail -f generated/run/ext-connector-worker.log
```

Containers:

```bash
docker logs -f openg2p-vsss-registry-celery-worker
```

The registry APIs log JSON. To read only what went wrong:

```bash
docker logs --tail 400 openg2p-vsss-registry-partner-api 2>&1 | python3 -c 'import sys,json; [print(d.get("module"), "|", d.get("msg")) for line in sys.stdin if (d:=__import__("json").loads(line) if line.startswith("{") else None) and d.get("level")=="ERROR"]'
```
