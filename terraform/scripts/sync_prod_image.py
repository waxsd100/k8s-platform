#!/usr/bin/env python3
"""Cloud Build sync-prod-image step script.

Updates components/apps/<app>/base/application.yaml and base / overlays/production
_result.json on the platform GitOps repository to :sha-<COMMIT_SHA> after image push,
even when the Dev environment is stopped or deleted.

Modes (PROD_DEPLOY_MODE):
  - "pr" (default): create or update a single rolling PR (chore/bump-<app>-image)
  - "direct": fast-forward commit directly to main (force=False, with concurrency retry)
"""

import base64
import http.client
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

GCLOUD_TIMEOUT_SECONDS = 30
HTTP_TIMEOUT_SECONDS = 30
GITHUB_API_BASE = "https://api.github.com"


SHA256_DIGEST_RE = re.compile(r"sha256:[0-9a-f]{64}")


def load_config(environ=None):
    env = os.environ if environ is None else environ
    cfg = {
        "secret_name": env["GITHUB_TOKEN_SECRET"],
        "project_id": env["PROJECT_ID"],
        "platform_repo": env["PLATFORM_REPO"].strip(),
        "app_name": env["APP_NAME"].strip(),
        "branch_built": env.get("BRANCH_NAME", "").strip(),
        "commit_sha": env.get("COMMIT_SHA", "").strip(),
        "image_ref": env["IMAGE_REF"].strip(),
        "image_digest": env.get("IMAGE_DIGEST", "").strip(),
        "build_id": env.get("BUILD_ID", "").strip(),
        "build_region": env.get("BUILD_REGION", "").strip(),
        "deploy_mode": env.get("PROD_DEPLOY_MODE", "pr").strip(),
        "target_components": [c.strip() for c in env["PROD_DEPLOY_COMPONENTS"].split(",") if c.strip()],
    }

    if cfg["deploy_mode"] not in ("pr", "direct"):
        print(f"ERROR: Invalid PROD_DEPLOY_MODE: {cfg['deploy_mode']!r}", file=sys.stderr)
        sys.exit(1)
    if not re.fullmatch(r"[0-9a-f]{40}", cfg["commit_sha"]):
        print(f"INFO: COMMIT_SHA ({cfg['commit_sha']!r}) is not a 40-char hex SHA; skipping production manifest update.")
        return None
    if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,47}[a-z0-9])?", cfg["app_name"]):
        print(f"ERROR: Invalid APP_NAME: {cfg['app_name']!r}", file=sys.stderr)
        sys.exit(1)
    platform_repo = cfg["platform_repo"]
    if (
        not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?/[A-Za-z0-9._-]+", platform_repo)
        or platform_repo.endswith("/.")
        or platform_repo.endswith("/..")
    ):
        print(f"ERROR: Invalid PLATFORM_REPO: {platform_repo!r}", file=sys.stderr)
        sys.exit(1)
    image_ref = cfg["image_ref"]
    if not image_ref or any(ch.isspace() or ch in "\"'\\" or ord(ch) < 32 for ch in image_ref):
        print(f"ERROR: Invalid IMAGE_REF: {image_ref!r}", file=sys.stderr)
        sys.exit(1)
    if "@" in image_ref:
        base_ref, _, inline_digest = image_ref.partition("@")
        if not base_ref or not SHA256_DIGEST_RE.fullmatch(inline_digest):
            print(f"ERROR: Invalid digest in IMAGE_REF: {image_ref!r}", file=sys.stderr)
            sys.exit(1)
    image_digest = cfg["image_digest"]
    if image_digest:
        if not SHA256_DIGEST_RE.fullmatch(image_digest):
            print(f"ERROR: Invalid IMAGE_DIGEST: {image_digest!r}", file=sys.stderr)
            sys.exit(1)
        base_ref = image_ref.split("@", 1)[0]
        if "@" in image_ref and image_ref.split("@", 1)[1] != image_digest:
            print(
                f"ERROR: Conflicting digest in IMAGE_REF ({image_ref!r}) and IMAGE_DIGEST ({image_digest!r})",
                file=sys.stderr,
            )
            sys.exit(1)
        cfg["image_ref"] = f"{base_ref}@{image_digest}"
    if not cfg["target_components"]:
        print("INFO: PROD_DEPLOY_COMPONENTS is empty; skipping production manifest update.")
        return None
    return cfg


