# =============================================================================
# アプリ用 Artifact Registry と Cloud Build トリガー（GCP 完結ビルド）
#
# GitHub Actions を使わずに、Cloud Build 第 2 世代 GitHub 接続経由でアプリの
# コンテナイメージをビルドし、プライベートな Artifact Registry（apps）へ push する。
#
# セキュリティ分離:
#   - プラットフォーム用 config-sync-repo（gitops.tf）とは別リポジトリ・別 SA にする。
#   - app-builder-sa に付与するのは apps リポジトリ限定の artifactregistry.writer、
#     logging.logWriter、cloudbuild.readTokenAccessor、Dev 自動デプロイ有効時の
#     Webhook 用 Secret（velaux-webhook-*）限定の secretmanager.secretAccessor、
#     および本番イメージ自動更新有効時（prod_deploy_components 指定時）の
#     vela-promote-github-token 限定の secretmanager.secretAccessor のみ
#     （roles/cloudbuild.builds.builder は付けない）。
#   - GKE ノード SA（gke-node）は iam.tf で roles/artifactregistry.reader を持つため、
#     Private リポジトリからビルドしたイメージも imagePullSecrets 不要で pull できる。
#   - Kyverno の artifact-registry-mirror（clusterpolicy-registry-mirror.yaml）は
#     *.pkg.dev を書き換えないため、asia-northeast1-docker.pkg.dev/<project>/apps/<app> を
#     そのまま VelaUX のコンテナイメージ欄へ指定できる。
# =============================================================================

