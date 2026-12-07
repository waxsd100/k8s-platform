#!/usr/bin/env python3
"""Cloud Build notify-velaux step script.

Calls the VelaUX custom webhook behind Cloudflare Access (Service Token) after
Cloud Build pushes :sha-<COMMIT_SHA> so the target Dev Application components
roll out automatically.
"""

import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request

secret_name = os.environ["VELAUX_WEBHOOK_SECRET"]
project_id = os.environ["PROJECT_ID"]
hostname = os.environ["VELAUX_HOSTNAME"]
image_ref = os.environ["IMAGE_REF"]
components = [c.strip() for c in os.environ["AUTO_DEPLOY_COMPONENTS"].split(",") if c.strip()]

res = subprocess.run(
    ["gcloud", "secrets", "versions", "access", "latest", "--secret", secret_name, "--project", project_id],
    capture_output=True,
    text=True,
)
if res.returncode != 0:
    err = (res.stderr or "").strip()
    if any(k in err for k in ("NOT_FOUND", "not found", "no versions", "DESTROYED", "DISABLED")):
        print(f"INFO: Secret '{secret_name}' has no enabled version yet; skipping VelaUX auto-deploy.")
        sys.exit(0)
    print(f"ERROR: Failed to read secret '{secret_name}': {err}", file=sys.stderr)
    sys.exit(1)

raw_token = res.stdout.strip()
prefix = f"https://{hostname}/api/v1/webhook/"
if raw_token.startswith(prefix):
    token = raw_token[len(prefix) :]
else:
    token = raw_token

if not re.fullmatch(r"[A-Za-z0-9_-]+", token):
    print(
        f"ERROR: Secret '{secret_name}' does not contain a valid VelaUX webhook token (or https://{hostname}/api/v1/webhook/<token>).",
        file=sys.stderr,
    )
    sys.exit(1)

payload = {
    "action": "execute",
    "upgrade": {comp: {"image": image_ref} for comp in components},
    "codeInfo": {
        "commit": os.environ.get("COMMIT_SHA", ""),
        "branch": os.environ.get("BRANCH_NAME", ""),
        "user": "cloud-build",
    },
}

req = urllib.request.Request(
    url=f"{prefix}{token}",
    data=json.dumps(payload).encode("utf-8"),
    headers={
        "Content-Type": "application/json",
        "CF-Access-Client-Id": os.environ["CF_ACCESS_CLIENT_ID"].strip(),
        "CF-Access-Client-Secret": os.environ["CF_ACCESS_CLIENT_SECRET"].strip(),
        "User-Agent": "cloud-build-velaux-webhook/1.0",
    },
    method="POST",
)

try:
    with urllib.request.urlopen(req, timeout=30) as resp:
        body = resp.read().decode("utf-8", errors="replace")
        print(f"VelaUX webhook accepted (HTTP {resp.status}) for components {components} -> {image_ref}")
        try:
            data = json.loads(body)
            rev = (data.get("applicationRevision") or {}).get("version") or data.get("version")
            wf = (data.get("workflowRecord") or {}).get("name")
            if rev or wf:
                print(f"Triggered revision={rev} workflowRecord={wf}")
        except Exception:
            pass
except urllib.error.HTTPError as e:
    body = e.read().decode("utf-8", errors="replace")[:500]
    print(f"ERROR: VelaUX webhook returned HTTP {e.code}: {body}", file=sys.stderr)
    sys.exit(1)
except urllib.error.URLError as e:
    print(f"ERROR: Failed to reach VelaUX webhook host {hostname}: {e.reason}", file=sys.stderr)
    sys.exit(1)