def resolve_image_digest(image_ref, project_id, timeout=GCLOUD_TIMEOUT_SECONDS):
    if "@" in image_ref:
        return image_ref
    try:
        res = subprocess.run(
            [
                "gcloud",
                "artifacts",
                "docker",
                "images",
                "describe",
                image_ref,
                "--project",
                project_id,
                "--format=value(image_summary.digest)",
            ],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except FileNotFoundError:
        print(
            f"WARN: gcloud CLI not found; proceeding without resolved @sha256 digest for {image_ref}",
            file=sys.stderr,
        )
        return image_ref
    except subprocess.TimeoutExpired:
        print(f"ERROR: Timed out resolving Artifact Registry digest for '{image_ref}' after {timeout}s", file=sys.stderr)
        sys.exit(1)

    if res.returncode != 0:
        err = (res.stderr or "").strip()
        print(f"ERROR: Failed to resolve Artifact Registry digest for '{image_ref}': {err}", file=sys.stderr)
        sys.exit(1)

    digest = (res.stdout or "").strip()
    if not SHA256_DIGEST_RE.fullmatch(digest):
        print(
            f"ERROR: Artifact Registry returned invalid sha256 digest for '{image_ref}': {digest!r}",
            file=sys.stderr,
        )
        sys.exit(1)
    return f"{image_ref}@{digest}"


def read_github_token(secret_name, project_id, timeout=GCLOUD_TIMEOUT_SECONDS):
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
            print(f"INFO: Secret '{secret_name}' has no enabled version yet; skipping production manifest update.")
            return None
        print(f"ERROR: Failed to read secret '{secret_name}': {err}", file=sys.stderr)
        sys.exit(1)

    token = res.stdout.strip()
    if not token or any(ch.isspace() or ord(ch) < 32 for ch in token):
        print(f"ERROR: Secret '{secret_name}' does not contain a valid GitHub token.", file=sys.stderr)
        sys.exit(1)
    return token


def redact(text, token):
    s = str(text)
    return s.replace(token, "[REDACTED]") if token else s


def format_build_url(build_region, build_id, project_id):
    if not (build_region and build_id):
        return None
    return f"https://console.cloud.google.com/cloud-build/builds;region={build_region}/{build_id}?project={project_id}"


class GitHubClient:
    def __init__(self, platform_repo, token, api_base=GITHUB_API_BASE):
        self.platform_repo = platform_repo
        self.token = token
        self.api_base = api_base.rstrip("/")

    def request(self, method, path, body=None, allow_status=()):
        url = f"{self.api_base}/repos/{self.platform_repo}{path}"
        data = None if body is None else json.dumps(body).encode("utf-8")
        headers = {
            "Authorization": f"Bearer {self.token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cloud-build-app-prod-sync/1.0",
        }
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url=url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECONDS) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                if not raw.strip():
                    return resp.status, {}
                try:
                    return resp.status, json.loads(raw)
                except json.JSONDecodeError as e:
                    print(
                        f"ERROR: Invalid JSON from GitHub API {method} {path}: {redact(e, self.token)}",
                        file=sys.stderr,
                    )
                    sys.exit(1)
        except urllib.error.HTTPError as e:
            try:
                raw_err = e.read().decode("utf-8", errors="replace")[:500]
            except (TimeoutError, OSError, http.client.HTTPException):
                raw_err = ""
            safe_err = redact(raw_err, self.token)
            if e.code in allow_status:
                return e.code, safe_err
            print(f"ERROR: GitHub API {method} {path} returned HTTP {e.code}: {safe_err}", file=sys.stderr)
            sys.exit(1)
        except urllib.error.URLError as e:
            print(
                f"ERROR: Failed to reach GitHub API ({method} {path}): {redact(e.reason, self.token)}",
                file=sys.stderr,
            )
            sys.exit(1)
        except (TimeoutError, OSError, http.client.HTTPException) as e:
            print(
                f"ERROR: I/O error calling GitHub API ({method} {path}): {redact(e, self.token)}",
                file=sys.stderr,
            )
            sys.exit(1)

    def get_file(self, rel_path, ref):
        q_path = urllib.parse.quote(rel_path, safe="/")
        q_ref = urllib.parse.quote(ref, safe="")
        status, payload = self.request("GET", f"/contents/{q_path}?ref={q_ref}", allow_status=(404,))
        if status == 404:
            return None
        if not isinstance(payload, dict):
            print(f"ERROR: Unexpected GitHub contents response for {rel_path}", file=sys.stderr)
            sys.exit(1)
        if payload.get("encoding") == "base64" and payload.get("content") is not None:
            return base64.b64decode(payload["content"]).decode("utf-8")
        blob_sha = payload.get("sha")
        if blob_sha:
            _, blob = self.request("GET", f"/git/blobs/{blob_sha}")
            if isinstance(blob, dict) and blob.get("encoding") == "base64" and blob.get("content") is not None:
                return base64.b64decode(blob["content"]).decode("utf-8")
        print(f"ERROR: Could not decode file content for {rel_path}", file=sys.stderr)
        sys.exit(1)


