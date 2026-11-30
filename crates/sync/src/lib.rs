//! 同步合并内核（无网络）。
//!
//! 设计目标：**乱序、重复、断连**都安全。所有合并规则满足交换律、结合律、幂等，
//! 因此设备之间可以任意顺序交换 op-log，最终一致。
//!
//! - 词频增量：按副本保存的 LWW 计数器（G-Counter 的 LWW 变体），合并取各副本最大值再求和。
//! - 设置/剪切板：LWW 寄存器，用 [`Hlc`] 定序，平局比 device id。
//! - 词库新增：LWW per (key, word)，取较新 Hlc。
//!
//! 传输层（QUIC + TLS 1.3 + mDNS）与配对流程见 `docs/sync-protocol.md`（M1）。

use std::collections::HashMap;

/// 混合逻辑时钟：不依赖可信时钟也能定序。
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
pub struct Hlc {
    pub wall_ms: u64,
    pub counter: u32,
    pub device: String,
}

impl Hlc {
    pub fn new(wall_ms: u64, device: impl Into<String>) -> Self {
        Self {
            wall_ms,
            counter: 0,
            device: device.into(),
        }
    }

    /// 本地事件：确保严格递增。
    pub fn tick(&self, now_ms: u64) -> Self {
        if now_ms > self.wall_ms {
            Self::new(now_ms, self.device.clone())
        } else {
            Self {
                wall_ms: self.wall_ms,
                counter: self.counter + 1,
                device: self.device.clone(),
            }
        }
    }

    /// 收到远端事件后的本地时钟推进。
    pub fn merge(&self, remote: &Hlc, now_ms: u64) -> Self {
        if remote.wall_ms > self.wall_ms {
            Self {
                wall_ms: remote.wall_ms,
                counter: remote.counter + 1,
                device: self.device.clone(),
            }
        } else if remote.wall_ms == self.wall_ms {
            Self {
                wall_ms: self.wall_ms,
                counter: self.counter.max(remote.counter) + 1,
                device: self.device.clone(),
            }
        } else {
            self.tick(now_ms)
        }
    }
}

impl Ord for Hlc {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.wall_ms
            .cmp(&other.wall_ms)
            .then_with(|| self.counter.cmp(&other.counter))
            .then_with(|| self.device.cmp(&other.device))
    }
}

impl PartialOrd for Hlc {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

/// 同步操作。
#[derive(Clone, PartialEq, Debug)]
pub enum Op {
    /// 用户词频增量（按副本记录，重复投递无副作用）
    WordFreq {
        key: String,
        word: String,
        delta: i64,
        at: Hlc,
    },
    /// 词库新增
    WordBookAdd {
        key: String,
        word: String,
        freq: u32,
        at: Hlc,
    },
    /// 设置项（LWW）
    Setting { key: String, value: String, at: Hlc },
    /// 剪切板条目（LWW + 墓碑）
    Clipboard {
        id: String,
        text: String,
        deleted: bool,
        at: Hlc,
    },
}

impl Op {
    pub fn at(&self) -> &Hlc {
        match self {
            Op::WordFreq { at, .. }
            | Op::WordBookAdd { at, .. }
            | Op::Setting { at, .. }
            | Op::Clipboard { at, .. } => at,
        }
    }
}

/// 合并后的状态。
#[derive(Default, Debug, Clone, PartialEq)]
pub struct Store {
    /// (key, word) → 副本 → (Hlc, delta)
    freq: HashMap<(String, String), HashMap<String, (Hlc, i64)>>,
    book: HashMap<(String, String), (Hlc, u32)>,
    settings: HashMap<String, (Hlc, String)>,
    clipboard: HashMap<String, (Hlc, String, bool)>,
}

impl Store {
    pub fn new() -> Self {
        Self::default()
    }

    /// 应用一条 op（幂等；重复投递结果不变）。
    pub fn apply(&mut self, op: &Op) {
        match op {
            Op::WordFreq {
                key,
                word,
                delta,
                at,
            } => {
                let slot = self
                    .freq
                    .entry((key.clone(), word.clone()))
                    .or_default()
                    .entry(at.device.clone())
                    .or_insert_with(|| (at.clone(), *delta));
                if at > &slot.0 {
                    *slot = (at.clone(), *delta);
                }
            }
            Op::WordBookAdd {
                key,
                word,
                freq,
                at,
            } => {
                let slot = self
                    .book
                    .entry((key.clone(), word.clone()))
                    .or_insert_with(|| (at.clone(), *freq));
                if at > &slot.0 {
                    *slot = (at.clone(), *freq);
                } else if at == &slot.0 && *freq > slot.1 {
                    slot.1 = *freq;
                }
            }
            Op::Setting { key, value, at } => {
                let slot = self
                    .settings
                    .entry(key.clone())
                    .or_insert_with(|| (at.clone(), value.clone()));
                if at > &slot.0 {
                    *slot = (at.clone(), value.clone());
                }
            }
            Op::Clipboard {
                id,
                text,
                deleted,
                at,
            } => {
                let slot = self
                    .clipboard
                    .entry(id.clone())
                    .or_insert_with(|| (at.clone(), text.clone(), *deleted));
                if at > &slot.0 {
                    *slot = (at.clone(), text.clone(), *deleted);
                }
            }
        }
    }

