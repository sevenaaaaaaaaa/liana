//! `xtask lm from-text`：从纯文本语料自建字级搭配模型（LMC2，与 `lm build` 同格式）。
//!
//! 动机：万象 octagram 的覆盖空洞会反转词频（`超市的` 缺失而 `潮湿的` 侥幸留存，
//! junction 对缺失记 0 分），实测「条目越多越准且单调」，而万象的语料不可得——
//! 自建管线让我们用 CC 授权的当代语料（维基 + 字幕口语）直接控制覆盖与规模。
//!
//! 计数：只统计常用字表内的 2～4 连字；表外字符（标点/拉丁/生僻字）当作边界，
//! 搭配永不跨句。打分默认**分位标定**：把自己的候选按词频排名，映射到 octagram
//! 同长度同排名的分数——继承 octagram 与解码常量（阈值 8 / 权重 0.35）匹配的尺度，
//! 而不是自己发明一套分布再重新调参。

use std::collections::HashMap;
use std::io::BufRead;
use std::path::{Path, PathBuf};

use liana_dict::lm::{Collocations, MAX_KEY_CHARS};

/// 计数键：长度(2bit) + 每字 14bit 字表排名。无哈希碰撞，确定序。
#[inline]
fn pack_key(len: usize, ranks: &[u16]) -> u64 {
    let mut key = (len as u64) << 56;
    for (i, &r) in ranks.iter().enumerate() {
        key |= (r as u64) << (42 - 14 * i);
    }
    key
}

#[inline]
fn key_len(key: u64) -> usize {
    (key >> 56) as usize
}

/// 常用字表：与 `lm build` 同源——base-large.tsv 单字条目按词频取前 top_chars 个。
fn charset_from_base(top_chars: usize) -> Result<(Vec<char>, HashMap<char, u16>), String> {
    let base_tsv = Path::new(env!("CARGO_MANIFEST_DIR")).join("../crates/dict/data/base-large.tsv");
    let tsv = std::fs::read_to_string(&base_tsv)
        .map_err(|e| format!("读不到 {}: {e}", base_tsv.display()))?;
    let mut char_freq: HashMap<char, u64> = HashMap::new();
    for line in tsv.lines() {
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() < 3 {
            continue;
        }
        let mut cs = f[0].chars();
        if let (Some(c), None) = (cs.next(), cs.next()) {
            let fr: u64 = f[2].trim().parse().unwrap_or(0);
            *char_freq.entry(c).or_default() += fr;
        }
    }
    let mut ranked: Vec<(char, u64)> = char_freq.into_iter().collect();
    ranked.sort_by_key(|p| std::cmp::Reverse(p.1));
    let chars: Vec<char> = ranked.into_iter().take(top_chars).map(|p| p.0).collect();
    let index: HashMap<char, u16> =
        chars.iter().enumerate().map(|(i, c)| (*c, i as u16)).collect();
    Ok((chars, index))
}

/// 单行文本 → 表内字符排名流（表外字符当边界，用 u16::MAX 表示，不进 n-gram）。
/// 顺带丢掉明显的非正文行（过短的残行）。
struct LineRanks {
    ranks: Vec<u16>,
}

fn encode_line(line: &str, index: &HashMap<char, u16>) -> LineRanks {
    let mut ranks = Vec::with_capacity(line.len());
    let mut kept = 0usize;
    for c in line.chars() {
        match index.get(&c) {
            Some(&r) => {
                ranks.push(r);
                kept += 1;
            }
            None => ranks.push(u16::MAX), // 边界
        }
    }
    if kept < 4 {
        ranks.clear(); // 残行（标题残片/乱码）不产生搭配
    }
    LineRanks { ranks }
}