def is_ignored(line):
    s = line.strip()
    return (not s) or s.startswith("#")


def indent_of(line):
    return len(line) - len(line.lstrip(" "))


def split_kv(text):
    s = text.rstrip("\r\n")
    if s.startswith("- ") or s == "-":
        return None, None
    m = re.fullmatch(r"([A-Za-z0-9_.-]+)[ \t]*:(?:[ \t]+(.*)|([ \t]*))", s)
    if not m:
        return None, None
    return m.group(1), (m.group(2) if m.group(2) is not None else "")


def parse_yaml_scalar(raw):
    s = raw.strip()
    if not s:
        return None, ""
    if s.startswith('"'):
        m = re.fullmatch(r'"((?:[^"\\]|\\.)*)"([ \t]*(?:#.*)?)', s)
        if not m:
            return None, ""
        val = m.group(1).replace('\\"', '"').replace("\\\\", "\\")
        tr = m.group(2).rstrip(" \t")
        return val, (tr if "#" in tr else "")
    if s.startswith("'"):
        m = re.fullmatch(r"'((?:[^']|'')*)'([ \t]*(?:#.*)?)", s)
        if not m:
            return None, ""
        val = m.group(1).replace("''", "'")
        tr = m.group(2).rstrip(" \t")
        return val, (tr if "#" in tr else "")
    m_cmt = re.search(r"[ \t]+#.*", s)
    if m_cmt:
        val = s[: m_cmt.start()].rstrip(" \t")
        tr = m_cmt.group(0).rstrip(" \t")
    else:
        val, tr = s, ""
    if not val or val in ("|", ">", "|-", ">-", "|+", ">+"):
        return None, ""
    return val, tr


def split_yaml_docs(lines):
    docs, cur_start = [], 0
    for i, line in enumerate(lines):
        if indent_of(line) == 0:
            s = line.strip()
            if s in ("---", "...") or s.startswith("--- ") or s.startswith("... "):
                if i > cur_start:
                    docs.append((cur_start, i))
                cur_start = i + 1
    if cur_start < len(lines):
        docs.append((cur_start, len(lines)))
    return docs


def find_top_block(lines, doc_start, doc_end, target_key):
    for i in range(doc_start, doc_end):
        if is_ignored(lines[i]) or indent_of(lines[i]) != 0:
            continue
        k, v = split_kv(lines[i])
        if k == target_key and (not v.strip() or v.strip().startswith("#")):
            end = doc_end
            for j in range(i + 1, doc_end):
                if not is_ignored(lines[j]) and indent_of(lines[j]) == 0:
                    end = j
                    break
            return i + 1, end
    return None


