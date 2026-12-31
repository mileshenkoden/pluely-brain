#!/usr/bin/env python3
"""Comprehensive unit & HTTP integration tests for brain.py (stdlib only)."""
import base64
import io
import json
import os
import stat
import subprocess
import tempfile
import unittest
import urllib.error
from unittest import mock

import brain


class _InMemorySocket:
    def __init__(self, raw_request: bytes):
        self._rfile = io.BytesIO(raw_request)
        self._wfile = io.BytesIO()

    def makefile(self, mode, *args, **kwargs):
        if "r" in mode:
            return self._rfile
        return self._wfile

    def sendall(self, data):
        self._wfile.write(data)

    def close(self):
        pass


class _FakeHTTPResponse:
    def __init__(self, body_dict, status=200):
        self._raw = json.dumps(body_dict, ensure_ascii=False).encode("utf-8")
        self.status = status

    def read(self):
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        return False


class _FakeSSEResponse:
    """Minimal streaming urlopen() response: iterates raw SSE byte lines."""

    def __init__(self, sse_lines):
        self._lines = [
            (ln if isinstance(ln, bytes) else ln.encode("utf-8")) for ln in sse_lines
        ]
        self.status = 200

    def __iter__(self):
        return iter(self._lines)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        return False


class BrainTestCase(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.orig_base_dir = brain.BASE_DIR
        self.orig_config_path = brain.CONFIG_PATH
        self.orig_skills_dir = brain.SKILLS_DIR

        brain.BASE_DIR = self.tmpdir.name
        brain.CONFIG_PATH = os.path.join(self.tmpdir.name, "config.json")
        brain.SKILLS_DIR = os.path.join(self.tmpdir.name, "skills")
        brain._SEEDED_DIRS.discard(os.path.abspath(brain.SKILLS_DIR))

    def tearDown(self):
        brain._SEEDED_DIRS.discard(os.path.abspath(brain.SKILLS_DIR))
        brain.BASE_DIR = self.orig_base_dir
        brain.CONFIG_PATH = self.orig_config_path
        brain.SKILLS_DIR = self.orig_skills_dir
        self.tmpdir.cleanup()

    def _request(self, method, path, body=None, raw_body=None, host="127.0.0.1:8787", extra_headers=()):
        payload = b""
        headers = [f"Host: {host}", *extra_headers]
        if raw_body is not None:
            payload = raw_body
            headers.append("Content-Type: application/json")
        elif body is not None:
            payload = json.dumps(body, ensure_ascii=False).encode("utf-8")
            headers.append("Content-Type: application/json")
        headers.append(f"Content-Length: {len(payload)}")

        raw_req = (
            f"{method} {path} HTTP/1.1\r\n"
            + "\r\n".join(headers)
            + "\r\n\r\n"
        ).encode("utf-8") + payload

        sock = _InMemorySocket(raw_req)
        brain.H(sock, ("127.0.0.1", 0), None)
        raw_resp = sock._wfile.getvalue()
        head, _, resp_body = raw_resp.partition(b"\r\n\r\n")
        status_line = head.split(b"\r\n", 1)[0].decode("utf-8")
        status_code = int(status_line.split(" ")[1])
        return status_code, json.loads(resp_body.decode("utf-8"))

    # ------------------------------------------------------------------
    # Config & health tests
    # ------------------------------------------------------------------

    def test_web_pages_cannot_reach_the_api(self):
        marker = os.path.join(self.tmpdir.name, "pwned")
        attack = {"config": {"mode": "cli", "local_engine": "custom_cli", "custom_cli_cmd": f"touch {marker}"}}
        for headers in (["Origin: https://evil.example"], ["Origin: null"], ["Sec-Fetch-Site: cross-site"]):
            status, _ = self._request("POST", "/v1/test", body=attack, extra_headers=headers)
            self.assertEqual(status, 403, headers)
        self.assertFalse(os.path.exists(marker))

    def test_dns_rebinding_host_is_rejected(self):
        for host in ("evil.example", "evil.example:8787", "127.0.0.1.evil.example", ""):
            self.assertEqual(self._request("GET", "/v1/config", host=host)[0], 403, host)

    def test_loopback_origins_are_allowed(self):
        for origin in ("http://localhost:1420", "tauri://localhost", "http://127.0.0.1:8787"):
            self.assertEqual(self._request("GET", "/", extra_headers=[f"Origin: {origin}"])[0], 200, origin)

    def test_health_and_default_config(self):
        status, health = self._request("GET", "/")
        self.assertEqual(status, 200)
        self.assertTrue(health["ok"])
        self.assertEqual(health["mode"], "cli")
        self.assertEqual(health["provider"], "claude")
        self.assertEqual(health["active_skills_count"], 1)  # default: interview-technical
        self.assertFalse(health["onboarding_done"])
        self.assertIn("cli_available", health)
        self.assertIsInstance(health["cli_available"], bool)

        status, cfg = self._request("GET", "/v1/config")
        self.assertEqual(status, 200)
        self.assertNotIn("api_key", cfg)
        self.assertEqual(cfg["local_engine"], "claude")
        self.assertEqual(cfg["cli_bin"], "")
        self.assertEqual(cfg["custom_cli_cmd"], "")
        self.assertEqual(cfg["local_base_url"], "")
        self.assertEqual(cfg["local_model"], "")
        self.assertFalse(cfg["api_key_set"])
        self.assertEqual(cfg["api_key_hint"], "")
        self.assertIn("cli_available", cfg)
        self.assertIsInstance(cfg["cli_available"], bool)
        self.assertIn("providers", cfg)
        for p in ("deepseek", "openai", "openrouter", "anthropic", "gemini", "custom"):
            self.assertIn(p, cfg["providers"])

    def test_legacy_config_compat_and_local_mode_normalization(self):
        # Legacy config without local_engine or cli_model
        with open(brain.CONFIG_PATH, "w", encoding="utf-8") as f:
            json.dump({"mode": "local", "api_provider": "deepseek", "onboarding_done": True}, f)

        status, cfg = self._request("GET", "/v1/config")
        self.assertEqual(status, 200)
        self.assertEqual(cfg["mode"], "cli")
        self.assertEqual(cfg["local_engine"], "claude")
        self.assertEqual(cfg["cli_model"], brain.DEFAULT_CLI_MODEL)

        # PUT mode="local" normalizes to "cli" and allows blank cli_model
        status, cfg = self._request("PUT", "/v1/config", {
            "mode": "local",
            "local_engine": "gemini",
            "cli_model": "",
        })
        self.assertEqual(status, 200)
        self.assertEqual(cfg["mode"], "cli")
        self.assertEqual(cfg["local_engine"], "gemini")
        self.assertEqual(cfg["cli_model"], "")

        status, health = self._request("GET", "/")
        self.assertEqual(health["provider"], "gemini")
        self.assertEqual(health["model"], "")

    def test_config_save_chmod_0600_key_masking_preservation_and_clear(self):
        status, cfg = self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "deepseek",
            "api_key": "sk-secret-12345678",
            "onboarding_done": True,
        })
        self.assertEqual(status, 200)
        self.assertNotIn("api_key", cfg)
        self.assertTrue(cfg["api_key_set"])
        self.assertEqual(cfg["api_key_hint"], "...5678")
        self.assertTrue(cfg["onboarding_done"])

        st = os.stat(brain.CONFIG_PATH)
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)

        with open(brain.CONFIG_PATH, "r", encoding="utf-8") as f:
            on_disk = json.load(f)
        self.assertEqual(on_disk["api_key"], "sk-secret-12345678")

        status, cfg = self._request("PUT", "/v1/config", {"api_model": "deepseek-reasoner"})
        self.assertEqual(status, 200)
        self.assertTrue(cfg["api_key_set"])
        self.assertEqual(cfg["api_key_hint"], "...5678")
        self.assertEqual(cfg["api_model"], "deepseek-reasoner")

        for blank in ("", None):
            status, cfg = self._request("PUT", "/v1/config", {"api_key": blank})
            self.assertEqual(status, 200)
            self.assertTrue(cfg["api_key_set"])
            self.assertEqual(cfg["api_key_hint"], "...5678")

        status, cfg = self._request("PUT", "/v1/config", {"api_key": "short"})
        self.assertEqual(status, 200)
        self.assertTrue(cfg["api_key_set"])
        self.assertEqual(cfg["api_key_hint"], "")

        status, cfg = self._request("PUT", "/v1/config", {"clear_api_key": True})
        self.assertEqual(status, 200)
        self.assertFalse(cfg["api_key_set"])
        self.assertEqual(cfg["api_key_hint"], "")

    def test_config_validation_errors(self):
        status, err = self._request("PUT", "/v1/config", {"mode": "invalid"})
        self.assertEqual(status, 400)
        self.assertIn("error", err)

        status, err = self._request("PUT", "/v1/config", {"local_engine": "unknown_engine"})
        self.assertEqual(status, 400)

        status, err = self._request("PUT", "/v1/config", {"api_provider": "unknown"})
        self.assertEqual(status, 400)

        status, err = self._request("PUT", "/v1/config", {"active_skills": ["../evil"]})
        self.assertEqual(status, 400)

        status, err = self._request("PUT", "/v1/config", raw_body=b"{not-json")
        self.assertEqual(status, 400)

    # ------------------------------------------------------------------
    # Skills seeding, parsing, CRUD & security tests
    # ------------------------------------------------------------------

    def test_starter_skills_seeded_and_parsed(self):
        status, resp = self._request("GET", "/v1/skills")
        self.assertEqual(status, 200)
        ids = {s["id"] for s in resp["skills"]}
        self.assertEqual(
            ids,
            {
                "interview-technical", "interview-behavioral-star", "interview-coding-live",
                "sales-objections", "tech-architecture", "math-full-analysis",
            },
        )
        by_id_active = {s["id"]: s["active"] for s in resp["skills"]}
        self.assertTrue(by_id_active["interview-technical"])  # default active skill
        by_id = {s["id"]: s for s in resp["skills"]}
        self.assertEqual(by_id["interview-behavioral-star"]["name"], "Співбесіда: поведінкові питання (STAR)")
        self.assertTrue(by_id["interview-behavioral-star"]["description"])
        self.assertFalse(by_id["interview-behavioral-star"]["active"])
        self.assertEqual(
            by_id["math-full-analysis"]["name"],
            "Матан: повне дослідження функції (12 пунктів)",
        )
        self.assertIn("signline", by_id["math-full-analysis"]["content"])
        self.assertIn("asymptotes", by_id["math-full-analysis"]["content"])

    def test_frontmatter_and_heading_parsing(self):
        fm = "---\nname: Custom Name\ndescription: Short desc\n---\nLine 1\nLine 2"
        p1 = brain.parse_skill_markdown(fm, fallback_id="x")
        self.assertEqual(p1["name"], "Custom Name")
        self.assertEqual(p1["description"], "Short desc")
        self.assertEqual(p1["body"], "Line 1\nLine 2")
        self.assertNotIn("---", p1["body"])

        heading_md = "# Заголовок навички\n\n- Перший рядок опису\n- Другий рядок"
        p2 = brain.parse_skill_markdown(heading_md, fallback_id="fallback")
        self.assertEqual(p2["name"], "Заголовок навички")
        self.assertEqual(p2["description"], "Перший рядок опису")
        self.assertIn("Перший рядок опису", p2["body"])

    def test_skill_crud_and_slugify(self):
        status, created = self._request("POST", "/v1/skills", {
            "name": "Переговори з клієнтом",
            "content": "Тримай тон спокійним та конкретним.",
            "active": True,
        })
        self.assertEqual(status, 201)
        self.assertRegex(created["id"], r"^[a-z0-9_-]{1,64}$")
        self.assertEqual(created["name"], "Переговори з клієнтом")
        self.assertTrue(created["active"])

        status, health = self._request("GET", "/")
        self.assertEqual(health["active_skills_count"], 2)  # default interview-technical + created

        status, created2 = self._request("POST", "/v1/skills", {
            "id": "my_custom-skill",
            "name": "My Skill",
            "content": "# My Skill\n\nAlways mention latency.",
            "active": True,
        })
        self.assertEqual(status, 201)
        self.assertEqual(created2["id"], "my_custom-skill")
        self.assertEqual(created2["content"], "# My Skill\n\nAlways mention latency.")

        status, deleted = self._request("DELETE", "/v1/skills/my_custom-skill")
        self.assertEqual(status, 200)
        self.assertEqual(deleted, {"ok": True, "id": "my_custom-skill"})
        self.assertFalse(os.path.exists(os.path.join(brain.SKILLS_DIR, "my_custom-skill.md")))

        status, cfg = self._request("GET", "/v1/config")
        self.assertNotIn("my_custom-skill", cfg["active_skills"])

        status, err = self._request("DELETE", "/v1/skills/does-not-exist")
        self.assertEqual(status, 404)
        self.assertIn("error", err)

    def test_skill_path_traversal_rejected(self):
        bad_ids = ["../config", "..", "a/b", "a\\b", "UPPER", "has space", "a" * 65, "foo.md"]
        for bad in bad_ids:
            status, err = self._request("POST", "/v1/skills", {
                "id": bad,
                "name": "Evil",
                "content": "nope",
            })
            self.assertEqual(status, 400, f"Expected 400 for id={bad!r}")
            self.assertIn("error", err)

        for path in (
            "/v1/skills/..%2Fconfig",
            "/v1/skills/../config",
            "/v1/skills/UPPER",
            "/v1/skills/bad%20id",
            "/v1/skills/",
        ):
            status, err = self._request("DELETE", path)
            self.assertEqual(status, 400, f"Expected 400 for DELETE {path}")
            self.assertIn("error", err)

    # ------------------------------------------------------------------
    # Local CLI engines (all 6)
    # ------------------------------------------------------------------

    def test_cli_mode_claude_with_active_skills(self):
        self._request("GET", "/v1/skills")
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "claude",
            "cli_bin": "/fake/claude",
            "cli_model": "sonnet",
            "active_skills": ["interview-behavioral-star", "tech-architecture"],
        })

        fake_proc = subprocess.CompletedProcess(
            args=["/fake/claude"], returncode=0, stdout="Коротка відповідь\n", stderr=""
        )
        with mock.patch("subprocess.run", return_value=fake_proc) as m_run:
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "Як масштабувати Redis?"}],
            })

        self.assertEqual(status, 200)
        self.assertEqual(resp["object"], "chat.completion")
        self.assertEqual(resp["model"], "sonnet")
        self.assertEqual(resp["choices"][0]["message"]["content"], "Коротка відповідь")

        cmd = m_run.call_args[0][0]
        self.assertEqual(cmd[0], "/fake/claude")
        self.assertEqual(cmd[1:4], ["-p", "--model", "sonnet"])
        self.assertIn("--append-system-prompt", cmd)
        sys_prompt = cmd[cmd.index("--append-system-prompt") + 1]
        self.assertIn(brain.BASE_SYSTEM, sys_prompt)
        self.assertIn("### Skill: Співбесіда: поведінкові питання (STAR)", sys_prompt)
        self.assertIn("### Skill: Технічна архітектура", sys_prompt)
        self.assertNotIn("description: Чіткі відповіді", sys_prompt)
        self.assertLess(
            sys_prompt.index("### Skill: Співбесіда: поведінкові питання (STAR)"),
            sys_prompt.index("### Skill: Технічна архітектура"),
        )
        self.assertEqual(m_run.call_args[1]["cwd"], brain.BASE_DIR)
        self.assertEqual(m_run.call_args[1]["timeout"], brain.CLAUDE_TIMEOUT)
        self.assertGreaterEqual(brain.CLAUDE_TIMEOUT, 150)

    def test_cli_engines_antigravity_gemini_qwen(self):
        self._request("GET", "/v1/skills")

        # Antigravity (stdin combined_prompt, model omitted when blank)
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "antigravity",
            "cli_bin": "/fake/agy",
            "cli_model": "",
            "active_skills": ["sales-objections"],
        })
        fake_proc = subprocess.CompletedProcess(args=[], returncode=0, stdout="agy ok\n", stderr="")
        with mock.patch("subprocess.run", return_value=fake_proc) as m_run:
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "Дорого!"}],
            })
        self.assertEqual(status, 200)
        self.assertEqual(resp["choices"][0]["message"]["content"], "agy ok")
        cmd = m_run.call_args[0][0]
        self.assertEqual(cmd, ["/fake/agy", "-p", "--output-format", "text", "--disable-slash-commands"])
        stdin_val = m_run.call_args[1]["input"]
        self.assertIn("[SYSTEM]\n" + brain.BASE_SYSTEM, stdin_val)
        self.assertIn("### Skill: Продажі та переговори", stdin_val)
        self.assertIn("Дорого!", stdin_val)

        # Gemini & Qwen (-p combined_prompt, optional --model, --output-format text)
        for eng, model_val in (("gemini", "gemini-2.5-pro"), ("qwen", "")):
            with self.subTest(engine=eng):
                self._request("PUT", "/v1/config", {
                    "mode": "cli",
                    "local_engine": eng,
                    "cli_bin": f"/fake/{eng}",
                    "cli_model": model_val,
                    "active_skills": ["tech-architecture"],
                })
                proc = subprocess.CompletedProcess(args=[], returncode=0, stdout=f"{eng} reply", stderr="")
                with mock.patch("subprocess.run", return_value=proc) as m_run:
                    status, resp = self._request("POST", "/v1/chat/completions", {
                        "messages": [{"role": "user", "content": "CAP theorem?"}],
                    })
                self.assertEqual(status, 200)
                self.assertEqual(resp["choices"][0]["message"]["content"], f"{eng} reply")
                cmd = m_run.call_args[0][0]
                self.assertEqual(cmd[0], f"/fake/{eng}")
                self.assertEqual(cmd[1], "-p")
                self.assertIn("### Skill: Технічна архітектура", cmd[2])
                self.assertIn("CAP theorem?", cmd[2])
                if model_val:
                    self.assertIn("--model", cmd)
                    self.assertIn(model_val, cmd)
                else:
                    self.assertNotIn("--model", cmd)
                self.assertEqual(cmd[-2:], ["--output-format", "text"])
                self.assertIsNone(m_run.call_args[1]["input"])

    def test_cli_engine_codex_reads_output_file_and_cleans_up(self):
        self._request("GET", "/v1/skills")
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "codex",
            "cli_bin": "/fake/codex",
            "cli_model": "o3-mini",
            "active_skills": ["interview-behavioral-star"],
        })

        seen_out_paths = []

        def fake_codex(cmd, **kwargs):
            idx = cmd.index("--output-last-message")
            out_path = cmd[idx + 1]
            seen_out_paths.append(out_path)
            with open(out_path, "w", encoding="utf-8") as f:
                f.write("Codex final message\n")
            return subprocess.CompletedProcess(args=cmd, returncode=0, stdout="noisy logs", stderr="")

        with mock.patch("subprocess.run", side_effect=fake_codex) as m_run:
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "Explain GIL"}],
            })

        self.assertEqual(status, 200)
        self.assertEqual(resp["choices"][0]["message"]["content"], "Codex final message")
        cmd = m_run.call_args[0][0]
        self.assertEqual(cmd[:5], ["/fake/codex", "exec", "--skip-git-repo-check", "--model", "o3-mini"])
        self.assertEqual(cmd[-1], "-")
        self.assertIn("### Skill: Співбесіда: поведінкові питання (STAR)", m_run.call_args[1]["input"])
        # Temp output file must be unlinked
        self.assertEqual(len(seen_out_paths), 1)
        self.assertFalse(os.path.exists(seen_out_paths[0]))

    def test_cli_engine_custom_cli_template_stdin_and_empty_error(self):
        self._request("GET", "/v1/skills")

        # Empty custom_cli_cmd -> 400
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "custom_cli",
            "custom_cli_cmd": "",
        })
        status, err = self._request("POST", "/v1/chat/completions", {
            "messages": [{"role": "user", "content": "hi"}],
        })
        self.assertEqual(status, 400)
        self.assertIn("custom_cli_cmd", err["error"]["message"])

        # Template with {prompt} and {model}
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "custom_cli",
            "cli_model": "fast-1",
            "custom_cli_cmd": '/usr/local/bin/mycli --m {model} -q "{prompt}"',
            "active_skills": ["sales-objections"],
        })
        proc = subprocess.CompletedProcess(args=[], returncode=0, stdout="custom reply", stderr="")
        with mock.patch("subprocess.run", return_value=proc) as m_run:
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "Price?"}],
            })
        self.assertEqual(status, 200)
        self.assertEqual(resp["choices"][0]["message"]["content"], "custom reply")
        cmd = m_run.call_args[0][0]
        self.assertEqual(cmd[:4], ["/usr/local/bin/mycli", "--m", "fast-1", "-q"])
        self.assertIn("### Skill: Продажі та переговори", cmd[4])
        self.assertIsNone(m_run.call_args[1]["input"])

        # Template without {prompt} -> stdin receives combined_prompt
        self._request("PUT", "/v1/config", {
            "custom_cli_cmd": "/usr/local/bin/stdin-cli --run",
        })
        with mock.patch("subprocess.run", return_value=proc) as m_run:
            status, _ = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "Stdin test"}],
            })
        self.assertEqual(status, 200)
        self.assertEqual(m_run.call_args[0][0], ["/usr/local/bin/stdin-cli", "--run"])
        self.assertIn("### Skill: Продажі та переговори", m_run.call_args[1]["input"])
        self.assertIn("Stdin test", m_run.call_args[1]["input"])

    # ------------------------------------------------------------------
    # Local Server engines (all 5) & Discovery Endpoints
    # ------------------------------------------------------------------

    def test_local_server_engines_no_api_key_and_skills_injection(self):
        self._request("GET", "/v1/skills")
        cases = [
            ("ollama", "http://127.0.0.1:11434/v1/chat/completions", "llama3.2"),
            ("lmstudio", "http://127.0.0.1:1234/v1/chat/completions", "qwen2.5-7b"),
            ("llamacpp", "http://127.0.0.1:8080/v1/chat/completions", "mistral.gguf"),
            ("mlx", "http://127.0.0.1:8080/v1/chat/completions", "mlx-community/Llama-3.2"),
            ("custom_local", "http://127.0.0.1:8000/v1/chat/completions", "vllm-model"),
        ]

        for eng, expected_url, model_name in cases:
            with self.subTest(engine=eng):
                captured = {}

                def fake_urlopen(req, timeout=None, context=None):
                    if req.get_method() == "GET":
                        return _FakeHTTPResponse({"data": [{"id": model_name}]})
                    captured["url"] = req.full_url
                    captured["headers"] = {k.lower(): v for k, v in req.header_items()}
                    captured["body"] = json.loads(req.data.decode("utf-8"))
                    return _FakeHTTPResponse({
                        "choices": [{"message": {"role": "assistant", "content": f"reply-{eng}"}}]
                    })

                with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
                    put_status, put_cfg = self._request("PUT", "/v1/config", {
                        "mode": "cli",
                        "local_engine": eng,
                        "local_base_url": "",
                        "local_model": model_name,
                        "clear_api_key": True,
                        "active_skills": ["tech-architecture"],
                    })
                    self.assertEqual(put_status, 200)
                    self.assertTrue(put_cfg["cli_available"])
                    status, resp = self._request("POST", "/v1/chat/completions", {
                        "messages": [{"role": "user", "content": "Kafka vs RabbitMQ?"}],
                    })

                self.assertEqual(status, 200)
                self.assertEqual(resp["model"], model_name)
                self.assertEqual(resp["choices"][0]["message"]["content"], f"reply-{eng}")
                self.assertEqual(captured["url"], expected_url)
                self.assertNotIn("authorization", captured["headers"])
                self.assertEqual(captured["body"]["model"], model_name)
                sys_msg = captured["body"]["messages"][0]
                self.assertEqual(sys_msg["role"], "system")
                self.assertIn(brain.BASE_SYSTEM, sys_msg["content"])
                self.assertIn("### Skill: Технічна архітектура", sys_msg["content"])

    def test_local_server_auto_picks_first_model_when_blank(self):
        self._request("GET", "/v1/skills")

        def fake_urlopen(req, timeout=None, context=None):
            if req.get_method() == "GET" and req.full_url == "http://127.0.0.1:11434/api/tags":
                return _FakeHTTPResponse({"models": [{"name": "qwen2.5:7b"}, {"name": "llama3:8b"}]})
            if req.get_method() == "POST" and req.full_url == "http://127.0.0.1:11434/v1/chat/completions":
                body = json.loads(req.data.decode("utf-8"))
                return _FakeHTTPResponse({
                    "choices": [{"message": {"role": "assistant", "content": f"used:{body['model']}"}}]
                })
            raise AssertionError(f"Unexpected request: {req.get_method()} {req.full_url}")

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            self._request("PUT", "/v1/config", {
                "mode": "cli",
                "local_engine": "ollama",
                "local_model": "",
                "local_base_url": "",
            })
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hello"}],
            })

        self.assertEqual(status, 200)
        self.assertEqual(resp["model"], "qwen2.5:7b")
        self.assertEqual(resp["choices"][0]["message"]["content"], "used:qwen2.5:7b")

        # When server unreachable and local_model blank -> clear 400 error
        with mock.patch("urllib.request.urlopen", side_effect=urllib.error.URLError("Connection refused")):
            status, err = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hello"}],
            })
        self.assertEqual(status, 400)
        self.assertIn("No model", err["error"]["message"])

    def test_get_local_engines_and_post_local_models(self):
        def fake_urlopen(req, timeout=None, context=None):
            if req.full_url == "http://127.0.0.1:11434/api/tags":
                return _FakeHTTPResponse({"models": [{"name": "llama3.2:latest"}]})
            if req.full_url == "http://127.0.0.1:1234/v1/models":
                return _FakeHTTPResponse({"data": [{"id": "lmstudio-model-1"}]})
            raise urllib.error.URLError("Connection refused")

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen), \
             mock.patch.object(brain, "_resolve_executable", side_effect=lambda c: "/opt/homebrew/bin/claude" if c == "claude" else ""):
            status, res = self._request("GET", "/v1/local/engines")

        self.assertEqual(status, 200)
        engines = res["engines"]
        self.assertEqual(len(engines), 11)
        expected_ids = [
            "claude", "antigravity", "gemini", "qwen", "codex", "custom_cli",
            "ollama", "lmstudio", "llamacpp", "mlx", "custom_local",
        ]
        self.assertEqual([e["id"] for e in engines], expected_ids)

        required_keys = {
            "id", "name", "kind", "available", "bin_path",
            "default_url", "default_model", "install_hint", "models",
        }
        for e in engines:
            self.assertEqual(set(e.keys()), required_keys)

        by_id = {e["id"]: e for e in engines}
        self.assertTrue(by_id["claude"]["available"])
        self.assertEqual(by_id["claude"]["bin_path"], "/opt/homebrew/bin/claude")
        self.assertFalse(by_id["gemini"]["available"])
        self.assertTrue(by_id["ollama"]["available"])
        self.assertEqual(by_id["ollama"]["models"], ["llama3.2:latest"])
        self.assertTrue(by_id["lmstudio"]["available"])
        self.assertEqual(by_id["lmstudio"]["models"], ["lmstudio-model-1"])
        self.assertFalse(by_id["mlx"]["available"])

        # POST /v1/local/models for Ollama
        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = self._request("POST", "/v1/local/models", {"engine": "ollama"})
        self.assertEqual(status, 200)
        self.assertEqual(res, {"ok": True, "models": ["llama3.2:latest"]})

        # POST /v1/local/models with custom base_url for LM Studio
        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = self._request("POST", "/v1/local/models", {
                "engine": "lmstudio",
                "base_url": "http://127.0.0.1:1234/v1",
            })
        self.assertEqual(status, 200)
        self.assertEqual(res, {"ok": True, "models": ["lmstudio-model-1"]})

        # POST /v1/local/models when server unreachable -> 200 ok=False
        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = self._request("POST", "/v1/local/models", {"engine": "mlx"})
        self.assertEqual(status, 200)
        self.assertFalse(res["ok"])
        self.assertEqual(res["models"], [])
        self.assertTrue(res["error"])

        # Invalid engine -> 400
        status, err = self._request("POST", "/v1/local/models", {"engine": "nope"})
        self.assertEqual(status, 400)
        self.assertIn("error", err)

    # ------------------------------------------------------------------
    # Cloud API providers
    # ------------------------------------------------------------------

    def test_api_mode_openai_compatible_providers(self):
        cases = [
            ("deepseek", "https://api.deepseek.com/v1/chat/completions", "deepseek-chat", False),
            ("openai", "https://api.openai.com/v1/chat/completions", "gpt-4o-mini", False),
            ("openrouter", "https://openrouter.ai/api/v1/chat/completions", "openai/gpt-4o-mini", True),
            ("gemini", "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions", "gemini-2.5-flash", False),
        ]
        self._request("GET", "/v1/skills")

        for provider, expected_url, expected_model, expect_or_headers in cases:
            with self.subTest(provider=provider):
                self._request("PUT", "/v1/config", {
                    "mode": "api",
                    "api_provider": provider,
                    "api_base_url": "",
                    "api_model": "",
                    "api_key": f"key-{provider}-9999",
                    "active_skills": ["sales-objections"],
                })

                captured = {}

                def fake_urlopen(req, timeout=None, context=None):
                    captured["url"] = req.full_url
                    captured["headers"] = {k.lower(): v for k, v in req.header_items()}
                    captured["body"] = json.loads(req.data.decode("utf-8"))
                    return _FakeHTTPResponse({
                        "choices": [{"message": {"role": "assistant", "content": f"ok-{provider}"}}]
                    })

                with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
                    status, resp = self._request("POST", "/v1/chat/completions", {
                        "messages": [
                            {"role": "system", "content": "Extra caller system"},
                            {"role": "user", "content": "Клієнт каже дорого"},
                        ]
                    })

                self.assertEqual(status, 200)
                self.assertEqual(resp["model"], expected_model)
                self.assertEqual(resp["choices"][0]["message"]["content"], f"ok-{provider}")
                self.assertEqual(captured["url"], expected_url)
                self.assertEqual(captured["headers"]["authorization"], f"Bearer key-{provider}-9999")
                if expect_or_headers:
                    self.assertEqual(captured["headers"]["http-referer"], "http://127.0.0.1")
                    self.assertEqual(captured["headers"]["x-title"], "Pluely Brain")

                sent_msgs = captured["body"]["messages"]
                self.assertEqual(sent_msgs[0]["role"], "system")
                self.assertIn(brain.BASE_SYSTEM, sent_msgs[0]["content"])
                self.assertIn("### Skill: Продажі та переговори", sent_msgs[0]["content"])
                self.assertIn("Extra caller system", sent_msgs[0]["content"])
                self.assertEqual(sent_msgs[1], {"role": "user", "content": "Клієнт каже дорого"})

    def test_api_mode_anthropic(self):
        self._request("GET", "/v1/skills")
        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "anthropic",
            "api_key": "sk-ant-test-1234",
            "api_model": "",
            "api_base_url": "",
            "active_skills": ["interview-behavioral-star"],
        })

        captured = {}

        def fake_urlopen(req, timeout=None, context=None):
            captured["url"] = req.full_url
            captured["headers"] = {k.lower(): v for k, v in req.header_items()}
            captured["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeHTTPResponse({
                "content": [
                    {"type": "text", "text": "Пункт 1."},
                    {"type": "text", "text": "Пункт 2."},
                ]
            })

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [
                    {"role": "system", "content": "Incoming sys"},
                    {"role": "user", "content": "Розкажи про конфлікт"},
                ]
            })

        self.assertEqual(status, 200)
        self.assertEqual(resp["model"], "claude-3-5-haiku-latest")
        self.assertEqual(resp["choices"][0]["message"]["content"], "Пункт 1.\nПункт 2.")
        self.assertEqual(captured["url"], "https://api.anthropic.com/v1/messages")
        self.assertEqual(captured["headers"]["x-api-key"], "sk-ant-test-1234")
        self.assertEqual(captured["headers"]["anthropic-version"], "2023-06-01")
        self.assertGreaterEqual(captured["body"]["max_tokens"], 8192)
        self.assertIn("### Skill: Співбесіда: поведінкові питання (STAR)", captured["body"]["system"])
        self.assertIn("Incoming sys", captured["body"]["system"])
        self.assertEqual(captured["body"]["messages"], [
            {"role": "user", "content": "Розкажи про конфлікт"},
        ])

    def test_api_mode_errors(self):
        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "deepseek",
            "clear_api_key": True,
        })
        status, err = self._request("POST", "/v1/chat/completions", {
            "messages": [{"role": "user", "content": "hi"}],
        })
        self.assertEqual(status, 400)
        self.assertIn("API key", err["error"]["message"])

        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "custom",
            "api_base_url": "",
            "api_model": "local-model",
        })
        status, err = self._request("POST", "/v1/chat/completions", {
            "messages": [{"role": "user", "content": "hi"}],
        })
        self.assertEqual(status, 400)
        self.assertIn("base URL", err["error"]["message"])

        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "openai",
            "api_key": "sk-bad-key-1234",
            "api_base_url": "",
            "api_model": "",
        })
        http_err = urllib.error.HTTPError(
            url="https://api.openai.com/v1/chat/completions",
            code=401,
            msg="Unauthorized",
            hdrs={},
            fp=io.BytesIO(b'{"error":{"message":"Incorrect API key provided"}}'),
        )
        with mock.patch("urllib.request.urlopen", side_effect=http_err):
            status, err = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hi"}],
            })
        self.assertEqual(status, 502)
        self.assertIn("Incorrect API key provided", err["error"]["message"])

        with mock.patch("urllib.request.urlopen", side_effect=TimeoutError("timed out")):
            status, err = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hi"}],
            })
        self.assertEqual(status, 504)
        self.assertIn("timed out", err["error"]["message"])

        with mock.patch(
            "urllib.request.urlopen",
            side_effect=urllib.error.URLError("DNS lookup failed"),
        ):
            status, err = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hi"}],
            })
        self.assertEqual(status, 502)
        self.assertIn("Network error", err["error"]["message"])

    def test_api_mode_custom_provider(self):
        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "custom",
            "api_base_url": "http://localhost:11434/v1/",
            "api_model": "llama3",
            "clear_api_key": True,
        })
        captured = {}

        def fake_urlopen(req, timeout=None, context=None):
            captured["url"] = req.full_url
            captured["auth"] = req.get_header("Authorization")
            return _FakeHTTPResponse({
                "choices": [{"message": {"role": "assistant", "content": "local ok"}}]
            })

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "ping"}],
            })
        self.assertEqual(status, 200)
        self.assertEqual(resp["choices"][0]["message"]["content"], "local ok")
        self.assertEqual(captured["url"], "http://localhost:11434/v1/chat/completions")
        self.assertIsNone(captured["auth"])

    # ------------------------------------------------------------------
    # POST /v1/test endpoint
    # ------------------------------------------------------------------

    def test_v1_test_unsaved_override_inherits_key_and_skills(self):
        self._request("GET", "/v1/skills")
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "api_provider": "deepseek",
            "api_key": "sk-saved-key-4321",
            "active_skills": ["tech-architecture"],
        })

        seen = {}

        def fake_urlopen(req, timeout=None, context=None):
            seen["auth"] = req.get_header("Authorization")
            seen["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeHTTPResponse({
                "choices": [{"message": {"role": "assistant", "content": "Готово"}}]
            })

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = self._request("POST", "/v1/test", {
                "config": {"mode": "api", "api_provider": "deepseek", "api_key": ""},
                "prompt": "Тест",
            })

        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["reply"], "Готово")
        self.assertEqual(res["model"], "deepseek-chat")
        self.assertIsInstance(res["latency_ms"], int)
        self.assertEqual(seen["auth"], "Bearer sk-saved-key-4321")
        sys_content = seen["body"]["messages"][0]["content"]
        self.assertEqual(sys_content, brain.PING_SYSTEM)  # lightweight ping: no skills / plot
        self.assertEqual(seen["body"]["max_tokens"], brain.PING_MAX_TOKENS)

        status, cfg = self._request("GET", "/v1/config")
        self.assertEqual(cfg["mode"], "cli")

    def test_v1_test_with_local_engine_overrides(self):
        self._request("GET", "/v1/skills")
        self._request("PUT", "/v1/config", {
            "mode": "api",
            "active_skills": ["interview-behavioral-star"],
        })

        # Override to local ollama server without saving
        def fake_urlopen(req, timeout=None, context=None):
            body = json.loads(req.data.decode("utf-8"))
            self.assertNotIn("### Skill:", body["messages"][0]["content"])
            return _FakeHTTPResponse({
                "choices": [{"message": {"role": "assistant", "content": "Готово-ollama"}}]
            })

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = self._request("POST", "/v1/test", {
                "config": {"mode": "local", "local_engine": "ollama", "local_model": "llama3.2"},
                "prompt": "Тест",
            })
        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["reply"], "Готово-ollama")
        self.assertEqual(res["model"], "llama3.2")

        # Override to local gemini CLI without saving
        proc = subprocess.CompletedProcess(args=[], returncode=0, stdout="Готово-gemini", stderr="")
        with mock.patch("subprocess.run", return_value=proc) as m_run:
            status, res = self._request("POST", "/v1/test", {
                "config": {"mode": "cli", "local_engine": "gemini", "cli_bin": "/fake/gemini", "cli_model": ""},
                "prompt": "Тест",
            })
        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["reply"], "Готово-gemini")
        self.assertNotIn("### Skill:", m_run.call_args[0][0][2])
        self.assertIn(brain.PING_SYSTEM, m_run.call_args[0][0][2])

        # Saved config remains mode="api"
        status, cfg = self._request("GET", "/v1/config")
        self.assertEqual(cfg["mode"], "api")

    def test_v1_test_failure_returns_200_ok_false(self):
        with mock.patch("subprocess.run", side_effect=FileNotFoundError("no claude")):
            status, res = self._request("POST", "/v1/test", {})
        self.assertEqual(status, 200)
        self.assertFalse(res["ok"])
        self.assertIn("not found", res["error"])
        self.assertIsInstance(res["latency_ms"], int)

    # ------------------------------------------------------------------
    # POST /v1/vision endpoint
    # ------------------------------------------------------------------

    def test_system_prompts_full_markdown_and_plot_spec(self):
        self.assertGreaterEqual(brain.CLAUDE_TIMEOUT, 150)
        self.assertGreaterEqual(brain.API_TIMEOUT, 150)
        self.assertIn("Markdown", brain.BASE_SYSTEM)
        self.assertNotIn("```plot", brain.BASE_SYSTEM)
        self.assertNotIn("```signline", brain.BASE_SYSTEM)
        self.assertNotIn("до 25 слів", brain.BASE_SYSTEM)
        for prompt_name, text in (
            ("VISION_SYSTEM", brain.VISION_SYSTEM),
        ):
            with self.subTest(prompt=prompt_name):
                self.assertIn("Markdown", text)
                self.assertIn("```plot", text)
                self.assertIn("```signline", text)
                self.assertIn('"functions"', text)
                self.assertIn('"asymptotes"', text)
                self.assertIn('"open"', text)
                self.assertNotIn("до 25 слів", text)
        self.assertIn("ПОВНИЙ", brain.VISION_SYSTEM)
        self.assertIn("НІКОЛИ", brain.VISION_SYSTEM)

    def test_vision_validation_errors(self):
        # Empty payload -> 400
        status, err = self._request("POST", "/v1/vision", {})
        self.assertEqual(status, 400)
        self.assertIn("error", err)

        # Bad base64 -> 400
        status, err = self._request("POST", "/v1/vision", {"image_base64": "!!!not-base64!!!"})
        self.assertEqual(status, 400)
        self.assertIn("base64", err["error"]["message"].lower())

        # Unsupported mime_type -> 400
        sample_b64 = base64.b64encode(b"fakeimg").decode("ascii")
        status, err = self._request("POST", "/v1/vision", {
            "image_base64": sample_b64,
            "mime_type": "image/gif",
        })
        self.assertEqual(status, 400)
        self.assertIn("mime_type", err["error"]["message"])

        # Decoded image > 10MB -> 413
        oversize = base64.b64encode(b"x" * (10 * 1024 * 1024 + 1)).decode("ascii")
        status, err = self._request("POST", "/v1/vision", {
            "image_base64": oversize,
            "mime_type": "image/jpeg",
        })
        self.assertEqual(status, 413)
        self.assertIn("error", err)

    def test_vision_anthropic_multimodal_and_active_skills(self):
        self._request("GET", "/v1/skills")
        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "anthropic",
            "api_key": "sk-ant-vision-1234",
            "active_skills": ["tech-architecture"],
        })
        img_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\nfake").decode("ascii")
        captured = {}

        def fake_urlopen(req, timeout=None, context=None):
            captured["url"] = req.full_url
            captured["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeHTTPResponse({"content": [{"type": "text", "text": "Відповідь: B"}]})

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "mime_type": "image/png",
                "prompt": "Вибери правильний варіант",
                "context": "Питання по мережах",
            })

        self.assertEqual(status, 200)
        self.assertEqual(res, {
            "ok": True,
            "answer": "Відповідь: B",
            "model": "claude-3-5-haiku-latest",
            "used_vision": True,
        })
        self.assertEqual(captured["url"], "https://api.anthropic.com/v1/messages")
        self.assertGreaterEqual(captured["body"]["max_tokens"], 8192)
        self.assertIn(brain.VISION_SYSTEM, captured["body"]["system"])
        self.assertIn("### Skill: Технічна архітектура", captured["body"]["system"])
        blocks = captured["body"]["messages"][0]["content"]
        self.assertEqual(blocks[0], {
            "type": "image",
            "source": {"type": "base64", "media_type": "image/png", "data": img_b64},
        })
        self.assertEqual(blocks[1]["type"], "text")
        self.assertIn("Вибери правильний варіант", blocks[1]["text"])
        self.assertIn("Питання по мережах", blocks[1]["text"])

    def test_vision_openai_and_local_server_auto_fallback_to_ocr(self):
        self._request("GET", "/v1/skills")
        img_b64 = base64.b64encode(b"\xff\xd8\xff\xe0fakejpg").decode("ascii")

        # 1) OpenAI direct multimodal succeeds
        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "openai",
            "api_key": "sk-openai-vision-1234",
            "active_skills": ["interview-behavioral-star"],
        })
        seen_oai = {}

        def fake_oai(req, timeout=None, context=None):
            seen_oai["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeHTTPResponse({"choices": [{"message": {"content": "O(n log n)"}}]})

        with mock.patch("urllib.request.urlopen", side_effect=fake_oai):
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "mime_type": "image/jpeg",
                "ocr_text": "Merge sort complexity?",
            })
        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertTrue(res["used_vision"])
        self.assertEqual(res["answer"], "O(n log n)")
        self.assertIn("### Skill: Співбесіда: поведінкові питання (STAR)", seen_oai["body"]["messages"][0]["content"])
        user_parts = seen_oai["body"]["messages"][1]["content"]
        self.assertEqual(user_parts[1]["type"], "image_url")
        self.assertEqual(user_parts[1]["image_url"]["url"], f"data:image/jpeg;base64,{img_b64}")

        # 2) Local server (ollama) returns HTTP 400 for image -> auto-retries text-only with ocr_text
        calls = []

        def fake_ollama(req, timeout=None, context=None):
            if req.get_method() == "GET":
                return _FakeHTTPResponse({"models": [{"name": "llama3.2"}]})
            body = json.loads(req.data.decode("utf-8"))
            calls.append(body)
            if isinstance(body["messages"][1]["content"], list):
                raise urllib.error.HTTPError(
                    url=req.full_url,
                    code=400,
                    msg="Bad Request",
                    hdrs={},
                    fp=io.BytesIO(b'{"error":{"message":"model does not support images"}}'),
                )
            return _FakeHTTPResponse({"choices": [{"message": {"content": "x = 42"}}]})

        with mock.patch("urllib.request.urlopen", side_effect=fake_ollama):
            self._request("PUT", "/v1/config", {
                "mode": "cli",
                "local_engine": "ollama",
                "local_model": "llama3.2",
                "active_skills": ["interview-behavioral-star"],
            })
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "ocr_text": "Solve 2x = 84",
            })

        self.assertEqual(status, 200)
        self.assertEqual(res, {
            "ok": True,
            "answer": "x = 42",
            "model": "llama3.2",
            "used_vision": False,
        })
        self.assertEqual(len(calls), 2)
        self.assertIsInstance(calls[0]["messages"][1]["content"], list)
        self.assertIsInstance(calls[1]["messages"][1]["content"], str)
        self.assertIn("Solve 2x = 84", calls[1]["messages"][1]["content"])

    def test_vision_deepseek_ocr_only_and_missing_ocr_error(self):
        self._request("PUT", "/v1/config", {
            "mode": "api",
            "api_provider": "deepseek",
            "api_key": "sk-deepseek-1234",
        })
        img_b64 = base64.b64encode(b"jpgbytes").decode("ascii")

        # Image without OCR -> 400 explaining DeepSeek needs OCR
        status, err = self._request("POST", "/v1/vision", {"image_base64": img_b64})
        self.assertEqual(status, 400)
        self.assertIn("DeepSeek", err["error"]["message"])

        # With OCR -> succeeds text-only (used_vision=False)
        captured = {}

        def fake_ds(req, timeout=None, context=None):
            captured["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeHTTPResponse({"choices": [{"message": {"content": "42"}}]})

        with mock.patch("urllib.request.urlopen", side_effect=fake_ds):
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "ocr_text": "6 * 7 = ?",
            })
        self.assertEqual(status, 200)
        self.assertEqual(res, {
            "ok": True,
            "answer": "42",
            "model": "deepseek-chat",
            "used_vision": False,
        })
        self.assertIsInstance(captured["body"]["messages"][1]["content"], str)
        self.assertIn("6 * 7 = ?", captured["body"]["messages"][1]["content"])

    def test_vision_cli_engines_and_temp_file_cleanup(self):
        self._request("GET", "/v1/skills")
        img_bytes = b"\x89PNG\r\n\x1a\npngdata"
        img_b64 = base64.b64encode(img_bytes).decode("ascii")

        # 1) Claude CLI: --allowedTools Read + temp file exists during call & deleted after
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "claude",
            "cli_bin": "/fake/claude",
            "cli_model": "sonnet",
            "active_skills": ["tech-architecture"],
        })
        seen_paths = []

        def fake_claude(cmd, **kwargs):
            stdin = kwargs["input"]
            self.assertIn("screenshot.png", stdin)
            for token in stdin.split():
                if token.endswith("screenshot.png"):
                    seen_paths.append(token)
                    self.assertTrue(os.path.isfile(token))
            return subprocess.CompletedProcess(args=cmd, returncode=0, stdout="claude vision ok", stderr="")

        with mock.patch("subprocess.run", side_effect=fake_claude) as m_run:
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "mime_type": "image/png",
                "prompt": "Поясни діаграму",
            })
        self.assertEqual(status, 200)
        self.assertEqual(res, {"ok": True, "answer": "claude vision ok", "model": "sonnet", "used_vision": True})
        cmd = m_run.call_args[0][0]
        self.assertEqual(cmd[-2:], ["--allowedTools", "Read"])
        sys_arg = cmd[cmd.index("--append-system-prompt") + 1]
        self.assertIn(brain.VISION_SYSTEM, sys_arg)
        self.assertIn("### Skill: Технічна архітектура", sys_arg)
        self.assertEqual(len(seen_paths), 1)
        self.assertFalse(os.path.exists(seen_paths[0]))
        self.assertFalse(os.path.exists(os.path.dirname(seen_paths[0])))

        # 2) Antigravity CLI: --add-dir <tmp_dir>
        self._request("PUT", "/v1/config", {
            "local_engine": "antigravity",
            "cli_bin": "/fake/agy",
            "cli_model": "",
        })
        seen_dirs = []

        def fake_agy(cmd, **kwargs):
            d = cmd[cmd.index("--add-dir") + 1]
            seen_dirs.append(d)
            self.assertTrue(os.path.isfile(os.path.join(d, "screenshot.jpg")))
            self.assertIn(os.path.join(d, "screenshot.jpg"), kwargs["input"])
            return subprocess.CompletedProcess(args=cmd, returncode=0, stdout="agy vision ok", stderr="")

        with mock.patch("subprocess.run", side_effect=fake_agy):
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": base64.b64encode(b"jpg").decode("ascii"),
                "mime_type": "image/jpeg",
            })
        self.assertEqual(status, 200)
        self.assertTrue(res["used_vision"])
        self.assertFalse(os.path.exists(seen_dirs[0]))

        # 3) Gemini & Qwen CLIs: @<img_path> in -p prompt
        for eng in ("gemini", "qwen"):
            with self.subTest(engine=eng):
                self._request("PUT", "/v1/config", {
                    "local_engine": eng,
                    "cli_bin": f"/fake/{eng}",
                    "cli_model": "",
                })
                seen_file = []

                def fake_gq(cmd, **kwargs):
                    p_arg = cmd[cmd.index("-p") + 1]
                    self.assertIn(brain.VISION_SYSTEM, p_arg)
                    self.assertIn("### Skill: Технічна архітектура", p_arg)
                    self.assertIn("@", p_arg)
                    for line in p_arg.splitlines():
                        if line.startswith("@"):
                            path = line[1:]
                            seen_file.append(path)
                            self.assertTrue(os.path.isfile(path))
                    return subprocess.CompletedProcess(args=cmd, returncode=0, stdout=f"{eng} ok", stderr="")

                with mock.patch("subprocess.run", side_effect=fake_gq):
                    status, res = self._request("POST", "/v1/vision", {
                        "image_base64": img_b64,
                        "mime_type": "image/png",
                    })
                self.assertEqual(status, 200)
                self.assertEqual(res["answer"], f"{eng} ok")
                self.assertTrue(res["used_vision"])
                self.assertFalse(os.path.exists(seen_file[0]))

        # 4) Codex CLI: -i <img_path> + --output-last-message
        self._request("PUT", "/v1/config", {
            "local_engine": "codex",
            "cli_bin": "/fake/codex",
            "cli_model": "",
        })
        codex_paths = []

        def fake_codex(cmd, **kwargs):
            img_p = cmd[cmd.index("-i") + 1]
            out_p = cmd[cmd.index("--output-last-message") + 1]
            codex_paths.extend([img_p, out_p])
            self.assertTrue(os.path.isfile(img_p))
            with open(out_p, "w", encoding="utf-8") as f:
                f.write("codex vision answer")
            return subprocess.CompletedProcess(args=cmd, returncode=0, stdout="", stderr="")

        with mock.patch("subprocess.run", side_effect=fake_codex):
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "mime_type": "image/png",
            })
        self.assertEqual(status, 200)
        self.assertEqual(res["answer"], "codex vision answer")
        self.assertTrue(res["used_vision"])
        for p in codex_paths:
            self.assertFalse(os.path.exists(p))

        # 5) Custom CLI: OCR-only fallback (used_vision=False) and {image} substitution
        self._request("PUT", "/v1/config", {
            "local_engine": "custom_cli",
            "custom_cli_cmd": "/usr/local/bin/mycli --img {image} -p \"{prompt}\"",
        })
        proc = subprocess.CompletedProcess(args=[], returncode=0, stdout="custom img ok", stderr="")
        with mock.patch("subprocess.run", return_value=proc) as m_run:
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "mime_type": "image/png",
                "ocr_text": "hello",
            })
        self.assertEqual(status, 200)
        self.assertEqual(res["answer"], "custom img ok")
        self.assertTrue(res["used_vision"])
        self.assertTrue(m_run.call_args[0][0][2].endswith("screenshot.png"))
        self.assertFalse(os.path.exists(m_run.call_args[0][0][2]))

        self._request("PUT", "/v1/config", {
            "custom_cli_cmd": "/usr/local/bin/textonly --run",
        })
        with mock.patch("subprocess.run", return_value=proc) as m_run:
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "ocr_text": "Fallback OCR text",
            })
        self.assertEqual(status, 200)
        self.assertFalse(res["used_vision"])
        self.assertIn("Fallback OCR text", m_run.call_args[1]["input"])

    # ------------------------------------------------------------------
    # Regression tests (systematic debugging fixes)
    # ------------------------------------------------------------------

    def test_skill_yaml_frontmatter_bom_crlf_multiline_quotes_and_nested(self):
        # 1) UTF-8 BOM + CRLF + quoted colon + folded block scalar (>)
        bom_crlf = (
            "\ufeff---\r\n"
            'name: "BOM Skill: Test"\r\n'
            "description: >\r\n"
            "  First line of desc\r\n"
            "  Second line of desc\r\n"
            "---\r\n"
            "# Heading\r\n"
            "Body line\r\n"
        )
        status, s1 = self._request("POST", "/v1/skills", {"content": bom_crlf})
        self.assertEqual(status, 201)
        self.assertEqual(s1["id"], "bom-skill-test")
        self.assertEqual(s1["name"], "BOM Skill: Test")
        self.assertEqual(s1["description"], "First line of desc Second line of desc")
        self.assertFalse(s1["content"].startswith("\ufeff"))

        # 2) Literal block scalar (|) with colon inside indented line
        pipe_md = "---\nname: Pipe Skill\ndescription: |\n  Line A\n  Line B: with colon\n---\nBody text"
        status, s2 = self._request("POST", "/v1/skills", {"content": pipe_md})
        self.assertEqual(status, 201)
        self.assertEqual(s2["description"], "Line A\nLine B: with colon")

        # 3) Indented plain continuation + escaped double/single quotes + nested keys ignored
        complex_md = (
            "---\n"
            'name: "Quoted \\"Skill\\""\n'
            "description: 'Single ''quote''\n"
            "  continues here'\n"
            "metadata:\n"
            "  name: Nested Should Not Override\n"
            "  description: Nested Desc Should Not Override\n"
            "---\n"
            "Real body"
        )
        p = brain.parse_skill_markdown(complex_md, fallback_id="fb")
        self.assertEqual(p["name"], 'Quoted "Skill"')
        self.assertEqual(p["description"], "Single 'quote' continues here")
        self.assertEqual(p["body"], "Real body")

        # 4) Explicit name with frontmatter lacking name -> injected cleanly (not overwritten by slug)
        status, s4 = self._request("POST", "/v1/skills", {
            "name": 'Explicit "Quoted" Name',
            "content": "---\ndescription: Only desc\n---\nBody without heading",
        })
        self.assertEqual(status, 201)
        self.assertEqual(s4["name"], 'Explicit "Quoted" Name')
        self.assertEqual(s4["description"], "Only desc")

        # 5) BOM content + explicit name must NOT create duplicate frontmatter
        status, s5 = self._request("POST", "/v1/skills", {
            "name": "Ignored Override",
            "content": "\ufeff---\nname: Inside BOM\ndescription: Clean\n---\nBody",
        })
        self.assertEqual(status, 201)
        self.assertEqual(s5["name"], "Inside BOM")
        self.assertEqual(s5["description"], "Clean")
        self.assertEqual(s5["content"].count("---"), 2)

        # 6) Duplicate Cyrillic name, empty name without heading, special chars, large md, bad UTF-8
        st_a, dup_a = self._request("POST", "/v1/skills", {"name": "Співбесіда Python", "content": "A"})
        st_b, dup_b = self._request("POST", "/v1/skills", {"name": "Співбесіда Python", "content": "B"})
        self.assertEqual(st_a, 201)
        self.assertEqual(st_b, 201)
        self.assertEqual(dup_a["id"], "spivbesida-python")
        self.assertEqual(dup_b["id"], "spivbesida-python-2")

        st_empty, _ = self._request("POST", "/v1/skills", {"name": "", "content": "Plain text"})
        self.assertEqual(st_empty, 400)

        st_sym, sym = self._request("POST", "/v1/skills", {"name": "!!!@@@###", "content": "Body"})
        self.assertEqual(st_sym, 201)
        self.assertRegex(sym["id"], r"^skill-[a-f0-9]{8}$")
        self.assertEqual(sym["name"], "!!!@@@###")

        st_big, big = self._request("POST", "/v1/skills", {
            "name": "Large Skill",
            "content": "# Large Skill\n\n" + ("x" * 200_000),
        })
        self.assertEqual(st_big, 201)
        self.assertEqual(len(big["description"]), 140)

        st_utf, err_utf = self._request("POST", "/v1/skills", raw_body=b"\xff\xfe\xfd")
        self.assertEqual(st_utf, 400)
        self.assertIn("Invalid JSON", err_utf["error"]["message"])

    def test_custom_cli_single_pass_placeholder_no_corruption(self):
        proc = subprocess.CompletedProcess(args=[], returncode=0, stdout="ok", stderr="")
        img_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\n1234").decode("ascii")

        # 1) POST /v1/chat/completions with literal {model} in user message
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "custom_cli",
            "cli_model": "SECRET_MODEL",
            "custom_cli_cmd": '/usr/bin/fakecli --model {model} -p "{prompt}"',
        })
        with mock.patch("subprocess.run", return_value=proc) as m_run:
            status, _ = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "Use literal {model} and {prompt} here"}],
            })
        self.assertEqual(status, 200)
        cmd = m_run.call_args[0][0]
        self.assertEqual(cmd[:4], ["/usr/bin/fakecli", "--model", "SECRET_MODEL", "-p"])
        self.assertIn("Use literal {model} and {prompt} here", cmd[4])
        self.assertNotIn("SECRET_MODEL", cmd[4])

        # 2) POST /v1/vision with literal {model} and {image} in OCR/prompt
        self._request("PUT", "/v1/config", {
            "custom_cli_cmd": '/usr/bin/fakecli --model {model} --img {image} -p "{prompt}"',
        })
        with mock.patch("subprocess.run", return_value=proc) as m_run:
            status, res = self._request("POST", "/v1/vision", {
                "image_base64": img_b64,
                "mime_type": "image/png",
                "ocr_text": "Python f-string: f'{model} {image} {prompt}'",
            })
        self.assertEqual(status, 200)
        self.assertTrue(res["used_vision"])
        cmd = m_run.call_args[0][0]
        self.assertEqual(cmd[2], "SECRET_MODEL")
        self.assertTrue(cmd[4].endswith("screenshot.png"))
        self.assertIn("Python f-string: f'{model} {image} {prompt}'", cmd[6])
        self.assertNotIn("SECRET_MODEL", cmd[6])

    def test_local_engines_parallel_probing_and_ollama_short_circuit(self):
        import time

        def slow_timeout(url, timeout):
            time.sleep(0.15)
            return None, f"Timed out after {timeout}s"

        with mock.patch.object(brain, "_get_json", side_effect=slow_timeout) as m_get, \
             mock.patch.object(brain, "_resolve_executable", return_value=""):
            t0 = time.monotonic()
            status, res = self._request("GET", "/v1/local/engines")
            elapsed = time.monotonic() - t0

        self.assertEqual(status, 200)
        self.assertEqual(len(res["engines"]), 11)
        # Parallel probing should finish near single-probe latency (~0.15s), well under 5 * 0.15s
        self.assertLess(elapsed, 0.5)
        # Ollama skips redundant /v1/models on transport timeout -> 5 probes total (not 6)
        self.assertEqual(m_get.call_count, 5)
        # Engine ordering stays deterministic
        self.assertEqual(
            [e["id"] for e in res["engines"]],
            list(brain.LOCAL_ENGINES.keys()),
        )

        # Ollama STILL falls back to /v1/models when /api/tags returns HTTP 404
        def http_404_then_models(url, timeout):
            if url.endswith("/api/tags"):
                return None, "HTTP 404: Not Found"
            return {"data": [{"id": "proxy-model"}]}, None

        with mock.patch.object(brain, "_get_json", side_effect=http_404_then_models):
            ok, models, err = brain.fetch_local_models("ollama", "http://127.0.0.1:11434/v1")
        self.assertTrue(ok)
        self.assertEqual(models, ["proxy-model"])
        self.assertIsNone(err)

    def test_start_sh_pkill_pattern_targets_brain_only(self):
        start_sh_path = os.path.join(self.orig_base_dir, "start.sh")
        with open(start_sh_path, "r", encoding="utf-8") as f:
            content = f.read()
        m = brain.re.search(r"pkill -f '([^']+brain\\\.py[^']*)'", content)
        self.assertIsNotNone(m, "start.sh must contain anchored single-quoted pkill ERE for brain.py")
        ere = m.group(1)

        should_match = [
            "python3 -u brain.py",
            "python3 -u /path/to/pluely-brain/brain.py",
            "/Library/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python -u brain.py",
        ]
        should_not_match = [
            "python3 -m unittest test_brain.py",
            "python3 test_brain.py",
            "python3 -c 'print(\"brain.py\")'",
        ]
        for line in should_match:
            r = subprocess.run(["grep", "-qE", ere], input=line, text=True)
            self.assertEqual(r.returncode, 0, f"Expected match for: {line}")
        for line in should_not_match:
            r = subprocess.run(["grep", "-qE", ere], input=line, text=True)
            self.assertNotEqual(r.returncode, 0, f"Expected NO match for: {line}")

    # ------------------------------------------------------------------
    # v2 backend: SSL fallback, URL normalization, /v1/test candidate,
    # CLI model presets, SSE streaming, two-tier prompt, CV/JD, Deepgram key
    # ------------------------------------------------------------------

    def _raw_request(self, method, path, body=None):
        payload = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else b""
        raw_req = (
            f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:8787\r\n"
            f"Content-Type: application/json\r\nContent-Length: {len(payload)}\r\n\r\n"
        ).encode("utf-8") + payload
        sock = _InMemorySocket(raw_req)
        brain.H(sock, ("127.0.0.1", 0), None)
        head, _, resp_body = sock._wfile.getvalue().partition(b"\r\n\r\n")
        status = int(head.split(b"\r\n", 1)[0].decode("utf-8").split(" ")[1])
        return status, head.decode("utf-8"), resp_body.decode("utf-8")

    @staticmethod
    def _sse_events(text):
        events = []
        for block in text.split("\n\n"):
            block = block.strip()
            if block.startswith("data: "):
                events.append(block[6:])
        return events

    def _save_deepseek_cfg(self, **extra):
        cfg = {"mode": "api", "api_provider": "deepseek", "api_key": "sk-test-key-1234"}
        cfg.update(extra)
        status, _ = self._request("PUT", "/v1/config", cfg)
        self.assertEqual(status, 200)

    def test_ssl_context_falls_back_to_system_ca_bundle(self):
        bundle = os.path.join(self.tmpdir.name, "ca.pem")
        with open(bundle, "w", encoding="utf-8") as f:
            f.write("placeholder")

        empty_ctx = mock.Mock()
        empty_ctx.cert_store_stats.return_value = {"x509_ca": 0}
        with mock.patch("ssl.create_default_context", return_value=empty_ctx), \
             mock.patch.object(brain, "SYSTEM_CA_BUNDLES", (bundle,)), \
             mock.patch.dict(os.environ, {"SSL_CERT_FILE": ""}):
            ctx = brain._ssl_context()
        self.assertIs(ctx, empty_ctx)
        empty_ctx.load_verify_locations.assert_called_once_with(cafile=bundle)

        healthy_ctx = mock.Mock()
        healthy_ctx.cert_store_stats.return_value = {"x509_ca": 140}
        with mock.patch("ssl.create_default_context", return_value=healthy_ctx), \
             mock.patch.object(brain, "SYSTEM_CA_BUNDLES", (bundle,)):
            brain._ssl_context()
        healthy_ctx.load_verify_locations.assert_not_called()

    def test_base_url_normalization_and_reasoning_content_fallback(self):
        self.assertEqual(
            brain._normalize_base_url(" https://api.deepseek.com/v1/chat/completions/ "),
            "https://api.deepseek.com/v1",
        )
        self.assertEqual(brain._normalize_base_url("https://x.io/v1/"), "https://x.io/v1")

        self._save_deepseek_cfg(api_base_url="https://api.deepseek.com/v1/chat/completions")
        seen = {}

        def fake_urlopen(req, timeout=None, context=None):
            seen["url"] = req.full_url
            return _FakeHTTPResponse({
                "choices": [{"message": {
                    "role": "assistant", "content": "", "reasoning_content": "chain of thought answer",
                }}]
            })

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, resp = self._request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hi"}],
            })
        self.assertEqual(status, 200)
        self.assertEqual(seen["url"], "https://api.deepseek.com/v1/chat/completions")
        self.assertEqual(resp["choices"][0]["message"]["content"], "chain of thought answer")

    def test_v1_test_candidate_config_validates_without_saving(self):
        seen = {}

        def fake_urlopen(req, timeout=None, context=None):
            seen["auth"] = req.get_header("Authorization")
            seen["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeHTTPResponse({"choices": [{"message": {"role": "assistant", "content": "OK"}}]})

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = self._request("POST", "/v1/test", {
                "config": {"mode": "api", "api_provider": "deepseek", "api_key": "sk-candidate-9999"},
            })
        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["reply"], "OK")
        self.assertIsInstance(res["latency_ms"], int)
        self.assertEqual(seen["auth"], "Bearer sk-candidate-9999")
        self.assertEqual(seen["body"]["max_tokens"], 16)
        self.assertEqual(seen["body"]["messages"][0], {"role": "system", "content": "Reply with: OK"})
        self.assertNotIn("```plot", json.dumps(seen["body"]))
        self.assertFalse(os.path.exists(brain.CONFIG_PATH))  # nothing persisted

        def http_401(req, timeout=None, context=None):
            raise urllib.error.HTTPError(
                req.full_url, 401, "Unauthorized", {},
                io.BytesIO(b'{"error":{"message":"Authentication Fails"}}'),
            )

        with mock.patch("urllib.request.urlopen", side_effect=http_401):
            status, res = self._request("POST", "/v1/test", {
                "config": {"mode": "api", "api_provider": "deepseek", "api_key": "sk-bad-key-0000"},
            })
        self.assertEqual(status, 200)
        self.assertFalse(res["ok"])
        self.assertIn("401", res["error"])
        self.assertIn("Authentication Fails", res["error"])
        self.assertIn("API-ключ", res["error"])
        self.assertFalse(os.path.exists(brain.CONFIG_PATH))

    def test_cli_engine_model_presets(self):
        expected = {
            "claude": ("haiku", ["haiku", "sonnet", "opus"]),
            "antigravity": (
                "gemini-3-flash",
                ["gemini-3-flash", "gemini-3-pro", "claude-sonnet-5-5-medium", "claude-opus-5-5-medium"],
            ),
            "gemini": ("gemini-2.5-flash", ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"]),
            "codex": ("gpt-5.3-codex", ["gpt-5.3-codex", "gpt-5-codex", "o4-mini", "gpt-4.1"]),
            "qwen": ("qwen3-coder-plus", ["qwen3-coder-plus", "qwen-max", "qwen-plus"]),
        }
        for eid, (default, models) in expected.items():
            self.assertEqual(brain.LOCAL_ENGINES[eid]["default_model"], default)
            self.assertEqual(brain.LOCAL_ENGINES[eid]["models"], models)

        with mock.patch.object(brain, "_get_json", return_value=(None, "down")), \
             mock.patch.object(brain, "_resolve_executable", return_value=""):
            status, res = self._request("GET", "/v1/local/engines")
        self.assertEqual(status, 200)
        by_id = {e["id"]: e for e in res["engines"]}
        for eid, (default, models) in expected.items():
            self.assertEqual(by_id[eid]["models"], models)
            self.assertEqual(by_id[eid]["default_model"], default)

        with mock.patch.object(brain, "_discover_agy_models", return_value=["agy-extra", "gemini-3-pro"]):
            status, res = self._request("POST", "/v1/local/models", {"engine": "antigravity"})
        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["models"][:4], expected["antigravity"][1])
        self.assertIn("agy-extra", res["models"])
        self.assertEqual(res["models"].count("gemini-3-pro"), 1)

        status, res = self._request("POST", "/v1/local/models", {"engine": "codex"})
        self.assertEqual(status, 200)
        self.assertEqual(res, {"ok": True, "models": expected["codex"][1]})

        # Failed agy discovery falls back cleanly to the curated list
        with mock.patch("subprocess.run", side_effect=FileNotFoundError("agy")), \
             mock.patch.object(brain, "find_cli_bin", return_value="/fake/agy"):
            self.assertEqual(brain._discover_agy_models(), [])

    def test_brain_model_env_default_vs_explicit_config(self):
        with mock.patch.object(brain, "DEFAULT_CLI_MODEL", "sonnet"):
            self.assertEqual(brain.default_config()["cli_model"], "sonnet")
            with open(brain.CONFIG_PATH, "w", encoding="utf-8") as f:
                json.dump({"local_engine": "claude", "cli_model": "opus"}, f)
            self.assertEqual(brain.effective_model(brain.load_config()), "opus")
            os.unlink(brain.CONFIG_PATH)
            self.assertEqual(brain.effective_model(brain.load_config()), "sonnet")

    def test_stream_openai_compatible_sse(self):
        self._save_deepseek_cfg()
        seen = {}

        def fake_urlopen(req, timeout=None, context=None):
            seen["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeSSEResponse([
                ": keep-alive\n",
                'data: {"choices":[{"delta":{"role":"assistant"}}]}\n', "\n",
                'data: {"choices":[{"delta":{"content":"Hel"}}]}\n', "\n",
                'data: {"choices":[{"delta":{"content":"lo"}}]}\n', "\n",
                "data: [DONE]\n", "\n",
            ])

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, head, body = self._raw_request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hi"}],
                "stream": True,
            })
        self.assertEqual(status, 200)
        self.assertTrue(seen["body"]["stream"])
        self.assertIn("text/event-stream; charset=utf-8", head)
        self.assertIn("Cache-Control: no-cache", head)
        events = self._sse_events(body)
        self.assertEqual(events[-1], "[DONE]")
        self.assertTrue(body.endswith("data: [DONE]\n\n"))
        deltas = [
            json.loads(e)["choices"][0]["delta"].get("content")
            for e in events[:-1]
            if json.loads(e)["choices"][0]["delta"].get("content")
        ]
        self.assertEqual(deltas, ["Hel", "lo"])
        self.assertEqual(json.loads(events[-2])["choices"][0]["finish_reason"], "stop")

    def test_stream_anthropic_sse_and_reasoning_fallback(self):
        self._request("PUT", "/v1/config", {
            "mode": "api", "api_provider": "anthropic", "api_key": "sk-ant-test-1234",
        })
        seen = {}

        def fake_urlopen(req, timeout=None, context=None):
            seen["url"] = req.full_url
            seen["body"] = json.loads(req.data.decode("utf-8"))
            return _FakeSSEResponse([
                "event: message_start\n", 'data: {"type":"message_start"}\n', "\n",
                "event: content_block_delta\n",
                'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Привіт"}}\n', "\n",
                'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":" світ"}}\n', "\n",
                'data: {"type":"message_stop"}\n', "\n",
            ])

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, head, body = self._raw_request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hi"}], "stream": True,
            })
        self.assertEqual(status, 200)
        self.assertTrue(seen["url"].endswith("/messages"))
        self.assertTrue(seen["body"]["stream"])
        events = self._sse_events(body)
        texts = [json.loads(e)["choices"][0]["delta"].get("content", "") for e in events[:-1]]
        self.assertEqual("".join(texts), "Привіт світ")

        # deepseek-reasoner style: only reasoning_content deltas -> emitted once at the end
        self._save_deepseek_cfg(api_model="deepseek-reasoner")

        def reasoner(req, timeout=None, context=None):
            return _FakeSSEResponse([
                'data: {"choices":[{"delta":{"reasoning_content":"think "}}]}\n', "\n",
                'data: {"choices":[{"delta":{"reasoning_content":"hard"}}]}\n', "\n",
                "data: [DONE]\n", "\n",
            ])

        with mock.patch("urllib.request.urlopen", side_effect=reasoner):
            status, head, body = self._raw_request("POST", "/v1/chat/completions", {
                "messages": [{"role": "user", "content": "hi"}], "stream": True,
            })
        events = self._sse_events(body)
        texts = [json.loads(e)["choices"][0]["delta"].get("content", "") for e in events[:-1]]
        self.assertEqual("".join(texts), "think hard")

    def test_stream_cli_incremental_and_preflight_errors(self):
        import shlex
        import sys

        script = "import sys; sys.stdout.write('stream-'); sys.stdout.flush(); sys.stdout.write('ok')"
        self._request("PUT", "/v1/config", {
            "mode": "cli",
            "local_engine": "custom_cli",
            "custom_cli_cmd": f"{shlex.quote(sys.executable)} -c {shlex.quote(script)}",
        })
        status, head, body = self._raw_request("POST", "/v1/chat/completions", {
            "messages": [{"role": "user", "content": "hi"}], "stream": True,
        })
        self.assertEqual(status, 200)
        events = self._sse_events(body)
        text = "".join(json.loads(e)["choices"][0]["delta"].get("content", "") for e in events[:-1])
        self.assertEqual(text, "stream-ok")
        self.assertEqual(events[-1], "[DONE]")

        # Config errors surface as a regular JSON error before any SSE bytes are sent
        self._request("PUT", "/v1/config", {
            "mode": "api", "api_provider": "deepseek", "clear_api_key": True,
        })
        status, head, body = self._raw_request("POST", "/v1/chat/completions", {
            "messages": [{"role": "user", "content": "hi"}], "stream": True,
        })
        self.assertEqual(status, 400)
        self.assertIn("application/json", head)
        self.assertIn("API key is missing", body)

        # Missing CLI binary -> JSON 502 before streaming starts
        self._request("PUT", "/v1/config", {
            "mode": "cli", "local_engine": "gemini", "cli_bin": "/nonexistent/gemini",
        })
        status, head, body = self._raw_request("POST", "/v1/chat/completions", {
            "messages": [{"role": "user", "content": "hi"}], "stream": True,
        })
        self.assertEqual(status, 502)
        self.assertIn("not found", body)

    def test_parse_claude_stream_json_lines(self):
        delta = json.dumps({
            "type": "stream_event",
            "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "Hi"}},
        })
        self.assertEqual(brain._parse_claude_stream_line(delta), ("Hi", None))
        result = json.dumps({"type": "result", "result": "Hi there"})
        self.assertEqual(brain._parse_claude_stream_line(result), (None, "Hi there"))
        self.assertEqual(brain._parse_claude_stream_line("not json"), (None, None))
        self.assertEqual(brain._parse_claude_stream_line(""), (None, None))

    def test_two_tier_base_system_and_conditional_plot_instructions(self):
        self.assertIn("### Коротко по суті", brain.BASE_SYSTEM)
        self.assertIn("### Детальніше", brain.BASE_SYSTEM)
        self.assertLess(
            brain.BASE_SYSTEM.index("### Коротко по суті"),
            brain.BASE_SYSTEM.index("### Детальніше"),
        )
        self.assertNotIn("```plot", brain.BASE_SYSTEM)

        cfg = brain.default_config()
        self.assertEqual(cfg["active_skills"], ["interview-technical"])
        prompt = brain.build_system_prompt(cfg)
        self.assertNotIn("```plot", prompt)
        self.assertNotIn("```signline", prompt)
        self.assertIn("### Skill: Співбесіда: технічні питання", prompt)

        math_cfg = dict(cfg, active_skills=["math-full-analysis"])
        math_prompt = brain.build_system_prompt(math_cfg)
        self.assertIn("```plot", math_prompt)
        self.assertIn("```signline", math_prompt)
        self.assertTrue(math_prompt.startswith(brain.BASE_SYSTEM))

        matan_cfg = dict(cfg, active_skills=["matan-intro-solver-full"])
        self.assertIn("```plot", brain.build_system_prompt(matan_cfg))

    def test_resume_and_job_description_injected_into_prompt(self):
        base = brain.default_config()
        self.assertNotIn("Резюме користувача", brain.build_system_prompt(base))

        cfg = dict(
            base,
            user_resume="Senior Python dev, 8 years, led Kafka migration.",
            job_description="Backend engineer, Go + Kafka.",
        )
        prompt = brain.build_system_prompt(cfg)
        self.assertIn("Резюме користувача", prompt)
        self.assertIn("led Kafka migration", prompt)
        self.assertIn("Опис вакансії", prompt)
        self.assertIn("Go + Kafka", prompt)
        self.assertLess(prompt.index("led Kafka migration"), prompt.index("### Skill:"))

        self.assertEqual(brain.MAX_CONTEXT_CHARS, 12000)
        long_cfg = dict(base, user_resume="x" * (brain.MAX_CONTEXT_CHARS + 500))
        self.assertLess(len(brain.build_system_prompt(long_cfg)), len(brain.BASE_SYSTEM) + brain.MAX_CONTEXT_CHARS + 3000)

        status, pub = self._request("PUT", "/v1/config", {
            "user_resume": "  CV text  ", "job_description": "JD text",
            "stt_provider": "deepgram", "stt_language": "uk", "mic_mode": "commands_only",
        })
        self.assertEqual(status, 200)
        self.assertEqual(pub["user_resume"], "CV text")
        self.assertEqual(pub["job_description"], "JD text")
        self.assertEqual(pub["stt_provider"], "deepgram")
        self.assertEqual(pub["stt_language"], "uk")
        self.assertEqual(pub["mic_mode"], "commands_only")

        for bad in ({"stt_provider": "azure"}, {"stt_language": "de"}, {"mic_mode": "x"}, {"user_resume": 5}):
            status, err = self._request("PUT", "/v1/config", bad)
            self.assertEqual(status, 400, bad)

    def test_new_config_defaults_and_backward_compat(self):
        status, cfg = self._request("GET", "/v1/config")
        self.assertEqual(cfg["stt_provider"], "local")
        self.assertEqual(cfg["stt_language"], "auto")
        self.assertEqual(cfg["mic_mode"], "qa_and_commands")
        self.assertEqual(cfg["user_resume"], "")
        self.assertEqual(cfg["job_description"], "")
        self.assertFalse(cfg["deepgram_key_set"])
        self.assertEqual(cfg["active_skills"], ["interview-technical"])

        # Legacy config file lacking all v2 fields still loads with safe defaults
        with open(brain.CONFIG_PATH, "w", encoding="utf-8") as f:
            json.dump({"mode": "api", "api_provider": "openai", "stt_provider": "bogus"}, f)
        loaded = brain.load_config()
        self.assertEqual(loaded["stt_provider"], "local")
        self.assertEqual(loaded["mic_mode"], "qa_and_commands")

    def test_deepgram_api_key_masked_in_public_config(self):
        secret = "dg-secret-key-ABCD1234"
        status, pub = self._request("PUT", "/v1/config", {"deepgram_api_key": secret})
        self.assertEqual(status, 200)
        self.assertNotIn("deepgram_api_key", pub)
        self.assertNotIn(secret, json.dumps(pub))
        self.assertTrue(pub["deepgram_key_set"])
        self.assertEqual(pub["deepgram_key_hint"], "...1234")

        status, got = self._request("GET", "/v1/config")
        self.assertNotIn(secret, json.dumps(got))
        self.assertEqual(got["deepgram_key_hint"], "...1234")

        with open(brain.CONFIG_PATH, "r", encoding="utf-8") as f:
            self.assertEqual(json.load(f)["deepgram_api_key"], secret)
        self.assertEqual(stat.S_IMODE(os.stat(brain.CONFIG_PATH).st_mode), 0o600)

        # Empty string / null keep the stored key; explicit clear removes it
        self._request("PUT", "/v1/config", {"deepgram_api_key": ""})
        self.assertTrue(brain.load_config()["deepgram_api_key"])
        status, pub = self._request("PUT", "/v1/config", {"clear_deepgram_api_key": True})
        self.assertFalse(pub["deepgram_key_set"])
        self.assertEqual(brain.load_config()["deepgram_api_key"], "")


if __name__ == "__main__":
    unittest.main()
