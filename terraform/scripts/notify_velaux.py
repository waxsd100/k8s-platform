#!/usr/bin/env python3
"""Cloud Build notify-velaux step script.

Calls the VelaUX custom webhook behind Cloudflare Access (Service Token) after
Cloud Build pushes :sha-<COMMIT_SHA> so the target Dev Application components
roll out automatically.
"""

import http.client
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

GCLOUD_TIMEOUT_SECONDS = 30
HTTP_TIMEOUT_SECONDS = 30
RETRYABLE_HTTP_STATUSES = (502, 503, 504)
MAX_WEBHOOK_ATTEMPTS = 3
DEFAULT_RETRY_BACKOFF_SECONDS = 2.0


def redact_secrets(text, secrets):
    result = str(text)
    for secret in secrets:
        if secret:
            result = result.replace(secret, "[REDACTED]")
    return result


def read_secret(secret_name, project_id, timeout=GCLOUD_TIMEOUT_SECONDS):
    try:
        res = subprocess.run(
            ["gcloud", "secrets", "versions", "access", "latest", "--secret", secret_name, "--project", project_id],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        print(f"ERROR: Timed out reading secret '{secret_name}' after {timeout}s", file=sys.stderr)
        sys.exit(1)

    if res.returncode != 0:
        err = (res.stderr or "").strip()
        if any(k in err for k in ("NOT_FOUND", "not found", "no versions", "DESTROYED", "DISABLED")):
            print(f"INFO: Secret '{secret_name}' has no enabled version yet; skipping VelaUX auto-deploy.")
            return None
        print(f"ERROR: Failed to read secret '{secret_name}': {err}", file=sys.stderr)
        sys.exit(1)

    return res.stdout.strip()


def parse_webhook_token(raw_token, hostname, secret_name):
    prefix = f"https://{hostname}/api/v1/webhook/"
    token = raw_token[len(prefix) :] if raw_token.startswith(prefix) else raw_token
    if not re.fullmatch(r"[A-Za-z0-9_-]+", token):
        print(
            f"ERROR: Secret '{secret_name}' does not contain a valid VelaUX webhook token "
            f"(or https://{hostname}/api/v1/webhook/<token>).",
            file=sys.stderr,
        )
        sys.exit(1)
    return prefix, token


def post_webhook(
    url,
    hostname,
    payload,
    cf_client_id,
    cf_client_secret,
    secrets_to_redact,
    max_attempts=MAX_WEBHOOK_ATTEMPTS,
    retry_backoff=DEFAULT_RETRY_BACKOFF_SECONDS,
):
    data = json.dumps(payload).encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "CF-Access-Client-Id": cf_client_id,
        "CF-Access-Client-Secret": cf_client_secret,
        "User-Agent": "cloud-build-velaux-webhook/1.0",
    }

    for attempt in range(1, max_attempts + 1):
        req = urllib.request.Request(url=url, data=data, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECONDS) as resp:
                body = resp.read().decode("utf-8", errors="replace")
                return resp.status, body
        except urllib.error.HTTPError as e:
            try:
                raw_err = e.read().decode("utf-8", errors="replace")[:500]
            except (TimeoutError, OSError, http.client.HTTPException):
                raw_err = ""
            safe_err = redact_secrets(raw_err, secrets_to_redact)
            if e.code in RETRYABLE_HTTP_STATUSES and attempt < max_attempts:
                print(
                    f"INFO: VelaUX webhook returned transient HTTP {e.code}; retrying ({attempt}/{max_attempts})..."
                )
                time.sleep(retry_backoff * attempt)
                continue
            print(f"ERROR: VelaUX webhook returned HTTP {e.code}: {safe_err}", file=sys.stderr)
            sys.exit(1)
        except urllib.error.URLError as e:
            safe_reason = redact_secrets(e.reason, secrets_to_redact)
            if attempt < max_attempts:
                print(
                    f"INFO: Transient error reaching VelaUX webhook host {hostname} ({safe_reason}); "
                    f"retrying ({attempt}/{max_attempts})..."
                )
                time.sleep(retry_backoff * attempt)
                continue
            print(f"ERROR: Failed to reach VelaUX webhook host {hostname}: {safe_reason}", file=sys.stderr)
            sys.exit(1)
        except (TimeoutError, OSError, http.client.HTTPException) as e:
            safe_err = redact_secrets(e, secrets_to_redact)
            if attempt < max_attempts:
                print(
                    f"INFO: Transient I/O error talking to VelaUX webhook host {hostname} ({safe_err}); "
                    f"retrying ({attempt}/{max_attempts})..."
                )
                time.sleep(retry_backoff * attempt)
                continue
            print(f"ERROR: I/O error talking to VelaUX webhook host {hostname}: {safe_err}", file=sys.stderr)
            sys.exit(1)

    sys.exit(1)


def main():
    secret_name = os.environ["VELAUX_WEBHOOK_SECRET"]
    project_id = os.environ["PROJECT_ID"]
    hostname = os.environ["VELAUX_HOSTNAME"].strip()
    image_ref = os.environ["IMAGE_REF"].strip()
    components = [c.strip() for c in os.environ["AUTO_DEPLOY_COMPONENTS"].split(",") if c.strip()]

    if not components:
        print("INFO: AUTO_DEPLOY_COMPONENTS is empty; skipping VelaUX auto-deploy.")
        sys.exit(0)

    raw_token = read_secret(secret_name, project_id)
    if raw_token is None:
        sys.exit(0)

    prefix, token = parse_webhook_token(raw_token, hostname, secret_name)
    cf_client_id = os.environ["CF_ACCESS_CLIENT_ID"].strip()
    cf_client_secret = os.environ["CF_ACCESS_CLIENT_SECRET"].strip()
    secrets_to_redact = [token, raw_token, cf_client_id, cf_client_secret]

    payload = {
        "action": "execute",
        "upgrade": {comp: {"image": image_ref} for comp in components},
        "codeInfo": {
            "commit": os.environ.get("COMMIT_SHA", ""),
            "branch": os.environ.get("BRANCH_NAME", ""),
            "user": "cloud-build",
        },
    }

    status, body = post_webhook(
        url=f"{prefix}{token}",
        hostname=hostname,
        payload=payload,
        cf_client_id=cf_client_id,
        cf_client_secret=cf_client_secret,
        secrets_to_redact=secrets_to_redact,
    )
    print(f"VelaUX webhook accepted (HTTP {status}) for components {components} -> {image_ref}")
    try:
        data = json.loads(body)
        if isinstance(data, dict):
            rev = (data.get("applicationRevision") or {}).get("version") or data.get("version")
            wf = (data.get("workflowRecord") or {}).get("name")
            if rev or wf:
                print(f"Triggered revision={rev} workflowRecord={wf}")
    except (json.JSONDecodeError, ValueError, TypeError, AttributeError):
        pass


if __name__ == "__main__":
    main()
