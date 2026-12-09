# Adding a register or a field

Two halves that must be done together: the **registry (SR)** half, in this
repo, and the **PBMS** half, in `pbms-connectors`. A register that exists only
in the SR is invisible to PBMS; one that exists only in PBMS has nothing to
read.

Paths below are relative to
`openg2p-registry-vsss-extension/src/openg2p_registry_vsss_extension/`.

After any change:

```bash
EXT=vsss make ext-verify
```

---

# Part 1 — The registry (SR)

## Adding a field to an existing register

Five places. Miss any one and the field exists but never reaches a user.

### 1. The ORM model

`register_domain/models/<register>.py` — add the column. For a coded field add
its enum to `register_domain/models/enums.py` first and store the enum member,
not the label.

```python
water_distance_minutes: Mapped[int | None] = mapped_column(Integer, nullable=True)
```

A child table (an ODK repeat, e.g. `individual_disability.py`) is its own model
with its own register id, referenced from the parent's section as a list
section.

### 2. The migration

The platform runs Alembic from the extension. Generate and review:

```bash
EXT=vsss make ext-registry-up
```

```bash
EXT=vsss make vsss-registry-migrate
```

Never hand-edit a migration that has already been applied anywhere.

### 3. `g2p_register_schemas.sql`

`meta_data/register-metadata/g2p_register_schemas.sql` — the field's type,
label, validation and whether it is required. This is what the staff portal and
the API use to validate; the ORM column alone is not enough.

### 4. The section

`meta_data/register-metadata/g2p_register_sections.sql` — a field belongs to a
section, and the section's `section_ui_schema` decides the widget and its order.
Find the section by `section_mnemonic` and add the field to its UI schema.

Sections are per register. To see what exists:

```bash
psql "postgresql://postgres:postgres@localhost:5434/vsss_registry_db" -tAc "SELECT rd.register_mnemonic, s.section_mnemonic, s.is_list FROM g2p_register_sections s JOIN g2p_register_definitions rd ON rd.register_id = s.register_id ORDER BY 1, 2"
```

### 5. The intake form, if staff or partners should capture it

A field is only on an intake form if its section is attached to one of that
form's tabs, via `g2p_intake_form_ui_tabs.sql` and
`g2p_intake_form_ui_tab_sections.sql`. The register's own view uses
`g2p_register_ui_tabs.sql` / `g2p_register_ui_tab_sections.sql` — the two are
separate, so a field can be visible on the record and absent from intake.

### 6. Inbound templates, if the field arrives from outside

Every `templates/*_odk_*.json.j2` that feeds the register needs the field added,
with its enum map if it is coded. See
`docs/../../openg2p-developer/docs/extension-stack-setup.md`,
section "The registry side of an inbound pipeline", for the template contract.

Test a template without a running stack:

```bash
python3 -c "
import json
from jinja2 import Environment
tpl = Environment().from_string(open('src/openg2p_registry_vsss_extension/templates/vsss_odk_individual.json.j2').read())
sub = json.load(open('../openg2p-developer/generated/odk/vsss_registration_v1.json'))['submissions'][0]
print(json.dumps(json.loads(tpl.render(expanded=sub)), indent=2))
"
```

A plain `Environment()` with lenient `Undefined` and `json.loads` on the output
is exactly what the registry does, so a template that passes this will not fail
at runtime for syntax or shape reasons.

### 7. Scores, if the field feeds one

`meta_data/register-metadata/g2p_register_score_definitions.sql` and
`score_compute/`.

---

## Adding a whole register

Do the above for every field, plus:

### 1. `g2p_register_definitions.sql`

A new row: `register_id` (a UUID you choose), `register_mnemonic`, labels, and
the id-generation settings. The mnemonic is what partners send as
`register_mnemonic` and what `G2PRegistryType` must mirror on the PBMS side —
pick it once and keep both in step.

### 2. The ORM model and migration

`register_domain/models/<register>.py`, inheriting the platform base so the
record gets `internal_record_id`, `functional_record_id`, `record_status`,
`search_text`, the geo columns and the audit columns. Register it in
`register_domain/models/__init__.py`.

### 3. Sections

At least one section whose `section_register_id` equals the new register's id —
the *subject* section, which must have `is_list = false`. Inbound records are
rejected without one.

