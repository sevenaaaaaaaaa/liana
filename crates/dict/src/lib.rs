//! 词典：内存索引 + IFD1 二进制格式 + 导入器。零第三方依赖。

pub mod binary;
pub mod import;
pub mod lm;
pub mod policy;

use std::collections::HashMap;
use std::fmt;
use std::sync::{Arc, OnceLock};

pub use import::{ImportReport, normalize_pinyin};

/// 词条。`letters`/`syls` 由 key 推导，用于计算候选消费掉多少按键字符。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub word: String,
    pub freq: u32,
    pub letters: u16,
    pub syls: u16,
}

/// 前缀查询命中：`key` 的字母串（去撇号）以查询串开头。
#[derive(Debug, Clone, Copy)]
pub struct PrefixHit<'a> {
    pub key: &'a str,
    pub entry: &'a Entry,
}

#[derive(Debug, Clone, Copy)]
struct KeySlot {
    key_off: u32,
    key_len: u16,
    entry_len: u16,
    entry_off: u32,
}

#[derive(Debug, Default)]
struct CompactStore {
    key_pool: String,
    slots: Vec<KeySlot>,
    entries: Vec<Entry>,
}

impl CompactStore {
    #[inline]
    fn key_of(&self, slot: &KeySlot) -> &str {
        let start = slot.key_off as usize;
        &self.key_pool[start..start + slot.key_len as usize]
    }

    #[inline]
    fn entries_of(&self, slot: &KeySlot) -> &[Entry] {
        let start = slot.entry_off as usize;
        &self.entries[start..start + slot.entry_len as usize]
    }

    #[inline]
    fn lookup(&self, key: &str) -> &[Entry] {
        match self.slots.binary_search_by(|s| self.key_of(s).cmp(key)) {
            Ok(i) => self.entries_of(&self.slots[i]),
            Err(_) => EMPTY,
        }
    }

    #[inline]
    fn contains_key(&self, key: &str) -> bool {
        self.slots
            .binary_search_by(|s| self.key_of(s).cmp(key))
            .is_ok()
    }
}

#[derive(Debug)]
enum Storage {
    Mutable(HashMap<String, Vec<Entry>>),
    Compact(CompactStore),
}

impl Default for Storage {
    fn default() -> Self {
        Self::Mutable(HashMap::new())
    }
}

#[derive(Debug)]
enum SortedIndex {
    Compact(Vec<u32>),
    Mutable(Vec<(Box<str>, Box<str>)>),
}

#[derive(Debug)]
enum WordIndex {
    /// 指向 `CompactStore::entries` 的下标，按 `entry.word` 字典序排列（同词按 freq 降序）。
    Compact(Vec<u32>),
    Mutable(Vec<(Box<str>, u32)>),
}

#[derive(Debug, Default)]
pub struct Dictionary {
    storage: Storage,
    entries: usize,
    /// 按字母串（去撇号）排序的索引；首次前缀查询时构建。
    prefix: OnceLock<SortedIndex>,
    /// 按首字母串排序的索引；简拼查询用。
    initials: OnceLock<SortedIndex>,
    /// 按词文本排序的索引；联想词前缀查词与词频校验用（惰性构建）。
    word_index: OnceLock<WordIndex>,
    /// 字 → 拼音音节（取词频最高的读音）；喂食层给营养词派生按键串用。
    char_pinyin: OnceLock<HashMap<char, Box<str>>>,
    /// 按首字节分桶的拉丁/中英混合词键（非标准拼音音节的单段键，如 `wifi`、`app`、`bzhan`、`wifi6`），
    /// 桶内按长度降序排列；解码器切分拉丁片段用，词典无拉丁词时为空表。
    latin_tokens: OnceLock<HashMap<u8, Vec<Box<str>>>>,
    /// ln(全部词频之和)：把词频换算成对数概率的归一化常数（解码器整句打分用）。
    log_total: OnceLock<f64>,
    /// 字级搭配模型（可选）：整句解码按上下文打分；没有时退回纯词频。
    collocations: Option<Arc<lm::Collocations>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DictError {
    BadMagic,
    Truncated,
    Overflow,
    InvalidUtf8,
}

impl fmt::Display for DictError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let s = match self {
            DictError::BadMagic => "不是合法的 IFD1 词典文件",
            DictError::Truncated => "词典文件被截断",
            DictError::Overflow => "词典文件长度字段溢出",
            DictError::InvalidUtf8 => "词典文件包含非法 UTF-8",
        };
        f.write_str(s)
    }
}

impl std::error::Error for DictError {}

const EMPTY: &[Entry] = &[];

/// key（`ni'hao`）的首字母串（`nh`）。
fn initials_of(key: &str) -> String {
    key.split('\'').filter_map(|s| s.chars().next()).collect()
}

/// 零分配迭代 key 去撇号后的字节（键均为 ASCII 字母/数字/撇号）。
#[inline]
fn letters_bytes(key: &str) -> impl Iterator<Item = u8> + '_ {
    key.bytes().filter(|&b| b != b'\'')
}

/// 零分配比较两个 key 去撇号后的字典序，并按原 key 破平。
#[inline]
fn cmp_without_apos(a: &str, b: &str) -> std::cmp::Ordering {
    letters_bytes(a).cmp(letters_bytes(b)).then_with(|| a.cmp(b))
}

/// 零分配比较 key 去撇号后的字节串与查询串。
#[inline]
fn cmp_without_apos_str(key: &str, target: &str) -> std::cmp::Ordering {
    letters_bytes(key).cmp(target.bytes())
}

/// key 去撇号后是否以 `prefix` 开头（零分配）。
#[inline]
fn starts_with_without_apos(key: &str, prefix: &str) -> bool {
    let mut ki = letters_bytes(key);
    for pb in prefix.bytes() {
        if ki.next() != Some(pb) {
            return false;
        }
    }
    true
}