def _parse_doc_header(lines, doc_start, doc_end):
    doc_api = doc_kind = ""
    for i in range(doc_start, doc_end):
        if is_ignored(lines[i]) or indent_of(lines[i]) != 0:
            continue
        k, v = split_kv(lines[i])
        if k == "apiVersion":
            doc_api = parse_yaml_scalar(v)[0] or ""
        elif k == "kind":
            doc_kind = parse_yaml_scalar(v)[0] or ""
    return doc_api, doc_kind


def _find_metadata_name(lines, doc_start, doc_end, default_name):
    meta_rng = find_top_block(lines, doc_start, doc_end, "metadata")
    if not meta_rng:
        return default_name
    meta_indent = None
    for i in range(*meta_rng):
        if is_ignored(lines[i]):
            continue
        ind = indent_of(lines[i])
        meta_indent = ind if meta_indent is None else meta_indent
        if ind == meta_indent:
            k, v = split_kv(lines[i][ind:])
            if k == "name":
                return parse_yaml_scalar(v)[0] or default_name
    return default_name


def _find_components_range(lines, spec_start, spec_end):
    spec_indent = None
    for i in range(spec_start, spec_end):
        if is_ignored(lines[i]):
            continue
        ind = indent_of(lines[i])
        spec_indent = ind if spec_indent is None else spec_indent
        if ind == spec_indent:
            k, v = split_kv(lines[i][ind:])
            if k == "components" and (not v.strip() or v.strip().startswith("#")):
                cend = spec_end
                for j in range(i + 1, spec_end):
                    if is_ignored(lines[j]):
                        continue
                    jind = indent_of(lines[j])
                    js = lines[j][jind:].rstrip("\r\n")
                    if jind < spec_indent or (jind == spec_indent and not (js.startswith("- ") or js == "-")):
                        cend = j
                        break
                return i + 1, cend
    return None


def _extract_component_items(lines, comp_start, comp_end):
    dash_indent, item_starts = None, []
    for i in range(comp_start, comp_end):
        if is_ignored(lines[i]):
            continue
        ind = indent_of(lines[i])
        rest = lines[i][ind:].rstrip("\r\n")
        if dash_indent is None:
            if not (rest.startswith("- ") or rest == "-"):
                break
            dash_indent = ind
        if ind == dash_indent and (rest.startswith("- ") or rest == "-"):
            item_starts.append(i)
    return dash_indent, item_starts


def _parse_component_fields(lines, blk_start, blk_end, dash_indent):
    after_dash = lines[blk_start][dash_indent + 1 :]
    direct_fields, field_indent = [], None
    if after_dash.strip() and not after_dash.lstrip(" ").startswith("#"):
        field_indent = dash_indent + 1 + len(after_dash) - len(after_dash.lstrip(" "))
        direct_fields.append((blk_start, after_dash.lstrip(" ")))
    for i in range(blk_start + 1, blk_end):
        if is_ignored(lines[i]):
            continue
        ind = indent_of(lines[i])
        field_indent = ind if field_indent is None else field_indent
        if ind == field_indent:
            direct_fields.append((i, lines[i][ind:]))

    comp_name = prop_rng = None
    for fpos, (fidx, ftext) in enumerate(direct_fields):
        k, v = split_kv(ftext)
        if k == "name":
            comp_name = parse_yaml_scalar(v)[0]
        elif k == "properties" and (not v.strip() or v.strip().startswith("#")):
            next_idx = direct_fields[fpos + 1][0] if fpos + 1 < len(direct_fields) else blk_end
            prop_rng = (fidx + 1, next_idx)
    return comp_name, field_indent, prop_rng


