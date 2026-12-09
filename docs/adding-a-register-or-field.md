# Registers, attributes, validation, connector pipelines, and PBMS lists

This guide assumes a running local VSSS stack. How to start the **whole** stack
or **each** piece: [extension-stack-runbook.md](extension-stack-runbook.md).

```bash
EXT=vsss make ext-up
# or piece by piece:
EXT=vsss make ext-registry-up
EXT=vsss make ext-connector-up
EXT=vsss make ext-pbms-up
```

## Hard rule — what is code vs what is UI

| Job | Where it really lives | Staff Portal / Connector UI? |
|---|---|---|
| **New register** (new mnemonic + table) | Extension: ORM model, Alembic migration, `meta_data/register-metadata/*.sql` | **No.** `Configuration → Registers → Add Register` only inserts a definition shell. It does **not** create `g2p_register_*` tables, intake tables, domain services, or PBMS adapters. |
| **New stored attribute** (new column) | Extension: ORM column + migration + `g2p_register_schemas.sql` (+ section UI SQL) | **No** for storage. Section Builder only binds widgets to paths that already exist on the model. |
| Layout, labels, widget order, required flags on **existing** fields | Staff Portal Section Builder / schema tabs | Yes — after the column exists in code/metadata |
| Filter / search / dedup JSON schemas | Staff Portal (or seed SQL) | Yes |
| Inbound data model, key paths, semantic patterns, `.j2` | Extension metadata + templates (Staff Portal can also edit ingest config) | Both |
| Connector pipeline | Connector admin UI :5173 (or `make ext-odk-pipeline`) | Yes |
| PBMS program + eligibility + list | Odoo PBMS | Yes — but **Base Registry** must already be wired in code |

VSSS already seeds **household** and **individual**. Day-to-day work is usually: tweak UI on those, wire a connector pipeline, then use them from PBMS. Adding a **third** register type is always Part A (code).

Three products:

| Product | Where | URL |
|---|---|---|
| **Social Registry (SR)** | Staff Portal | http://127.0.0.1:3020 → **Configuration** |
| **Connector** | Vite admin SPA | http://127.0.0.1:5173 → **Integration Pipelines** |
| **PBMS** | Odoo | http://127.0.0.1:8069 → **PBMS** |

Partner API (no separate UI):  
`POST http://127.0.0.1:8022/partner/ingest_data?data_model=VSSS_ODK_V1`

Order of work:

1. **New** register / **new** stored column → Part A (extension code + SQL)
2. Optional UI polish on that register → Part B
3. Inbound + connector pipeline → Part C
4. PBMS program + list → Part D

---

# Part A — Add a new register or stored attribute (extension code)

Paths below are relative to the VSSS extension package:

`village-social-security-registry/openg2p-registry-vsss-extension/src/openg2p_registry_vsss_extension/`

Pick the mnemonic once (e.g. `household`, `individual`, `farmers`). The same
string must appear in SR metadata, connector **Target Register**, and PBMS
`G2PRegistryType` / **Base Registry**.

## A1. New register (full checklist)

### 1. ORM model + migration

1. Add `register_domain/models/<register>.py` inheriting the platform register
   base (gets `internal_record_id`, `functional_record_id`, `record_status`,
   geo/audit columns, …).
2. Register it in `register_domain/models/__init__.py`.
3. Tables are named like `g2p_register_<plural>`, plus matching intake and
   history tables (copy `household.py` / `individual.py`).
4. Generate and apply Alembic:

```bash
EXT=vsss make ext-registry-up
EXT=vsss make vsss-registry-migrate
```

Never hand-edit a migration that has already been applied anywhere.

### 2. Seed metadata SQL (`meta_data/register-metadata/`)

| File | What you add |
|---|---|
| `g2p_register_definitions.sql` | New row: `register_id` (UUID you choose), `register_mnemonic`, labels, id-generation flags |
| `g2p_register_schemas.sql` | Field types, labels, validation, required — staff portal + API use this; ORM alone is not enough |
| `g2p_register_sections.sql` | At least one **subject** section (`is_list = false`, `section_register_id` = this register). Inbound rejects records without one. `section_ui_schema` holds widget layout |
| `g2p_register_ui_tabs.sql` + `g2p_register_ui_tab_sections.sql` | Record view tabs |
| `g2p_intake_form_definitions.sql` + intake UI tab SQL | Intake form bound to this `register_id` |
| AWE policy SQL under `meta_data/awe-integration/` | Without a policy, change requests never approve |

### 3. Domain behaviour

- `register_domain/services/` for register-specific behaviour
- `register_domain/id_generator/` if it needs its own functional id format
- Enricher under `ingestion_pipeline/enricher_services/` if inbound (semantic
  pattern `raw_payload_enricher_class` is NOT NULL)

