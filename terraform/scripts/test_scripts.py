#!/usr/bin/env python3
"""Unit and end-to-end tests for Cloud Build Python scripts in terraform/scripts/."""

import base64
import hashlib
import http.server
import io
import json
import os
import pathlib
import re
import socketserver
import stat
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest
from unittest import mock

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
TERRAFORM_DIR = SCRIPTS_DIR.parent
REPO_ROOT = TERRAFORM_DIR.parent
APP_BUILDS_TF = TERRAFORM_DIR / "app-builds.tf"

if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import notify_velaux  # noqa: E402
import sync_prod_image  # noqa: E402


def extract_gcs_python_runner() -> str:
    tf_text = APP_BUILDS_TF.read_text(encoding="utf-8")
    m_heredoc = re.search(r"^\s*gcs_python_runner\s*=\s*<<-([A-Z]+)\n(.*?)^\s*\1\s*$", tf_text, re.MULTILINE | re.DOTALL)
    if m_heredoc:
        return textwrap.dedent(m_heredoc.group(2))
    m_str = re.search(r'^\s*gcs_python_runner\s*=\s*"((?:[^"\\]|\\.)*)"\s*$', tf_text, re.MULTILINE)
    if m_str:
        return json.loads(f'"{m_str.group(1)}"')
    raise AssertionError("Could not extract gcs_python_runner from terraform/app-builds.tf")


class MockGitHubState:
    def __init__(
        self,
        files,
        open_prs=None,
        existing_branch=False,
        prefix_list_ref=False,
        fail_create_pr=False,
        pr_head_files=None,
        main_patch_failures=None,
    ):
        self.main_sha = "1111111111111111111111111111111111111111"
        self.base_tree_sha = "2222222222222222222222222222222222222222"
        self.files = dict(files)
        self.pr_head_files = dict(pr_head_files or {})
        self.open_prs = list(open_prs or [])
        self.existing_branch = existing_branch
        self.prefix_list_ref = prefix_list_ref
        self.fail_create_pr = fail_create_pr
        self.main_patch_failures = list(main_patch_failures or [])
        self.blobs = {}
        self.trees = {}
        self.commits = {}
        self.requests = []
        self.created_pr = None
        self.updated_pr = None
        self.deleted_refs = []
        self.ref_updates = []
        self.ref_creates = []
        self._seq = 0

    def next_sha(self):
        self._seq += 1
        return f"{self._seq:040x}"