locals {
  apps_registry_prefix = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.apps.repository_id}"

  # 本番イメージ自動更新（Cloud Build -> GitHub k8s-platform）を有効にするアプリの一覧
  prod_deploy_apps = {
    for k, v in var.app_build_triggers : k => v
    if length(v.prod_deploy_components) > 0
  }

  # Cloud Build の notify-velaux ステップで実行する Python スクリプト。
  # NOTE: Cloud Build のインライン step.args は `$VAR` を置換対象とみなすため、
  #       このスクリプト内には `$` を一切含めないこと（環境変数は os.environ で参照する）。
  velaux_webhook_notify_script = <<-PY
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
        token = raw_token[len(prefix):]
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
  PY

  # Cloud Build の sync-prod-image ステップで実行する Python スクリプト。
  # Dev 環境が停止・削除されていても、components/apps/<app>/base/application.yaml と
  # base / overlays/production の _result.json を :sha-<commit> へ更新する。
  # - PROD_DEPLOY_MODE="pr"（既定）: 単一ローリングブランチ chore/bump-<app>-image で PR を作成・更新
  # - PROD_DEPLOY_MODE="direct": PR を作らず main へ fast-forward コミット（force=False・競合リトライ付き）
  # NOTE: Cloud Build のインライン step.args は `$VAR` を置換対象とみなすため、
  #       このスクリプト内には `$` を一切含めないこと（環境変数は os.environ で参照する）。
  prod_image_sync_script = <<-PY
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
            "User-Agent": "cloud-build-app-prod-pr/1.0",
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
            val = s
            tr = ""
        if not val or val in ("|", ">", "|-", ">-", "|+", ">+"):
            return None, ""
        return val, tr


    def split_yaml_docs(lines):
        docs = []
        cur_start = 0
        for i, line in enumerate(lines):
            if indent_of(line) == 0:
                s = line.strip()
                if s == "---" or s.startswith("--- "):
                    if i > cur_start:
                        docs.append((cur_start, i))
                    cur_start = i + 1
                elif s == "..." or s.startswith("... "):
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
        matched = {}
        changes = {}
        app_meta_name = app_name
        found_app_doc = False

        for doc_start, doc_end in split_yaml_docs(lines):
            doc_api = ""
            doc_kind = ""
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
                ms, me = meta_rng
                meta_indent = None
                for i in range(ms, me):
                    if is_ignored(lines[i]):
                        continue
                    ind = indent_of(lines[i])
                    if meta_indent is None:
                        meta_indent = ind
                    if ind == meta_indent:
                        k, v = split_kv(lines[i][ind:])
                        if k == "name":
                            parsed = parse_yaml_scalar(v)[0]
                            if parsed:
                                app_meta_name = parsed
                            break

            spec_rng = find_top_block(lines, doc_start, doc_end, "spec")
            if not spec_rng:
                continue
            ss, se = spec_rng
            spec_indent = None
            comp_rng = None
            for i in range(ss, se):
                if is_ignored(lines[i]):
                    continue
                ind = indent_of(lines[i])
                if spec_indent is None:
                    spec_indent = ind
                if ind == spec_indent:
                    k, v = split_kv(lines[i][ind:])
                    if k == "components" and (not v.strip() or v.strip().startswith("#")):
                        cend = se
                        for j in range(i + 1, se):
                            if is_ignored(lines[j]):
                                continue
                            jind = indent_of(lines[j])
                            js = lines[j][jind:].rstrip("\r\n")
                            if jind < spec_indent:
                                cend = j
                                break
                            if jind == spec_indent and not (js.startswith("- ") or js == "-"):
                                cend = j
                                break
                        comp_rng = (i + 1, cend)
                        break

            if not comp_rng:
                continue
            cs, ce = comp_rng
            dash_indent = None
            item_starts = []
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
                direct_fields = []
                field_indent = None
                if after_dash.strip() and not after_dash.lstrip(" ").startswith("#"):
                    extra_ws = len(after_dash) - len(after_dash.lstrip(" "))
                    field_indent = dash_indent + 1 + extra_ws
                    direct_fields.append((blk_start, after_dash.lstrip(" ")))
                for i in range(blk_start + 1, blk_end):
                    if is_ignored(lines[i]):
                        continue
                    ind = indent_of(lines[i])
                    if field_indent is None:
                        field_indent = ind
                    if ind == field_indent:
                        direct_fields.append((i, lines[i][ind:]))

                comp_name = None
                prop_rng = None
                for fpos, (fidx, ftext) in enumerate(direct_fields):
                    k, v = split_kv(ftext)
                    if k == "name":
                        comp_name = parse_yaml_scalar(v)[0]
                    elif k == "properties" and (not v.strip() or v.strip().startswith("#")):
                        next_idx = direct_fields[fpos + 1][0] if fpos + 1 < len(direct_fields) else blk_end
                        prop_rng = (fidx + 1, next_idx)

                if comp_name not in target_set or not prop_rng:
                    continue

                ps, pe = prop_rng
                prop_indent = None
                for i in range(ps, pe):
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
            print(
                f"ERROR: Component(s) {missing} with properties.image not found in {app_yaml_path}",
                file=sys.stderr,
            )
            sys.exit(1)
        return "".join(lines), app_meta_name, changes


    def update_result_json(json_text, app_meta_name, changes):
        data = json.loads(json_text)
        if not isinstance(data, list):
            return None
        modified = False
        for obj in data:
            if not isinstance(obj, dict):
                continue
            if obj.get("kind") != "Application":
                continue
            if not str(obj.get("apiVersion", "")).startswith("core.oam.dev/"):
                continue
            meta = obj.get("metadata") or {}
            if meta.get("name") != app_meta_name:
                continue
            comps = (obj.get("spec") or {}).get("components")
            if not isinstance(comps, list):
                continue
            for comp in comps:
                if not isinstance(comp, dict):
                    continue
                cname = comp.get("name")
                if cname not in changes:
                    continue
                old_img, new_img = changes[cname]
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
  PY
}