### 4. Re-apply metadata and verify

Reseed / run the SQL tree, restart registry APIs if needed, then:

```bash
EXT=vsss make ext-verify
```

You should see the new mnemonic under Staff Portal → **Configuration →
Registers**, and the physical table in Postgres.

### 5. PBMS half (same mnemonic) — required if PBMS will use it

Do all of these; CI checks the first four agree:

1. `G2PRegistryType` in  
   `pbms-connectors/extensions/registry-adapters/.../models/enum.py`  
   **and**  
   `pbms-connectors/odoo/g2p_registry_type_addon/models/registry_type.py`
2. `computations/<register>.py` + `_summary.py` + `registers.py` pair
3. Helm `values.yaml` + `questions.own.yaml` register blocks (deployed envs)
4. Odoo model under `pbms-connectors/odoo/g2p_registry_addon`
5. Locally:

```bash
PBMS_REGISTER=<mnemonic> EXT=vsss make ext-pbms-up
```

That writes `REGISTRY_ADAPTERS_<REGISTER>_CONNECTOR` and
`REGISTRY_ADAPTERS_<REGISTER>_CONNECTION_STRING` into `generated/pbms/*`.

Then continue with Part D (Odoo program).

## A2. New stored attribute on an existing register

Same idea — code first, UI second.

1. Add the column on `register_domain/models/<register>.py` (and enum in
   `enums.py` if coded — store the enum member, not the label).
2. Alembic migration.
3. `g2p_register_schemas.sql` — type, label, validation, required.
4. `g2p_register_sections.sql` — put the field in the right section’s
   `section_ui_schema` (or add it later in Section Builder once the column
   exists).
5. If intake should capture it: intake tab/section SQL (or Staff Portal intake
   config).
6. If ODK / connector should fill it: update the `.j2` template (Part C).
7. If PBMS eligibility should filter on it: add the field on the PBMS registry
   Odoo model + adapter computation payload (Part A1 step 5 style).

After migrate + SQL:

```bash
EXT=vsss make ext-verify
```

Then optional UI polish in Part B.

## A3. What Staff Portal “Add Register” actually does

**Configuration → Registers → Add Register** creates:

- one `g2p_register_definitions` row
- empty filter / search / dedup schema slots

It does **not** create tables, ORM classes, intake forms, AWE policy, inbound
templates, or PBMS wiring. Do not treat it as the way to introduce a product
register. Use Part A1.

---

# Part B — Staff UI on an existing register (layout and validation display)

Open: **http://127.0.0.1:3020** → **Configuration → Registers** → open a
register that already exists from seed/code (e.g. household).

Use this after Part A when columns and sections already exist.

## B1. Arrange attributes (Section Builder)

1. Open the register → **Sections** tab.
2. Open a section → **Section Builder**.
3. Add/reorder widgets, set labels, bind each widget to an **existing** data
   path on the register model.
4. **Save**.

Attach sections to tabs:

5. **Tabs** → add/open a tab → **Add section** → pick the section → save.

Intake is separate: **Configuration → Intake Forms**. A field can appear on the
register view and still be missing from intake if you never attach its section
there.

## B2. Validation

### Field / form validation

In **Section Builder**, on each widget: required, type constraints, coded
options. This is what forms enforce at capture time. Deep / schema-level rules
also live in `g2p_register_schemas.sql` (Part A2).

### Filter / search / deduplication schemas

On the register page tabs **Filter schema**, **Search schema**,
**Deduplication schema**: edit JSON → **Save Schema**.

### AWE policy

**Configuration → AWE Policy Config** — required so change requests for that
register can approve. New registers must get a policy in seed SQL or here.

## B3. Quick check

```bash
EXT=vsss make ext-verify
```

Or open **Register →** mnemonic in the staff UI and confirm fields render.

---

# Part C — Connector pipeline (ODK → Partner API → SR)

A pipeline is one row in the **connector** DB: source (ODK, …), auth, **data
model**, **sender**, **target register**.

For the sample ODK path the connector does **not** own field mapping. It
forwards the submission. The SR **Jinja `.j2`** maps into section payloads.

```text
ODK Central (or mock :8071)
        │
        ▼
Connector API :8070  +  Admin UI :5173
        │  POST /partner/ingest_data?data_model=VSSS_ODK_V1
        ▼
SR Partner API :8022
        │  data model → key paths → semantic pattern → .j2
        ▼
Intake submission in SR  (approve later → register row)
```

Create / fix **SR inbound metadata before** the pipeline, or every run lands in
the Dead Letter Queue (`DATA_MODEL_NOT_FOUND`, `Template not found`).

## C1. Prerequisites in SR

