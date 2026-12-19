# 词典数据来源与许可

## `base-large.tsv`（随包分发的主词库，20 万词条）

由以下来源合并、按全局同一尺度归一化并剪枝生成（单音节条目全量保留）：

| 来源 | 说明 | 许可 |
|---|---|---|
| [rime-ice / cn_dicts/8105.dict.yaml](https://github.com/iDvel/rime-ice) | 通用规范汉字表（单字 + 权重） | GPL-3.0-only |
| rime-ice / cn_dicts/base.dict.yaml | 常用词库 | GPL-3.0-only |
| rime-ice / cn_dicts/ext.dict.yaml | 扩展词汇 | GPL-3.0-only |
| rime-ice / cn_dicts/41448.dict.yaml | GB2312 生僻字 | GPL-3.0-only |
| rime-ice / cn_dicts/others.dict.yaml | 补充词条 | GPL-3.0-only |
| `data/base.tsv`（本项目） | 人工校准的常用词/短句频次，×100 权重优先 | AGPL-3.0-only |

### 词频重排（2026-10）

rime-ice 的权重为配合其语法模型设计，常用词大量挤在同一档（大家/等级/点击/好的≈500k），
单独做 unigram 排序时首选经常不对。现行 `base-large.tsv` 的词频由 `tools/reweight_dict.py`
重排：以 [wordfreq](https://github.com/rspeer/wordfreq)（多语料融合词频，数据 CC BY-SA 4.0，
可单向兼容 GPL-3.0）为主信号，rime-ice 权重做单调校准兜底与多音字读音分摊，
再叠加本项目维护的 `modern.tsv`（当代平台名/科技词/网络用语，AGPL-3.0-only）。
词频尺度为 10^(zipf-0.6)（「的」≈1e7）。

```bash
pip install wordfreq
python3 tools/reweight_dict.py <上一步生成的 base-large.tsv> crates/dict/data/base.tsv \
    crates/dict/data/modern.tsv > /tmp/new.tsv && mv /tmp/new.tsv crates/dict/data/base-large.tsv
cargo run --release -p xtask -- accuracy --hard   # 困难评测集 + 学习能力
```

rime-ice 的许可证全文见 `LICENSE-rime-ice.txt`（GPL-3.0-only）。本项目按 AGPL-3.0-only
分发，与 GPL-3.0 的兼容性见 AGPL-3.0 第 13 条；词库数据本身仍为 GPL-3.0-only。

## 重新生成

```bash
# 1. 下载 rime-ice 词库（任选镜像）
RI=https://raw.githubusercontent.com/iDvel/rime-ice/main/cn_dicts
mkdir -p /tmp/rime-ice && cd /tmp/rime-ice
for f in 8105 base ext 41448 others; do curl -sSLO "$RI/$f.dict.yaml"; done

# 2. 合并（×100 的人工校准词表保证首屏常用词优先）
cd <repo>
cargo run --release -p xtask -- dict import-rime-multi \
    -o /tmp/base-large.ifd --tsv crates/dict/data/base-large.tsv --max-entries 200000 \
    /tmp/rime-ice/8105.dict.yaml:1 \
    /tmp/rime-ice/base.dict.yaml:1 \
    /tmp/rime-ice/ext.dict.yaml:1 \
    /tmp/rime-ice/41448.dict.yaml:10000 \
    /tmp/rime-ice/others.dict.yaml:10000 \
    crates/dict/data/base.tsv:100

# 3. 校验
cargo run --release -p liana-pinyin --example dump -- /tmp/base-large.ifd
```

## `packs/`（官方词包）

`packs/default/*.tsv` 在构建 `base.ifd` 时自动合并进基础词库（`xtask dict build` 读取输入文件同目录的
`packs/default`，同词同音取较大词频——词包只补词、抬词频，不压低已有词；`--no-packs` 可关闭）。

`packs/default/common-gaps.tsv`（2026-12-19）：主词库自 fb6e93f 起漏收了一批常用词（泰国、北部、高校、处理器、嫉妒、复合、尽可能、平方米…）。
取 wordfreq 中文 zipf≥3.2、2~4 字、主词库与词包均未收录者，人工剔除音译碎片、繁体/台湾用字、粗口与分词残片，共 449 条；
词频 10^(zipf-0.6)，同音首选词频 ≥150 时封顶为首选的 0.8 倍，避免新闻语料偏置抢走口语首选（搞笑/中奖/等会不变）。
`packs/optional/*.tsv`（人名、诗词、法律、医学、动物）默认不合并进桌面基础词库，留给用户按需开启；
iOS full 档会把它们一并合入 `mobile.sqlite`。`packs/mobile/extras.tsv` 只进 iOS full SQLite
（B站、RAG、LLM、B超、K线、A股、U盘 等混合拉丁/缩写词）：Rust 词典只接受纯拼音音节，
这些条目刻意不参与 `base.ifd` 构建。

| 词包 | 来源 | 许可 |
|---|---|---|
| apps / companies | `packs/src/apps.txt`、`companies.txt`：应用、平台、产品、公司品牌 | AGPL-3.0-only |
| slang | `packs/src/slang.txt`：口语、网络流行语、年度热词、新质生产力等 | AGPL-3.0-only |
| places-extra | `packs/src/places.txt`：省市、城市、景点与多音字地名 | AGPL-3.0-only |
| office | `packs/src/office.txt`：办公用品、文具、桌面设备 | AGPL-3.0-only |
| life | `packs/src/life.txt`：生活用品、家居、小家电、随身物件 | AGPL-3.0-only |
| ai | `packs/src/ai.txt`：大模型、机器学习、AI 术语 | AGPL-3.0-only |
| medical-extra | `packs/src/medical.txt`：医疗、养生、常见病与保健 | AGPL-3.0-only |
| finance-extra | `packs/src/finance.txt`：金融、财经、投资 | AGPL-3.0-only |
| poem-extra | `packs/src/poem.txt`：诗词名句、古文常用句 | AGPL-3.0-only |
| names | `packs/src/names.txt`：常见人名、公众人物 | AGPL-3.0-only |
| annual | `packs/src/annual.txt`：每年媒体年度盘点、新闻热词 | AGPL-3.0-only |
| idioms | [chinese-xinhua](https://github.com/pwxcoo/chinese-xinhua) 成语表（含拼音）+ THUOCL 成语频次 | MIT（`packs/LICENSE-chinese-xinhua.txt`） |
| it / finance / places / food / car，optional/* | [清华 THUOCL](https://github.com/thunlp/THUOCL) 各领域词表，只取基础词库没有的词，按重合词把文档频次校准到同一尺度后打 6 折 | MIT（`packs/LICENSE-THUOCL.txt`） |

新增人工词条（办公用品、生活用品、AI、医疗养生、金融、诗词、人名、地名、年度盘点、网络流行语等）
由本项目逐条整理并校对多音字读音，按 AGPL-3.0-only 随仓库分发；词频沿用 A/B/C/D/E 档位，
与 `base-large.tsv` 同一尺度。THUOCL 与 chinese-xinhua 的来源和许可不变。

重新生成（需要 `pip install pypinyin`）：

```bash
# 只重建 packs/src/*.txt 人工清单（离线可用，不动 THUOCL/成语词包）
python3 tools/build_vocab_packs.py --curated-only
# 连带重建 THUOCL / 成语词包
git clone --depth 1 https://github.com/thunlp/THUOCL /tmp/THUOCL
curl -sSL -o /tmp/idiom.json https://raw.githubusercontent.com/pwxcoo/chinese-xinhua/master/data/idiom.json
python3 tools/build_vocab_packs.py --thuocl /tmp/THUOCL/data --idioms /tmp/idiom.json
cargo run --release -p xtask -- accuracy --hard --cases xtask/data/accuracy-vocab.tsv
```

### iOS 两档词库

`platforms/ios/build.sh` 的 `core` 档从 `base-large.tsv` 选 10 万条、保留全部单字和简拼先验，
并合并 `packs/default/*` 生成 `platforms/ios/Resources/base.ifd`（135,113 词条 / 2.53 MB）；
`full` 档合并 `base-large.tsv`（199,776 条）+ `packs/default` + `packs/optional` + `packs/mobile`，
同词同音取最大词频去重后生成 `mobile.sqlite`（236,317 条拼音词条 / 39.1 MB，另含 13.6 万五笔、1.9 万英文）。
构建在 `platforms/ios/build/dict` 下用 `packs` 软链读取词包，不往 `crates/dict/data` 写构建垃圾。

常用简拼先验（`crates/pinyin/data/jianpin.tsv`，本项目维护）不在词库里，由解码器内置。

## `base.lm`（整句搭配模型，构建时生成；仓库另签入一份 42MB 兜底档）

由 [万象 RIME-LMDG](https://github.com/amzxyz/RIME-LMDG) 的语法模型 `wanxiang-lts-zh-hans.gram`
（作者 amzxyz，[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)）抽取常用字的 2～4 字搭配并重新编码（LMC2 格式），
作为整句解码的上下文打分。设计见 `docs/adr/0012-collocation-language-model.md`。

```bash
curl -fL -o /tmp/wanxiang-lts-zh-hans.gram https://github.com/amzxyz/RIME-LMDG/releases/download/LTS/wanxiang-lts-zh-hans.gram
cargo run --release -p xtask -- lm build /tmp/wanxiang-lts-zh-hans.gram -o base.lm --max-len 4 --top-chars 10000
cargo run --release -p xtask -- eval-corpus --set liana-seed --lm base.lm
```

macOS 与 Linux 的 `build.sh` 会自动完成以上步骤（原始模型缓存在 `~/Library/Caches/Liana-build`
与 `${XDG_CACHE_HOME:-~/.cache}/Liana-build`，可用 `LIANA_LM_CACHE` 覆盖；`LIANA_NO_LM=1` 跳过）。
参数写在脚本的 `LM_ARGS` 里，同时落一份 `$LM_OUT.params` 戳——**改了参数必须重建**，
否则旧 `.lm` 会因为「文件存在且比词典新」被一直沿用（10000 字全量档升级后本机仍停在
6000 字旧档就是这么来的）。拿不到 `.gram` 时（CI）退回仓库签入的 42MB 档。

### 分档实测（2026-12-01，桌面词典 23.2 万条，语料已修）

| 搭配模型 | 文件 | seed Top-1/3 | voice Top-1/3 | scenario Top-1/3 |
|---|---|---|---|---|
| 不带 | — | 55.8% / 66.7% | 74.0% / 82.0% | 57.5% / 68.3% |
| iOS 剪枝档 | 17 MB | 64.2% / 76.7% | 77.0% / 84.0% | 65.0% / 82.5% |
| 6000 字 + band4（仓库兜底档） | 42 MB | 69.2% / 79.2% | 80.0% / 86.0% | 72.5% / 82.5% |
| **10000 字 + 4 字全量（桌面现行）** | **173 MB** | **75.0% / 82.5%** | **80.0% / 87.0%** | **75.0% / 84.2%** |

移动端（`mobile-core` 13.4 万词词典）同一规律、同一单调性：
不带 51.7/60.8 → 5.3MB 剪枝 56.7/71.7 → 17MB 60.0/70.0 → 全量 71.7/80.8（seed）。
键盘扩展内存预算装不下全量档，所以移动端停在 17MB。

> ⚠️ **测这类对比必须显式 `--no-lm`。** `eval-corpus` 不给 `--lm` 时会自动回落到生产位
> `~/Library/Application Support/Liana/base.lm`，「对照组」其实带着模型。本次就因此一度得出
> 「42MB 档与不带模型同分、应当删除」的错误结论（对照组实测 69.2% 其实是那个自动加载的
> 41MB 生产档，真正的无模型是 55.8%），并据此删掉了签入文件——已从 git 恢复。
> 结论修正为：42MB 兜底档值 +13.4 个点，全量档再 +5.8 个点，两者都要留。

搭配模型的覆盖空洞仍会**局部**排错，值得记下来：octagram 的空洞不与真实频率对齐——
`超市`(11.2)、`超市里`(15.6)、`到超市`(13.8) 都在，`超市的` 偏偏没有；`潮湿` 本身没有，
`潮湿的` 却有 15.9（42MB 与 173MB 档都如此）。`junction` 对缺失片段记 0 分，于是词频 7368 的
「超市」被词频 1501 的「潮湿」靠一次侥幸留存反超（ln 差 1.59 vs 加分 2.77），
`chaoshidejidandazhele` 出「潮湿的鸡蛋」。试过两种在打分侧打补丁的做法都不划算：
给搭配加分封顶会连带削掉真正有用的强搭配（seed 69.2→65.0）；缺失时回退到词自身搭配分
是噪声级（scenario +0.8 / seed −0.8）。**有效解法是把模型建全**——条目从 1100 万涨到
5160 万后，空洞被真实搭配填上，整体 +5.8 个点。

### iOS 移动端剪枝版（随包分发）

iOS 键盘扩展的内存预算装不下桌面那份 ~170 MB 模型，因此另存一份 5.3 MB 剪枝版：
保留全部 2 字交界片段，并按分数截取 80 万条 3 字、20 万条 4 字片段（共 1,072,121 条）。

```bash
cargo run --release -p xtask -- lm prune platforms/macos/build/base.lm \
    -o platforms/ios/Vendor/LM/base.lm.bin --len2 all --len3 800000 --len4 200000
```

文件以 `.bin` 后缀 vendor 在 `platforms/ios/Vendor/LM/`（避免 Xcode 把 `.lm` 当 Lex 源文件），
构建时由 target 的 postBuildScripts 复制成键盘 bundle 里的 `base.lm`。许可与来源标注见
`platforms/ios/Vendor/LM/ATTRIBUTION.md`。

### 剪枝规模与整句首选率（147 句，mobile-core 词库）

> 历史测量，口径与上表不同（147 句旧语料 + mobile-core 词库，非现行 `xtask/data/corpus/`），
> 仅用于比较剪枝规模之间的相对关系；表里的「桌面全量 42 MB」是旧的 band4 截断档。

| 模型 | 文件 | 进程 RSS 增量 | 首选 | 前 k |
|---|---|---|---|---|
| 无 LM | — | — | 62% | 75% |
| 2 字全 + 3 字 30 万 | 2.0 MB | — | 71% | 85% |
| **2 字全 + 3 字 80 万 + 4 字 20 万（随包）** | **5.3 MB** | **+7.3 MB** | **72%** | **84%** |
| 2 字全 + 3 字 150 万 | 7.7 MB | — | 73% | 83% |
| 2 字全 + 3 字 250 万 | 12.3 MB | — | 74% | 85% |
| 2 字全 + 3 字 80 万 + 4 字 300 万 | 15.5 MB | +27.3 MB | 76% | 85% |
| 2 字全 + 3 字 80 万 + 4 字全量 | 27 MB | +50.4 MB | 76% | 86% |
| 桌面全量 | 42 MB | — | 79% | 88% |

结论：「3 字全量」本身就有 19.7 MB，10 MB 预算内无法达到 76%；76% 需要约 15.5 MB、
进程额外 RSS +27 MB，对键盘扩展（约 60–70 MB 上限）风险偏高；79% 只有全量 42 MB 才能达到。
因此随包仍用 5.3 MB 版本，后续靠词级 bigram 或按「是否改变排序」选择片段，而不是继续加大模型。

## `base.tsv`（内置兜底词库）

本项目人工维护的 367 条高频词/短语，供 `cargo test`、无外部词典的兜底场景使用，
并在大词典生成时作为高优先权重来源参与合并。

## `glossary/zh-en.tsv` 与 `crates/gloss/data/zh-en.tsv`（跨语言候选词表，3 万条多字词）

| 来源 | 说明 | 许可 |
|---|---|---|
| [CC-CEDICT](https://www.mdbg.net/chinese/dictionary?page=cc-cedict) | 中英词典 12.5 万词条（本仓库 2026-11-24 下载版） | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) |
| `crates/en/data/words.txt` | 英文词频，用来在多条释义里挑「最像日常词」的那条 | MIT |
| `base-large.tsv` | 词频与词形交集，按频率裁剪 | 见本文上半部分 |

生成命令（`crates/gloss/data/zh-en.tsv` 是产物，勿手改）：

```bash
curl -L -o /tmp/cedict.txt.gz https://www.mdbg.net/chinese/export/cedict/cedict_1_0_ts_utf-8_mdbg.txt.gz
gzip -dc /tmp/cedict.txt.gz > /tmp/cedict.txt
python3 tools/build_zh_en_gloss.py /tmp/cedict.txt crates/gloss/data/zh-en.tsv --limit 30000
```

**署名义务**：CC BY-SA 4.0 要求保留作者与许可声明并注明改动。本仓库对 CEDICT 做了
裁剪（只留多字词、每词一条释义、按词频排序），这些改动记录在生成脚本里。
与 AGPL-3.0-only 的兼容性属法务判断，分发前需确认。