/// 对一行排名流做滑动窗口计数（窗口遇边界 u16::MAX 重置）。
fn count_line(line: &LineRanks, map: &mut HashMap<u64, u32>) {
    let ranks = &line.ranks;
    let mut window: Vec<u16> = Vec::with_capacity(MAX_KEY_CHARS);
    for &r in ranks {
        if r == u16::MAX {
            window.clear();
            continue;
        }
        window.push(r);
        if window.len() > MAX_KEY_CHARS {
            window.remove(0);
        }
        let n = window.len();
        if n < 2 {
            continue;
        }
        for l in 2..=n {
            let key = pack_key(l, &window[n - l..]);
            *map.entry(key).or_insert(0) += 1;
        }
    }
}

/// 地图超限时剪掉只出现一次的词条：哈普克斯词（只见过一回的搭配）本来就在保留尾部之下。
fn prune_singletons(map: &mut HashMap<u64, u32>, limit: usize) -> usize {
    if map.len() < limit {
        return 0;
    }
    map.retain(|_, v| *v > 1);
    // 剪完仍超限就翻倍阈值再来一轮（极端情况兜底）
    let mut floor = 2u32;
    while map.len() > limit {
        floor += 1;
        map.retain(|_, v| *v > floor);
    }
    map.len()
}

/// 从 .gram 采样每个长度的分数分布（降序），供分位标定。stride 采样足够稳（几百万个点）。
fn sample_gram_scores(
    gram_path: &str,
    max_len: usize,
    per_len: usize,
) -> Result<[Vec<f64>; 5], String> {
    use crate::gram::GramFile;
    let g = GramFile::open(gram_path)?;
    let mut all: [Vec<f64>; 5] = [Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new()];
    let mut seen = 0u64;
    // 注意 keep_prefix 是**子树剪枝器**：对每个已解码前缀返回 false 会剪掉整棵子树。
    // 单字前缀必须放行（所有 2~4 字搭配都经过它），长度过滤放在 emit 侧做——
    // 否则 0 采样，分位标定全返 0，整个模型被 8.05 阈值滤成 0 条。
    g.for_each(
        &|prefix| prefix.len() <= max_len,
        &mut |chars, v| {
            seen += 1;
            let l = chars.len();
            if seen % 13 == 0 && (2..=max_len).contains(&l) && all[l].len() < per_len {
                all[l].push(v as f64 / 10000.0);
            }
        },
    );
    for v in all.iter_mut().skip(2) {
        v.sort_unstable_by(|a, b| b.total_cmp(a));
    }
    Ok(all)
}

/// 第 r 名（0 起）映射到 octagram 同长度第 r 名的分数；采样不足时落在最后一位。
fn quantile_score(rank: usize, total: usize, samples: &[f64]) -> f64 {
    if samples.is_empty() || total == 0 {
        return 0.0;
    }
    let idx = rank.min(total - 1) * samples.len() / total.max(1);
    samples[idx.min(samples.len() - 1)]
}

// ────────────────────────── 补洞合并 ──────────────────────────

