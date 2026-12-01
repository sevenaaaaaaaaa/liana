#!/usr/bin/env python3
"""P1 语料准备：wikimedia/wikipedia zh parquet → 纯文本行（喂 xtask lm from-text）。

- 只保留 text 列；每行一个自然段（正文里 \n 已分段）。
- 跳过重定向/消歧义残留（title 以 "(消歧义)" 结尾的条目）。
- 输出按输入 parquet 分文件，编码 UTF-8。
用法：python3 tools/wiki_parquet_to_text.py <parquet...> -o <输出目录>
"""
from __future__ import annotations

import argparse
import re
from pathlib import Path

from pyarrow.parquet import ParquetFile

# zh 维基正文是各地区变体原文（繁简混排）；用户输入与词典都是简体，
# 不归一的话「该/該」会把搭配计数劈成两半。
import opencc  # noqa: E402  (pip install opencc)

_T2S = opencc.OpenCC("t2s")


def convert(src: Path, out_dir: Path) -> tuple[int, int]:
    pf = ParquetFile(src)
    # 输出名只留文件名主干并白名单化（防 ../ 之类的意外成分落进输出路径）
    stem = re.sub(r"[^A-Za-z0-9._-]", "_", src.stem) or "corpus"
    out_path = out_dir / f"{stem}.txt"
    n_rows = 0
    n_kept = 0
    with open(out_path, "w", encoding="utf-8") as w:
        for batch in pf.iter_batches(batch_size=2000, columns=["title", "text"]):
            titles = batch.column("title").to_pylist()
            texts = batch.column("text").to_pylist()
            for title, text in zip(titles, texts):
                n_rows += 1
                if not text or title.endswith("消歧义)"):
                    continue
                n_kept += 1
                for para in _T2S.convert(text).split("\n"):
                    para = para.strip()
                    # 段落级过滤：太短（标题/残片）或以结构标记开头的行
                    if len(para) < 20 or para.startswith(("#", "|", "*", "!", "{", "}", ":", ";", "=")):
                        continue
                    w.write(para + "\n")
    return n_rows, n_kept


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("parquets", nargs="+", type=Path)
    ap.add_argument("-o", "--out-dir", type=Path, required=True)
    args = ap.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    total = kept = 0
    for src in args.parquets:
        rows, ok = convert(src, args.out_dir)
        total += rows
        kept += ok
        print(f"{src.name}: {rows} 条 → 保留 {ok} 条正文段")
    print(f"合计 {total} 条 → {kept} 段")


if __name__ == "__main__":
    main()