/// 零分配迭代 key 的各音节首字符。
#[inline]
fn initial_chars(key: &str) -> impl Iterator<Item = char> + '_ {
    key.split('\'').filter_map(|s| s.chars().next())
}

/// 零分配比较两个 key 的首字母串字典序，并按原 key 破平。
#[inline]
fn cmp_initials(a: &str, b: &str) -> std::cmp::Ordering {
    initial_chars(a).cmp(initial_chars(b)).then_with(|| a.cmp(b))
}

/// 零分配比较 key 的首字母串与查询串。
#[inline]
fn cmp_initials_str(key: &str, target: &str) -> std::cmp::Ordering {
    initial_chars(key).cmp(target.chars())
}

/// key 的首字母串是否以 `prefix` 开头（零分配）。
#[inline]
fn starts_with_initials(key: &str, prefix: &str) -> bool {
    let mut ki = initial_chars(key);
    for pc in prefix.chars() {
        if ki.next() != Some(pc) {
            return false;
        }
    }
    true
}

/// 混拼匹配：query 的每个字母要么对应「整音节」，要么对应「音节首字母」。
fn abbrev_match(query: &str, key: &str) -> bool {
    fn go(q: &[u8], rest: &str) -> bool {
        if q.is_empty() {
            return rest.is_empty();
        }
        if rest.is_empty() {
            return false;
        }
        let (syl, tail) = match rest.find('\'') {
            Some(i) => (&rest[..i], &rest[i + 1..]),
            None => (rest, ""),
        };
        let sb = syl.as_bytes();
        if q.len() >= sb.len() && &q[..sb.len()] == sb && go(&q[sb.len()..], tail) {
            return true;
        }
        if q[0] == sb[0] && go(&q[1..], tail) {
            return true;
        }
        false
    }
    go(query.as_bytes(), key)
}

impl Dictionary {
    pub fn new() -> Self {
        Self::default()
    }

    fn invalidate_indexes(&mut self) {
        self.prefix = OnceLock::new();
        self.initials = OnceLock::new();
        self.word_index = OnceLock::new();
        self.char_pinyin = OnceLock::new();
        self.latin_tokens = OnceLock::new();
        self.log_total = OnceLock::new();
    }

    fn ensure_mutable(&mut self) -> &mut HashMap<String, Vec<Entry>> {
        if matches!(self.storage, Storage::Compact(_)) {
            let old = std::mem::take(&mut self.storage);
            if let Storage::Compact(c) = old {
                let CompactStore {
                    key_pool,
                    slots,
                    entries,
                } = c;
                let mut map: HashMap<String, Vec<Entry>> = HashMap::with_capacity(slots.len());
                let mut entries = entries.into_iter();
                for slot in &slots {
                    let start = slot.key_off as usize;
                    let key = key_pool[start..start + slot.key_len as usize].to_string();
                    let list: Vec<Entry> = entries.by_ref().take(slot.entry_len as usize).collect();
                    map.insert(key, list);
                }
                self.storage = Storage::Mutable(map);
            }
        }
        match &mut self.storage {
            Storage::Mutable(m) => m,
            Storage::Compact(_) => unreachable!(),
        }
    }

    /// 把可变词典压成连续紧凑存储（单块 `key_pool` + 排序 `slots` + 连续 `entries`），
    /// 省掉几十万次零碎堆分配，且 `prefix`/`initials` 索引只需 `Vec<u32>`（约 0.4 MB/索引）。
    pub fn compact(&mut self) {
        let Storage::Mutable(map) = &self.storage else {
            return;
        };
        if map.is_empty() {
            return;
        }
        let total_key_bytes: usize = map.keys().map(|k| k.len()).sum();
        if total_key_bytes > u32::MAX as usize
            || self.entries > u32::MAX as usize
            || map.keys().any(|k| k.len() > u16::MAX as usize)
            || map.values().any(|v| v.len() > u16::MAX as usize)
        {
            return;
        }
        let old = std::mem::take(&mut self.storage);
        let Storage::Mutable(map) = old else {
            unreachable!();
        };
        let mut pairs: Vec<(String, Vec<Entry>)> = map.into_iter().collect();
        pairs.sort_unstable_by(|a, b| a.0.cmp(&b.0));

        let mut key_pool = String::with_capacity(total_key_bytes);
        let mut slots = Vec::with_capacity(pairs.len());
        let mut entries = Vec::with_capacity(self.entries);
        for (key, list) in pairs {
            if list.is_empty() {
                continue;
            }
            let key_off = key_pool.len() as u32;
            let key_len = key.len() as u16;
            key_pool.push_str(&key);
            let entry_off = entries.len() as u32;
            let entry_len = list.len() as u16;
            entries.extend(list);
            slots.push(KeySlot {
                key_off,
                key_len,
                entry_len,
                entry_off,
            });
        }
        key_pool.shrink_to_fit();
        slots.shrink_to_fit();
        entries.shrink_to_fit();
        self.storage = Storage::Compact(CompactStore {
            key_pool,
            slots,
            entries,
        });
        self.invalidate_indexes();
    }