def start_mock_github(state: MockGitHubState, expected_token: str):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _send(self, code, obj):
            body = json.dumps(obj).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length else b""
            return json.loads(raw.decode("utf-8")) if raw else {}

        def do_GET(self):
            state.requests.append(("GET", self.path, None))
            assert self.headers.get("Authorization") == f"Bearer {expected_token}"
            prefix = "/repos/waxsd100/k8s-platform"
            assert self.path.startswith(prefix), self.path
            p = self.path[len(prefix) :]

            if p == "/git/ref/heads/main":
                return self._send(200, {"ref": "refs/heads/main", "object": {"sha": state.main_sha}})
            if p == f"/git/commits/{state.main_sha}":
                return self._send(200, {"sha": state.main_sha, "tree": {"sha": state.base_tree_sha}})
            if p.startswith("/contents/"):
                path_part, _, query = p[len("/contents/") :].partition("?")
                ref = ""
                for kv in query.split("&"):
                    if kv.startswith("ref="):
                        ref = kv.split("=", 1)[1]
                store = state.pr_head_files if (ref and ref != state.main_sha) else state.files
                if path_part not in store:
                    return self._send(404, {"message": "Not Found"})
                b64 = base64.b64encode(store[path_part].encode("utf-8")).decode("ascii")
                return self._send(200, {"encoding": "base64", "content": b64, "sha": "abcd" * 10})
            if p.startswith("/pulls?"):
                return self._send(200, state.open_prs)
            if p.startswith("/git/ref/heads/chore/bump-"):
                branch = p[len("/git/ref/heads/") :]
                if state.prefix_list_ref:
                    return self._send(200, [{"ref": f"refs/heads/{branch}-2", "object": {"sha": "3333" * 10}}])
                if state.existing_branch:
                    return self._send(200, {"ref": f"refs/heads/{branch}", "object": {"sha": "3333" * 10}})
                return self._send(404, {"message": "Not Found"})
            return self._send(404, {"message": f"Unhandled GET {p}"})

        def do_POST(self):
            body = self._read_json()
            state.requests.append(("POST", self.path, body))
            prefix = "/repos/waxsd100/k8s-platform"
            p = self.path[len(prefix) :]
            if p == "/git/blobs":
                sha = state.next_sha()
                state.blobs[sha] = body["content"]
                return self._send(201, {"sha": sha})
            if p == "/git/trees":
                sha = state.next_sha()
                state.trees[sha] = body
                return self._send(201, {"sha": sha})
            if p == "/git/commits":
                sha = state.next_sha()
                state.commits[sha] = body
                return self._send(201, {"sha": sha})
            if p == "/git/refs":
                state.ref_creates.append(body)
                return self._send(201, {"ref": body["ref"], "object": {"sha": body["sha"]}})
            if p == "/pulls":
                if state.fail_create_pr:
                    return self._send(403, {"message": f"Forbidden for token {expected_token}"})
                state.created_pr = body
                return self._send(
                    201,
                    {"number": 99, "html_url": "https://github.com/waxsd100/k8s-platform/pull/99", **body},
                )
            return self._send(404, {"message": f"Unhandled POST {p}"})

        def do_PATCH(self):
            body = self._read_json()
            state.requests.append(("PATCH", self.path, body))
            prefix = "/repos/waxsd100/k8s-platform"
            p = self.path[len(prefix) :]
            if p == "/git/refs/heads/main":
                state.ref_updates.append((p, body))
                if state.main_patch_failures:
                    code, msg = state.main_patch_failures.pop(0)
                    state.main_sha = state.next_sha()
                    return self._send(code, {"message": msg})
                state.main_sha = body["sha"]
                return self._send(200, {"object": {"sha": body["sha"]}})
            if p.startswith("/git/refs/heads/"):
                state.ref_updates.append((p, body))
                return self._send(200, {"object": {"sha": body["sha"]}})
            if p.startswith("/pulls/"):
                num = int(p.split("/")[-1])
                state.updated_pr = (num, body)
                return self._send(
                    200,
                    {"number": num, "html_url": f"https://github.com/waxsd100/k8s-platform/pull/{num}", **body},
                )
            return self._send(404, {"message": f"Unhandled PATCH {p}"})

        def do_DELETE(self):
            state.requests.append(("DELETE", self.path, None))
            prefix = "/repos/waxsd100/k8s-platform"
            p = self.path[len(prefix) :]
            if p.startswith("/git/refs/heads/"):
                state.deleted_refs.append(p)
                return self._send(204, {})
            return self._send(404, {"message": f"Unhandled DELETE {p}"})

    httpd = socketserver.TCPServer(("127.0.0.1", 0), Handler)
    port = httpd.server_address[1]
    t = threading.Thread(target=httpd.serve_forever, daemon=True)
    t.start()
    return httpd, port