def _update_component_image(lines, prop_rng, field_indent, new_image):
    prop_indent = None
    for i in range(*prop_rng):
        if is_ignored(lines[i]):
            continue
        ind = indent_of(lines[i])
        if prop_indent is None:
            if ind <= field_indent:
                break
            prop_indent = ind
        if ind == prop_indent:
            k, v = split_kv(lines[i][ind:])
            if k == "image":
                old_img, trailing = parse_yaml_scalar(v)
                if old_img is None:
                    return None
                if old_img != new_image:
                    nl = "\r\n" if lines[i].endswith("\r\n") else ("\n" if lines[i].endswith("\n") else "")
                    lines[i] = f'{" " * prop_indent}image: "{new_image}"{trailing}{nl}'
                return old_img
    return None


def update_application_yaml(yaml_text, targets, new_image, app_name, app_yaml_path):
    lines = yaml_text.splitlines(keepends=True)
    target_set = set(targets)
    matched, changes = {}, {}
    app_meta_name = app_name
    found_app_doc = False

    for doc_start, doc_end in split_yaml_docs(lines):
        doc_api, doc_kind = _parse_doc_header(lines, doc_start, doc_end)
        if doc_kind != "Application" or not doc_api.startswith("core.oam.dev/"):
            continue

        found_app_doc = True
        app_meta_name = _find_metadata_name(lines, doc_start, doc_end, app_meta_name)
        spec_rng = find_top_block(lines, doc_start, doc_end, "spec")
        if not spec_rng:
            break
        comp_rng = _find_components_range(lines, *spec_rng)
        if not comp_rng:
            break
        cs, ce = comp_rng
        dash_indent, item_starts = _extract_component_items(lines, cs, ce)

        for idx_pos, blk_start in enumerate(item_starts):
            blk_end = item_starts[idx_pos + 1] if idx_pos + 1 < len(item_starts) else ce
            comp_name, field_indent, prop_rng = _parse_component_fields(lines, blk_start, blk_end, dash_indent)
            if comp_name not in target_set or not prop_rng:
                continue
            old_img = _update_component_image(lines, prop_rng, field_indent, new_image)
            if old_img is None:
                continue
            matched[comp_name] = old_img
            if old_img != new_image:
                changes[comp_name] = (old_img, new_image)
        break

    if not found_app_doc:
        print(f"ERROR: No KubeVela Application document found in {app_yaml_path}", file=sys.stderr)
        sys.exit(1)
    missing = [c for c in targets if c not in matched]
    if missing:
        print(f"ERROR: Component(s) {missing} with properties.image not found in {app_yaml_path}", file=sys.stderr)
        sys.exit(1)
    return "".join(lines), app_meta_name, changes