    /// 合并另一份状态（各字段按各自规则取并）。
    pub fn merge(&mut self, other: &Store) {
        for (k, replicas) in &other.freq {
            let slot = self.freq.entry(k.clone()).or_default();
            for (device, (at, delta)) in replicas {
                let e = slot
                    .entry(device.clone())
                    .or_insert_with(|| (at.clone(), *delta));
                if at > &e.0 {
                    *e = (at.clone(), *delta);
                }
            }
        }
        for (k, (at, freq)) in &other.book {
            let e = self
                .book
                .entry(k.clone())
                .or_insert_with(|| (at.clone(), *freq));
            if at > &e.0 || (at == &e.0 && *freq > e.1) {
                *e = (at.clone(), *freq);
            }
        }
        for (k, (at, v)) in &other.settings {
            let e = self
                .settings
                .entry(k.clone())
                .or_insert_with(|| (at.clone(), v.clone()));
            if at > &e.0 {
                *e = (at.clone(), v.clone());
            }
        }
        for (k, (at, text, deleted)) in &other.clipboard {
            let e = self
                .clipboard
                .entry(k.clone())
                .or_insert_with(|| (at.clone(), text.clone(), *deleted));
            if at > &e.0 {
                *e = (at.clone(), text.clone(), *deleted);
            }
        }
    }

    /// 合并后的词频：各副本增量求和。
    pub fn word_freq(&self, key: &str, word: &str) -> i64 {
        self.freq
            .get(&(key.to_string(), word.to_string()))
            .map(|m| m.values().map(|(_, d)| *d).sum())
            .unwrap_or(0)
    }

    pub fn word_book(&self, key: &str, word: &str) -> Option<u32> {
        self.book
            .get(&(key.to_string(), word.to_string()))
            .map(|(_, f)| *f)
    }

    pub fn setting(&self, key: &str) -> Option<&str> {
        self.settings.get(key).map(|(_, v)| v.as_str())
    }

    /// 剪切板（不含墓碑），按 Hlc 新→旧。
    pub fn clipboard(&self) -> Vec<(&str, &str)> {
        let mut items: Vec<(&Hlc, &str, &str, bool)> = self
            .clipboard
            .iter()
            .map(|(id, (at, text, deleted))| (at, id.as_str(), text.as_str(), *deleted))
            .collect();
        items.sort_by(|a, b| b.0.cmp(a.0));
        items
            .into_iter()
            .filter(|(_, _, _, deleted)| !*deleted)
            .map(|(_, id, text, _)| (id, text))
            .collect()
    }

    pub fn clipboard_len(&self) -> usize {
        self.clipboard().len()
    }

    /// 展开为 op 集（作为对外同步的增量载荷；合并规则幂等，重复投递安全）。
    pub fn ops(&self) -> Vec<Op> {
        let mut ops = Vec::new();
        for ((key, word), replicas) in &self.freq {
            for (at, delta) in replicas.values() {
                ops.push(Op::WordFreq {
                    key: key.clone(),
                    word: word.clone(),
                    delta: *delta,
                    at: at.clone(),
                });
            }
        }
        for ((key, word), (at, freq)) in &self.book {
            ops.push(Op::WordBookAdd {
                key: key.clone(),
                word: word.clone(),
                freq: *freq,
                at: at.clone(),
            });
        }
        for (key, (at, value)) in &self.settings {
            ops.push(Op::Setting {
                key: key.clone(),
                value: value.clone(),
                at: at.clone(),
            });
        }
        for (id, (at, text, deleted)) in &self.clipboard {
            ops.push(Op::Clipboard {
                id: id.clone(),
                text: text.clone(),
                deleted: *deleted,
                at: at.clone(),
            });
        }
        ops
    }