resource "google_artifact_registry_repository" "apps" {
  location      = var.region
  repository_id = "apps"
  description   = "Private container images built by Cloud Build for cluster applications"
  format        = "DOCKER"

  # イメージの無制限蓄積を防ぎストレージ課金を抑える。
  # :latest タグと直近 5 世代は常に残し、それ以外で 30 日経過した古いタグ・未タグを削除する。
  cleanup_policy_dry_run = false

  cleanup_policies {
    id     = "keep-latest-tag"
    action = "KEEP"
    condition {
      tag_state    = "TAGGED"
      tag_prefixes = ["latest"]
    }
  }

  cleanup_policies {
    id     = "keep-recent-versions"
    action = "KEEP"
    most_recent_versions {
      keep_count = 5
    }
  }

  cleanup_policies {
    id     = "delete-old-images"
    action = "DELETE"
    condition {
      tag_state  = "ANY"
      older_than = "2592000s"
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

# =============================================================================
# アプリビルド専用の最小権限サービスアカウント（app-builder-sa）
# =============================================================================
resource "google_service_account" "app_builder_sa" {
  account_id   = "app-builder-sa"
  display_name = "Cloud Build Application Image Builder"

  depends_on = [google_project_service.enabled_apis]
}

# apps リポジトリだけに書き込みを限定する（config-sync-repo への書換を構造的に防ぐ）
resource "google_artifact_registry_repository_iam_member" "app_builder_ar_writer" {
  project    = var.project_id
  location   = google_artifact_registry_repository.apps.location
  repository = google_artifact_registry_repository.apps.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

resource "google_project_iam_member" "app_builder_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

# Cloud Build 第 2 世代リポジトリのアクセス用トークン読み取り（gitops.tf と同様）
resource "google_project_iam_member" "app_builder_repo_token_reader" {
  project = var.project_id
  role    = "roles/cloudbuild.readTokenAccessor"
  member  = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

# =============================================================================
# Dev 自動デプロイ用 Secret Manager（app-builder-sa 限定、ESO からは読めない）
#
# - velaux-webhook-cf-client-id / velaux-webhook-cf-client-secret:
#     cloudflare-access.tf が作成した Service Token を Terraform が自動投入する。
# - velaux-webhook-<app>:
#     各アプリの VelaUX Webhook トリガーのトークンを格納する「器」。
#     VelaUX UI（トリガー一覧）から取得したトークンを 1 度だけ手動登録する。
#     未登録のあいだは notify-velaux ステップが安全にスキップするためビルド自体は失敗しない。
# =============================================================================
resource "google_secret_manager_secret" "velaux_webhook_cf_client_id" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret_id = "velaux-webhook-cf-client-id"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_secret_manager_secret_version" "velaux_webhook_cf_client_id" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret      = google_secret_manager_secret.velaux_webhook_cf_client_id[0].id
  secret_data = cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].client_id
}

resource "google_secret_manager_secret_iam_member" "app_builder_cf_client_id" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.velaux_webhook_cf_client_id[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

resource "google_secret_manager_secret" "velaux_webhook_cf_client_secret" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret_id = "velaux-webhook-cf-client-secret"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_secret_manager_secret_version" "velaux_webhook_cf_client_secret" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  secret      = google_secret_manager_secret.velaux_webhook_cf_client_secret[0].id
  secret_data = cloudflare_zero_trust_access_service_token.cloudbuild_velaux_webhook[0].client_secret
}

resource "google_secret_manager_secret_iam_member" "app_builder_cf_client_secret" {
  count = local.velaux_webhook_access_enabled ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.velaux_webhook_cf_client_secret[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

resource "google_secret_manager_secret" "app_velaux_webhook" {
  for_each = local.velaux_webhook_apps

  secret_id = "velaux-webhook-${each.key}"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }

  depends_on = [google_project_service.enabled_apis]
}

resource "google_secret_manager_secret_iam_member" "app_builder_velaux_webhook" {
  for_each = local.velaux_webhook_apps

  project   = var.project_id
  secret_id = google_secret_manager_secret.app_velaux_webhook[each.key].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

# 本番イメージ自動更新有効アプリ（prod_deploy_components 指定時）向けに、
# 既存の vela-promote-github-token（k8s-platform の Contents / Pull requests: RW）の
# 読み取り権限だけを app-builder-sa へ単一 Secret 単位で付与する。
resource "google_secret_manager_secret_iam_member" "app_builder_prod_deploy_github_token" {
  count = length(local.prod_deploy_apps) > 0 ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.vela_promote_github_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_builder_sa.email}"
}

# =============================================================================
# アプリ用 Cloud Build 第 2 世代リポジトリリンクとトリガー
#
# 前提: 既存の Cloud Build 第 2 世代 GitHub 接続（var.github_account_name）に紐付く
#       Google Cloud Build GitHub App へ対象リポジトリのアクセス権が付与されていること。
# =============================================================================
resource "google_cloudbuildv2_repository" "app" {
  for_each = var.app_build_triggers

  location          = var.region
  name              = "app-${each.key}"
  parent_connection = var.github_account_name
  remote_uri        = "https://github.com/${coalesce(each.value.github_owner, var.github_account_name)}/${each.value.github_repo}.git"

  depends_on = [google_project_service.enabled_apis]
}

resource "google_cloudbuild_trigger" "app_build" {
  for_each = var.app_build_triggers

  name            = "app-build-${each.key}"
  location        = var.region
  description     = "Build ${coalesce(each.value.github_owner, var.github_account_name)}/${each.value.github_repo} and push to Artifact Registry (apps/${each.key})"
  disabled        = each.value.disabled
  service_account = google_service_account.app_builder_sa.id

  repository_event_config {
    repository = google_cloudbuildv2_repository.app[each.key].id
    push {
      branch = "^${replace(each.value.branch, ".", "\\.")}$"
    }
  }

  # cloudbuild_filename を指定した場合はリポジトリ側の cloudbuild.yaml を使い、
  # 既定（null）では下のインラインビルドで Dockerfile から直接 linux/amd64 イメージをビルドする。
  filename = each.value.cloudbuild_filename

  dynamic "build" {
    for_each = each.value.cloudbuild_filename == null ? [1] : []
    content {
      timeout = each.value.build_timeout

      # 前回の :latest をキャッシュ用にベストエフォート取得（初回ビルド時は未存在のため失敗を許容）
      step {
        id            = "pull-cache"
        name          = "gcr.io/cloud-builders/docker"
        args          = ["pull", "${local.apps_registry_prefix}/${each.key}:latest"]
        allow_failure = true
      }

      # BuildKit で linux/amd64 イメージをビルドし、コミット固定タグ (:sha-$COMMIT_SHA) と :latest を付与する
      step {
        id   = "build"
        name = "gcr.io/cloud-builders/docker"
        env  = ["DOCKER_BUILDKIT=1"]
        args = [
          "build",
          "--platform=linux/amd64",
          "--build-arg",
          "BUILDKIT_INLINE_CACHE=1",
          "--cache-from",
          "${local.apps_registry_prefix}/${each.key}:latest",
          "-f",
          each.value.dockerfile,
          "-t",
          "${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
          "-t",
          "${local.apps_registry_prefix}/${each.key}:latest",
          each.value.context,
        ]
      }

      # Webhook 通知や本番マニフェスト更新より先に Artifact Registry へ push 完了させておく
      # （build.images の自動 push は全 step 終了後に走るため、反映開始時にイメージ未存在になるのを防ぐ）
      dynamic "step" {
        for_each = (local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0) || length(each.value.prod_deploy_components) > 0 ? [1] : []
        content {
          id   = "push-sha"
          name = "gcr.io/cloud-builders/docker"
          args = ["push", "${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA"]
        }
      }

      dynamic "step" {
        for_each = (local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0) || length(each.value.prod_deploy_components) > 0 ? [1] : []
        content {
          id   = "push-latest"
          name = "gcr.io/cloud-builders/docker"
          args = ["push", "${local.apps_registry_prefix}/${each.key}:latest"]
        }
      }

      # VelaUX の custom Webhook を叩き、対象コンポーネントのイメージを :sha-$COMMIT_SHA へ更新して Dev を自動再デプロイする
      dynamic "step" {
        for_each = local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0 ? [1] : []
        content {
          id         = "notify-velaux"
          name       = "gcr.io/google.com/cloudsdktool/cloud-sdk:slim"
          entrypoint = "python3"
          wait_for   = ["push-sha", "push-latest"]
          secret_env = [
            "CF_ACCESS_CLIENT_ID",
            "CF_ACCESS_CLIENT_SECRET",
          ]
          env = [
            "VELAUX_HOSTNAME=${var.velaux_hostname}",
            "VELAUX_WEBHOOK_SECRET=velaux-webhook-${each.key}",
            "AUTO_DEPLOY_COMPONENTS=${join(",", each.value.auto_deploy_components)}",
            "IMAGE_REF=${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
            "COMMIT_SHA=$COMMIT_SHA",
            "BRANCH_NAME=$BRANCH_NAME",
            "PROJECT_ID=$PROJECT_ID",
          ]
          args = ["-c", local.velaux_webhook_notify_script]
        }
      }

      # Dev 環境の起動有無に関わらず、k8s-platform 側（components/apps/<app>/base/application.yaml と _result.json）の
      # イメージを :sha-$COMMIT_SHA へ更新する（prod_deploy_mode="pr" で PR 作成・更新、"direct" で main へ直接コミット）
      dynamic "step" {
        for_each = length(each.value.prod_deploy_components) > 0 ? [1] : []
        content {
          id         = "sync-prod-image"
          name       = "gcr.io/google.com/cloudsdktool/cloud-sdk:slim"
          entrypoint = "python3"
          wait_for   = ["push-sha", "push-latest"]
          env = [
            "GITHUB_TOKEN_SECRET=${google_secret_manager_secret.vela_promote_github_token.secret_id}",
            "PROJECT_ID=$PROJECT_ID",
            "PLATFORM_REPO=${var.github_platform_repo}",
            "APP_NAME=${each.key}",
            "BRANCH_NAME=$BRANCH_NAME",
            "COMMIT_SHA=$COMMIT_SHA",
            "IMAGE_REF=${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
            "PROD_DEPLOY_COMPONENTS=${join(",", each.value.prod_deploy_components)}",
            "PROD_DEPLOY_MODE=${each.value.prod_deploy_mode}",
            "BUILD_ID=$BUILD_ID",
            "BUILD_REGION=${var.region}",
          ]
          args = ["-c", local.prod_image_sync_script]
        }
      }

      dynamic "available_secrets" {
        for_each = local.velaux_webhook_access_enabled && length(each.value.auto_deploy_components) > 0 ? [1] : []
        content {
          secret_manager {
            env          = "CF_ACCESS_CLIENT_ID"
            version_name = "${google_secret_manager_secret.velaux_webhook_cf_client_id[0].id}/versions/latest"
          }
          secret_manager {
            env          = "CF_ACCESS_CLIENT_SECRET"
            version_name = "${google_secret_manager_secret.velaux_webhook_cf_client_secret[0].id}/versions/latest"
          }
        }
      }

      # Cloud Build が両タグを Artifact Registry (apps) へ push し、ダイジェストをビルド結果に記録する
      images = [
        "${local.apps_registry_prefix}/${each.key}:sha-$COMMIT_SHA",
        "${local.apps_registry_prefix}/${each.key}:latest",
      ]

      options {
        logging = "CLOUD_LOGGING_ONLY"
      }
    }
  }

  depends_on = [
    google_project_service.enabled_apis,
    google_artifact_registry_repository_iam_member.app_builder_ar_writer,
    google_project_iam_member.app_builder_log_writer,
    google_project_iam_member.app_builder_repo_token_reader,
    google_secret_manager_secret_version.velaux_webhook_cf_client_id,
    google_secret_manager_secret_version.velaux_webhook_cf_client_secret,
    google_secret_manager_secret_iam_member.app_builder_cf_client_id,
    google_secret_manager_secret_iam_member.app_builder_cf_client_secret,
    google_secret_manager_secret_iam_member.app_builder_velaux_webhook,
    google_secret_manager_secret_iam_member.app_builder_prod_deploy_github_token,
  ]
}
