#!/usr/bin/env python3
"""Create or update the sample ODK pipeline on a running connector service.

A pipeline is one row in the connector's own database describing a single
source: how data arrives, how the connector authenticates to it, which partner
the data is attributed to and which register it belongs in. The connector
exposes them over REST, so this talks to the API rather than to Postgres — the
same path the Connector admin UI uses, which means anything created here is
visible and editable there.

Idempotent: a pipeline with the same name is PATCHed rather than duplicated.

Note on data_model: the connector upper-cases the ``data_model`` query
parameter before calling ``POST /partner/ingest_data``, and the registry
matches ``data_models.data_model_mnemonic`` with an exact, case-sensitive
comparison. A mixed-case mnemonic in the registry can therefore never be
reached from a connector, which is why the sample mnemonic is upper-case.

Standard library only, so it runs under any Python the connector venv is not.
"""

from __future__ import annotations

import argparse
import json
import sys
import urllib.error
import urllib.request


def _request(method: str, url: str, body: dict | None = None, timeout: float = 20.0):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)  # noqa: S310 - localhost
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as exc:
        raw = exc.read()
        detail: object
        try:
            detail = json.loads(raw) if raw else None
        except ValueError:
            detail = raw.decode("utf-8", "replace")
        return exc.code, detail
    except urllib.error.URLError as exc:
        print(f"[odk-pipeline] Cannot reach {url}: {exc.reason}", file=sys.stderr)
        raise SystemExit(1) from exc


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--connector-url", required=True, help="e.g. http://127.0.0.1:8070")
    parser.add_argument("--name", required=True)
    parser.add_argument("--odk-base-url", required=True)
    parser.add_argument("--form-id", required=True)
    parser.add_argument("--project-id", default="1")
    parser.add_argument("--sender-id", required=True, help="envelope header.sender_id")
    parser.add_argument("--register", default="Individual", help="target register mnemonic")
    parser.add_argument("--data-model", required=True, help="registry data_model mnemonic (UPPER_CASE)")
    parser.add_argument("--poll-interval", type=int, default=60)
    parser.add_argument("--odk-email", default="odk-mock@example.test")
    parser.add_argument("--odk-password", default="odk-mock-password")
    parser.add_argument("--poll-now", action="store_true")
    args = parser.parse_args()

    base = args.connector_url.rstrip("/")

    source_config = {
        "base_url": args.odk_base_url.rstrip("/"),
        "project_id": int(args.project_id) if str(args.project_id).isdigit() else args.project_id,
        "form_id": args.form_id,
        "poll_interval_seconds": args.poll_interval,
        "page_size": 50,
        "max_pages": 10,
        # Submission-date watermarking is the only incremental mode real ODK
        # Central supports server-side; __id returns 501.
        "incremental_mode": "timestamp",
        "incremental_field": "__system/submissionDate",
        # A dev form is low volume: a full re-scan is cheap and beats a failed
        # poll when the server cannot filter.
        "strict_incremental": False,
        "full_scan_on_incremental_unsupported": True,
        # ODK exposes repeat groups as OData navigation links rather than
        # inline arrays, so they have to be dereferenced per submission.
        "resolve_nav_links": True,
    }

    payload = {
        "name": args.name,
        "platform": "odk",
        "transport_type": "odk_central",
        "enabled": True,
        "paused": False,
        "auth_type": "odk_session",
        "auth_secret_json": json.dumps(
            {"email": args.odk_email, "password": args.odk_password}
        ),
        "source_config_json": json.dumps(source_config),
        # No mapper_expression on purpose. The connector forwards the ODK
        # submission as-is and the registry's incoming Jinja template owns the
        # field mapping, so the shape of a form is described in one place
        # (the extension) instead of two.
        "data_model_mnemonic": args.data_model,
        "g2p_sender_id": args.sender_id,
        "g2p_register_mnemonic": args.register,
    }

    status, existing = _request("GET", f"{base}/connectors")
    if status != 200 or not isinstance(existing, list):
        print(f"[odk-pipeline] GET /connectors returned {status}: {existing}", file=sys.stderr)
        raise SystemExit(1)

    match = next((c for c in existing if c.get("name") == args.name), None)

    if match is None:
        status, created = _request("POST", f"{base}/connectors", payload)
        if status != 201:
            print(f"[odk-pipeline] Create failed ({status}): {created}", file=sys.stderr)
            raise SystemExit(1)
        connector_id = created["connector_id"]
        print(f"[odk-pipeline] Created pipeline {args.name!r} (id={connector_id})")
    else:
        connector_id = match["connector_id"]
        status, updated = _request("PATCH", f"{base}/connectors/{connector_id}", payload)
        if status != 200:
            print(f"[odk-pipeline] Update failed ({status}): {updated}", file=sys.stderr)
            raise SystemExit(1)
        print(f"[odk-pipeline] Updated pipeline {args.name!r} (id={connector_id})")

    print(f"[odk-pipeline]   source    {source_config['base_url']} "
          f"project {source_config['project_id']} form {args.form_id}")
    print(f"[odk-pipeline]   sender    {args.sender_id}")
    print(f"[odk-pipeline]   register  {args.register}")
    print(f"[odk-pipeline]   data model {args.data_model}")
    print(f"[odk-pipeline]   poll every {args.poll_interval}s")

    if args.poll_now:
        status, body = _request("POST", f"{base}/connectors/{connector_id}/poll", {})
        if status != 202:
            print(f"[odk-pipeline] Poll trigger returned {status}: {body}", file=sys.stderr)
            raise SystemExit(1)
        print("[odk-pipeline] Poll queued. Watch it with:")
        print(f"[odk-pipeline]   curl -s {base}/runs | python3 -m json.tool")

    print(connector_id)


if __name__ == "__main__":
    main()