    /// 合并后的用户词频导出：`word\tfreq` 行（可直接喂 `liana_user_import`）。
    pub fn wordfreq_tsv(&self) -> String {
        let mut freqs: HashMap<&String, i64> = HashMap::new();
        for ((_, word), replicas) in &self.freq {
            for (_, delta) in replicas.values() {
                *freqs.entry(word).or_insert(0) += delta;
            }
        }
        let mut lines: Vec<String> = freqs
            .into_iter()
            .filter(|(_, freq)| *freq > 0)
            .map(|(word, freq)| format!("{word}\t{freq}"))
            .collect();
        lines.sort();
        lines.join("\n")
    }

    /// 合并后的全部设置项（按键排序，供序列化成配置快照）。
    pub fn settings(&self) -> Vec<(&str, &str)> {
        let mut out: Vec<(&str, &str)> = self
            .settings
            .iter()
            .map(|(k, (_, v))| (k.as_str(), v.as_str()))
            .collect();
        out.sort_by(|a, b| a.0.cmp(b.0));
        out
    }
}

/// —— 线格式（PetLink kind 3 帧）：TSV 行，字段内转义 \t \n \r \\ ——
///
/// 行前缀：WF 词频增量 / WB 词库新增 / ST 设置 / CB 剪贴板；
/// Hlc 展开为 ms、counter、device 三个字段。解析严格：坏行报错不静默跳过，
/// 两端同发同版，不牺牲前向兼容换取静默丢数据。

pub fn escape_field(field: &str) -> String {
    let mut out = String::with_capacity(field.len());
    for c in field.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '\t' => out.push_str("\\t"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            _ => out.push(c),
        }
    }
    out
}