| Piece | Where | Notes |
|---|---|---|
| Register + subject section | Part A (code) / seed | Must already exist |
| Intake form | seed / Configuration → Intake Forms | Semantic pattern points here |
| Data model | Configuration → Data Models | Mnemonic **UPPER CASE** only |
| Key paths | Configuration → Ingest Configurations → Key Paths | Envelope paths under `$.body` |
| Semantic pattern | … → Semantic Patterns | Register + intake + business payload path |
| Templates row + `.j2` | … → Templates + extension `templates/` | One row per `(data_model, register)` |

VSSS ships working sample `VSSS_ODK_V1` (individual + household). Prefer that
before inventing a new model.

## C2. Data Model

1. **Configuration → Data Models** → add (or use seeded `VSSS_ODK_V1`).
2. **Mnemonic** UPPER CASE (`VSSS_ODK_V1`). Connector upper-cases the query
   param; registry compares exactly.
3. **Response template** must be set (e.g. `vsss_ingest_response.json.j2`).
   Empty response template → ingest can succeed then HTTP 500 on the reply →
   connector retries forever.

## C3. Key Paths

**Configuration → Ingest Configurations → Key Paths** for that data model.
Partner API wraps the request as `{"headers":…,"body":<JSON>}`, so paths start
at `$.body`.

| Field | Value for G2P envelope |
|---|---|
| Message id | `$.body.header.message_id` |
| Sender | `$.body.header.sender_id` |
| Signature | `$.body.header.signature` |
| Signature payload | `$.body.message` |
| Is list | false |

Sender / signature / signature payload must be non-empty. Connector sends
`"signature": "stub-sig"`.

Locally a synthetic partner is enough. Deployed stacks need a real partner row.

## C4. Semantic Patterns

**Configuration → Ingest Configurations → Semantic Patterns** → **Add New
Semantic Pattern**:

| Field | Example |
|---|---|
| Register | Individual |
| Pattern for register | `$.body.message.payload.registration_type=>^individual$` |
| Intake form | that register’s intake form |
| Pattern for intake form | same discriminator |
| Key path for business payload | `$.body.message.payload` |
| Raw payload enricher class | `G2PSpdciIndividualCreateEnricherService` (required) |

One form → many registers: one pattern per register on a shared discriminator.

## C5. Jinja `.j2` + Templates row

### Template file

e.g. `templates/vsss_odk_individual.json.j2`

- `render(expanded=<business payload>)` then `json.loads`
- Top-level keys = **section mnemonics** on that intake form
- Every section value is a **list** (even non-list sections)
- Subject section: one object, `is_list = false`
- Map ODK option names → exact enum members
- Geo: slugged master-data ids + usually `geo_code_hierarchy_json`

Dry-run:

```bash
python3 -c "
import json
from jinja2 import Environment
tpl = Environment().from_string(open('path/to/your.json.j2').read())
sub = json.load(open('openg2p-developer/generated/odk/vsss_registration_v1.json'))['submissions'][0]
print(json.dumps(json.loads(tpl.render(expanded=sub)), indent=2))
"
```

### Bind in SR

1. Upload `.j2` to MinIO bucket `templates` (seed: `LOAD_TEMPLATES=true`; object
   key = filename).
2. Document row in `g2p_registry_documents`.
3. **Configuration → Ingest Configurations → Templates**:

| Field | Rule |
|---|---|
| Data model | UPPER_CASE model |
| Register | one register the pattern can select |
| Template document | that `.j2` |
| JSON-LD expansion | **False** for ODK |

Exactly **one** template row per `(data_model_id, register_id)`. Individual +
household ⇒ two rows, two `.j2` files.

Seed SQL alternative:
`meta_data/registry-inbound-message-rules/` + `templates/*.json.j2`.  
More traps: `docs/extension-stack-setup.md` → **The registry side of an inbound
pipeline**.

## C6. Create the pipeline (Connector UI)

1. Open **http://127.0.0.1:5173/** (not `:8070` — API `/` is 404).
2. **Integration Pipelines** → create.

### Identity

| Field | Example |
|---|---|
| **Name** | `VSSS ODK sample` |
| **Platform** | `odk` |
| **Transport Type** | `odk_central` (poll) |
| **Data Model Mnemonic** | `VSSS_ODK_V1` |
| **Enabled** | on |

### Registry Delivery

| Field | Example |
|---|---|
| **Sender (Partner Mnemonic)** | `VSSS_ODK` → envelope `header.sender_id` |
| **Target Register** | `Individual` / `Household` (patterns can override per record) |

### Source Configuration

| Field | Example |
|---|---|
| **Cursor field** | `__system/submissionDate` |
| **Cursor mode** | `timestamp` |
| **Additional source config (JSON)** | below |