/// `lm merge-fill --base <万象.lm> --holes <自建.lm> -o <merged.lm>`。
///
/// 整体替换自建模型是负收益（书面语域错配 + 2 字档量化映射塌缩），但覆盖空洞是真实的
/// （万象缺 `超市的`，junction 记 0 分让词频 1501 的「潮湿」反超 7368 的「超市」）。
/// 补洞合并：base 条目原样保留（零回归），自建模型只填 base 没有的键。
/// 分数语义已对齐（两边都是 ln 语料频次量级的搭配分），洞条目按自建分进入。
pub fn merge_fill(args: &[String]) -> Result<(), String> {
    use std::collections::HashSet;

    let (mut base, mut holes, mut out) = (None, None, None);
    // 洞条目分数衰减：分位标定把 2.1GB 语料的排名映射到 48GB 语料的分数尺度，
    // 等于给书面语搭配超发证据（wiki 高频 ≠ 聊天高频）。scale<1 收敛到「证据弱但存在」。
    let (mut scale, mut max_len) = (1.0f32, MAX_KEY_CHARS);
    let mut i = 0;
    while i < args.len() {
        let next = || args.get(i + 1).cloned().ok_or(format!("{} 缺值", args[i]));
        match args[i].as_str() {
            "--base" => {
                base = Some(next()?);
                i += 2;
            }
            "--holes" => {
                holes = Some(next()?);
                i += 2;
            }
            "-o" => {
                out = Some(next()?);
                i += 2;
            }
            "--holes-scale" => {
                scale = next()?.parse().map_err(|_| "--holes-scale 要数字")?;
                i += 2;
            }
            "--holes-max-len" => {
                max_len = next()?.parse().map_err(|_| "--holes-max-len 要整数")?;
                i += 2;
            }
            other => return Err(format!("未知参数: {other}")),
        }
    }
    let (base, holes, out) = (
        base.ok_or("--base 缺万象档")?,
        holes.ok_or("--holes 缺自建档")?,
        out.ok_or("需要 -o 输出路径")?,
    );
    let t0 = std::time::Instant::now();

    let load = |p: &str| -> Result<Collocations, String> {
        let bytes = std::fs::read(p).map_err(|e| format!("读不到 {p}: {e}"))?;
        Collocations::from_bytes(&bytes).map_err(|e| format!("{p}: {e:?}"))
    };
    let base_lm = load(&base)?;
    let base_entries = base_lm.entries();
    let hole_lm = load(&holes)?;
    let hole_entries = hole_lm.entries();
    println!(
        "base {}: {} 条；holes {}: {} 条",
        base,
        base_entries.len(),
        holes,
        hole_entries.len()
    );

    let mut seen: HashSet<String> = HashSet::with_capacity(base_entries.len());
    let mut merged: Vec<(String, f32)> = Vec::with_capacity(base_entries.len() + hole_entries.len());
    for (text, score) in base_entries {
        seen.insert(text.clone());
        merged.push((text, score));
    }
    let mut filled = 0usize;
    for (text, score) in hole_entries {
        if text.chars().count() > max_len {
            continue;
        }
        // 衰减：保留「存在证据」的排序，压低与 base 竞争的火力
        let score = 8.0 + (score - 8.0) * scale;
        if seen.insert(text.clone()) {
            merged.push((text, score));
            filled += 1;
        }
    }

    let lm = Collocations::build(merged);
    let bytes = lm.to_bytes();
    std::fs::write(&out, &bytes).map_err(|e| format!("写 {out} 失败: {e}"))?;
    println!(
        "已写出 {out}：{} 条（base 原样 + 补洞 {filled}），{:.1} MB，用时 {:.0}s",
        lm.len(),
        bytes.len() as f64 / 1e6,
        t0.elapsed().as_secs_f64()
    );
    Ok(())
}

// ────────────────────────── 维基 dump → 纯文本 ──────────────────────────

/// 清理一条 wiki 文本行；返回 None 表示整行丢弃（模板/表格/标题等非正文）。
fn clean_wiki_line(line: &str) -> Option<String> {
    let t = line.trim();
    if t.is_empty() {
        return None;
    }
    // 行首即结构性标记的直接丢（表格/模板/列表/标题/HTML/分类/文件）
    let drop_prefix = [
        "|", "}}", "{{", "!", "*", "#", ":", ";", "=", "<", "[[分类", "[[Category",
        "[[File", "[[Image", "[[Wikipedia", "[[wikt",
    ];
    if drop_prefix.iter().any(|p| t.starts_with(p)) {
        return None;
    }
    let mut s = t.to_string();
    // dump 里的 wikitext 是 XML 转义过的（<ref> 存成 &lt;ref&gt;），
    // 必须先解码实体再剥标签，否则 ref/模板一个都剥不掉。
    let s = decode_entities(&s);
    let mut s = strip_ref_tags(&s);
    s = strip_templates(&s);
    let s = strip_wikilinks(&s);
    let mut s = strip_html_tags(&s);
    s = s.replace("'''", "").replace("''", "");
    // 剩下太短或没有中文的行（纯数字/拉丁残片）对字级搭配没用
    let cjk = s.chars().filter(|c| ('\u{4E00}'..='\u{9FFF}').contains(c)).count();
    if cjk < 4 {
        return None;
    }
    Some(s)
}

