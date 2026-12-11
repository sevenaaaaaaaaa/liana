//! 内嵌日语词典：jmdict.tsv（读音 → 表记 + 粗词性 + 频率权重）。
//!
//! 解析一次即共享（OnceLock）；词成本在加载时折算为整数：
//!   cost = -ln(weight / Σweight) × 100
//! 与 matrix.bin 的 i16 成本同一量纲，Viterbi 里可以直接相加。
//! 权重来自语料计数 + JMdict 优先标签的伪计数，见 crates/ja/tools/prune_jmdict.py。

use std::borrow::Cow;
use std::sync::OnceLock;

use crate::pos;

pub struct Word {
    pub surface: Cow<'static, str>,
    pub pos: u8,
    pub cost: i32,
}

pub struct Dictionary {
    /// 按读音升序排列的槽位：(读音, words 起始偏移, 词条数)；同时承担精确查词与前缀判定。
    slots: Vec<(Cow<'static, str>, u32, u16)>,
    words: Vec<Word>,
    max_len: usize,
    entries: usize,
}

impl Dictionary {
    pub fn parse(tsv: &str) -> Self {
        Self::parse_rows(tsv, |s| Cow::Owned(s.to_string()))
    }

    /// 零拷贝解析编译期内嵌 TSV：读音与表记直接借用 `.rodata`，不产生十万次堆字符串拷贝。
    fn parse_static(tsv: &'static str) -> Self {
        Self::parse_rows(tsv, Cow::Borrowed)
    }

    fn parse_rows<'a>(tsv: &'a str, mut make: impl FnMut(&'a str) -> Cow<'static, str>) -> Self {
        let mut rows: Vec<(&'a str, &'a str, u8, u32)> = Vec::new();
        let mut total = 0f64;
        for line in tsv.lines() {
            let mut it = line.split('\t');
            let (Some(reading), Some(surface), Some(pos_name), Some(weight)) =
                (it.next(), it.next(), it.next(), it.next())
            else {
                continue;
            };
            let Ok(weight) = weight.trim().parse::<u32>() else { continue };
            if reading.is_empty() || surface.is_empty() || weight == 0 {
                continue;
            }
            let pos = pos::id(pos_name).unwrap_or(pos::UNK);
            total += weight as f64;
            rows.push((reading, surface, pos, weight));
        }
        // 稳定排序保持同读音内原始先后顺序
        rows.sort_by(|a, b| a.0.cmp(b.0));
        let entries = rows.len();
        let mut slots: Vec<(Cow<'static, str>, u32, u16)> = Vec::new();
        let mut words: Vec<Word> = Vec::with_capacity(entries);
        let mut max_len = 1usize;
        let mut i = 0usize;
        while i < rows.len() {
            let reading = rows[i].0;
            max_len = max_len.max(reading.chars().count());
            let start = words.len() as u32;
            let mut count = 0u16;
            while i < rows.len() && rows[i].0 == reading {
                let (_, surface, pos, weight) = rows[i];
                let cost = ((total / weight as f64).ln() * 100.0).round() as i32;
                words.push(Word {
                    surface: make(surface),
                    pos,
                    cost,
                });
                count = count.saturating_add(1);
                i += 1;
            }
            slots.push((make(reading), start, count));
        }
        slots.shrink_to_fit();
        words.shrink_to_fit();
        Self {
            slots,
            words,
            max_len,
            entries,
        }
    }

    pub fn embedded() -> &'static Dictionary {
        static D: OnceLock<Dictionary> = OnceLock::new();
        D.get_or_init(|| Dictionary::parse_static(include_str!("../data/jmdict.tsv")))
    }

    pub fn lookup(&self, reading: &str) -> Option<&[Word]> {
        let i = self.slots.binary_search_by(|(r, _, _)| r.as_ref().cmp(reading)).ok()?;
        let (_, start, len) = self.slots[i];
        let s = start as usize;
        Some(&self.words[s..s + len as usize])
    }

    /// 词典里是否存在 (读音, 表记) 这一对。评测用：判断假名写法是否也是合法表记。
    pub fn has_surface(&self, reading: &str, surface: &str) -> bool {
        self.lookup(reading).is_some_and(|ws| ws.iter().any(|w| &*w.surface == surface))
    }

    /// 是否存在以 prefix 开头的读音（脚本判定用）。
    pub fn has_prefix(&self, prefix: &str) -> bool {
        let i = self.slots.partition_point(|(r, _, _)| r.as_ref() < prefix);
        self.slots.get(i).is_some_and(|(r, _, _)| r.starts_with(prefix))
    }

    pub fn max_len(&self) -> usize {
        self.max_len
    }

    pub fn entry_count(&self) -> usize {
        self.entries
    }

    pub fn key_count(&self) -> usize {
        self.slots.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_dictionary_covers_core_words() {
        let d = Dictionary::embedded();
        assert!(d.entry_count() > 60_000, "条目数 {}", d.entry_count());
        assert!(d.key_count() > 30_000, "读音数 {}", d.key_count());
        let has = |reading: &str, surface: &str| {
            d.lookup(reading).is_some_and(|ws| ws.iter().any(|w| &*w.surface == surface))
        };
        assert!(has("にほん", "日本"));
        assert!(has("がっこう", "学校"));
        assert!(has("たべました", "食べました"));
        assert!(has("こんにちわ", "こんにちは"));
    }

    #[test]
    fn word_cost_is_ordered_by_score() {
        let d = Dictionary::parse("あ\t亜\tNOUN\t10\nあ\t唖\tNOUN\t90\n");
        let ws = d.lookup("あ").unwrap();
        let cheap = ws.iter().find(|w| &*w.surface == "唖").unwrap();
        let dear = ws.iter().find(|w| &*w.surface == "亜").unwrap();
        assert!(cheap.cost < dear.cost);
    }
}