### 4. Register view and intake form

`g2p_register_ui_tabs.sql` + `g2p_register_ui_tab_sections.sql` for the record
view; `g2p_intake_form_definitions.sql` + `g2p_intake_form_ui_tabs.sql` +
`g2p_intake_form_ui_tab_sections.sql` for the intake form. An intake form row
also needs `register_id` pointing at the new register.

### 5. Domain service and id generator

`register_domain/services/` for the register's behaviour, and an entry in
`register_domain/id_generator/` if it needs its own functional id format.

### 6. AWE policy

`meta_data/awe-integration/g2p_registry_awe_policy_configurations.sql` — without
a policy, change requests for the new register have no approval route and sit
unapproved forever.

### 7. Inbound and outbound

If records arrive from a partner or connector, add a semantic pattern and an
incoming template for the new register (one `incoming_templates` row per
`(data_model_id, register_id)` pair — the lookup is `scalar_one_or_none`). If
records are published outward, add an `outgoing_templates.sql` row.

### 8. Enricher services

`ingestion_pipeline/enricher_services/` — `raw_payload_enricher_class` is
`NOT NULL` on a semantic pattern. A `G2PSpdci<Register>CreateEnricherService`
pass-through is enough unless the payload needs server-side enrichment.

---

# Part 2 — PBMS

In `pbms-connectors`. All five steps, or `test/test_register_config.py` fails
CI (it checks steps 1–4 agree).

### 1. The enum, in two files

- `extensions/registry-adapters/.../models/enum.py` → `G2PRegistryType`
- `odoo/g2p_registry_type_addon/models/registry_type.py`

The value must match the SR's `register_mnemonic`.

### 2. The computation classes

`computations/<register>.py`, two small classes:

- on `RegistryDB` — set `model` and `payload`
- on `RegistryDCI` — set `payload`, `reg_type`, `reg_record_type`,
  `match_field`, `fields`, `flat()`

Copy `computations/farmer.py`. Then add its summaries mixin in
`computations/_summary.py` and the `(DB, DCI)` pair in `registers.py`.

### 3. Helm values

`helm/openg2p-pbms/values.yaml` — `global.registers.<register>` plus its two
`REGISTRY_ADAPTERS_*` lines.

### 4. Helm questions

`helm/openg2p-pbms/questions.own.yaml` — copy an existing register block.

### 5. The Odoo model

`odoo/g2p_registry_addon` — the model PBMS staff see.

### Locally

The two `REGISTRY_ADAPTERS_*` settings are generated, not hand-written. Set the
register and re-run:

```bash
PBMS_REGISTER=<register> EXT=vsss make ext-pbms-up
```

That writes `REGISTRY_ADAPTERS_<REGISTER>_CONNECTOR` and
`REGISTRY_ADAPTERS_<REGISTER>_CONNECTION_STRING` into all three files under
`generated/pbms/`, asserts they are non-empty, and installs the Odoo modules.
`ext-verify` then parses the DSN with the adapter's own `RegistryConnection.parse`
and runs a query through it, so a wrong DSN fails loudly instead of showing an
empty beneficiary list.

---

# Checklist

**SR**

- [ ] ORM model + enum
- [ ] Alembic migration
- [ ] `g2p_register_schemas.sql`
- [ ] `g2p_register_sections.sql` (subject section, `is_list = false`)
- [ ] `g2p_register_definitions.sql` (new register only)
- [ ] register UI tabs + tab sections
- [ ] intake form definition + UI tabs + tab sections
- [ ] AWE policy configuration (new register only)
- [ ] inbound: semantic pattern, `incoming_templates` row, `.j2`, document row
- [ ] outbound template, if published
- [ ] enricher service, if inbound
- [ ] score definition, if scored

**PBMS**

- [ ] `G2PRegistryType` in both files, matching the SR mnemonic
- [ ] `computations/<register>.py` + `_summary.py` + `registers.py`
- [ ] `values.yaml`
- [ ] `questions.own.yaml`
- [ ] Odoo model in `g2p_registry_addon`

**Verify**

- [ ] `EXT=vsss make ext-verify` is green
- [ ] a record travels end to end: `EXT=vsss make ext-odk-pipeline` then check
      the intake submission count