fn strip_ref_tags(s: &str) -> String {
    // <ref ...>...</ref> 与 <ref .../>；ref 内容常含引用网站名，全部剔除
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(open) = find_tag_start(rest, "ref") {
        out.push_str(&rest[..open]);
        let after = &rest[open..];
        let gt = match after.find('>') {
            Some(g) => g,
            None => return out,
        };
        if after[..gt].ends_with('/') {
            // 自闭合 <ref name="x"/>
            rest = &after[gt + 1..];
        } else {
            match after.find("</ref>") {
                Some(close) => rest = &after[close + 6..],
                None => return out, // 未闭合，剩余全丢
            }
        }
    }
    out.push_str(rest);
    out
}

fn find_tag_start(s: &str, name: &str) -> Option<usize> {
    let mut from = 0;
    while let Some(rel) = s[from..].find('<') {
        let at = from + rel;
        let after = &s[at + 1..];
        if after.starts_with(name)
            && after[name.len()..]
                .chars()
                .next()
                .is_some_and(|c| c.is_whitespace() || c == '>' || c == '/')
        {
            return Some(at);
        }
        from = at + 1;
    }
    None
}

fn strip_templates(s: &str) -> String {
    // {{..{{..}}..}}：深度扫描
    let mut out = String::with_capacity(s.len());
    let chars: Vec<char> = s.chars().collect();
    let mut depth = 0usize;
    let mut buf = String::new();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '{' && i + 1 < chars.len() && chars[i + 1] == '{' {
            depth += 1;
            i += 2;
            continue;
        }
        if chars[i] == '}' && i + 1 < chars.len() && chars[i + 1] == '}' && depth > 0 {
            depth -= 1;
            i += 2;
            continue;
        }
        if depth == 0 {
            buf.push(chars[i]);
        }
        i += 1;
    }
    out.push_str(&buf);
    out
}

fn strip_wikilinks(s: &str) -> String {
    // [[目标|别名]] → 别名；[[目标]] → 目标
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(open) = rest.find("[[") {
        out.push_str(&rest[..open]);
        let after = &rest[open + 2..];
        match after.find("]]") {
            Some(close) => {
                let inner = &after[..close];
                let shown = inner.rsplit('|').next().unwrap_or(inner);
                // 链接目标里的命名空间/井号去掉
                let shown = shown.split('#').next().unwrap_or(shown);
                out.push_str(shown);
                rest = &after[close + 2..];
            }
            None => return out,
        }
    }
    out.push_str(rest);
    out
}

fn strip_html_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(p) = rest.find('<') {
        out.push_str(&rest[..p]);
        match rest[p..].find('>') {
            Some(q) => rest = &rest[p + q + 1..],
            None => return out, // 剩余没有闭合 '>'，全丢
        }
    }
    out.push_str(rest);
    out
}

fn decode_entities(s: &str) -> String {
    s.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&nbsp;", " ")
        .replace("&nbsp", " ")
}

