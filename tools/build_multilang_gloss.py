#!/usr/bin/env python3
"""生成 iOS/移动端多语对照表 glossary/multilang.tsv。

为什么要有这个生成器：随包的 multilang.tsv 长期只有 ~105 行手写演示数据，
iOS 键盘的「本地翻译一行」在设备上基本空转——30k 词的 CC-CEDICT（zh-en.tsv）
只喂了桌面端，从没进过移动端索引，「不是我」只能靠 en_glossary 兜底拼出 Is not I。

合并规则（优先级从高到低）：
  1. multilang-base.tsv 的人工七语行（质量最高，整行保留）
  2. zh-en.tsv（CC-CEDICT 30k）的 en 列：取第一义项、去注释、去 "to " 前缀；
     ja..ru 列留空——空列在翻译时被省略（该语言暂缺 = 诚实降级），不硬凑机翻。

输出带表头注释并全列写出（8 列，缺列补空 tab），供 tools/build_mobile_index.py 消费。
用法：python3 tools/build_multilang_gloss.py（路径写死，与仓库布局一致）
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ZH_EN = ROOT / "crates/gloss/data/zh-en.tsv"
EN_GLOSSARY = ROOT / "crates/dict/data/en-glossary.tsv"
BASE = ROOT / "crates/dict/data/glossary/multilang-base.tsv"
OUT = ROOT / "crates/dict/data/glossary/multilang.tsv"

import re

ANNOTATION = re.compile(r"\([^)]*\)")


def clean_en(definition: str) -> str:
    """CC-CEDICT 词典义 → 适合候选条一行的短译文。"""
    value = definition.strip()
    # 第一义项：句中分号是义项分隔
    for sep in ("；", ";"):
        if sep in value:
            value = value.split(sep, 1)[0]
    # 去地区/领域注释（(Tw)、(computer) 等）
    value = ANNOTATION.sub("", value).strip()
    # 动词的 "to " 前缀是 CC-CEDICT 惯例，展示时不带
    if value.startswith("to ") and len(value) > 4:
        value = value[3:]
    value = " ".join(value.split())
    return value


def main() -> None:
    rows: dict[str, list[str]] = {}

    if BASE.exists():
        for line in BASE.read_text(encoding="utf-8").splitlines():
            if not line or line.startswith("#"):
                continue
            fields = [f.strip() for f in line.split("\t")]
            if len(fields) >= 2 and fields[0]:
                cols = (fields[1:8] + [""] * 7)[:7]
                rows[fields[0]] = cols
    base_count = len(rows)

    zh_en_count = 0
    glossary_count = 0
    for line in ZH_EN.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) < 2 or not fields[0].strip():
            continue
        word = fields[0].strip()
        if word in rows:
            continue  # 人工行优先
        en = clean_en(fields[1])
        if not en:
            continue
        rows[word] = [en, "", "", "", "", "", ""]
        zh_en_count += 1

    # 单字兜底（你/我/谁…）：zh-en.tsv 剪枝时丢掉了单字，en-glossary 是它们的唯一来源
    if EN_GLOSSARY.exists():
        for line in EN_GLOSSARY.read_text(encoding="utf-8").splitlines():
            if not line or line.startswith("#"):
                continue
            fields = line.split("\t")
            if len(fields) < 2 or not fields[0].strip():
                continue
            word = fields[0].strip()
            if word in rows:
                continue
            en = clean_en(fields[1])
            if not en:
                continue
            rows[word] = [en, "", "", "", "", "", ""]
            glossary_count += 1

    lines = [
        "# 多语对照表：中文 → 英/日/韩/法/德/西/俄。由 tools/build_multilang_gloss.py 生成，勿手改。",
        "# 人工七语行来自 multilang-base.tsv（整行优先）；en 兜底来自 CC-CEDICT（crates/gloss/data/zh-en.tsv），",
        "# 只取第一义项；ja..ru 空列 = 该语言暂缺，翻译时诚实省略。",
        "# 格式：中文<TAB>en<TAB>ja<TAB>ko<TAB>fr<TAB>de<TAB>es<TAB>ru",
    ]
    for word, cols in rows.items():
        lines.append(word + "\t" + "\t".join(cols))
    OUT.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"multilang.tsv: 共 {len(rows)} 行（人工 {base_count} + CC-CEDICT {zh_en_count} + 单字兜底 {glossary_count}）")


if __name__ == "__main__":
    main()
