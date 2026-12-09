#!/usr/bin/env python3
"""A stand-in for ODK Central, just big enough to drive a connector pipeline.

Why this exists
---------------
The connector's ODK transport talks OData to a real ODK Central. Running ODK
Central locally means Postgres, Enketo, nginx and an email-verified account
before a single submission exists, which is far too much to ask of someone who
only wants to see the pipeline move. This server speaks the two endpoints the
transport actually calls, from a JSON fixture of submissions:

    POST /v1/sessions
        -> {"token": "..."}                             (odk_session auth)
    GET  /v1/projects/<pid>/forms/<form>.svc/Submissions
        -> {"value": [ ...submissions... ]}             (OData page)

Supported OData parameters: $top, $skip, $orderby (ignored beyond ordering by
submissionDate) and $filter limited to
``__system/submissionDate ge <iso8601>``, which is the one filter the
transport's default incremental mode emits. Anything else in $filter is
answered with 501, the same code real ODK Central returns for an unsupported
filter, so the connector's strict/fallback policy can be exercised too.

Pointing a connector at real ODK Central later is a change of base_url and
credentials in the connector definition. Nothing else about the pipeline moves.

Usage:
    python3 odk_mock_central.py --port 8071 --submissions path/to/file.json
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import sys
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

_logger = logging.getLogger("odk-mock")

SESSION_TOKEN = "mock-odk-session-token"  # noqa: S105 - fixture, not a secret

# __system/submissionDate ge 2026-01-01T00:00:00Z   (quoted or bare)
_FILTER_RE = re.compile(
    r"^\s*__system/submissionDate\s+ge\s+'?([0-9T:\-\.+Z]+)'?\s*$",
    re.IGNORECASE,
)
_SUBMISSIONS_PATH_RE = re.compile(
    r"^/v1/projects/(?P<project>[^/]+)/forms/(?P<form>[^/]+?)(?:\.svc|/draft\.svc)/Submissions/?$"
)


def _parse_iso(value: str) -> datetime | None:
    if not value:
        return None
    text = value.strip().replace("Z", "+00:00")
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


def _submission_date(entry: dict) -> datetime:
    stamp = _parse_iso(((entry.get("__system") or {}).get("submissionDate") or ""))
    return stamp or datetime.min.replace(tzinfo=timezone.utc)


class OdkMockHandler(BaseHTTPRequestHandler):
    server_version = "odk-mock/1.0"
    submissions: list[dict] = []

    # BaseHTTPRequestHandler logs to stderr in Apache format; route it through
    # logging so the run-service log file reads like the other services'.
    def log_message(self, fmt: str, *args) -> None:  # noqa: A003
        _logger.info("%s - %s", self.address_string(), fmt % args)

    def _send_json(self, status: int, body: dict) -> None:
        payload = json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        path = urlsplit(self.path).path
        if path.rstrip("/") == "/v1/sessions":
            length = int(self.headers.get("Content-Length") or 0)
            if length:
                self.rfile.read(length)
            self._send_json(200, {"token": SESSION_TOKEN, "csrf": "mock-csrf"})
            return
        self._send_json(404, {"message": f"No POST handler for {path}"})

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler API
        parts = urlsplit(self.path)
        path = parts.path

        if path.rstrip("/") in ("/health", "/v1/projects"):
            self._send_json(200, {"status": "ok", "submissions": len(self.submissions)})
            return

        match = _SUBMISSIONS_PATH_RE.match(path)
        if not match:
            self._send_json(404, {"message": f"No GET handler for {path}"})
            return

        params = {k: v[-1] for k, v in parse_qs(parts.query).items()}
        rows = sorted(self.submissions, key=_submission_date)

        raw_filter = params.get("$filter")
        if raw_filter:
            filter_match = _FILTER_RE.match(raw_filter)
            if not filter_match:
                # Real ODK Central answers unsupported filters with 501; the
                # connector has an explicit policy for exactly that.
                self._send_json(501, {"message": f"Unsupported $filter: {raw_filter}"})
                return
            since = _parse_iso(filter_match.group(1))
            if since is not None:
                rows = [r for r in rows if _submission_date(r) >= since]

        try:
            top = max(1, min(int(params.get("$top", 100)), 1000))
            skip = max(0, int(params.get("$skip", 0)))
        except ValueError:
            self._send_json(400, {"message": "$top and $skip must be integers"})
            return

        page = rows[skip : skip + top]
        self._send_json(
            200,
            {
                "@odata.context": f"http://{self.headers.get('Host', 'localhost')}{path}",
                "@odata.count": len(rows),
                "value": page,
            },
        )


def load_submissions(path: Path) -> list[dict]:
    if not path.is_file():
        print(f"[odk-mock] Missing submissions fixture: {path}", file=sys.stderr)
        raise SystemExit(1)
    data = json.loads(path.read_text())
    rows = data.get("submissions") if isinstance(data, dict) else data
    if not isinstance(rows, list):
        print(
            f"[odk-mock] {path} must hold a JSON list, or an object with a "
            f"'submissions' list",
            file=sys.stderr,
        )
        raise SystemExit(1)

    now = datetime.now(timezone.utc)
    for index, row in enumerate(rows):
        row.setdefault("__id", f"uuid:mock-submission-{index + 1:04d}")
        system = row.setdefault("__system", {})
        system.setdefault("submissionDate", now.isoformat())
        system.setdefault("updatedAt", system["submissionDate"])
        system.setdefault("submitterId", "1")
        system.setdefault("reviewState", None)
    return rows


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8071)
    parser.add_argument("--submissions", required=True, type=Path)
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s"
    )

    OdkMockHandler.submissions = load_submissions(args.submissions)
    _logger.info(
        "Serving %d submission(s) from %s on http://%s:%d",
        len(OdkMockHandler.submissions),
        args.submissions,
        args.host,
        args.port,
    )
    ThreadingHTTPServer((args.host, args.port), OdkMockHandler).serve_forever()


if __name__ == "__main__":
    main()