pub fn unescape_field(field: &str) -> String {
    let mut out = String::with_capacity(field.len());
    let mut chars = field.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('t') => out.push('\t'),
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('\\') => out.push('\\'),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

fn hlc_to_fields(at: &Hlc) -> String {
    format!(
        "{}\t{}\t{}",
        escape_field(&at.wall_ms.to_string()),
        at.counter,
        escape_field(&at.device)
    )
}

/// op 集 → 线文本（带版本头注释行）。
pub fn ops_to_wire(ops: &[Op]) -> String {
    let mut out = String::from("# liana-sync-ops v1\n");
    for op in ops {
        match op {
            Op::WordFreq {
                key,
                word,
                delta,
                at,
            } => out.push_str(&format!(
                "WF\t{}\t{}\t{}\t{}\n",
                escape_field(key),
                escape_field(word),
                delta,
                hlc_to_fields(at)
            )),
            Op::WordBookAdd {
                key,
                word,
                freq,
                at,
            } => out.push_str(&format!(
                "WB\t{}\t{}\t{}\t{}\n",
                escape_field(key),
                escape_field(word),
                freq,
                hlc_to_fields(at)
            )),
            Op::Setting { key, value, at } => out.push_str(&format!(
                "ST\t{}\t{}\t{}\n",
                escape_field(key),
                escape_field(value),
                hlc_to_fields(at)
            )),
            Op::Clipboard {
                id,
                text,
                deleted,
                at,
            } => out.push_str(&format!(
                "CB\t{}\t{}\t{}\t{}\n",
                escape_field(id),
                escape_field(text),
                if *deleted { 1 } else { 0 },
                hlc_to_fields(at)
            )),
        }
    }
    out
}

fn parse_hlc(ms: &str, counter: &str, device: &str) -> Result<Hlc, String> {
    let wall_ms = ms
        .parse::<u64>()
        .map_err(|_| format!("Hlc 毫秒字段无效：{ms:?}"))?;
    let counter = counter
        .parse::<u32>()
        .map_err(|_| format!("Hlc 计数字段无效：{counter:?}"))?;
    if device.is_empty() {
        return Err("Hlc 设备字段为空".to_string());
    }
    Ok(Hlc {
        wall_ms,
        counter,
        device: unescape_field(device),
    })
}

/// 线文本 → op 集。严格解析：未知前缀或字段缺失直接报错。
pub fn ops_from_wire(text: &str) -> Result<Vec<Op>, String> {
    let mut ops = Vec::new();
    for (no, line) in text.lines().enumerate() {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let fields: Vec<&str> = line.split('\t').collect();
        let err = |why: &str| format!("第 {} 行无效：{why}", no + 1);
        let op = match fields.first().copied().unwrap_or("") {
            "WF" => {
                if fields.len() != 7 {
                    return Err(err("WF 需要 7 个字段"));
                }
                Op::WordFreq {
                    key: unescape_field(fields[1]),
                    word: unescape_field(fields[2]),
                    delta: fields[3]
                        .parse::<i64>()
                        .map_err(|_| err("delta 非整数"))?,
                    at: parse_hlc(fields[4], fields[5], fields[6]).map_err(|e| err(&e))?,
                }
            }
            "WB" => {
                if fields.len() != 7 {
                    return Err(err("WB 需要 7 个字段"));
                }
                Op::WordBookAdd {
                    key: unescape_field(fields[1]),
                    word: unescape_field(fields[2]),
                    freq: fields[3]
                        .parse::<u32>()
                        .map_err(|_| err("freq 非整数"))?,
                    at: parse_hlc(fields[4], fields[5], fields[6]).map_err(|e| err(&e))?,
                }
            }
            "ST" => {
                if fields.len() != 6 {
                    return Err(err("ST 需要 6 个字段"));
                }
                Op::Setting {
                    key: unescape_field(fields[1]),
                    value: unescape_field(fields[2]),
                    at: parse_hlc(fields[3], fields[4], fields[5]).map_err(|e| err(&e))?,
                }
            }
            "CB" => {
                if fields.len() != 7 {
                    return Err(err("CB 需要 7 个字段"));
                }
                Op::Clipboard {
                    id: unescape_field(fields[1]),
                    text: unescape_field(fields[2]),
                    deleted: match fields[3] {
                        "0" => false,
                        "1" => true,
                        other => return Err(err(&format!("deleted 位无效：{other:?}"))),
                    },
                    at: parse_hlc(fields[4], fields[5], fields[6]).map_err(|e| err(&e))?,
                }
            }
            other => return Err(err(&format!("未知行前缀 {other:?}"))),
        };
        ops.push(op);
    }
    Ok(ops)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn op_freq(device: &str, wall: u64, delta: i64) -> Op {
        Op::WordFreq {
            key: "ni'hao".into(),
            word: "你好".into(),
            delta,
            at: Hlc::new(wall, device),
        }
    }

    #[test]
    fn hlc_is_monotonic() {
        let a = Hlc::new(1000, "A");
        let b = a.tick(900);
        let c = b.tick(1000);
        let d = c.tick(2000);
        assert!(a < b && b < c && c < d);
        assert_eq!(d.wall_ms, 2000);
    }

    #[test]
    fn hlc_merge_advances() {
        let local = Hlc::new(100, "A");
        let remote = Hlc::new(500, "B");
        let merged = local.merge(&remote, 200);
        assert!(merged > remote, "merge 后本地时钟必须领先远端");
    }

    #[test]
    fn freq_counters_sum_and_are_idempotent() {
        let mut s = Store::new();
        s.apply(&op_freq("A", 10, 3));
        s.apply(&op_freq("A", 10, 3)); // 重复投递
        s.apply(&op_freq("B", 20, 5));
        assert_eq!(s.word_freq("ni'hao", "你好"), 8);
    }

    #[test]
    fn merge_is_commutative_and_idempotent() {
        let ops = vec![
            op_freq("A", 10, 3),
            op_freq("B", 12, 5),
            Op::Setting {
                key: "mode".into(),
                value: "flypy".into(),
                at: Hlc::new(10, "A"),
            },
            Op::Setting {
                key: "mode".into(),
                value: "zrm".into(),
                at: Hlc::new(11, "B"),
            },
            Op::Clipboard {
                id: "c1".into(),
                text: "秘密".into(),
                deleted: false,
                at: Hlc::new(10, "A"),
            },
        ];

        let mut a = Store::new();
        for op in &ops {
            a.apply(op);
        }
        let mut b = Store::new();
        for op in ops.iter().rev() {
            b.apply(op);
        }
        assert_eq!(a, b, "应用顺序不应影响结果");
        assert_eq!(a.setting("mode"), Some("zrm"));
        assert_eq!(a.word_freq("ni'hao", "你好"), 8);

        let mut c = a.clone();
        c.merge(&c.clone());
        assert_eq!(c, a, "自合并必须是幂等的");
    }

    #[test]
    fn concurrent_store_merge_matches_direct_apply() {
        let ops_a = vec![op_freq("A", 10, 3), op_freq("A", 11, 1)];
        let ops_b = vec![op_freq("B", 10, 5)];
        let mut a = Store::new();
        for op in &ops_a {
            a.apply(op);
        }
        let mut b = Store::new();
        for op in &ops_b {
            b.apply(op);
        }
        let mut merged = a.clone();
        merged.merge(&b);
        let mut direct = Store::new();
        for op in ops_a.iter().chain(ops_b.iter()) {
            direct.apply(op);
        }
        assert_eq!(merged, direct);
    }

    #[test]
    fn wire_roundtrip_and_escaping() {
        let ops = vec![
            op_freq("phone", 1000, 2),
            Op::WordFreq {
                key: "nihao".into(),
                word: "带\\制\t表\n符".into(),
                delta: -1,
                at: Hlc::new(2000, "pad"),
            },
            Op::WordBookAdd {
                key: "nihao".into(),
                word: "新词".into(),
                freq: 77,
                at: Hlc::new(3000, "mac"),
            },
            Op::Setting {
                key: "candidate.font".into(),
                value: "18\tpt".into(),
                at: Hlc::new(4000, "mac"),
            },
            Op::Clipboard {
                id: "cb1".into(),
                text: "多行\n文本\t带\\转义".into(),
                deleted: false,
                at: Hlc::new(5000, "phone"),
            },
        ];
        let wire = ops_to_wire(&ops);
        assert!(wire.starts_with("# liana-sync-ops v1\n"));
        let parsed = ops_from_wire(&wire).expect("线文本应能解析");
        assert_eq!(parsed.len(), ops.len());
        for (a, b) in ops.iter().zip(parsed.iter()) {
            assert_eq!(a, b, "往返后 op 应一致");
        }
        // 未收录前缀严格报错，不静默跳过
        let bad = format!("{}XX\t垃圾行\n", wire);
        assert!(ops_from_wire(&bad).is_err(), "未知前缀必须报错");
    }

    #[test]
    fn wire_exchange_converges_two_stores() {
        // phone 产生的 ops 与 mac 产生的 ops 各自落库，互换线文本后两边收敛一致
        let mut phone = Store::new();
        let mut mac = Store::new();
        let phone_ops = vec![
            op_freq("phone", 1000, 3),
            Op::WordBookAdd {
                key: "nihao".into(),
                word: "你好".into(),
                freq: 10,
                at: Hlc::new(100, "phone"),
            },
        ];
        let mac_ops: Vec<Op> = vec![Op::WordBookAdd {
            key: "nihao".into(),
            word: "您好".into(),
            freq: 5,
            at: Hlc::new(200, "mac"),
        }];
        for op in &phone_ops {
            phone.apply(op);
        }
        for op in mac_ops.iter() {
            mac.apply(op);
        }
        // 互换
        let incoming = ops_from_wire(&ops_to_wire(&mac_ops)).expect("解析 mac ops");
        for op in &incoming {
            phone.apply(op);
        }
        let incoming = ops_from_wire(&ops_to_wire(&phone_ops)).expect("解析 phone ops");
        for op in &incoming {
            mac.apply(op);
        }
        assert_eq!(phone.word_freq("nihao", "你好"), mac.word_freq("nihao", "你好"));
        assert_eq!(phone.word_book("nihao", "您好"), mac.word_book("nihao", "您好"));
    }

    #[test]
    fn clipboard_last_write_wins_and_tombstone() {
        let mut s = Store::new();
        s.apply(&Op::Clipboard {
            id: "c1".into(),
            text: "v1".into(),
            deleted: false,
            at: Hlc::new(10, "A"),
        });
        s.apply(&Op::Clipboard {
            id: "c1".into(),
            text: "v2".into(),
            deleted: false,
            at: Hlc::new(20, "B"),
        });
        assert_eq!(s.clipboard(), vec![("c1", "v2")]);
        s.apply(&Op::Clipboard {
            id: "c1".into(),
            text: String::new(),
            deleted: true,
            at: Hlc::new(30, "A"),
        });
        assert!(s.clipboard().is_empty());
    }

    #[test]
    fn stale_op_does_not_override_newer() {
        let mut s = Store::new();
        s.apply(&Op::Setting {
            key: "k".into(),
            value: "new".into(),
            at: Hlc::new(100, "A"),
        });
        s.apply(&Op::Setting {
            key: "k".into(),
            value: "old".into(),
            at: Hlc::new(50, "B"),
        });
        assert_eq!(s.setting("k"), Some("new"));
    }

    #[test]
    fn word_book_lww() {
        let mut s = Store::new();
        s.apply(&Op::WordBookAdd {
            key: "ni".into(),
            word: "你".into(),
            freq: 1,
            at: Hlc::new(10, "A"),
        });
        s.apply(&Op::WordBookAdd {
            key: "ni".into(),
            word: "你".into(),
            freq: 9,
            at: Hlc::new(20, "B"),
        });
        assert_eq!(s.word_book("ni", "你"), Some(9));
    }
}