/// `lm wiki-text <dump.xml> -o <out.txt>`：流式扫描维基 XML dump，抽取正文成纯文本。
/// 跳过重定向页与超过 1MB 的异常大页（列表/数据页，正文质量差）。
pub fn wiki_text(args: &[String]) -> Result<(), String> {
    let mut src: Option<String> = None;
    let mut out: Option<String> = None;
    let mut min_page_bytes = 40usize; // 正文少于这么多字节的页跳过（消歧义/小作品）
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-o" => {
                out = Some(args.get(i + 1).cloned().ok_or("-o 缺值")?);
                i += 2;
            }
            "--min-page" => {
                min_page_bytes = args.get(i + 1).cloned().ok_or("--min-page 缺值")?.parse().map_err(|_| "--min-page 要整数")?;
                i += 2;
            }
            other => {
                if src.is_none() {
                    src = Some(other.to_string());
                }
                i += 1;
            }
        }
    }
    let src = src.ok_or("需要 dump.xml 路径")?;
    let out = out.ok_or("需要 -o 输出路径")?;
    let t0 = std::time::Instant::now();

    let file = std::fs::File::open(&src).map_err(|e| format!("读不到 {src}: {e}"))?;
    let reader = std::io::BufReader::with_capacity(1 << 22, file);
    let writer = std::io::BufWriter::with_capacity(1 << 22, std::fs::File::create(&out).map_err(|e| format!("建 {out}: {e}"))?);
    let mut w = writer;

    let (mut pages, mut kept, mut redirects) = (0u64, 0u64, 0u64);
    let mut in_text = false;
    let mut page_lines: Vec<String> = Vec::new();
    let mut page_bytes = 0usize;
    for line in reader.lines() {
        let line = line.map_err(|e| format!("读行失败: {e}"))?;
        if !in_text {
            if line.contains("<text") {
                // 重定向页直接跳过
                let lower = line.to_lowercase();
                if lower.contains("#redirect") || lower.contains("#重定向") {
                    redirects += 1;
                    continue;
                }
                in_text = true;
                page_lines.clear();
                page_bytes = 0;
                // <text ...>可能同行就有正文
                if let Some(p) = line.find('>') {
                    if let Some(clean) = clean_wiki_line(&line[p + 1..]) {
                        page_bytes += clean.len();
                        page_lines.push(clean);
                    }
                }
            }
            continue;
        }
        if line.contains("</text>") {
            in_text = false;
            pages += 1;
            if page_bytes >= min_page_bytes && page_bytes < 1_000_000 {
                for l in &page_lines {
                    let _ = std::io::Write::write_all(&mut w, l.as_bytes());
                    let _ = std::io::Write::write_all(&mut w, b"\n");
                }
                kept += 1;
            }
            continue;
        }
        if let Some(clean) = clean_wiki_line(&line) {
            page_bytes += clean.len();
            page_lines.push(clean);
        }
    }
    std::io::Write::flush(&mut w).ok();
    println!(
        "抽取完成：{pages} 页 → 保留 {kept} 页（跳过重定向 {redirects}），输出 {out}（{} MB），用时 {:.0}s",
        std::fs::metadata(&out).map(|m| m.len() / 1_000_000).unwrap_or(0),
        t0.elapsed().as_secs_f64()
    );
    Ok(())
}

pub struct FromTextOptions {
    pub inputs: Vec<PathBuf>,
    pub out: String,
    pub top_chars: usize,
    pub max_per_len: [usize; 5], // index 2..=4 有意义
    pub min_count: u32,
    pub prune_at: usize,
    pub calibrate: Option<String>,
    pub score_scale: f64,
}

