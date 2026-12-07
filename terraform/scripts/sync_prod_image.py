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
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

secret_name = os.environ["GITHUB_TOKEN_SECRET"]
project_id = os.environ["PROJECT_ID"]
platform_repo = os.environ["PLATFORM_REPO"].strip()
app_name = os.environ["APP_NAME"].strip()
branch_built = os.environ.get("BRANCH_NAME", "").strip()
commit_sha = os.environ.get("COMMIT_SHA", "").strip()
image_ref = os.environ["IMAGE_REF"].strip()
build_id = os.environ.get("BUILD_ID", "").strip()
build_region = os.environ.get("BUILD_REGION", "").strip()
deploy_mode = os.environ.get("PROD_DEPLOY_MODE", "pr").strip()
target_components = [c.strip() for c in os.environ["PROD_DEPLOY_COMPONENTS"].split(",") if c.strip()]

if deploy_mode not in ("pr", "direct"):
    print(f"ERROR: Invalid PROD_DEPLOY_MODE: {deploy_mode!r}", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[0-9a-f]{40}", commit_sha):
    print(f"INFO: COMMIT_SHA ({commit_sha!r}) is not a 40-char hex SHA; skipping production manifest update.")
    sys.exit(0)
if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,47}[a-z0-9])?", app_name):
    print(f"ERROR: Invalid APP_NAME: {app_name!r}", file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?/[A-Za-z0-9._-]+", platform_repo):
    print(f"ERROR: Invalid PLATFORM_REPO: {platform_repo!r}", file=sys.stderr)
    sys.exit(1)
if not image_ref or any(ch.isspace() or ch in "\"'\\" or ord(ch) < 32 for ch in image_ref):
    print(f"ERROR: Invalid IMAGE_REF: {image_ref!r}", file=sys.stderr)
    sys.exit(1)
if not target_components:
    print("INFO: PROD_DEPLOY_COMPONENTS is empty; skipping production manifest update.")
    sys.exit(0)

res = subprocess.run(
    ["gcloud", "secrets", "versions", "access", "latest", "--secret", secret_name, "--project", project_id],
    capture_output=True,
    text=True,
)
if res.returncode != 0:
    err = (res.stderr or "").strip()
    if any(k in err for k in ("NOT_FOUND", "not found", "no versions", "DESTROYED", "DISABLED")):
        print(f"INFO: Secret '{secret_name}' has no enabled version yet; skipping production manifest update.")
        sys.exit(0)
    print(f"ERROR: Failed to read secret '{secret_name}': {err}", file=sys.stderr)
    sys.exit(1)

token = res.stdout.strip()
if not token or any(ch.isspace() or ord(ch) < 32 for ch in token):
    print(f"ERROR: Secret '{secret_name}' does not contain a valid GitHub token.", file=sys.stderr)
    sys.exit(1)

platform_owner = platform_repo.split("/", 1)[0]
short_sha = commit_sha[:7]
pr_branch = f"chore/bump-{app_name}-image"
app_yaml_path = f"components/apps/{app_name}/base/application.yaml"
result_json_paths = (
    f"components/apps/{app_name}/base/_result.json",
    f"components/apps/{app_name}/overlays/production/_result.json",
)


def redact(text):
    return text.replace(token, "[REDACTED]")


def gh_api(method, path, body=None, allow_status=()):
    url = f"https://api.github.com/repos/{platform_repo}{path}"
    data = None if body is None else json.dumps(body).encode("utf-8")
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "cloud-build-app-prod-sync/1.0",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url=url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, (json.loads(raw) if raw.strip() else {})
    except urllib.error.HTTPError as e:
        raw = redact(e.read().decode("utf-8", errors="replace")[:500])
        if e.code in allow_status:
            return e.code, raw
        print(f"ERROR: GitHub API {method} {path} returned HTTP {e.code}: {raw}", file=sys.stderr)
        sys.exit(1)
    except urllib.error.URLError as e:
        print(f"ERROR: Failed to reach GitHub API ({method} {path}): {redact(str(e.reason))}", file=sys.stderr)
        sys.exit(1)


def get_repo_file(rel_path, ref):
    q_path = urllib.parse.quote(rel_path, safe="/")
    q_ref = urllib.parse.quote(ref, safe="")
    status, payload = gh_api("GET", f"/contents/{q_path}?ref={q_ref}", allow_status=(404,))
    if status == 404:
        return None
    if not isinstance(payload, dict):
        print(f"ERROR: Unexpected GitHub contents response for {rel_path}", file=sys.stderr)
        sys.exit(1)
    if payload.get("encoding") == "base64" and payload.get("content"):
        return base64.b64decode(payload["content"]).decode("utf-8")
    blob_sha = payload.get("sha")
    if blob_sha:
        _, blob = gh_api("GET", f"/git/blobs/{blob_sha}")
        if isinstance(blob, dict) and blob.get("encoding") == "base64" and blob.get("content"):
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


def update_application_yaml(yaml_text, targets, new_image):
    lines = yaml_text.splitlines(keepends=True)
    target_set = set(targets)
    matched, changes = {}, {}
    app_meta_name = app_name
    found_app_doc = False

    for doc_start, doc_end in split_yaml_docs(lines):
        doc_api = doc_kind = ""
        for i in range(doc_start, doc_end):
            if is_ignored(lines[i]) or indent_of(lines[i]) != 0:
                continue
            k, v = split_kv(lines[i])
            if k == "apiVersion":
                doc_api = parse_yaml_scalar(v)[0] or ""
            elif k == "kind":
                doc_kind = parse_yaml_scalar(v)[0] or ""
        if doc_kind != "Application" or not doc_api.startswith("core.oam.dev/"):
            continue

        found_app_doc = True
        meta_rng = find_top_block(lines, doc_start, doc_end, "metadata")
        if meta_rng:
            meta_indent = None
            for i in range(*meta_rng):
                if is_ignored(lines[i]):
                    continue
                ind = indent_of(lines[i])
                meta_indent = ind if meta_indent is None else meta_indent
                if ind == meta_indent:
                    k, v = split_kv(lines[i][ind:])
                    if k == "name":
                        app_meta_name = parse_yaml_scalar(v)[0] or app_meta_name
                        break

        spec_rng = find_top_block(lines, doc_start, doc_end, "spec")
        if not spec_rng:
            continue
        ss, se = spec_rng
        spec_indent = comp_rng = None
        for i in range(ss, se):
            if is_ignored(lines[i]):
                continue
            ind = indent_of(lines[i])
            spec_indent = ind if spec_indent is None else spec_indent
            if ind == spec_indent:
                k, v = split_kv(lines[i][ind:])
                if k == "components" and (not v.strip() or v.strip().startswith("#")):
                    cend = se
                    for j in range(i + 1, se):
                        if is_ignored(lines[j]):
                            continue
                        jind = indent_of(lines[j])
                        js = lines[j][jind:].rstrip("\r\n")
                        if jind < spec_indent or (jind == spec_indent and not (js.startswith("- ") or js == "-")):
                            cend = j
                            break
                    comp_rng = (i + 1, cend)
                    break

        if not comp_rng:
            continue
        cs, ce = comp_rng
        dash_indent, item_starts = None, []
        for i in range(cs, ce):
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

        for idx_pos, blk_start in enumerate(item_starts):
            blk_end = item_starts[idx_pos + 1] if idx_pos + 1 < len(item_starts) else ce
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

            if comp_name not in target_set or not prop_rng:
                continue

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
                            break
                        matched[comp_name] = old_img
                        if old_img != new_image:
                            nl = "\r\n" if lines[i].endswith("\r\n") else ("\n" if lines[i].endswith("\n") else "")
                            lines[i] = f'{" " * prop_indent}image: "{new_image}"{trailing}{nl}'
                            changes[comp_name] = (old_img, new_image)
                        break
        break

    if not found_app_doc:
        print(f"ERROR: No KubeVela Application document found in {app_yaml_path}", file=sys.stderr)
        sys.exit(1)
    missing = [c for c in targets if c not in matched]
    if missing:
        print(f"ERROR: Component(s) {missing} with properties.image not found in {app_yaml_path}", file=sys.stderr)
        sys.exit(1)
    return "".join(lines), app_meta_name, changes


def update_result_json(json_text, app_meta_name, changes):
    data = json.loads(json_text)
    if not isinstance(data, list):
        return None
    modified = False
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
                modified = True
    if not modified:
        return None
    return json.dumps(data, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


pr_title = f"chore({app_name}): イメージを sha-{short_sha} へ更新"
max_attempts = 3 if deploy_mode == "direct" else 1

for attempt in range(1, max_attempts + 1):
    _, main_ref = gh_api("GET", "/git/ref/heads/main")
    main_sha = main_ref["object"]["sha"]
    _, main_commit = gh_api("GET", f"/git/commits/{main_sha}")
    base_tree_sha = main_commit["tree"]["sha"]

    app_yaml = get_repo_file(app_yaml_path, main_sha)
    if app_yaml is None:
        print(f"INFO: {app_yaml_path} not found on main (app not promoted to production yet); skipping.")
        sys.exit(0)

    new_app_yaml, app_meta_name, changes = update_application_yaml(app_yaml, target_components, image_ref)
    if not changes:
        print(f"INFO: All target components {target_components} already use {image_ref}; no update needed.")
        sys.exit(0)

    updated_files = {app_yaml_path: new_app_yaml}
    for rpath in result_json_paths:
        raw_json = get_repo_file(rpath, main_sha)
        if raw_json is None:
            continue
        new_json = update_result_json(raw_json, app_meta_name, changes)
        if new_json is not None and new_json != raw_json:
            updated_files[rpath] = new_json

    existing_pr = None
    if deploy_mode == "pr":
        head_query = urllib.parse.quote(f"{platform_owner}:{pr_branch}", safe="")
        _, open_prs = gh_api("GET", f"/pulls?state=open&head={head_query}&base=main")
        existing_pr = open_prs[0] if isinstance(open_prs, list) and open_prs else None
        if existing_pr and existing_pr.get("title") == pr_title:
            pr_head_sha = (existing_pr.get("head") or {}).get("sha", "")
            if pr_head_sha and all(get_repo_file(p, pr_head_sha) == content for p, content in updated_files.items()):
                print(f"INFO: Open PR #{existing_pr['number']} already up to date with {image_ref}; skipping.")
                sys.exit(0)

    tree_entries = []
    for rel_path, content in updated_files.items():
        _, blob = gh_api("POST", "/git/blobs", {"content": content, "encoding": "utf-8"})
        tree_entries.append({"path": rel_path, "mode": "100644", "type": "blob", "sha": blob["sha"]})

    _, new_tree = gh_api("POST", "/git/trees", {"base_tree": base_tree_sha, "tree": tree_entries})

    commit_lines = [
        pr_title,
        "",
        f"App: {app_name}",
        f"Commit: {commit_sha}",
        f"Components: {', '.join(changes.keys())}",
    ]
    if build_id and build_region:
        commit_lines.append(
            f"Build: https://console.cloud.google.com/cloud-build/builds;region={build_region}/{build_id}?project={project_id}"
        )
    _, new_commit = gh_api(
        "POST",
        "/git/commits",
        {"message": "\n".join(commit_lines), "tree": new_tree["sha"], "parents": [main_sha]},
    )
    new_commit_sha = new_commit["sha"]

    if deploy_mode == "direct":
        patch_status, patch_resp = gh_api(
            "PATCH",
            "/git/refs/heads/main",
            {"sha": new_commit_sha, "force": False},
            allow_status=(409, 422),
        )
        if patch_status == 200:
            print(
                f"Committed directly to main ({new_commit_sha[:7]}) for {app_name} ({list(changes.keys())} -> {image_ref})"
            )
            sys.exit(0)
        resp_lower = str(patch_resp).lower()
        is_retryable = patch_status == 409 or (
            patch_status == 422 and "protected" not in resp_lower and "pull request" not in resp_lower
        )
        if is_retryable and attempt < max_attempts:
            print(f"INFO: main advanced concurrently (HTTP {patch_status}); retrying ({attempt}/{max_attempts})...")
            time.sleep(attempt)
            continue
        print(
            f"ERROR: Failed to fast-forward main (HTTP {patch_status}, attempt {attempt}/{max_attempts}): {patch_resp}",
            file=sys.stderr,
        )
        sys.exit(1)

    ref_status, _ = gh_api("GET", f"/git/ref/heads/{pr_branch}", allow_status=(404,))
    if ref_status == 200:
        gh_api("PATCH", f"/git/refs/heads/{pr_branch}", {"sha": new_commit_sha, "force": True})
        created_branch = False
    else:
        gh_api("POST", "/git/refs", {"ref": f"refs/heads/{pr_branch}", "sha": new_commit_sha})
        created_branch = True

    rows = "\n".join(f"| `{c}` | `{old}` | `{new}` |" for c, (old, new) in changes.items())
    build_meta = [f"- **対象アプリ**: `{app_name}` (`prod-{app_name}`)", f"- **コミット SHA**: `{commit_sha}`"]
    if branch_built:
        build_meta.append(f"- **ビルド元ブランチ**: `{branch_built}`")
    if build_id and build_region:
        build_url = f"https://console.cloud.google.com/cloud-build/builds;region={build_region}/{build_id}?project={project_id}"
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
        _, pr = gh_api("PATCH", f"/pulls/{existing_pr['number']}", {"title": pr_title, "body": pr_body})
        print(f"Updated PR #{pr['number']}: {pr.get('html_url', '')}")
    else:
        pr_status, pr = gh_api(
            "POST",
            "/pulls",
            {"title": pr_title, "head": pr_branch, "base": "main", "body": pr_body},
            allow_status=(400, 403, 404, 422),
        )
        if pr_status not in (200, 201):
            if created_branch:
                gh_api("DELETE", f"/git/refs/heads/{pr_branch}", allow_status=(404, 422))
            print(f"ERROR: Failed to create Pull Request (HTTP {pr_status}): {pr}", file=sys.stderr)
            sys.exit(1)
        print(f"Created PR #{pr['number']}: {pr.get('html_url', '')}")
