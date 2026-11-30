#!/usr/bin/env python3
"""评测语料格式校验：类别<TAB>全拼<TAB>句子。

错误（退出码 1）：字段数不对、拼音含大写/声调/分隔符、句子为空。
警告（默认不失败，--strict 时算错）：拼音与句子反推结果不一致——
多音字场景允许人工指定读音，所以只在 --strict 下当错误。

语料文件可在头部写指令关闭部分检查：
    # pinyin-check: loose   只做字符集检查，不比对句子（错音/容错语料 liana-typos、
                            英文混输 liana-en：第二列本来就不是句子的正确读音）
    # pinyin-check: off     连字符集也不查（日文语料第二列是假名）

    python3 tools/check_corpus_pinyin.py xtask/data/corpus/*.tsv
    python3 tools/check_corpus_pinyin.py --strict --fix xtask/data/corpus/liana-scenario.tsv

--fix 直接把拼音列改写成反推结果（需要 pypinyin）。
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

PINYIN_RE = re.compile(r"^[a-z]+$")
# loose 模式允许空格：混输语料的第二列是「拼音段 + 英文段」用空格分隔
PINYIN_LOOSE_RE = re.compile(r"^[a-z ]+$")


def derived(sentence: str) -> str | None:
    """句子的无声调连写全拼；缺 pypinyin 时返回 None（跳过一致性检查）。"""
    try:
        from pypinyin import Style, lazy_pinyin
    except ImportError:
        return None
    parts: list[str] = []
    for chunk in lazy_pinyin(sentence, style=Style.NORMAL, errors=lambda x: list(x)):
        for ch in chunk:
            if ch.isascii():
                if ch.isalpha():
                    parts.append(ch.lower())
                continue
            parts.append(ch)
    return "".join(parts).replace("ü", "v").replace("u:", "v")


def check(path: Path, strict: bool, fix: bool) -> tuple[int, int, list[str]]:
    lines = path.read_text(encoding="utf-8").splitlines()
    # 头部指令：off 关闭全部检查，loose 只关闭「拼音 vs 句子」一致性比对
    mode = "full"
    for line in lines[:20]:
        m = re.match(r"#\s*pinyin-check:\s*(\w+)", line.strip())
        if m:
            mode = m.group(1)
            break
    check_charset = mode != "off"
    check_match = mode == "full"
    charset_re = PINYIN_RE if mode == "full" else PINYIN_LOOSE_RE
    errors: list[str] = []
    warnings: list[str] = []
    out: list[str] = []
    cache: dict[str, str | None] = {}
    for lineno, line in enumerate(lines, 1):
        if not line.strip() or line.lstrip().startswith("#"):
            out.append(line)
            continue
        fields = line.split("\t")
        # 与 eval-corpus 同一套解析：2 列时类别取文件名
        if len(fields) == 2:
            category, pinyin, sentence = path.stem, fields[0], fields[1]
        elif len(fields) == 3:
            category, pinyin, sentence = fields[0], fields[1], fields[2]
        else:
            errors.append(f"{path}:{lineno}: 需要 2 或 3 个 TAB 字段，实际 {len(fields)} 个: {line!r}")
            out.append(line)
            continue
        if not sentence.strip():
            errors.append(f"{path}:{lineno}: 句子为空")
        if check_charset and not charset_re.match(pinyin):
            errors.append(
                f"{path}:{lineno}: 拼音必须是纯小写 a-z（无声调、无 ü、无标点）: {pinyin!r}"
            )
        if check_match and (fix or strict):
            if sentence not in cache:
                cache[sentence] = derived(sentence)
            want = cache[sentence]
            if want is None:
                warnings.append(f"{path}:{lineno}: 未安装 pypinyin，跳过一致性检查")
            elif want != pinyin:
                msg = f"{path}:{lineno}: 拼音与句子不一致 {pinyin!r} != {want!r}"
                (errors if strict else warnings).append(msg)
                if fix:
                    line = (
                        f"{category}\t{want}\t{sentence}"
                        if len(fields) == 3
                        else f"{want}\t{sentence}"
                    )
        out.append(line)
    if fix:
        path.write_text("\n".join(out) + "\n", encoding="utf-8")
    return len(errors), len(warnings), errors + warnings


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="+", type=Path)
    parser.add_argument("--strict", action="store_true", help="拼音不一致视为错误")
    parser.add_argument("--fix", action="store_true", help="用反推结果改写拼音列")
    args = parser.parse_args()

    total_errors = 0
    for path in args.paths:
        if not path.exists():
            print(f"跳过（不存在）：{path}")
            continue
        errors, warnings, messages = check(path, args.strict, args.fix)
        total_errors += errors
        for m in messages:
            print(("ERROR " if m in messages[:errors] else "WARN  ") + m)
        status = "FAIL" if errors else ("WARN" if warnings else "OK")
        print(f"[{status}] {path}: {errors} 错误 {warnings} 警告")
    return 1 if total_errors else 0


if __name__ == "__main__":
    sys.exit(main())
