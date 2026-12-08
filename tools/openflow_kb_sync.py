#!/usr/bin/env python3
"""OpenFlow Platform v3 只读知识库同步 CLI（connector-liana）。

隐私铁律（严格单向只读）：
  - 仅接受 kb.read 权限，绝不上传击键或本地输入历史；
  - 校验 schema == "liana.kb.v1" 且 direction == "openflow_to_liana_readonly"；
  - 将开放术语与知识标签写入松萝词包 TSV（dicts/openflow-kb.tsv）与离线缓存（openflow-kb.json），
    ETag 未变化时不触发文件重写。

用法：
  python3 tools/openflow_kb_sync.py pair --deep-link "liana://connect?site=...&code=ofp_..."
  python3 tools/openflow_kb_sync.py sync --config ~/.config/liana/openflow-kb.json --dicts-dir ...
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

CJK_RE = re.compile(r"[\u3400-\u9fff]")
BRAND_ASCII_RE = re.compile(r"^[A-Za-z0-9-]{3,16}$")


def parse_deep_link(uri: str) -> tuple[str, str]:
    parsed = urllib.parse.urlparse((uri or "").strip())
    if parsed.scheme.lower() != "liana" or parsed.netloc.lower() != "connect":
        raise ValueError("深链必须是 liana://connect")
    qs = urllib.parse.parse_qs(parsed.query)
    site = (qs.get("site", [""])[0] or "").strip().rstrip("/")
    code = (qs.get("code", [""])[0] or "").strip()
    if not (site.startswith("http://") or site.startswith("https://")):
        raise ValueError("缺少有效的 OpenFlow 站点地址")
    if not code.startswith("ofp_") or len(code) < 8:
        raise ValueError("缺少有效的 60 秒配对码（ofp_*）")
    return site, code


def _unwrap(raw: Any) -> dict[str, Any]:
    if not isinstance(raw, dict):
        raise ValueError("响应不是 JSON 对象")
    if raw.get("ok") is False:
        raise RuntimeError(str(raw.get("error") or "OpenFlow 返回错误"))
    if isinstance(raw.get("data"), dict):
        return raw["data"]
    return raw


def redeem_pairing(site_url: str, code: str, device: str = "Liana CLI") -> dict[str, Any]:
    base = site_url.strip().rstrip("/")
    if not (base.startswith("http://") or base.startswith("https://")):
        raise ValueError("站点地址无效")
    if not code.strip().startswith("ofp_"):
        raise ValueError("配对码无效")
    payload = json.dumps({"code": code.strip(), "device": device}).encode("utf-8")
    req = urllib.request.Request(
        f"{base}/api/plugin/connector-liana/pair/redeem",
        data=payload,
        method="POST",
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = _unwrap(json.loads(resp.read().decode("utf-8")))
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="ignore")
        raise RuntimeError(f"配对失败 HTTP {exc.code}: {body}") from exc

    token = str(data.get("token") or "").strip()
    if not token.startswith("ofc_"):
        raise RuntimeError("OpenFlow 未返回有效的 ofc_* 凭据")
    scopes = [str(s) for s in (data.get("scopes") or ["kb.read"])]
    if any(s != "kb.read" for s in scopes):
        raise PermissionError(f"隐私保护拒绝超出 kb.read 范围的权限: {scopes}")

    return {
        "plugin_id": "connector-liana",
        "site_url": base,
        "token": token,
        "token_id": str(data.get("token_id") or ""),
        "scopes": scopes,
        "device": device,
        "last_etag": "",
        "last_synced_at": "",
    }


def extract_lexicon_words(bundle: dict[str, Any]) -> list[str]:
    words: set[str] = set()

    def accept(raw: Any) -> None:
        s = str(raw or "").strip()
        if len(s) < 2 or len(s) > 16 or any(ch in s for ch in ("\t", "\n", "\r")):
            return
        if CJK_RE.search(s) or BRAND_ASCII_RE.match(s):
            words.add(s)

    for term in bundle.get("terms") or []:
        if isinstance(term, dict):
            accept(term.get("word"))
            accept(term.get("alias"))
    for snip in bundle.get("snippets") or []:
        if isinstance(snip, dict):
            for tag in snip.get("tags") or []:
                accept(tag)
    return sorted(words)


def sync_once(
    cfg: dict[str, Any],
    dicts_dir: Path,
    cache_dir: Path,
    freq: int = 3500,
) -> dict[str, Any]:
    base = str(cfg["site_url"]).rstrip("/")
    since = str(cfg.get("last_synced_at") or "").strip()
    url = f"{base}/api/plugin/connector-liana/kb-sync"
    if since:
        url += "?" + urllib.parse.urlencode({"since": since})
    req = urllib.request.Request(
        url,
        method="GET",
        headers={
            "Accept": "application/json",
            "Authorization": f"Bearer {cfg['token']}",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            bundle = _unwrap(json.loads(resp.read().decode("utf-8")))
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="ignore")
        raise RuntimeError(f"知识库同步失败 HTTP {exc.code}: {body}") from exc

    if bundle.get("schema") != "liana.kb.v1":
        raise ValueError(f"不支持的 schema: {bundle.get('schema')}")
    if bundle.get("direction") != "openflow_to_liana_readonly":
        raise PermissionError(f"拒绝非单向只读包: {bundle.get('direction')}")

    etag = str(bundle.get("etag") or "")
    updated = False
    words = extract_lexicon_words(bundle)
    if not etag or etag != str(cfg.get("last_etag") or ""):
        dicts_dir.mkdir(parents=True, exist_ok=True)
        cache_dir.mkdir(parents=True, exist_ok=True)
        lines = [f"# 松萝 · OpenFlow 知识库词包（单向只读同步，ETag={etag}，勿手改）"]
        lines.extend(f"{w}\t\t{freq}" for w in words)
        tsv_text = "\n".join(lines) + "\n"
        tsv_path = dicts_dir / "openflow-kb.tsv"
        if not tsv_path.exists() or tsv_path.read_text(encoding="utf-8") != tsv_text:
            tsv_path.write_text(tsv_text, encoding="utf-8")
        (cache_dir / "openflow-kb.json").write_text(
            json.dumps(bundle, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        updated = True

    cfg["last_etag"] = etag
    cfg["last_synced_at"] = str(bundle.get("generated_at") or "")
    return {"ok": True, "updated": updated, "etag": etag, "word_count": len(words), "bundle": bundle}


def save_config(path: Path, cfg: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")
    os.chmod(path, 0o600)


def main(argv: list[str] | None = None) -> int:
    default_support = Path.home() / "Library/Application Support/Liana"
    parser = argparse.ArgumentParser(description="Liana × OpenFlow 单向只读知识库同步工具")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_pair = sub.add_parser("pair", help="使用 60 秒一次性配对码或 liana://connect 深链绑定")
    p_pair.add_argument("--deep-link", default="")
    p_pair.add_argument("--site", default="")
    p_pair.add_argument("--code", default="")
    p_pair.add_argument("--device", default="Liana CLI")
    p_pair.add_argument("--config", type=Path, default=default_support / "openflow-kb-config.json")

    p_sync = sub.add_parser("sync", help="执行一次单向只读增量同步")
    p_sync.add_argument("--config", type=Path, default=default_support / "openflow-kb-config.json")
    p_sync.add_argument("--dicts-dir", type=Path, default=default_support / "dicts")
    p_sync.add_argument("--cache-dir", type=Path, default=default_support)

    args = parser.parse_args(argv)
    if args.cmd == "pair":
        site, code = parse_deep_link(args.deep_link) if args.deep_link else (args.site, args.code)
        cfg = redeem_pairing(site, code, device=args.device)
        save_config(args.config, cfg)
        print(json.dumps({"ok": True, "site_url": cfg["site_url"], "scopes": cfg["scopes"], "config": str(args.config)}, ensure_ascii=False))
        return 0

    cfg = json.loads(args.config.read_text(encoding="utf-8"))
    res = sync_once(cfg, dicts_dir=args.dicts_dir, cache_dir=args.cache_dir)
    save_config(args.config, cfg)
    print(json.dumps({"ok": True, "updated": res["updated"], "etag": res["etag"], "word_count": res["word_count"]}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
