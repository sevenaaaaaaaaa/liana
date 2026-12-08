#!/usr/bin/env python3
"""OpenFlow Platform v3 连接器单测（connector-liana）：端到端 Mock HTTP 验证。"""
from __future__ import annotations

import http.server
import json
import socketserver
import tempfile
import threading
import unittest
from pathlib import Path

from openflow_kb_sync import parse_deep_link, redeem_pairing, save_config, sync_once


class _MockOpenFlowServer:
    def __init__(self) -> None:
        self.revoked = False
        self.bad_direction = False
        self.bad_scopes = False
        self.seen_since: list[str] = []

        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                return

            def _send(self, code: int, obj: dict) -> None:
                data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8") or "{}")
                if self.path == "/api/plugin/connector-liana/pair/redeem":
                    if body.get("code") != "ofp_liana_pair_001":
                        return self._send(401, {"ok": False, "error": "配对码无效"})
                    scopes = ["kb.read", "keystrokes.write"] if parent.bad_scopes else ["kb.read"]
                    return self._send(
                        200,
                        {
                            "ok": True,
                            "data": {
                                "ok": True,
                                "token": "ofc_liana_readonly_pat_999",
                                "token_id": "tok_liana_01",
                                "scopes": scopes,
                            },
                        },
                    )
                return self._send(404, {"ok": False, "error": "not found"})

            def do_GET(self) -> None:
                if self.path.startswith("/api/plugin/connector-liana/kb-sync"):
                    if parent.revoked or self.headers.get("Authorization") != "Bearer ofc_liana_readonly_pat_999":
                        return self._send(401, {"ok": False, "error": "无效的松萝只读凭据"})
                    if "since=" in self.path:
                        parent.seen_since.append(self.path.split("since=", 1)[1])
                    return self._send(
                        200,
                        {
                            "ok": True,
                            "data": {
                                "schema": "liana.kb.v1",
                                "direction": "upload_keystrokes" if parent.bad_direction else "openflow_to_liana_readonly",
                                "generated_at": "2026-12-09T00:10:00Z",
                                "terms": [
                                    {"word": "OpenFlow", "alias": "开务", "hint": "增长操作系统"},
                                    {"word": "ZeroZen", "alias": "零真", "hint": "网页净化与剪藏"},
                                ],
                                "snippets": [
                                    {
                                        "id": "kb_10",
                                        "source": "knowledge",
                                        "title": "品牌词库",
                                        "content": "林下全系产品名",
                                        "tags": ["林下矩阵", "松萝输入法"],
                                        "updated_at": "2026-12-09T00:05:00Z",
                                    }
                                ],
                                "etag": "abcdef1234567890",
                            },
                        },
                    )
                return self._send(404, {"ok": False, "error": "not found"})

        self._httpd = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        self.base_url = f"http://127.0.0.1:{self._httpd.server_address[1]}"
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)

    def __enter__(self) -> "_MockOpenFlowServer":
        self._thread.start()
        return self

    def __exit__(self, *args: object) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()


class TestLianaOpenFlowKBSync(unittest.TestCase):
    def test_deep_link_parse_and_validate(self) -> None:
        site, code = parse_deep_link("liana://connect?site=https%3A%2F%2Fnownexts.com%2F&code=ofp_liana_pair_001")
        self.assertEqual(site, "https://nownexts.com")
        self.assertEqual(code, "ofp_liana_pair_001")
        with self.assertRaises(ValueError):
            parse_deep_link("https://nownexts.com?code=ofp_liana_pair_001")

    def test_pair_sync_etag_and_privacy_guards(self) -> None:
        with _MockOpenFlowServer() as srv, tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = redeem_pairing(srv.base_url, "ofp_liana_pair_001", device="Liana Test")
            self.assertEqual(cfg["scopes"], ["kb.read"])
            save_config(root / "cfg.json", cfg)

            r1 = sync_once(cfg, dicts_dir=root / "dicts", cache_dir=root)
            self.assertTrue(r1["updated"])
            self.assertGreaterEqual(r1["word_count"], 5)
            tsv = (root / "dicts/openflow-kb.tsv").read_text(encoding="utf-8")
            self.assertIn("OpenFlow\t\t3500", tsv)
            self.assertIn("开务\t\t3500", tsv)
            self.assertIn("松萝输入法\t\t3500", tsv)

            # 相同 ETag 二次同步应携带 since 并跳过重写
            r2 = sync_once(cfg, dicts_dir=root / "dicts", cache_dir=root)
            self.assertFalse(r2["updated"])
            self.assertEqual(len(srv.seen_since), 1)

            # 非单向只读包必须拒绝
            srv.bad_direction = True
            with self.assertRaises(PermissionError):
                sync_once(cfg, dicts_dir=root / "dicts", cache_dir=root)
            srv.bad_direction = False

            # 吊销 PAT 返回 401
            srv.revoked = True
            with self.assertRaises(RuntimeError):
                sync_once(cfg, dicts_dir=root / "dicts", cache_dir=root)

            # 配对越权 scope 必须拒绝
            srv.bad_scopes = True
            with self.assertRaises(PermissionError):
                redeem_pairing(srv.base_url, "ofp_liana_pair_001")


if __name__ == "__main__":
    unittest.main()