    fn for_each_kv<'a>(&'a self, mut f: impl FnMut(&'a str, &'a [Entry])) {
        match &self.storage {
            Storage::Mutable(map) => {
                for (k, v) in map {
                    f(k.as_str(), v.as_slice());
                }
            }
            Storage::Compact(c) => {
                for slot in &c.slots {
                    f(c.key_of(slot), c.entries_of(slot));
                }
            }
        }
    }

    /// 插入或提升词频。key 形如 `ni'hao`。
    pub fn insert(&mut self, key: &str, word: &str, freq: u32) {
        if key.is_empty() || word.is_empty() {
            return;
        }
        let letters = key.bytes().filter(u8::is_ascii_alphanumeric).count() as u16;
        let syls = key.split('\'').count() as u16;
        let freq = freq.max(1);
        let added = {
            let map = self.ensure_mutable();
            let list = if let Some(existing) = map.get_mut(key) {
                existing
            } else {
                map.entry(key.to_string()).or_default()
            };
            let mut inserted = false;
            if let Some(e) = list.iter_mut().find(|e| e.word == word) {
                if freq > e.freq {
                    e.freq = freq;
                }
            } else {
                list.push(Entry {
                    word: word.to_string(),
                    freq,
                    letters,
                    syls,
                });
                inserted = true;
            }
            if list.len() > 1 {
                list.sort_by(|a, b| b.freq.cmp(&a.freq).then_with(|| a.word.cmp(&b.word)));
            }
            inserted
        };
        if added {
            self.entries += 1;
        }
        // 索引与内容保持一致：内容变化时重建。
        self.invalidate_indexes();
    }

    /// 挂上字级搭配模型（与词库同生命周期，进程内共享）。
    pub fn set_collocations(&mut self, lm: Option<Arc<lm::Collocations>>) {
        self.collocations = lm;
    }

    pub fn collocations(&self) -> Option<&lm::Collocations> {
        self.collocations.as_deref()
    }

    /// ln(Σ词频)：词频 → 对数概率的归一化常数。空词典返回 0。
    pub fn log_total(&self) -> f64 {
        *self.log_total.get_or_init(|| {
            let mut sum = 0.0f64;
            match &self.storage {
                Storage::Mutable(map) => {
                    for v in map.values() {
                        for e in v {
                            sum += f64::from(e.freq);
                        }
                    }
                }
                Storage::Compact(c) => {
                    for e in &c.entries {
                        sum += f64::from(e.freq);
                    }
                }
            }
            if sum > 0.0 { sum.ln() } else { 0.0 }
        })
    }

    /// 按 key 查候选（词频降序，同频按字典序）。
    pub fn lookup(&self, key: &str) -> &[Entry] {
        match &self.storage {
            Storage::Mutable(map) => map.get(key).map(Vec::as_slice).unwrap_or(EMPTY),
            Storage::Compact(c) => c.lookup(key),
        }
    }

    fn word_index(&self) -> &WordIndex {
        self.word_index.get_or_init(|| match &self.storage {
            Storage::Compact(c) => {
                let mut idx: Vec<u32> = (0..c.entries.len() as u32).collect();
                idx.sort_unstable_by(|&a, &b| {
                    let ea = &c.entries[a as usize];
                    let eb = &c.entries[b as usize];
                    ea.word.cmp(&eb.word).then_with(|| eb.freq.cmp(&ea.freq))
                });
                WordIndex::Compact(idx)
            }
            Storage::Mutable(map) => {
                let mut best: HashMap<&str, u32> = HashMap::new();
                for list in map.values() {
                    for e in list {
                        let slot = best.entry(e.word.as_str()).or_insert(0);
                        if e.freq > *slot {
                            *slot = e.freq;
                        }
                    }
                }
                let mut idx: Vec<(Box<str>, u32)> = best
                    .into_iter()
                    .map(|(w, f)| (Box::<str>::from(w), f))
                    .collect();
                idx.sort_unstable_by(|a, b| a.0.cmp(&b.0));
                WordIndex::Mutable(idx)
            }
        })
    }

    /// 查词典里某个词文本的最高词频（O(log N)，不存在返回 0）。
    pub fn word_freq(&self, word: &str) -> u32 {
        if word.is_empty() {
            return 0;
        }
        match (self.word_index(), &self.storage) {
            (WordIndex::Compact(idx), Storage::Compact(c)) => {
                let pos = idx.partition_point(|&i| c.entries[i as usize].word.as_str() < word);
                idx.get(pos)
                    .map(|&i| &c.entries[i as usize])
                    .filter(|e| e.word == word)
                    .map(|e| e.freq)
                    .unwrap_or(0)
            }
            (WordIndex::Mutable(idx), Storage::Mutable(_)) => idx
                .binary_search_by(|(w, _)| w.as_ref().cmp(word))
                .ok()
                .map(|i| idx[i].1)
                .unwrap_or(0),
            _ => 0,
        }
    }

    /// 词典扩展词联想：找出以 `prefix` 开头且更长的词条，截去 `prefix` 后按词频降序返回接续词。
    /// 例如 `prefix = "人工"` → `["智能", "客服", "成本", ...]`。
    pub fn associations(&self, prefix: &str, limit: usize) -> Vec<(String, u32)> {
        if prefix.is_empty() || limit == 0 {
            return Vec::new();
        }
        const MAX_SCAN: usize = 2048;
        let mut best: HashMap<&str, u32> = HashMap::new();
        fn collect_word<'a>(best: &mut HashMap<&'a str, u32>, prefix: &str, word: &'a str, freq: u32) {
            if word.len() <= prefix.len() {
                return;
            }
            let suffix = &word[prefix.len()..];
            let suffix_chars = suffix.chars().count();
            if !(1..=6).contains(&suffix_chars) {
                return;
            }
            let slot = best.entry(suffix).or_insert(0);
            if freq > *slot {
                *slot = freq;
            }
        }
        match (self.word_index(), &self.storage) {
            (WordIndex::Compact(idx), Storage::Compact(c)) => {
                let start = idx.partition_point(|&i| c.entries[i as usize].word.as_str() < prefix);
                for &i in idx[start..].iter().take(MAX_SCAN) {
                    let e = &c.entries[i as usize];
                    if !e.word.starts_with(prefix) {
                        break;
                    }
                    collect_word(&mut best, prefix, &e.word, e.freq);
                }
            }
            (WordIndex::Mutable(idx), Storage::Mutable(_)) => {
                let start = idx.partition_point(|(w, _)| w.as_ref() < prefix);
                for (w, freq) in idx[start..].iter().take(MAX_SCAN) {
                    if !w.starts_with(prefix) {
                        break;
                    }
                    collect_word(&mut best, prefix, w.as_ref(), *freq);
                }
            }
            _ => {}
        }
        let mut out: Vec<(String, u32)> = best
            .into_iter()
            .map(|(s, f)| (s.to_string(), f))
            .collect();
        out.sort_unstable_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        out.truncate(limit);
        out
    }

    fn latin_index(&self) -> &HashMap<u8, Vec<Box<str>>> {
        self.latin_tokens.get_or_init(|| {
            let mut buckets: HashMap<u8, Vec<Box<str>>> = HashMap::new();
            self.for_each_kv(|key, _| {
                if key.len() < 2
                    || key.contains('\'')
                    || !key.bytes().all(|b| b.is_ascii_alphanumeric())
                    || liana_core::syllables::is_syllable(key)
                {
                    return;
                }
                buckets
                    .entry(key.as_bytes()[0])
                    .or_default()
                    .push(Box::<str>::from(key));
            });
            for list in buckets.values_mut() {
                list.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
            }
            buckets
        })
    }

    /// 在归一化字符序列 `chars` 中，为每个起点列出所有匹配的词典拉丁/混合词长度（长词在前）。
    /// 词典无拉丁词时返回空 `Vec`，切分器零额外开销。
    pub fn match_latin_positions(&self, chars: &[char]) -> Vec<Vec<usize>> {
        let buckets = self.latin_index();
        if buckets.is_empty() || chars.is_empty() {
            return Vec::new();
        }
        let bytes: Vec<u8> = chars
            .iter()
            .map(|&c| if c.is_ascii() { c as u8 } else { 0 })
            .collect();
        let n = bytes.len();
        let mut out: Vec<Vec<usize>> = vec![Vec::new(); n];
        for i in 0..n {
            let Some(tokens) = buckets.get(&bytes[i]) else {
                continue;
            };
            for tok in tokens {
                let tb = tok.as_bytes();
                if i + tb.len() <= n && &bytes[i..i + tb.len()] == tb {
                    out[i].push(tb.len());
                }
            }
        }
        out
    }

    /// 字 → 拼音音节（无分隔符的小写字母串，如 `zhang`），取词典里词频最高的读音。
    /// 喂食层用它给营养词派生按键串；缺字返回 None。首次调用时构建，之后只读。
    pub fn char_pinyin(&self) -> &HashMap<char, Box<str>> {
        self.char_pinyin.get_or_init(|| {
            let mut best: HashMap<char, (u32, &str)> = HashMap::new();
            self.for_each_kv(|key, entries| {
                // 单音节键才可能是单字条目（多字词的键含分隔符）
                if key.contains('\'') {
                    return;
                }
                for e in entries {
                    let mut cs = e.word.chars();
                    let (Some(ch), None) = (cs.next(), cs.next()) else {
                        continue;
                    };
                    match best.get(&ch) {
                        Some(&(freq, _)) if freq >= e.freq => continue,
                        _ => {
                            best.insert(ch, (e.freq, key));
                        }
                    }
                }
            });
            best.into_iter()
                .map(|(ch, (_, key))| (ch, Box::<str>::from(key)))
                .collect()
        })
    }

    /// 给一批没有拼音的词自动注音，返回词库 key（`yin'hang`）；有字不在词库里时为 None。
    ///
    /// 先按词库里已有的词切分（「招商银行」→ 招商 + 银行，多音字跟着词走），
    /// 切不出来的部分逐字取最高频读音；切分取段数最少的方案。
    pub fn annotate(&self, words: &[&str]) -> Vec<Option<String>> {
        // 词 → 最高词频的读音（只借用词库里的字符串，不复制）
        let mut readings: HashMap<&str, (&str, u32)> = HashMap::with_capacity(self.entries);
        self.for_each_kv(|key, list| {
            for e in list {
                let slot = readings.entry(e.word.as_str()).or_insert((key, 0));
                if e.freq > slot.1 {
                    *slot = (key, e.freq);
                }
            }
        });
        const MAX_PIECE: usize = 8;
        words
            .iter()
            .map(|word| {
                let chars: Vec<(usize, char)> = word.char_indices().collect();
                let n = chars.len();
                if n == 0 {
                    return None;
                }
                let byte_at = |i: usize| if i == n { word.len() } else { chars[i].0 };
                // best[i] = 前 i 个字的 (段数, 读音列表)
                let mut best: Vec<Option<(usize, Vec<&str>)>> = vec![None; n + 1];
                best[0] = Some((0, Vec::new()));
                for end in 1..=n {
                    for start in end.saturating_sub(MAX_PIECE)..end {
                        let Some((segs, keys)) = &best[start] else {
                            continue;
                        };
                        let piece = &word[byte_at(start)..byte_at(end)];
                        let Some(&(key, _)) = readings.get(piece) else {
                            continue;
                        };
                        if best[end].as_ref().is_none_or(|(s, _)| segs + 1 < *s) {
                            let mut next = keys.clone();
                            next.push(key);
                            best[end] = Some((segs + 1, next));
                        }
                    }
                }
                best[n].take().map(|(_, keys)| keys.join("'"))
            })
            .collect()
    }

    fn prefix_index(&self) -> &SortedIndex {
        self.prefix.get_or_init(|| match &self.storage {
            Storage::Compact(c) => {
                let mut idx: Vec<u32> = (0..c.slots.len() as u32).collect();
                idx.sort_unstable_by(|&a, &b| {
                    cmp_without_apos(c.key_of(&c.slots[a as usize]), c.key_of(&c.slots[b as usize]))
                });
                SortedIndex::Compact(idx)
            }
            Storage::Mutable(map) => {
                let mut idx: Vec<(Box<str>, Box<str>)> = map
                    .keys()
                    .map(|key| {
                        let letters: String = key.chars().filter(|c| *c != '\'').collect();
                        (letters.into_boxed_str(), key.clone().into_boxed_str())
                    })
                    .collect();
                idx.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
                SortedIndex::Mutable(idx)
            }
        })
    }

    /// 前缀查询：返回字母串以 `letters` 开头的 key（每个 key 取词频最高的一条）。
    ///
    /// `max_per_key` 控制同一 key 下取多少条词条（如 `shi` 下的 是/时/事）。
    pub fn lookup_prefix(&self, letters: &str, per_key: usize, limit: usize) -> Vec<PrefixHit<'_>> {
        if letters.is_empty() || limit == 0 {
            return Vec::new();
        }
        let per_key = per_key.max(1);
        let mut out = Vec::new();
        match (self.prefix_index(), &self.storage) {
            (SortedIndex::Compact(idx), Storage::Compact(c)) => {
                let start = idx.partition_point(|&i| {
                    cmp_without_apos_str(c.key_of(&c.slots[i as usize]), letters).is_lt()
                });
                for &i in &idx[start..] {
                    let slot = &c.slots[i as usize];
                    let key = c.key_of(slot);
                    if !starts_with_without_apos(key, letters) {
                        break;
                    }
                    for entry in c.entries_of(slot).iter().take(per_key) {
                        out.push(PrefixHit { key, entry });
                        if out.len() >= limit {
                            return out;
                        }
                    }
                }
            }
            (SortedIndex::Mutable(idx), Storage::Mutable(map)) => {
                let start = idx.partition_point(|(l, _)| l.as_ref() < letters);
                for (l, key) in &idx[start..] {
                    if !l.starts_with(letters) {
                        break;
                    }
                    if let Some(entries) = map.get(key.as_ref()) {
                        for entry in entries.iter().take(per_key) {
                            out.push(PrefixHit {
                                key: key.as_ref(),
                                entry,
                            });
                            if out.len() >= limit {
                                return out;
                            }
                        }
                    }
                }
            }
            _ => {}
        }
        out
    }

    fn initials_index(&self) -> &SortedIndex {
        self.initials.get_or_init(|| match &self.storage {
            Storage::Compact(c) => {
                let mut idx: Vec<u32> = (0..c.slots.len() as u32).collect();
                idx.sort_unstable_by(|&a, &b| {
                    cmp_initials(c.key_of(&c.slots[a as usize]), c.key_of(&c.slots[b as usize]))
                });
                SortedIndex::Compact(idx)
            }
            Storage::Mutable(map) => {
                let mut idx: Vec<(Box<str>, Box<str>)> = map
                    .keys()
                    .map(|key| {
                        (
                            initials_of(key).into_boxed_str(),
                            key.clone().into_boxed_str(),
                        )
                    })
                    .collect();
                idx.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
                SortedIndex::Mutable(idx)
            }
        })
    }

    /// 简拼查询：返回首字母串以 `initials` 开头的 key（`nh` → 你好）。
    pub fn lookup_initials(
        &self,
        initials: &str,
        per_key: usize,
        limit: usize,
    ) -> Vec<PrefixHit<'_>> {
        if initials.is_empty() || limit == 0 {
            return Vec::new();
        }
        let per_key = per_key.max(1);
        let mut out = Vec::new();
        match (self.initials_index(), &self.storage) {
            (SortedIndex::Compact(idx), Storage::Compact(c)) => {
                let start = idx.partition_point(|&i| {
                    cmp_initials_str(c.key_of(&c.slots[i as usize]), initials).is_lt()
                });
                for &i in &idx[start..] {
                    let slot = &c.slots[i as usize];
                    let key = c.key_of(slot);
                    if !starts_with_initials(key, initials) {
                        break;
                    }
                    for entry in c.entries_of(slot).iter().take(per_key) {
                        out.push(PrefixHit { key, entry });
                        if out.len() >= limit {
                            return out;
                        }
                    }
                }
            }
            (SortedIndex::Mutable(idx), Storage::Mutable(map)) => {
                let start = idx.partition_point(|(l, _)| l.as_ref() < initials);
                for (l, key) in &idx[start..] {
                    if !l.starts_with(initials) {
                        break;
                    }
                    if let Some(entries) = map.get(key.as_ref()) {
                        for entry in entries.iter().take(per_key) {
                            out.push(PrefixHit {
                                key: key.as_ref(),
                                entry,
                            });
                            if out.len() >= limit {
                                return out;
                            }
                        }
                    }
                }
            }
            _ => {}
        }
        out
    }

    /// 混拼查询：输入按「整音节 或 首字母」任意混打也能整词命中。
    ///
    /// 例：`nhao`→`ni'hao`（n 为 ni 的首字母，hao 为整音节）、`nh`→`ni'hao`。
    /// 只扫描首字母相同的 key，避免全表遍历；返回词频最高的至多 `limit` 条。
    pub fn lookup_mixed(&self, query: &str, limit: usize) -> Vec<PrefixHit<'_>> {
        if query.len() < 2 || limit == 0 {
            return Vec::new();
        }
        let first = &query[..1];
        let mut out: Vec<PrefixHit<'_>> = Vec::new();
        let cap = limit * 4;
        match (self.prefix_index(), &self.storage) {
            (SortedIndex::Compact(idx), Storage::Compact(c)) => {
                let start = idx.partition_point(|&i| {
                    cmp_without_apos_str(c.key_of(&c.slots[i as usize]), first).is_lt()
                });
                for &i in &idx[start..] {
                    let slot = &c.slots[i as usize];
                    let key = c.key_of(slot);
                    if !starts_with_without_apos(key, first) {
                        break;
                    }
                    if !abbrev_match(query, key) {
                        continue;
                    }
                    if let Some(entry) = c.entries_of(slot).first() {
                        out.push(PrefixHit { key, entry });
                        if out.len() >= cap {
                            out.sort_by_key(|h| std::cmp::Reverse(h.entry.freq));
                            out.truncate(limit);
                        }
                    }
                }
            }
            (SortedIndex::Mutable(idx), Storage::Mutable(map)) => {
                let start = idx.partition_point(|(l, _)| l.as_ref() < first);
                for (l, key) in &idx[start..] {
                    if !l.starts_with(first) {
                        break;
                    }
                    if !abbrev_match(query, key) {
                        continue;
                    }
                    if let Some(entry) = map.get(key.as_ref()).and_then(|v| v.first()) {
                        out.push(PrefixHit {
                            key: key.as_ref(),
                            entry,
                        });
                        if out.len() >= cap {
                            out.sort_by_key(|h| std::cmp::Reverse(h.entry.freq));
                            out.truncate(limit);
                        }
                    }
                }
            }
            _ => {}
        }
        out.sort_by_key(|h| std::cmp::Reverse(h.entry.freq));
        out.truncate(limit);
        out
    }

    pub fn contains_key(&self, key: &str) -> bool {
        match &self.storage {
            Storage::Mutable(map) => map.contains_key(key),
            Storage::Compact(c) => c.contains_key(key),
        }
    }

    pub fn key_count(&self) -> usize {
        match &self.storage {
            Storage::Mutable(map) => map.len(),
            Storage::Compact(c) => c.slots.len(),
        }
    }

    pub fn entry_count(&self) -> usize {
        self.entries
    }

    pub fn is_empty(&self) -> bool {
        self.entries == 0
    }

    /// 合并另一个词典（同 key 同词取较大词频）。
    pub fn merge(&mut self, other: &Dictionary) {
        if other.is_empty() {
            return;
        }
        other.for_each_kv(|key, list| {
            for e in list {
                self.insert(key, &e.word, e.freq);
            }
        });
    }

    /// 只保留词频最高的至多 `max_entries` 条；单音节条目（生僻字输入）始终保留。
    ///
    /// 返回 `(保留单音节数, 保留多音节数)`。
    pub fn prune(&mut self, max_entries: usize) -> (usize, usize) {
        if self.entries <= max_entries {
            return (0, 0);
        }
        self.ensure_mutable();
        let Storage::Mutable(map) = &self.storage else {
            unreachable!();
        };
        let mut singles: Vec<(&String, usize)> = Vec::new();
        let mut multis: Vec<(&String, usize, u32)> = Vec::new();
        for (key, list) in map {
            for (i, _) in list.iter().enumerate() {
                if list[i].syls <= 1 {
                    singles.push((key, i));
                } else {
                    multis.push((key, i, list[i].freq));
                }
            }
        }
        let keep_multi = max_entries.saturating_sub(singles.len());
        multis.sort_by_key(|x| std::cmp::Reverse(x.2));
        multis.truncate(keep_multi);

        let mut kept: std::collections::HashSet<(&str, usize)> =
            std::collections::HashSet::with_capacity(singles.len() + multis.len());
        for (k, i) in &singles {
            kept.insert((k.as_str(), *i));
        }
        for (k, i, _) in &multis {
            kept.insert((k.as_str(), *i));
        }

        let mut new_map: HashMap<String, Vec<Entry>> = HashMap::with_capacity(kept.len() / 2 + 1);
        let mut new_entries = 0usize;
        let mut kept_singles = 0usize;
        let mut kept_multi = 0usize;
        for (key, list) in map {
            let mut filtered = Vec::new();
            for (i, e) in list.iter().enumerate() {
                if kept.contains(&(key.as_str(), i)) {
                    filtered.push(e.clone());
                }
            }
            if !filtered.is_empty() {
                new_entries += filtered.len();
                kept_singles += filtered.iter().filter(|e| e.syls <= 1).count();
                kept_multi += filtered.iter().filter(|e| e.syls > 1).count();
                new_map.insert(key.clone(), filtered);
            }
        }
        self.storage = Storage::Mutable(new_map);
        self.entries = new_entries;
        self.invalidate_indexes();
        (kept_singles, kept_multi)
    }

    /// 导出为 TSV（`词\t拼音\t词频`），按 key 排序，便于入库与 diff。
    pub fn to_tsv(&self) -> String {
        let mut out = String::with_capacity(self.entries * 32);
        match &self.storage {
            Storage::Compact(c) => {
                for slot in &c.slots {
                    let pinyin = c.key_of(slot).replace('\'', " ");
                    for e in c.entries_of(slot) {
                        out.push_str(&e.word);
                        out.push('\t');
                        out.push_str(&pinyin);
                        out.push('\t');
                        out.push_str(&e.freq.to_string());
                        out.push('\n');
                    }
                }
            }
            Storage::Mutable(map) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                for key in keys {
                    let pinyin = key.replace('\'', " ");
                    for e in &map[key] {
                        out.push_str(&e.word);
                        out.push('\t');
                        out.push_str(&pinyin);
                        out.push('\t');
                        out.push_str(&e.freq.to_string());
                        out.push('\n');
                    }
                }
            }
        }
        out
    }

    /// 确定性序列化（key 排序后写入），便于校验与 diff。
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(64 + self.entries * 12);
        out.extend_from_slice(&binary::MAGIC);
        binary::write_varint(&mut out, self.entries as u64);
        match &self.storage {
            Storage::Compact(c) => {
                for slot in &c.slots {
                    let key = c.key_of(slot);
                    for e in c.entries_of(slot) {
                        binary::write_str(&mut out, key);
                        binary::write_str(&mut out, &e.word);
                        binary::write_varint(&mut out, u64::from(e.freq));
                    }
                }
            }
            Storage::Mutable(map) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                for key in keys {
                    for e in &map[key] {
                        binary::write_str(&mut out, key);
                        binary::write_str(&mut out, &e.word);
                        binary::write_varint(&mut out, u64::from(e.freq));
                    }
                }
            }
        }
        out
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, DictError> {
        if bytes.len() < 4 || bytes[..4] != binary::MAGIC {
            return Err(DictError::BadMagic);
        }
        let mut pos = 4;
        let count = binary::read_varint(bytes, &mut pos)? as usize;
        if count == 0 {
            return Ok(Dictionary::new());
        }
        // to_bytes() 按 key 严格升序写出：流式直装进 CompactStore，零临时 HashMap 峰值。
        let mut key_pool = String::with_capacity(bytes.len() / 2);
        let mut slots: Vec<KeySlot> = Vec::with_capacity(count / 2 + 16);
        let mut entries: Vec<Entry> = Vec::with_capacity(count);
        let mut sorted = true;
        let mut cur_key_off = 0usize;
        let mut cur_key_len = 0usize;
        let mut cur_entry_off = 0usize;
        let mut cur_letters = 0u16;
        let mut cur_syls = 0u16;

        let finalize_slot = |slots: &mut Vec<KeySlot>,
                             entries: &mut Vec<Entry>,
                             key_off: usize,
                             key_len: usize,
                             entry_off: usize|
         -> bool {
            let entry_len = entries.len() - entry_off;
            if entry_len == 0 {
                return true;
            }
            if key_off > u32::MAX as usize
                || key_len > u16::MAX as usize
                || entry_off > u32::MAX as usize
                || entry_len > u16::MAX as usize
            {
                return false;
            }
            let slice = &mut entries[entry_off..];
            if slice.len() > 1
                && slice.windows(2).any(|w| {
                    w[0].freq < w[1].freq || (w[0].freq == w[1].freq && w[0].word > w[1].word)
                })
            {
                slice.sort_by(|a, b| b.freq.cmp(&a.freq).then_with(|| a.word.cmp(&b.word)));
            }
            slots.push(KeySlot {
                key_off: key_off as u32,
                key_len: key_len as u16,
                entry_len: entry_len as u16,
                entry_off: entry_off as u32,
            });
            true
        };

        for _ in 0..count {
            let key = binary::read_str_slice(bytes, &mut pos)?;
            let word = binary::read_str_slice(bytes, &mut pos)?;
            let freq = (binary::read_varint(bytes, &mut pos)? as u32).max(1);
            if key.is_empty() || word.is_empty() {
                continue;
            }
            if cur_key_len == 0 {
                cur_key_off = key_pool.len();
                cur_key_len = key.len();
                key_pool.push_str(key);
                cur_entry_off = entries.len();
                cur_letters = key.bytes().filter(u8::is_ascii_alphanumeric).count() as u16;
                cur_syls = key.split('\'').count() as u16;
            } else {
                let prev_key = &key_pool[cur_key_off..cur_key_off + cur_key_len];
                match key.cmp(prev_key) {
                    std::cmp::Ordering::Equal => {}
                    std::cmp::Ordering::Greater => {
                        if !finalize_slot(&mut slots, &mut entries, cur_key_off, cur_key_len, cur_entry_off) {
                            sorted = false;
                            break;
                        }
                        cur_key_off = key_pool.len();
                        cur_key_len = key.len();
                        key_pool.push_str(key);
                        cur_entry_off = entries.len();
                        cur_letters = key.bytes().filter(u8::is_ascii_alphanumeric).count() as u16;
                        cur_syls = key.split('\'').count() as u16;
                    }
                    std::cmp::Ordering::Less => {
                        sorted = false;
                        break;
                    }
                }
            }
            let slice = &mut entries[cur_entry_off..];
            if let Some(e) = slice.iter_mut().find(|e| e.word == word) {
                if freq > e.freq {
                    e.freq = freq;
                }
            } else {
                entries.push(Entry {
                    word: word.to_string(),
                    freq,
                    letters: cur_letters,
                    syls: cur_syls,
                });
            }
        }

        if sorted
            && finalize_slot(&mut slots, &mut entries, cur_key_off, cur_key_len, cur_entry_off)
        {
            key_pool.shrink_to_fit();
            slots.shrink_to_fit();
            entries.shrink_to_fit();
            let total_entries = entries.len();
            return Ok(Dictionary {
                storage: Storage::Compact(CompactStore {
                    key_pool,
                    slots,
                    entries,
                }),
                entries: total_entries,
                ..Dictionary::default()
            });
        }

        // 兜底：输入文件 key 未排序或超限，走通用插入后压紧。
        drop(key_pool);
        drop(slots);
        drop(entries);
        let mut pos = 4;
        let count = binary::read_varint(bytes, &mut pos)? as usize;
        let mut dict = Dictionary::new();
        for _ in 0..count {
            let key = binary::read_str_slice(bytes, &mut pos)?;
            let word = binary::read_str_slice(bytes, &mut pos)?;
            let freq = binary::read_varint(bytes, &mut pos)? as u32;
            dict.insert(key, word, freq);
        }
        dict.compact();
        Ok(dict)
    }

    /// 内置基础词典（约 200 条），保证首次可用与测试确定性。
    /// 正式词库用 `xtask dict import-rime` 从 Rime 词库生成。
    pub fn embedded() -> Self {
        let mut d = import::parse_tsv(include_str!("../data/base.tsv")).0;
        d.compact();
        d
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn demo() -> Dictionary {
        let mut d = Dictionary::new();
        d.insert("ni'hao", "你好", 100);
        d.insert("ni'hao", "泥号", 1);
        d.insert("ni", "你", 500);
        d
    }

    #[test]
    fn lookup_order_and_dedupe() {
        let d = demo();
        let l = d.lookup("ni'hao");
        assert_eq!(l.len(), 2);
        assert_eq!(l[0].word, "你好");
        assert_eq!(l[0].letters, 5);
        assert_eq!(l[0].syls, 2);
        assert_eq!(l[1].word, "泥号");
        assert!(d.lookup("nothing").is_empty());
    }

    #[test]
    fn duplicate_word_keeps_max_freq() {
        let mut d = Dictionary::new();
        d.insert("ni", "你", 1);
        d.insert("ni", "你", 9);
        assert_eq!(d.entry_count(), 1);
        assert_eq!(d.lookup("ni")[0].freq, 9);
    }

    #[test]
    fn binary_roundtrip_is_deterministic() {
        let d = demo();
        let b1 = d.to_bytes();
        let b2 = d.to_bytes();
        assert_eq!(b1, b2);
        let r = Dictionary::from_bytes(&b1).unwrap();
        assert_eq!(r.entry_count(), d.entry_count());
        assert_eq!(r.to_bytes(), b1);
        assert_eq!(r.lookup("ni'hao")[0].word, "你好");
    }

    #[test]
    fn binary_rejects_garbage() {
        assert_eq!(
            Dictionary::from_bytes(b"NOPE").unwrap_err(),
            DictError::BadMagic
        );
        assert_eq!(
            Dictionary::from_bytes(b"IFD1").unwrap_err(),
            DictError::Truncated
        );
    }

    #[test]
    fn merge_keeps_max() {
        let mut a = Dictionary::new();
        a.insert("ni", "你", 5);
        let mut b = Dictionary::new();
        b.insert("ni", "你", 7);
        b.insert("ni", "尼", 3);
        a.merge(&b);
        assert_eq!(a.entry_count(), 2);
        assert_eq!(a.lookup("ni")[0].freq, 7);
    }

    #[test]
    fn prune_keeps_singles_and_top_words() {
        let mut d = Dictionary::new();
        d.insert("ni", "你", 10);
        d.insert("ni'hao", "你好", 100);
        d.insert("ni'hao", "泥号", 1);
        d.insert("wo", "我", 50);
        d.insert("bei'jing", "北京", 90);
        let (singles, multi) = d.prune(3);
        assert_eq!(singles, 2, "单音节始终保留");
        assert_eq!(multi, 1, "多音节按词频取前 1");
        assert_eq!(d.entry_count(), 3);
        assert!(!d.lookup("ni'hao").is_empty());
        assert!(d.lookup("bei'jing").is_empty(), "词频较低的多音节被剪掉");

        let tsv = d.to_tsv();
        assert!(tsv.contains("你\tni\t10"), "{tsv}");
        assert!(tsv.contains("你好\tni hao\t100"), "{tsv}");
    }

    #[test]
    fn prefix_lookup_returns_extensions() {
        let mut d = Dictionary::new();
        d.insert("ni", "你", 500);
        d.insert("ni'hao", "你好", 100);
        d.insert("ni'hai", "你孩", 10);
        d.insert("shi", "是", 900);
        d.insert("ni'hao", "泥号", 1);

        let hits = d.lookup_prefix("nih", 1, 100);
        let words: Vec<&str> = hits.iter().map(|h| h.entry.word.as_str()).collect();
        assert!(words.contains(&"你好"), "{words:?}");
        assert!(words.contains(&"你孩"), "{words:?}");
        assert!(!words.contains(&"你"), "「你」不是 nih 的扩展: {words:?}");

        let multi = d.lookup_prefix("ni", 2, 100);
        let ni_words: Vec<&str> = multi
            .iter()
            .filter(|h| h.key == "ni")
            .map(|h| h.entry.word.as_str())
            .collect();
        assert_eq!(ni_words.first().copied(), Some("你"));
        assert!(!multi.iter().any(|h| h.key == "shi"));

        assert!(d.lookup_prefix("zzz", 1, 100).is_empty());
    }

    #[test]
    fn initials_and_mixed_lookup() {
        let mut d = Dictionary::new();
        d.insert("ni'hao", "你好", 100);
        d.insert("ni'hao'ma", "你好吗", 50);
        d.insert("nan'hai", "男孩", 40);
        d.insert("bei'jing", "北京", 90);

        let hits = d.lookup_initials("nh", 1, 100);
        let words: Vec<&str> = hits.iter().map(|h| h.entry.word.as_str()).collect();
        assert!(words.contains(&"你好"), "{words:?}");
        assert!(words.contains(&"你好吗"), "{words:?}");
        assert!(words.contains(&"男孩"), "{words:?}");

        let mixed = d.lookup_mixed("nhao", 100);
        let words: Vec<&str> = mixed.iter().map(|h| h.entry.word.as_str()).collect();
        assert!(words.contains(&"你好"), "{words:?}");
        assert!(!words.contains(&"北京"), "{words:?}");

        // 混拼要求整词命中：`nh` 不会命中「你好吗」（还有未匹配的音节）
        assert!(
            !d.lookup_mixed("nh", 100)
                .iter()
                .any(|h| h.entry.word == "你好吗")
        );

        // 全首字母也能作为混拼整词命中，且不跨首字母扫描
        let bj = d.lookup_mixed("bj", 100);
        assert!(bj.iter().any(|h| h.entry.word == "北京"), "bj 应命中北京");
        assert!(!bj.iter().any(|h| h.entry.word == "你好"));
    }

    #[test]
    fn embedded_dict_is_clean_and_useful() {
        let (d, report) = import::parse_tsv(include_str!("../data/base.tsv"));
        assert_eq!(report.skipped, 0, "内置词典有非法行: {:?}", report.errors);
        assert!(report.imported > 150);
        assert_eq!(d.lookup("ni'hao")[0].word, "你好");
        assert!(!d.lookup("wo'men").is_empty());
    }
}
