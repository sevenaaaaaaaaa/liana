#!/usr/bin/env bash
# 整句准确率闸门：固定语料 + 仓库内自带的搭配模型，跨机器可复现。
#
# 为什么需要它：发版脚本过去只把准确率当「趋势打印」，明确写了「失败不阻断发版」。
# 于是移动端换了剪枝模型、候选排序改了，都没有任何东西会红。
#
# 口径：
#   语料 xtask/data/corpus/liana-seed.tsv（120 句，随仓库走）
#   词典 crates/dict/data/base-large.tsv（随仓库走）
#   模型 platforms/ios/Vendor/LM/base.lm（随仓库走，17MB / 450 万条，iOS 实际分发的档位）
# 同一份输入 → 同一组数字，不受本机装了什么影响。
#
# 2026-12-01 基线（语料修复后重测；修复内容见下）：
#   整句 Top-1 64.2% · Top-3 76.7% · 字准确率 94.5% · 逐键 p95 14ms
# 对照（同一套语料、同一份词典，只换模型，实测；必须用 --no-lm 才是真正的「无模型」，
# 不给 --lm 时 eval-corpus 会自动回落生产位 base.lm，对照组会被污染）：
#   无模型：55.8% / 66.7% / 93.0%
#   iOS 旧剪枝档 5.3MB（107 万条）：—
#   17MB（450 万条，iOS 现行，本闸门用）：64.2% / 76.7% / 94.5%
#   仓库签入 42MB（1100 万条，桌面兜底档）：69.2% / 79.2% / 94.5%
#   10000 字 4 字全量 173MB（5160 万条，桌面现行）：75.0% / 82.5% / 95.5%
#
# 旧基线 53.3% 是在**损坏的语料**上测的：liana-seed 120 行里有 96 行的拼音列与句子列
# 不一致（音节缺失、非法拼音如 zhejiann、CamelCase），期望输出根本不可达，
# 准确率被无声压低。用 tools/check_corpus_pinyin.py 反推修复后，同一配置从 53.3% 升到 64.2%。
# 该脚本已进 CI（语料格式闸门），防止再次腐烂。
#
# 2026-12-19 更正：上面的 64.2% 是在本机测的，eval-corpus 默认会自动挂载
# ~/Library/Application Support/Liana/models/rerank/sentence-model.safetensors 神经重排模型，
# CI 与没下载该模型的机器没有它，于是自 a961839 起 CI 每次都是 58.3% 而闸门一直红。
# 闸门现在显式 --no-rerank，只量「词典 + 仓库内模型」，真正跨机器可复现：
#   整句 Top-1 58.3% · Top-3 76.7% · 字准确率 93.6%（本机与 CI 一致）
#   同配置挂上重排模型：64.2% / 76.7% / 94.5%（只作对照，不进闸门）
#
# 阈值取基线下方约 1 个百分点（延迟给到 25ms）：只拦真回归，不拦抖动。
# 改阈值必须在同一次提交里说明原因。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MIN_TOP1=57
MIN_TOP3=75
MIN_CHAR=93
MAX_P95=25

echo "==> 跑 liana-seed 固定语料（120 句，仓库内模型）"
OUT="$(cargo run -q --release -p xtask -- eval-corpus \
  --set liana-seed --lm platforms/ios/Vendor/LM/base.lm --no-rerank --show 0 2>&1 | tail -20)"
echo "$OUT" | grep -E '语料集|liana-seed|逐键延迟' || true

LINE="$(echo "$OUT" | awk '/^  liana-seed/ {print; exit}')"
if [[ -z "$LINE" ]]; then
  echo "✗ 没能解析到 liana-seed 结果行" >&2
  echo "RESULT: accuracy gate error"; exit 2
fi

read -r top1 top3 char < <(echo "$LINE" | awk '{gsub("%","",$3); gsub("%","",$4); gsub("%","",$5); print $3, $4, $5}')
p95="$(echo "$OUT" | awk '/逐键延迟/{for(i=1;i<=NF;i++) if($i=="p95"){print $(i+1); exit}}')"

echo "解析：Top-1=${top1}% Top-3=${top3}% 字准确率=${char}% p95=${p95:-?}ms"

FAIL=0
awk -v v="$top1" -v m="$MIN_TOP1" 'BEGIN{exit !(v+0 >= m+0)}' || { echo "✗ 整句 Top-1 ${top1}% < 门槛 ${MIN_TOP1}%" >&2; FAIL=1; }
awk -v v="$top3" -v m="$MIN_TOP3" 'BEGIN{exit !(v+0 >= m+0)}' || { echo "✗ Top-3 ${top3}% < 门槛 ${MIN_TOP3}%" >&2; FAIL=1; }
awk -v v="$char" -v m="$MIN_CHAR" 'BEGIN{exit !(v+0 >= m+0)}' || { echo "✗ 字准确率 ${char}% < 门槛 ${MIN_CHAR}%" >&2; FAIL=1; }

[[ $FAIL -eq 0 ]] || { echo "RESULT: accuracy gate failed"; exit 1; }

# —— 英文补全闸门 ——
# 129 条（前缀 → 词表内该前缀词频最高的词）。这条闸门守的是「补全排序别乱动」，
# 不是「英文输入质量」：期望值由词表词频派生，因此 100% 是正常的，低于 99% 说明排序退化了。
echo "==> 跑英文补全语料（129 条）"
EN_OUT="$(cargo run -q --release -p xtask -- eval-corpus --set liana-en --lang en --show 0 2>&1 | tail -20)"
EN_LINE="$(echo "$EN_OUT" | awk '/^  liana-en/ {print; exit}')"
if [[ -z "$EN_LINE" ]]; then
  echo "✗ 没能解析到 liana-en 结果行" >&2
  echo "RESULT: accuracy gate error"; exit 2
fi
EN_TOP1="$(echo "$EN_LINE" | awk '{gsub("%","",$3); print $3}')"
echo "英文解析：Top-1=${EN_TOP1}%"
EN_MIN_TOP1=99
awk -v v="$EN_TOP1" -v m="$EN_MIN_TOP1" 'BEGIN{exit !(v+0 >= m+0)}' || { echo "✗ 英文补全 Top-1 ${EN_TOP1}% < 门槛 ${EN_MIN_TOP1}%" >&2; FAIL=1; }

# 延迟放最后：它受机器负载影响最大，红了也不该吞掉前面语料段的结果。
if [[ -n "${p95:-}" ]]; then
  awk -v v="$p95" -v m="$MAX_P95" 'BEGIN{exit !(v+0 <= m+0)}' || { echo "✗ 逐键延迟 p95 ${p95}ms > 上限 ${MAX_P95}ms" >&2; FAIL=1; }
fi

[[ $FAIL -eq 0 ]] || { echo "RESULT: accuracy gate failed"; exit 1; }
echo "RESULT: accuracy gate passed"