class TestGcsPythonRunner(unittest.TestCase):
    def test_runner_static_safety_and_sha256_verification(self):
        runner = extract_gcs_python_runner()
        self.assertNotIn("$", runner)
        self.assertLessEqual(len(runner.encode("utf-8")), 9500)
        compile(runner, "<gcs_python_runner>", "exec")

        sample_script = 'print("runner-ok")\n'
        sha_hex = hashlib.sha256(sample_script.encode("utf-8")).hexdigest()

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            gcs_obj = tmp_path / "script.py"
            gcs_obj.write_bytes(sample_script.encode("utf-8"))
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            gcloud = bin_dir / "gcloud"
            gcloud.write_text(
                f'#!/bin/sh\ncp "{gcs_obj}" "$4"\n',
                encoding="utf-8",
            )
            gcloud.chmod(gcloud.stat().st_mode | stat.S_IEXEC)

            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            env["SCRIPT_URI"] = "gs://wax100-app-build-scripts/scripts/test.py"

            # Valid hash executes cleanly
            env["SCRIPT_SHA256"] = sha_hex
            ok = subprocess.run([sys.executable, "-c", runner], env=env, capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn("runner-ok", ok.stdout)

            # Tampered hash fails before exec
            env["SCRIPT_SHA256"] = "0" * 64
            bad = subprocess.run([sys.executable, "-c", runner], env=env, capture_output=True, text=True)
            self.assertEqual(bad.returncode, 1)
            self.assertIn("SCRIPT_SHA256 mismatch", bad.stderr)
            self.assertNotIn("runner-ok", bad.stdout)

    def test_runner_executes_real_scripts(self):
        runner = extract_gcs_python_runner()
        cases = [
            (
                SCRIPTS_DIR / "notify_velaux.py",
                {
                    "VELAUX_WEBHOOK_SECRET": "velaux-webhook-demo",
                    "PROJECT_ID": "wax100",
                    "VELAUX_HOSTNAME": "vela.wax100.io",
                    "IMAGE_REF": "asia-northeast1-docker.pkg.dev/wax100/apps/demo:sha-" + "a" * 40,
                    "AUTO_DEPLOY_COMPONENTS": "",
                },
                "skipping VelaUX auto-deploy",
            ),
            (
                SCRIPTS_DIR / "sync_prod_image.py",
                {
                    "GITHUB_TOKEN_SECRET": "vela-promote-github-token",
                    "PROJECT_ID": "wax100",
                    "PLATFORM_REPO": "waxsd100/k8s-platform",
                    "APP_NAME": "robopolice",
                    "COMMIT_SHA": "a" * 40,
                    "IMAGE_REF": "asia-northeast1-docker.pkg.dev/wax100/apps/robopolice:sha-" + "a" * 40,
                    "PROD_DEPLOY_COMPONENTS": "",
                },
                "skipping production manifest update",
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            bin_dir = tmp_path / "bin"
            bin_dir.mkdir()
            gcloud = bin_dir / "gcloud"
            gcloud.write_text('#!/bin/sh\ncp "$MOCK_SCRIPT_SRC" "$4"\n', encoding="utf-8")
            gcloud.chmod(gcloud.stat().st_mode | stat.S_IEXEC)

            for script_file, extra_env, expected_stdout in cases:
                raw = script_file.read_text(encoding="utf-8").replace("\r\n", "\n").encode("utf-8")
                normalized = tmp_path / script_file.name
                normalized.write_bytes(raw)
                env = os.environ.copy()
                env.update(extra_env)
                env["PATH"] = f"{bin_dir}:{env['PATH']}"
                env["MOCK_SCRIPT_SRC"] = str(normalized)
                env["SCRIPT_URI"] = f"gs://wax100-app-build-scripts/scripts/{script_file.name}"
                env["SCRIPT_SHA256"] = hashlib.sha256(raw).hexdigest()
                res = subprocess.run([sys.executable, "-c", runner], env=env, capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, f"{script_file.name} stderr={res.stderr}")
                self.assertIn(expected_stdout, res.stdout)


class TestNotifyVelaux(unittest.TestCase):
    def test_parse_webhook_token_raw_and_url(self):
        prefix, tok = notify_velaux.parse_webhook_token("abc_123-XYZ", "vela.wax100.io", "sec")
        self.assertEqual(prefix, "https://vela.wax100.io/api/v1/webhook/")
        self.assertEqual(tok, "abc_123-XYZ")

        _, tok2 = notify_velaux.parse_webhook_token(
            "https://vela.wax100.io/api/v1/webhook/tok_999", "vela.wax100.io", "sec"
        )
        self.assertEqual(tok2, "tok_999")

        with self.assertRaises(SystemExit) as cm:
            notify_velaux.parse_webhook_token("bad token/with space", "vela.wax100.io", "sec")
        self.assertEqual(cm.exception.code, 1)

    def test_secret_redaction_and_transient_retry(self):
        secret_tok = "dummy-webhook-token-secret-123"
        cf_id = "dummy-cf-client-id-456"
        cf_sec = "dummy-cf-client-secret-789"
        responses = [
            (502, {"error": f"bad gateway {secret_tok}"}),
            (200, {"applicationRevision": {"version": "v42"}, "workflowRecord": {"name": "wf-1"}}),
        ]
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                seen.append((self.path, dict(self.headers), json.loads(self.rfile.read(length).decode("utf-8"))))
                code, body_obj = responses.pop(0)
                raw = json.dumps(body_obj).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        httpd = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        port = httpd.server_address[1]
        t = threading.Thread(target=httpd.serve_forever, daemon=True)
        t.start()
        try:
            status, body = notify_velaux.post_webhook(
                url=f"http://127.0.0.1:{port}/api/v1/webhook/{secret_tok}",
                hostname="vela.wax100.io",
                payload={"action": "execute"},
                cf_client_id=cf_id,
                cf_client_secret=cf_sec,
                secrets_to_redact=[secret_tok, cf_id, cf_sec],
                retry_backoff=0.01,
            )
            self.assertEqual(status, 200)
            self.assertIn("wf-1", body)
            self.assertEqual(len(seen), 2)

            # Non-retryable 401 must redact all secrets in stderr
            responses.append((401, {"error": f"denied token={secret_tok} id={cf_id} sec={cf_sec}"}))
            err_buf = io.StringIO()
            with mock.patch("sys.stderr", err_buf), self.assertRaises(SystemExit) as cm:
                notify_velaux.post_webhook(
                    url=f"http://127.0.0.1:{port}/api/v1/webhook/{secret_tok}",
                    hostname="vela.wax100.io",
                    payload={"action": "execute"},
                    cf_client_id=cf_id,
                    cf_client_secret=cf_sec,
                    secrets_to_redact=[secret_tok, cf_id, cf_sec],
                    retry_backoff=0.01,
                )
            self.assertEqual(cm.exception.code, 1)
            err_out = err_buf.getvalue()
            self.assertNotIn(secret_tok, err_out)
            self.assertNotIn(cf_id, err_out)
            self.assertNotIn(cf_sec, err_out)
            self.assertIn("[REDACTED]", err_out)
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_empty_components_skips_cleanly(self):
        env = {
            "VELAUX_WEBHOOK_SECRET": "velaux-webhook-demo",
            "PROJECT_ID": "wax100",
            "VELAUX_HOSTNAME": "vela.wax100.io",
            "IMAGE_REF": "asia-northeast1-docker.pkg.dev/wax100/apps/demo:sha-123",
            "AUTO_DEPLOY_COMPONENTS": " , ",
        }
        with mock.patch.dict(os.environ, env, clear=True), self.assertRaises(SystemExit) as cm:
            notify_velaux.main()
        self.assertEqual(cm.exception.code, 0)


class TestSyncProdImage(unittest.TestCase):
    def _base_cfg(self, **overrides):
        cfg = {
            "secret_name": "vela-promote-github-token",
            "project_id": "wax100",
            "platform_repo": "waxsd100/k8s-platform",
            "app_name": "robopolice",
            "branch_built": "master",
            "commit_sha": "8c6333b1234567890abcdef1234567890abcdef1",
            "image_ref": "asia-northeast1-docker.pkg.dev/wax100/apps/robopolice:sha-8c6333b1234567890abcdef1234567890abcdef1",
            "build_id": "test-build-1234",
            "build_region": "asia-northeast1",
            "deploy_mode": "direct",
            "target_components": ["robopolice-app"],
        }
        cfg.update(overrides)
        return cfg

    def test_load_config_rejects_dot_repo_names(self):
        base_env = {
            "GITHUB_TOKEN_SECRET": "sec",
            "PROJECT_ID": "wax100",
            "PLATFORM_REPO": "waxsd100/..",
            "APP_NAME": "robopolice",
            "COMMIT_SHA": "a" * 40,
            "IMAGE_REF": "asia-northeast1-docker.pkg.dev/wax100/apps/robopolice:sha-" + "a" * 40,
            "PROD_DEPLOY_COMPONENTS": "robopolice-app",
        }
        for bad_repo in ("waxsd100/.", "waxsd100/.."):
            env = dict(base_env, PLATFORM_REPO=bad_repo)
            with self.assertRaises(SystemExit) as cm:
                sync_prod_image.load_config(env)
            self.assertEqual(cm.exception.code, 1)

    def test_update_application_yaml_tricky_layout(self):
        tricky_yaml = textwrap.dedent(
            """\
            ---
            apiVersion: core.oam.dev/v1beta1
            kind: Application
            metadata:
              name: "my-tricky-app" # quoted
            spec:
              components:
              - properties:
                  image: asia-northeast1-docker.pkg.dev/wax100/apps/myapp:latest # keep comment
                  cpu: 100m
                traits:
                  - type: sidecar
                    properties:
                      image: "busybox:1.36"
                name: 'api'
                type: webservice
              - name: worker
                properties:
                  image: 'asia-northeast1-docker.pkg.dev/wax100/apps/myapp:old'
                type: worker
            """
        )
        new_img = "asia-northeast1-docker.pkg.dev/wax100/apps/myapp:sha-" + "a" * 40
        out, meta_name, changes = sync_prod_image.update_application_yaml(
            tricky_yaml, ["api", "worker"], new_img, "myapp", "components/apps/myapp/base/application.yaml"
        )
        self.assertEqual(meta_name, "my-tricky-app")
        self.assertEqual(set(changes.keys()), {"api", "worker"})
        self.assertIn(f'image: "{new_img}" # keep comment\n', out)
        self.assertIn(f'image: "{new_img}"\n', out)
        self.assertIn('image: "busybox:1.36"', out)

    def test_update_result_json_warns_on_drift(self):
        drifted = json.dumps(
            [
                {
                    "apiVersion": "core.oam.dev/v1beta1",
                    "kind": "Application",
                    "metadata": {"name": "demo"},
                    "spec": {"components": [{"name": "api", "properties": {"image": "different:tag"}}]},
                }
            ]
        )
        err_buf = io.StringIO()
        with mock.patch("sys.stderr", err_buf):
            res = sync_prod_image.update_result_json(drifted, "demo", {"api": ("old:tag", "new:tag")}, "base/_result.json")
        self.assertIsNone(res)
        self.assertIn("WARN:", err_buf.getvalue())
        self.assertIn("base/_result.json", err_buf.getvalue())

    def test_direct_mode_commits_real_robopolice_and_retries_422(self):
        rp_app = (REPO_ROOT / "components/apps/robopolice/base/application.yaml").read_text(encoding="utf-8")
        rp_base = (REPO_ROOT / "components/apps/robopolice/base/_result.json").read_text(encoding="utf-8")
        rp_prod = (REPO_ROOT / "components/apps/robopolice/overlays/production/_result.json").read_text(encoding="utf-8")
        files = {
            "components/apps/robopolice/base/application.yaml": rp_app,
            "components/apps/robopolice/base/_result.json": rp_base,
            "components/apps/robopolice/overlays/production/_result.json": rp_prod,
        }
        tok = "dummy-github-pat-for-unit-test"
        state = MockGitHubState(files, main_patch_failures=[(422, "Update is not a fast forward")])
        httpd, port = start_mock_github(state, tok)
        try:
            gh = sync_prod_image.GitHubClient("waxsd100/k8s-platform", tok, api_base=f"http://127.0.0.1:{port}")
            sync_prod_image.run_sync(self._base_cfg(deploy_mode="direct"), gh, retry_sleep=lambda _: None)
            self.assertEqual(len(state.ref_updates), 2)
            self.assertTrue(all(body["force"] is False for _, body in state.ref_updates))
            self.assertIsNone(state.created_pr)
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_pr_mode_handles_prefix_list_ref_and_cleans_up_on_failure(self):
        rp_app = (REPO_ROOT / "components/apps/robopolice/base/application.yaml").read_text(encoding="utf-8")
        files = {"components/apps/robopolice/base/application.yaml": rp_app}
        tok = "dummy-github-pat-for-unit-test"
        # GitHub returns a list of prefix-matched branches instead of exact ref object -> must POST new ref!
        state = MockGitHubState(files, prefix_list_ref=True, fail_create_pr=True)
        httpd, port = start_mock_github(state, tok)
        try:
            gh = sync_prod_image.GitHubClient("waxsd100/k8s-platform", tok, api_base=f"http://127.0.0.1:{port}")
            err_buf = io.StringIO()
            with mock.patch("sys.stderr", err_buf), self.assertRaises(SystemExit) as cm:
                sync_prod_image.run_sync(self._base_cfg(deploy_mode="pr"), gh, retry_sleep=lambda _: None)
            self.assertEqual(cm.exception.code, 1)
            self.assertEqual(len(state.ref_creates), 1)
            self.assertEqual(state.deleted_refs, ["/git/refs/heads/chore/bump-robopolice-image"])
            self.assertNotIn(tok, err_buf.getvalue())
            self.assertIn("[REDACTED]", err_buf.getvalue())
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_get_file_handles_empty_zero_byte_file(self):
        tok = "dummy-github-pat-for-unit-test"
        state = MockGitHubState({"empty.txt": ""})
        httpd, port = start_mock_github(state, tok)
        try:
            gh = sync_prod_image.GitHubClient("waxsd100/k8s-platform", tok, api_base=f"http://127.0.0.1:{port}")
            self.assertEqual(gh.get_file("empty.txt", state.main_sha), "")
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_direct_mode_updates_real_robopolice_worker(self):
        rp_app = (REPO_ROOT / "components/apps/robopolice/base/application.yaml").read_text(encoding="utf-8")
        rp_base = (REPO_ROOT / "components/apps/robopolice/base/_result.json").read_text(encoding="utf-8")
        rp_prod = (REPO_ROOT / "components/apps/robopolice/overlays/production/_result.json").read_text(encoding="utf-8")
        m_app_img = re.search(r"asia-northeast1-docker\.pkg\.dev/wax100/apps/robopolice:[^\s\"]+", rp_app)
        self.assertIsNotNone(m_app_img)
        app_img = m_app_img.group(0)
        files = {
            "components/apps/robopolice/base/application.yaml": rp_app,
            "components/apps/robopolice/base/_result.json": rp_base,
            "components/apps/robopolice/overlays/production/_result.json": rp_prod,
        }
        tok = "dummy-github-pat-for-unit-test"
        state = MockGitHubState(files)
        httpd, port = start_mock_github(state, tok)
        try:
            sha = "f" * 40
            worker_img = f"asia-northeast1-docker.pkg.dev/wax100/apps/robopolice-worker:sha-{sha}"
            cfg = self._base_cfg(
                commit_sha=sha,
                image_ref=worker_img,
                target_components=["robopolice-worker"],
            )
            gh = sync_prod_image.GitHubClient("waxsd100/k8s-platform", tok, api_base=f"http://127.0.0.1:{port}")
            sync_prod_image.run_sync(cfg, gh, retry_sleep=lambda _: None)
            self.assertEqual(len(state.ref_updates), 1)
            blobs = "\n".join(state.blobs.values())
            self.assertIn(worker_img, blobs)
            self.assertIn(app_img, blobs)
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_load_config_and_resolve_image_digest_pinning(self):
        sha = "c" * 40
        digest = "sha256:" + "d" * 64
        unpinned = f"asia-northeast1-docker.pkg.dev/wax100/apps/robopolice:sha-{sha}"
        base_env = {
            "GITHUB_TOKEN_SECRET": "sec",
            "PROJECT_ID": "wax100",
            "PLATFORM_REPO": "waxsd100/k8s-platform",
            "APP_NAME": "robopolice",
            "COMMIT_SHA": sha,
            "IMAGE_REF": unpinned,
            "PROD_DEPLOY_COMPONENTS": "robopolice-app",
        }

        # Default deploy_mode is "pr" and IMAGE_DIGEST pins IMAGE_REF
        cfg = sync_prod_image.load_config(dict(base_env, IMAGE_DIGEST=digest))
        self.assertEqual(cfg["deploy_mode"], "pr")
        self.assertEqual(cfg["image_ref"], f"{unpinned}@{digest}")

        # Malformed inline digest or IMAGE_DIGEST must fail closed
        for bad_env in (
            dict(base_env, IMAGE_REF=f"{unpinned}@sha256:short"),
            dict(base_env, IMAGE_DIGEST="sha256:not-64-hex"),
            dict(base_env, IMAGE_REF=f"{unpinned}@sha256:{'e' * 64}", IMAGE_DIGEST=digest),
        ):
            with self.assertRaises(SystemExit) as cm:
                sync_prod_image.load_config(bad_env)
            self.assertEqual(cm.exception.code, 1)

        # resolve_image_digest queries gcloud artifacts docker images describe when unpinned
        mock_completed = subprocess.CompletedProcess(args=["gcloud"], returncode=0, stdout=f"{digest}\n", stderr="")
        with mock.patch("sync_prod_image.subprocess.run", return_value=mock_completed) as m_run:
            resolved = sync_prod_image.resolve_image_digest(unpinned, "wax100")
            self.assertEqual(resolved, f"{unpinned}@{digest}")
            m_run.assert_called_once()

        # Already pinned image_ref skips gcloud subprocess
        with mock.patch("sync_prod_image.subprocess.run") as m_run2:
            self.assertEqual(sync_prod_image.resolve_image_digest(f"{unpinned}@{digest}", "wax100"), f"{unpinned}@{digest}")
            m_run2.assert_not_called()

        # Offline fallback when gcloud binary is absent
        err_buf = io.StringIO()
        with mock.patch("sys.stderr", err_buf), mock.patch("sync_prod_image.subprocess.run", side_effect=FileNotFoundError):
            self.assertEqual(sync_prod_image.resolve_image_digest(unpinned, "wax100"), unpinned)
        self.assertIn("WARN:", err_buf.getvalue())

    def test_pr_mode_creates_pr_with_digest_pinned_image_ref(self):
        rp_app = (REPO_ROOT / "components/apps/robopolice/base/application.yaml").read_text(encoding="utf-8")
        rp_base = (REPO_ROOT / "components/apps/robopolice/base/_result.json").read_text(encoding="utf-8")
        rp_prod = (REPO_ROOT / "components/apps/robopolice/overlays/production/_result.json").read_text(encoding="utf-8")
        files = {
            "components/apps/robopolice/base/application.yaml": rp_app,
            "components/apps/robopolice/base/_result.json": rp_base,
            "components/apps/robopolice/overlays/production/_result.json": rp_prod,
        }
        tok = "dummy-github-pat-for-unit-test"
        state = MockGitHubState(files)
        httpd, port = start_mock_github(state, tok)
        try:
            sha = "e" * 40
            digest = "sha256:" + "9" * 64
            pinned_img = f"asia-northeast1-docker.pkg.dev/wax100/apps/robopolice:sha-{sha}@{digest}"
            cfg = self._base_cfg(
                commit_sha=sha,
                image_ref=pinned_img,
                deploy_mode="pr",
                target_components=["robopolice-app"],
            )
            gh = sync_prod_image.GitHubClient("waxsd100/k8s-platform", tok, api_base=f"http://127.0.0.1:{port}")
            sync_prod_image.run_sync(cfg, gh, retry_sleep=lambda _: None)
            self.assertIsNotNone(state.created_pr)
            self.assertEqual(state.created_pr["base"], "main")
            self.assertEqual(state.created_pr["head"], "chore/bump-robopolice-image")
            self.assertIn(pinned_img, state.created_pr["body"])
            self.assertEqual(len(state.blobs), 3)
            for blob_text in state.blobs.values():
                self.assertIn(pinned_img, blob_text)
        finally:
            httpd.shutdown()
            httpd.server_close()


if __name__ == "__main__":
    unittest.main()