def update_result_json(json_text, app_meta_name, changes, rel_path=""):
    try:
        data = json.loads(json_text)
    except json.JSONDecodeError as e:
        print(f"WARN: Skipping malformed JSON in {rel_path or '_result.json'}: {e}", file=sys.stderr)
        return None
    if not isinstance(data, list):
        return None

    updated_comps = set()
    drifted_comps = []
    for obj in data:
        if not isinstance(obj, dict) or obj.get("kind") != "Application":
            continue
        if not str(obj.get("apiVersion", "")).startswith("core.oam.dev/"):
            continue
        if (obj.get("metadata") or {}).get("name") != app_meta_name:
            continue
        comps = (obj.get("spec") or {}).get("components")
        if not isinstance(comps, list):
            continue
        for comp in comps:
            if not isinstance(comp, dict) or comp.get("name") not in changes:
                continue
            old_img, new_img = changes[comp["name"]]
            props = comp.get("properties")
            if isinstance(props, dict) and props.get("image") == old_img:
                props["image"] = new_img
                updated_comps.add(comp["name"])
            else:
                drifted_comps.append(comp["name"])

    if drifted_comps or (changes and not updated_comps):
        label = rel_path or "_result.json"
        missing_or_drifted = sorted(set(changes.keys()) - updated_comps)
        print(
            f"WARN: {label} appears drifted from application.yaml for component(s) {missing_or_drifted}; "
            "hydrate.yml will reconcile on PR if needed.",
            file=sys.stderr,
        )
    if not updated_comps:
        return None
    return json.dumps(data, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def run_sync(cfg, gh, retry_sleep=time.sleep):
    app_name = cfg["app_name"]
    commit_sha = cfg["commit_sha"]
    image_ref = cfg["image_ref"]
    deploy_mode = cfg["deploy_mode"]
    target_components = cfg["target_components"]
    platform_owner = cfg["platform_repo"].split("/", 1)[0]
    short_sha = commit_sha[:7]
    pr_branch = f"chore/bump-{app_name}-image"
    app_yaml_path = f"components/apps/{app_name}/base/application.yaml"
    result_json_paths = (
        f"components/apps/{app_name}/base/_result.json",
        f"components/apps/{app_name}/overlays/production/_result.json",
    )
    pr_title = f"chore({app_name}): イメージを sha-{short_sha} へ更新"
    build_url = format_build_url(cfg["build_region"], cfg["build_id"], cfg["project_id"])
    max_attempts = 3 if deploy_mode == "direct" else 1

    for attempt in range(1, max_attempts + 1):
        _, main_ref = gh.request("GET", "/git/ref/heads/main")
        main_sha = main_ref["object"]["sha"]
        _, main_commit = gh.request("GET", f"/git/commits/{main_sha}")
        base_tree_sha = main_commit["tree"]["sha"]

        app_yaml = gh.get_file(app_yaml_path, main_sha)
        if app_yaml is None:
            print(f"INFO: {app_yaml_path} not found on main (app not promoted to production yet); skipping.")
            return

        new_app_yaml, app_meta_name, changes = update_application_yaml(
            app_yaml, target_components, image_ref, app_name, app_yaml_path
        )
        if not changes:
            print(f"INFO: All target components {target_components} already use {image_ref}; no update needed.")
            return

        updated_files = {app_yaml_path: new_app_yaml}
        for rpath in result_json_paths:
            raw_json = gh.get_file(rpath, main_sha)
            if raw_json is None:
                continue
            new_json = update_result_json(raw_json, app_meta_name, changes, rel_path=rpath)
            if new_json is not None and new_json != raw_json:
                updated_files[rpath] = new_json

        existing_pr = None
        if deploy_mode == "pr":
            head_query = urllib.parse.quote(f"{platform_owner}:{pr_branch}", safe="")
            _, open_prs = gh.request("GET", f"/pulls?state=open&head={head_query}&base=main")
            existing_pr = open_prs[0] if isinstance(open_prs, list) and open_prs else None
            if existing_pr and existing_pr.get("title") == pr_title:
                pr_head_sha = (existing_pr.get("head") or {}).get("sha", "")
                if pr_head_sha and all(gh.get_file(p, pr_head_sha) == content for p, content in updated_files.items()):
                    print(f"INFO: Open PR #{existing_pr['number']} already up to date with {image_ref}; skipping.")
                    return

        tree_entries = []
        for rel_path, content in updated_files.items():
            _, blob = gh.request("POST", "/git/blobs", {"content": content, "encoding": "utf-8"})
            tree_entries.append({"path": rel_path, "mode": "100644", "type": "blob", "sha": blob["sha"]})

        _, new_tree = gh.request("POST", "/git/trees", {"base_tree": base_tree_sha, "tree": tree_entries})

        commit_lines = [
            pr_title,
            "",
            f"App: {app_name}",
            f"Commit: {commit_sha}",
            f"Components: {', '.join(changes.keys())}",
        ]
        if build_url:
            commit_lines.append(f"Build: {build_url}")
        _, new_commit = gh.request(
            "POST",
            "/git/commits",
            {"message": "\n".join(commit_lines), "tree": new_tree["sha"], "parents": [main_sha]},
        )
        new_commit_sha = new_commit["sha"]

        if deploy_mode == "direct":
            patch_status, patch_resp = gh.request(
                "PATCH",
                "/git/refs/heads/main",
                {"sha": new_commit_sha, "force": False},
                allow_status=(409, 422),
            )
            if patch_status == 200:
                print(
                    f"Committed directly to main ({new_commit_sha[:7]}) for {app_name} "
                    f"({list(changes.keys())} -> {image_ref})"
                )
                return
            resp_lower = str(patch_resp).lower()
            is_retryable = patch_status == 409 or (
                patch_status == 422 and "protected" not in resp_lower and "pull request" not in resp_lower
            )
            if is_retryable and attempt < max_attempts:
                print(f"INFO: main advanced concurrently (HTTP {patch_status}); retrying ({attempt}/{max_attempts})...")
                retry_sleep(attempt)
                continue
            print(
                f"ERROR: Failed to fast-forward main (HTTP {patch_status}, attempt {attempt}/{max_attempts}): {patch_resp}",
                file=sys.stderr,
            )
            sys.exit(1)

        ref_status, ref_payload = gh.request("GET", f"/git/ref/heads/{pr_branch}", allow_status=(404,))
        exact_branch_exists = (
            ref_status == 200
            and isinstance(ref_payload, dict)
            and ref_payload.get("ref") == f"refs/heads/{pr_branch}"
        )
        if exact_branch_exists:
            gh.request("PATCH", f"/git/refs/heads/{pr_branch}", {"sha": new_commit_sha, "force": True})
            created_branch = False
        else:
            gh.request("POST", "/git/refs", {"ref": f"refs/heads/{pr_branch}", "sha": new_commit_sha})
            created_branch = True

        rows = "\n".join(f"| `{c}` | `{old}` | `{new}` |" for c, (old, new) in changes.items())
        build_meta = [f"- **対象アプリ**: `{app_name}` (`prod-{app_name}`)", f"- **コミット SHA**: `{commit_sha}`"]
        if cfg["branch_built"]:
            build_meta.append(f"- **ビルド元ブランチ**: `{cfg['branch_built']}`")
        if build_url:
            build_meta.append(f"- **Cloud Build ログ**: [ビルド詳細を開く]({build_url})")

        pr_body = "\n".join(
            [
                "Cloud Build のアプリビルド完了に伴い、本番コンテナイメージを更新する自動 PR です（Dev 環境の起動有無に関わらず自動作成されます）。",
                "",
                *build_meta,
                "",
                "## 更新対象コンポーネント",
                "",
                "| コンポーネント | 更新前 | 更新後 |",
                "| :------------- | :----- | :----- |",
                rows,
                "",
                "## マージ後の反映",
                "",
                f"- この PR を `main` へマージすると `manifest-sync` Cloud Build → Config Sync 経由で `prod-{app_name}` へ自動反映されます。",
                "- マージ前に追加コミットが push された場合は、この PR ブランチが最新コミットへ自動更新されます。",
            ]
        )

        if existing_pr:
            _, pr = gh.request("PATCH", f"/pulls/{existing_pr['number']}", {"title": pr_title, "body": pr_body})
            print(f"Updated PR #{pr['number']}: {pr.get('html_url', '')}")
        else:
            pr_status, pr = gh.request(
                "POST",
                "/pulls",
                {"title": pr_title, "head": pr_branch, "base": "main", "body": pr_body},
                allow_status=(400, 403, 404, 422),
            )
            if pr_status not in (200, 201):
                if created_branch:
                    gh.request("DELETE", f"/git/refs/heads/{pr_branch}", allow_status=(404, 422))
                print(f"ERROR: Failed to create Pull Request (HTTP {pr_status}): {pr}", file=sys.stderr)
                sys.exit(1)
            print(f"Created PR #{pr['number']}: {pr.get('html_url', '')}")


def main():
    cfg = load_config()
    if cfg is None:
        sys.exit(0)
    token = read_github_token(cfg["secret_name"], cfg["project_id"])
    if token is None:
        sys.exit(0)
    cfg["image_ref"] = resolve_image_digest(cfg["image_ref"], cfg["project_id"])
    gh = GitHubClient(cfg["platform_repo"], token)
    run_sync(cfg, gh)


if __name__ == "__main__":
    main()