```json
{
  "base_url": "http://127.0.0.1:8071",
  "project_id": 1,
  "form_id": "vsss_registration_v1",
  "poll_interval_seconds": 60,
  "strict_incremental": false,
  "full_scan_on_incremental_unsupported": true,
  "resolve_nav_links": true
}
```

Mock: `EXT=vsss make ext-odk-mock-up`. Real ODK: change `base_url` + credentials
only.

### Authentication

| Field | Example |
|---|---|
| **Auth Type** | `odk_session` |
| **Auth Secrets (JSON)** | `{"email":"odk-mock@example.test","password":"odk-mock-password"}` |

### Mapping

**Mapper Expression** → leave **blank** (passthrough). Mapping lives in the
`.j2`.

3. **Create Pipeline**.

Script equivalent: `EXT=vsss make ext-odk-pipeline`.

## C7. Run and watch

1. Pipeline → **Poll now**.
2. **Runs** tab / http://127.0.0.1:8070/runs.
3. Failures → **Dead Letter Queue** / `/dlq` (Replay after fix).

```bash
EXT=vsss make ext-verify
```

Pass: run SUCCESS + intake submission counts under `ODK -> SR`. Approving into
the register is a separate AWE step.

Partner call:  
`POST http://127.0.0.1:8022/partner/ingest_data?data_model=VSSS_ODK_V1`  
(`CONNECTOR_PARTNER_INGEST_BASE_URL` from `ext-connector-up`).

---

# Part D — PBMS: program, eligibility, generate list

Open: **http://127.0.0.1:8069** → **PBMS**.

PBMS only sees registers wired in Part A1 step 5. Eligibility **Domain** fields
are adapter/Odoo columns (e.g. household `size_total`, `record_status`), not
free-text Section Builder labels.

## D1. Prerequisites

Installed: `g2p_pbms`, `g2p_registry_addon`, `g2p_pbms_program_access`,
`pbms_theme_extension`.

```bash
EXT=vsss make ext-verify
```

If adapter DSN missing: `EXT=vsss make ext-pbms-up`.

## D2. Program → Base Registry

1. **PBMS → Programs** → **Add Program**.
2. Set mnemonic, description, **Base Registry** (`Household`, …) matching the
   SR/adapter mnemonic.
3. Save. **Base Registry** is create-only — wrong choice means a new program.

## D3. Eligibility (and entitlement) domains

**Eligibility Rules** → **Add Eligibility Rule**:

- **Target Registry** = program Base Registry
- **Set Operator**: first `NONE`; later `INTERSECT` / `UNION` / `EXCEPT`
- **Domain** examples:

```text
[('size_total', '>=', 3)]
```

```text
['&', ('record_status', '=', 'active'), ('size_total', '>=', 1)]
```

`[]` = everyone the adapter can see. New filter columns need Part A2 + PBMS
model/adapter updates.

Same pattern on **Entitlement Rules** and disbursement **Priority Rules**.

## D4. Benefit codes and enrolment workflow

- **Program Benefit Codes** — at least one before disbursement computation is
  useful.
- **Enrolment Workflow** → **Add New Stage** if you need approval stages.

## D5. Generate enrolment list

1. **PBMS → Enrolment Cycles**.
2. Program row → **Create New Cycle** → **Create**.
3. **View** cycle → **Create New Enrolment List** → optional **Brief** →
   **Create**.
4. Wait for Resolution complete → **View Beneficiary List**.

Disbursement: after enrolment list approved → **Disbursement Cycles** →
**Create New Cycle** → **Create New Disbursement List** → Resolution then
Computation.

## D6. Browse SR rows in PBMS

Register menus from `g2p_registry_addon` (e.g. **Register Household**) —
read-only check that adapter data exists before debugging empty lists.

---

# Checklist

**New register / new stored column (code)**

- [ ] ORM model (+ enum) and Alembic migration
- [ ] `g2p_register_definitions` / schemas / sections / UI + intake SQL
- [ ] AWE policy
- [ ] If PBMS: `G2PRegistryType`, computations, Odoo model, adapter DSN
- [ ] `EXT=vsss make ext-verify` green

**Staff UI polish (existing register only)**

- [ ] Section Builder bound to existing paths; tabs / intake attached
- [ ] Widget validation + filter/search/dedup schemas as needed

**Connector**

- [ ] Data model UPPER CASE + response template
- [ ] Key paths, semantic pattern(s), `.j2` + Templates row (JSON-LD off for ODK)
- [ ] Pipeline on :5173; Mapper blank; Poll → SUCCESS; intake submissions visible

**PBMS**

- [ ] Base Registry matches wired mnemonic
- [ ] Eligibility domains use adapter field names
- [ ] Benefit codes + workflow stages as needed
- [ ] Enrolment Cycle → Create New Enrolment List → complete