pub fn run(opts: FromTextOptions) -> Result<(), String> {
    let t0 = std::time::Instant::now();
    let max_len = MAX_KEY_CHARS;
    let (chars, index) = charset_from_base(opts.top_chars)?;
    println!(
        "字表 {} 字（top {}）；输入 {} 个文本文件",
        chars.len(),
        opts.top_chars,
        opts.inputs.len()
    );

    // ── 1. 计数 ──
    let mut map: HashMap<u64, u32> = HashMap::new();
    let mut total_lines = 0u64;
    let mut total_kept = 0u64;
    for path in &opts.inputs {
        let file = std::fs::File::open(path).map_err(|e| format!("读不到 {}: {e}", path.display()))?;
        for line in std::io::BufReader::new(file).lines() {
            let line = line.map_err(|e| format!("{path:?} 读行失败: {e}"))?;
            total_lines += 1;
            let encoded = encode_line(&line, &index);
            if encoded.ranks.is_empty() {
                continue;
            }
            total_kept += encoded.ranks.iter().filter(|&&r| r != u16::MAX).count() as u64;
            count_line(&encoded, &mut map);
            prune_singletons(&mut map, opts.prune_at);
        }
        println!(
            "  已过 {}: 计 {} 种搭配（{} 行）",
            path.display(),
            map.len(),
            total_lines
        );
    }
    println!(
        "计数完成：{} 行 / {} 表内字 → {} 种搭配，用时 {:.0}s",
        total_lines,
        total_kept,
        map.len(),
        t0.elapsed().as_secs_f64()
    );

    // ── 2. 分长度取词频前列 ──
    let mut by_len: [Vec<(u64, u32)>; 5] = [Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new()];
    for (k, c) in &map {
        let l = key_len(*k);
        if (2..=4).contains(&l) && *c >= opts.min_count {
            by_len[l].push((*k, *c));
        }
    }
    drop(map);
    // 每长度候选数统计
    for l in 2..=4 {
        println!("  {} 字候选（count≥{}）：{} 种", l, opts.min_count, by_len[l].len());
    }

    // ── 3. 分位标定 ──
    let samples = match &opts.calibrate {
        Some(g) => {
            let s = sample_gram_scores(g, max_len, 4_000_000)?;
            for l in 2..=4 {
                println!("  octagram {} 字采样 {} 点", l, s[l].len());
            }
            Some(s)
        }
        None => None,
    };

    let mut entries: Vec<(String, f32)> = Vec::new();
    for l in 2..=4 {
        by_len[l].sort_unstable_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
        by_len[l].truncate(opts.max_per_len[l]);
        let n = by_len[l].len();
        for (rank, (key, count)) in by_len[l].iter().enumerate() {
            let score = match &samples {
                Some(s) => quantile_score(rank, n, &s[l]),
                None => 8.0 + (1.0 + *count as f64).ln() * opts.score_scale,
            };
            // VALUE_BASE=8：分数必须过阈值才有意义（量化 (v-8)×10 ≤ 0 的条目无证据价值）
            if score > 8.05 {
                let text: String = (0..l)
                    .map(|i| {
                        let shift = 42 - 14 * i;
                        chars[((key >> shift) & 0x3FFF) as usize]
                    })
                    .collect();
                entries.push((text, score as f32));
            }
        }
        println!("  {} 字保留 {} 条", l, n);
    }

    // ── 4. 写 LMC2 ──
    let lm = Collocations::build(entries);
    let bytes = lm.to_bytes();
    std::fs::write(&opts.out, &bytes).map_err(|e| format!("写 {out} 失败: {e}", out = opts.out))?;
    println!(
        "已写出 {}：{} 条 / {:.1} MB，总用时 {:.0}s",
        opts.out,
        lm.len(),
        bytes.len() as f64 / 1e6,
        t0.elapsed().as_secs_f64()
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_fixture(dir: &Path, name: &str, text: &str) -> PathBuf {
        let p = dir.join(name);
        std::fs::write(&p, text).unwrap();
        p
    }

    #[test]
    fn counts_respect_boundaries_and_calibration_floor() {
        let dir = std::env::temp_dir().join(format!("lmft-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        // 三句：超市的鸡蛋 高频重复；潮湿的 出现一次（count=1 < min_count）
        let text = "超市的鸡蛋打折了。超市的鸡蛋新鲜。超市的鸡蛋便宜！\n潮湿的地面。\n";
        let f = write_fixture(&dir, "a.txt", text);
        let out = dir.join("base.lm");
        let opts = FromTextOptions {
            inputs: vec![f],
            out: out.to_string_lossy().into_owned(),
            top_chars: 3000,
            max_per_len: [0, 0, 1000, 1000, 1000],
            min_count: 2,
            prune_at: 10_000_000,
            calibrate: None,
            score_scale: 0.6,
        };
        run(opts).unwrap();
        // 产物可被 Collocations 读回且非空
        let bytes = std::fs::read(&out).unwrap();
        let lm = Collocations::from_bytes(&bytes).unwrap();
        assert!(lm.len() >= 5, "应保留一批搭配，实得 {}", lm.len());
        // 「超市」频次远高于「潮湿」，count=1 的「潮湿」被 min_count 滤掉
        let idx = |s: &str| lm.get(&s.chars().collect::<Vec<_>>()).map(|v| v as i64).unwrap_or(-1);
        assert!(idx("超市") > idx("潮湿"), "超市应≥潮湿（潮湿被滤掉时为 -1）");
        std::fs::remove_dir_all(&dir).ok();
    }
}
