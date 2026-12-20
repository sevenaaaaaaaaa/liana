//! 字级搭配模型（整句解码的上下文打分）。
//!
//! 每条是 2～4 个字的片段及其搭配分（越高越像真实语料里的连续片段）。整句解码时，
//! 在词与词的交界处取「上文末尾 1～3 个字 + 下一个词开头 1～3 个字（合计不超过 4 字）」
//! 能匹配到的最高分（`junction_wide`；旧 `junction` 只用 2+2），
//! 让「什么时候到的」压过「什么时候道德」、「尽快回复你」压过「尽快恢复你」。
//!
//! 文件格式 LMC2（小端），按块压缩，加载后不再展开：
//! `"LMC2"` | u32 字数 | 字表（u32 码点 × 字数，升序）| u32 条数 | u32 块数
//! | 块索引（u64 块首键 + u32 块内字节偏移）× 块数 | u32 数据字节数 | 数据
//!
//! - 键：每个字取字表下标 + 1 占 14 位，第一个字在最高位，不足 4 个字的低位补 0；整体升序；
//! - 每块最多 `BLOCK` 条：块首键记在索引里，块内每条是「与上一条键的差（LEB128 变长整数，块首记 0）+ 1 字节分」；
//! - 分：`(搭配分 - VALUE_BASE) × 10` 量化到 0～255。

use std::collections::HashMap;
use std::path::Path;

use crate::DictError;

const MAGIC: &[u8; 4] = b"LMC2";
/// 单个键最多几个字。
pub const MAX_KEY_CHARS: usize = 4;
const SLOT_BITS: u32 = 14;
const BLOCK: usize = 128;
/// 量化基准：octagram 里低于 8 分的搭配不起作用（与解码器的阈值一致）。
const VALUE_BASE: f32 = 8.0;

#[cfg(all(unix, target_pointer_width = "64"))]
struct MmapRegion {
    ptr: *mut std::ffi::c_void,
    len: usize,
}

#[cfg(all(unix, target_pointer_width = "64"))]
// 只读私有映射，映射期内不可变，跨线程共享读完全安全。
unsafe impl Send for MmapRegion {}
#[cfg(all(unix, target_pointer_width = "64"))]
unsafe impl Sync for MmapRegion {}

#[cfg(all(unix, target_pointer_width = "64"))]
impl Drop for MmapRegion {
    fn drop(&mut self) {
        if self.len > 0 && !self.ptr.is_null() {
            unsafe {
                munmap(self.ptr, self.len);
            }
        }
    }
}

#[cfg(all(unix, target_pointer_width = "64"))]
unsafe extern "C" {
    fn mmap(
        addr: *mut std::ffi::c_void,
        len: usize,
        prot: i32,
        flags: i32,
        fd: i32,
        offset: i64,
    ) -> *mut std::ffi::c_void;
    fn munmap(addr: *mut std::ffi::c_void, len: usize) -> i32;
}

#[cfg(all(unix, target_pointer_width = "64"))]
fn mmap_readonly(path: &Path) -> std::io::Result<MmapRegion> {
    use std::os::unix::io::AsRawFd;
    const PROT_READ: i32 = 1;
    const MAP_PRIVATE: i32 = 2;
    let file = std::fs::File::open(path)?;
    let len = file.metadata()?.len() as usize;
    if len == 0 {
        return Ok(MmapRegion {
            ptr: std::ptr::null_mut(),
            len: 0,
        });
    }
    let ptr = unsafe {
        mmap(
            std::ptr::null_mut(),
            len,
            PROT_READ,
            MAP_PRIVATE,
            file.as_raw_fd(),
            0,
        )
    };
    if ptr == usize::MAX as *mut std::ffi::c_void {
        return Err(std::io::Error::last_os_error());
    }
    Ok(MmapRegion { ptr, len })
}

enum LmBacking {
    Owned(Vec<u8>),
    #[cfg(all(unix, target_pointer_width = "64"))]
    Mmap(MmapRegion),
}

impl Default for LmBacking {
    fn default() -> Self {
        Self::Owned(Vec::new())
    }
}

impl std::fmt::Debug for LmBacking {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Owned(v) => write!(f, "Owned({} bytes)", v.len()),
            #[cfg(all(unix, target_pointer_width = "64"))]
            Self::Mmap(m) => write!(f, "Mmap({} bytes)", m.len),
        }
    }
}

impl LmBacking {
    #[inline]
    fn as_slice(&self) -> &[u8] {
        match self {
            Self::Owned(v) => v.as_slice(),
            #[cfg(all(unix, target_pointer_width = "64"))]
            Self::Mmap(m) => {
                if m.len == 0 || m.ptr.is_null() {
                    &[]
                } else {
                    unsafe { std::slice::from_raw_parts(m.ptr as *const u8, m.len) }
                }
            }
        }
    }
}

#[derive(Debug, Default)]
pub struct Collocations {
    index: HashMap<char, u16>,
    chars: Vec<char>,
    count: usize,
    blocks_offset: usize,
    blocks_count: usize,
    data_offset: usize,
    data_len: usize,
    backing: LmBacking,
}

impl Collocations {
    /// 由 (片段, 分) 构建；超长、字数不足 2 或字表放不下的片段跳过。
    pub fn build(entries: impl IntoIterator<Item = (String, f32)>) -> Self {
        let entries: Vec<(Vec<char>, f32)> = entries
            .into_iter()
            .map(|(s, v)| (s.chars().collect::<Vec<_>>(), v))
            .filter(|(c, _)| (2..=MAX_KEY_CHARS).contains(&c.len()))
            .collect();
        let mut chars: Vec<char> = entries
            .iter()
            .flat_map(|(c, _)| c.iter().copied())
            .collect();
        chars.sort_unstable();
        chars.dedup();
        chars.truncate((1 << SLOT_BITS) - 1);
        let index: HashMap<char, u16> = chars
            .iter()
            .enumerate()
            .map(|(i, c)| (*c, i as u16))
            .collect();
        let mut pairs: Vec<(u64, u8)> = entries
            .iter()
            .filter_map(|(c, v)| Some((pack(&index, c)?, quantize(*v))))
            .collect();
        pairs.sort_unstable_by_key(|p| p.0);
        pairs.dedup_by_key(|p| p.0);
        let mut blocks: Vec<(u64, u32)> = Vec::with_capacity(pairs.len() / BLOCK + 1);
        let mut data = Vec::with_capacity(pairs.len() * 4);
        for chunk in pairs.chunks(BLOCK) {
            blocks.push((chunk[0].0, data.len() as u32));
            let mut prev = chunk[0].0;
            for &(key, value) in chunk {
                write_varint(&mut data, key - prev);
                data.push(value);
                prev = key;
            }
        }
        let mut buf = Vec::with_capacity(
            24 + chars.len() * 4 + blocks.len() * 12 + data.len(),
        );
        buf.extend_from_slice(MAGIC);
        buf.extend_from_slice(&(chars.len() as u32).to_le_bytes());
        for c in &chars {
            buf.extend_from_slice(&(*c as u32).to_le_bytes());
        }
        buf.extend_from_slice(&(pairs.len() as u32).to_le_bytes());
        buf.extend_from_slice(&(blocks.len() as u32).to_le_bytes());
        let blocks_offset = buf.len();
        for &(first, offset) in &blocks {
            buf.extend_from_slice(&first.to_le_bytes());
            buf.extend_from_slice(&offset.to_le_bytes());
        }
        buf.extend_from_slice(&(data.len() as u32).to_le_bytes());
        let data_offset = buf.len();
        buf.extend_from_slice(&data);
        Self {
            index,
            chars,
            count: pairs.len(),
            blocks_offset,
            blocks_count: blocks.len(),
            data_offset,
            data_len: data.len(),
            backing: LmBacking::Owned(buf),
        }
    }

    pub fn len(&self) -> usize {
        self.count
    }

    pub fn is_empty(&self) -> bool {
        self.count == 0
    }

    #[inline]
    fn block_at(&self, i: usize) -> (u64, u32) {
        let off = self.blocks_offset + i * 12;
        let b = &self.backing.as_slice()[off..off + 12];
        (
            u64::from_le_bytes(b[..8].try_into().unwrap()),
            u32::from_le_bytes(b[8..12].try_into().unwrap()),
        )
    }

    #[inline]
    fn data_slice(&self) -> &[u8] {
        &self.backing.as_slice()[self.data_offset..self.data_offset + self.data_len]
    }

    /// 展开全部片段，用于离线剪枝/统计。分数已还原为原始搭配分。
    pub fn entries(&self) -> Vec<(String, f32)> {
        let mut out = Vec::with_capacity(self.count);
        let data = self.data_slice();
        for b in 0..self.blocks_count {
            let (first, start) = self.block_at(b);
            let end = if b + 1 < self.blocks_count {
                self.block_at(b + 1).1 as usize
            } else {
                data.len()
            };
            let mut pos = start as usize;
            let mut cur = first;
            while pos < end {
                let Some((delta, used)) = read_varint(&data[pos..end]) else { break };
                pos += used;
                let Some(value) = data.get(pos).copied() else { break };
                pos += 1;
                cur = cur.wrapping_add(delta);
                if let Some(text) = self.unpack(cur) {
                    out.push((text, dequantize(value)));
                }
            }
        }
        out
    }

    fn unpack(&self, key: u64) -> Option<String> {
        let mut chars = Vec::with_capacity(MAX_KEY_CHARS);
        for i in 0..MAX_KEY_CHARS {
            let shift = SLOT_BITS * (MAX_KEY_CHARS - 1 - i) as u32;
            let slot = ((key >> shift) & ((1 << SLOT_BITS) - 1)) as usize;
            if slot == 0 {
                break;
            }
            chars.push(*self.chars.get(slot - 1)?);
        }
        if chars.len() < 2 {
            return None;
        }
        Some(chars.into_iter().collect())
    }

    /// 某个片段的搭配分。
    pub fn get(&self, chars: &[char]) -> Option<f32> {
        if self.blocks_count == 0 {
            return None;
        }
        let key = pack(&self.index, chars)?;
        // 最后一个块首键 ≤ key 的块
        let mut lo = 0usize;
        let mut hi = self.blocks_count;
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            if self.block_at(mid).0 <= key {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        let b = lo.checked_sub(1)?;
        let (first, start) = self.block_at(b);
        let data = self.data_slice();
        let end = if b + 1 < self.blocks_count {
            self.block_at(b + 1).1 as usize
        } else {
            data.len()
        };
        let mut pos = start as usize;
        let mut cur = first;
        while pos < end {
            let (delta, used) = read_varint(&data[pos..end])?;
            pos += used;
            cur += delta;
            let value = *data.get(pos)?;
            pos += 1;
            if cur == key {
                return Some(dequantize(value));
            }
            if cur > key {
                return None;
            }
        }
        None
    }

    /// 交界处的搭配证据（旧窗口 2+2）：上文末尾 1～2 个字 + 词开头 1～2 个字的各种拼法里，
    /// 每条命中的片段贡献 `max(0, 分 - base)`，全部加起来（多条证据一起投票，比只取最高分稳：
    /// 越长的片段原始分天然越高，只取最高分会让一条偶然的 4 字片段压过几条一致的短片段）。
    /// 一条都没命中返回 0。
    ///
    /// 注意「没命中」不等于「搭配不成立」：octagram 的覆盖空洞不与真实频率对齐
    /// （`超市`(11.2)、`超市里`(15.6)、`到超市`(13.8) 都在，`超市的` 偏偏没有；
    /// `潮湿` 本身没有，`潮湿的` 却有 15.9），所以词频 7368 的「超市」会被词频 1501 的
    /// 「潮湿」靠一次侥幸留存反超（ln 差 1.59 vs 加分 2.77）。在打分侧打补丁试过三种，
    /// 全部被语料否掉：① 给加分封顶会连带削掉真正有用的强搭配（seed 69.2→65.0）；
    /// ② 缺失时回退到词自身搭配分是噪声级（scenario +0.8 / seed −0.8）；
    /// ③ 按片段长度归一化阈值（3 字片段原始分天然比 2 字高约 4.5）会让 Top-1 单调下降
    /// （penalty 0→6 时 seed 69.2→55.8，等于把模型关掉），只有 Top-3 微升。
    /// **有效解法是把模型建全**——抽取条目从 1100 万（42MB 档）涨到 5160 万（173MB 档）后
    /// seed 整句 Top-1 69.2%→75.0%。分档实测与测量注意事项见 `crates/dict/data/SOURCES.md`。
    pub fn junction(&self, context: &str, word: &str, base: f32) -> f32 {
        self.junction_window(context, word, base, 2, 2)
    }

    /// 与 [`junction`] 相同，但用满 4 字窗口的所有切法：上文末尾 1～3 字 + 词开头 1～3 字
    /// （合计不超过 4 字）。旧版只取 2+2，漏掉「1 字上文 + 3 字词头」和「3 字上文 + 1 字词头」，
    /// 例如「交 + 物业费」这种 1+3 搭配无法命中「交物业费」。
    pub fn junction_wide(&self, context: &str, word: &str, base: f32) -> f32 {
        self.junction_window(context, word, base, 3, 3)
    }

    fn junction_window(
        &self,
        context: &str,
        word: &str,
        base: f32,
        max_tail: usize,
        max_head: usize,
    ) -> f32 {
        let tail: Vec<char> = context
            .chars()
            .rev()
            .take(max_tail)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        let head: Vec<char> = word.chars().take(max_head).collect();
        let mut total = 0.0;
        let mut buf: Vec<char> = Vec::with_capacity(MAX_KEY_CHARS);
        for cl in 1..=tail.len() {
            for wl in 1..=head.len() {
                if cl + wl > MAX_KEY_CHARS {
                    continue;
                }
                buf.clear();
                buf.extend_from_slice(&tail[tail.len() - cl..]);
                buf.extend_from_slice(&head[..wl]);
                if let Some(v) = self.get(&buf) {
                    total += (v - base).max(0.0);
                }
            }
        }
        total
    }

    /// 遍历 `context` 在搭配模型中的自然接续片段：回调 `(suffix, raw_score, ngram_len)`。
    /// - 3 字及以上上下文：扫描末 3 字（4-gram，提取 1 字接续）+ 末 2 字（3/4-gram，提取 1～2 字接续），绝不退回单字；
    /// - 2 字上下文：仅扫描末 2 字（3/4-gram），绝不退回单字；
    /// - 1 字上下文：扫描单字（2/3-gram，限制接续 1～2 字）。
    pub fn for_each_next(&self, context: &str, mut visit: impl FnMut(&str, f32, usize)) {
        if self.blocks_count == 0 {
            return;
        }
        let tail: Vec<char> = context
            .chars()
            .rev()
            .take(3)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        if tail.is_empty() {
            return;
        }
        let mask = (1u64 << SLOT_BITS) - 1;
        let mut suffix = String::with_capacity(12);

        let mut scan_prefix = |prefix: &[char], max_suffix_chars: usize, max_scan: usize| {
            let prefix_len = prefix.len();
            if prefix_len == 0 || prefix_len >= MAX_KEY_CHARS {
                return;
            }
            let Some(base_key) = pack(&self.index, prefix) else {
                return;
            };
            let rest_bits = SLOT_BITS * (MAX_KEY_CHARS - prefix_len) as u32;
            let min_key = base_key | (1u64 << (rest_bits - SLOT_BITS));
            let max_key = base_key | ((1u64 << rest_bits) - 1);

            let mut lo = 0usize;
            let mut hi = self.blocks_count;
            while lo < hi {
                let mid = lo + (hi - lo) / 2;
                if self.block_at(mid).0 <= min_key {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            let start_block = lo.saturating_sub(1);
            let data = self.data_slice();
            let mut scanned = 0usize;
            'blocks: for b in start_block..self.blocks_count {
                let (first, start) = self.block_at(b);
                if first > max_key {
                    break;
                }
                let end = if b + 1 < self.blocks_count {
                    self.block_at(b + 1).1 as usize
                } else {
                    data.len()
                };
                let mut pos = start as usize;
                let mut cur = first;
                while pos < end {
                    let Some((delta, used)) = read_varint(&data[pos..end]) else {
                        break;
                    };
                    pos += used;
                    cur = cur.wrapping_add(delta);
                    let Some(val) = data.get(pos).copied() else {
                        break;
                    };
                    pos += 1;
                    if cur < min_key {
                        continue;
                    }
                    if cur > max_key {
                        break 'blocks;
                    }
                    scanned += 1;
                    if scanned > max_scan {
                        break 'blocks;
                    }
                    suffix.clear();
                    let mut suffix_chars = 0usize;
                    let mut valid = true;
                    for i in prefix_len..MAX_KEY_CHARS {
                        let shift = SLOT_BITS * (MAX_KEY_CHARS - 1 - i) as u32;
                        let slot = ((cur >> shift) & mask) as usize;
                        if slot == 0 {
                            break;
                        }
                        match self.chars.get(slot - 1) {
                            Some(&ch) => {
                                suffix.push(ch);
                                suffix_chars += 1;
                            }
                            None => {
                                valid = false;
                                break;
                            }
                        }
                    }
                    if valid && suffix_chars > 0 && suffix_chars <= max_suffix_chars {
                        visit(&suffix, dequantize(val), prefix_len + suffix_chars);
                    }
                }
            }
        };

        match tail.len() {
            3 => {
                scan_prefix(&tail, 1, 8_192);
                scan_prefix(&tail[1..], 2, 65_536);
            }
            2 => {
                scan_prefix(&tail, 2, 65_536);
            }
            _ => {
                scan_prefix(&tail, 2, 24_000);
            }
        }
    }

    /// 联想词预测（基于 LMC2 按键升序块索引的 O(log B) 范围扫描）：
    /// 按归一化搭配分返回前 `limit` 条接续文本。
    pub fn predict_next(&self, context: &str, limit: usize) -> Vec<(String, f32)> {
        if self.blocks_count == 0 || limit == 0 {
            return Vec::new();
        }
        let mut scores: HashMap<String, f32> = HashMap::new();
        self.for_each_next(context, |suffix, raw, ngram_len| {
            // 抑制 octagram 中极少数 18.5–20.7 的长尾异常尖峰（如「如果律师=20.6」「时候不得=19.6」）
            let capped = match ngram_len {
                4 => raw.min(18.4),
                3 => raw.min(16.1),
                _ => raw.min(11.5),
            };
            let entry = scores.entry(suffix.to_string()).or_insert(f32::NEG_INFINITY);
            if capped > *entry {
                *entry = capped;
            }
        });
        let mut out: Vec<(String, f32)> = scores.into_iter().collect();
        out.sort_unstable_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        out.truncate(limit);
        out
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let slice = self.backing.as_slice();
        if !slice.is_empty() {
            return slice.to_vec();
        }
        let mut out = Vec::with_capacity(24);
        out.extend_from_slice(MAGIC);
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out
    }

    /// 直接以只读 mmap 打开 LMC2 文件（64 位 Unix 下文件页零拷贝、零脏内存，
    /// 避免 iOS 键盘扩展与桌面端启动时双倍堆峰值）；其他平台回退到 `std::fs::read`。
    pub fn from_file(path: &Path) -> Result<Self, DictError> {
        #[cfg(all(unix, target_pointer_width = "64"))]
        {
            if let Ok(region) = mmap_readonly(path) {
                return Self::from_backing(LmBacking::Mmap(region));
            }
        }
        let bytes = std::fs::read(path).map_err(|_| DictError::Truncated)?;
        Self::from_backing(LmBacking::Owned(bytes))
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, DictError> {
        Self::from_backing(LmBacking::Owned(bytes.to_vec()))
    }

    fn from_backing(backing: LmBacking) -> Result<Self, DictError> {
        let bytes = backing.as_slice();
        if bytes.len() < 20 || &bytes[..4] != MAGIC {
            return Err(DictError::BadMagic);
        }
        let mut pos: usize = 4;
        let mut take = |n: usize| -> Result<&[u8], DictError> {
            let end = pos.checked_add(n).ok_or(DictError::Overflow)?;
            let s = bytes.get(pos..end).ok_or(DictError::Truncated)?;
            pos = end;
            Ok(s)
        };
        let u32_of = |s: &[u8]| u32::from_le_bytes(s.try_into().unwrap());
        let n_chars = u32_of(take(4)?) as usize;
        let mut chars = Vec::with_capacity(n_chars);
        for _ in 0..n_chars {
            chars.push(char::from_u32(u32_of(take(4)?)).ok_or(DictError::InvalidUtf8)?);
        }
        let count = u32_of(take(4)?) as usize;
        let blocks_count = u32_of(take(4)?) as usize;
        let blocks_bytes_len = blocks_count.checked_mul(12).ok_or(DictError::Overflow)?;
        let blocks_slice = take(blocks_bytes_len)?;
        let blocks_offset = blocks_slice.as_ptr() as usize - bytes.as_ptr() as usize;
        let data_len = u32_of(take(4)?) as usize;
        let data_slice = take(data_len)?;
        let data_offset = data_slice.as_ptr() as usize - bytes.as_ptr() as usize;
        let mut index = HashMap::with_capacity(chars.len());
        for (i, c) in chars.iter().enumerate() {
            index.insert(*c, i as u16);
        }
        Ok(Self {
            index,
            chars,
            count,
            blocks_offset,
            blocks_count,
            data_offset,
            data_len,
            backing,
        })
    }
}

fn quantize(v: f32) -> u8 {
    ((v - VALUE_BASE) * 10.0).round().clamp(0.0, 255.0) as u8
}

fn dequantize(q: u8) -> f32 {
    VALUE_BASE + q as f32 / 10.0
}

fn write_varint(out: &mut Vec<u8>, mut v: u64) {
    loop {
        let byte = (v & 0x7f) as u8;
        v >>= 7;
        if v == 0 {
            out.push(byte);
            return;
        }
        out.push(byte | 0x80);
    }
}

fn read_varint(bytes: &[u8]) -> Option<(u64, usize)> {
    let mut v = 0u64;
    for (i, b) in bytes.iter().enumerate().take(10) {
        v |= ((b & 0x7f) as u64) << (7 * i);
        if b & 0x80 == 0 {
            return Some((v, i + 1));
        }
    }
    None
}

fn pack(index: &HashMap<char, u16>, chars: &[char]) -> Option<u64> {
    if chars.len() > MAX_KEY_CHARS {
        return None;
    }
    let mut key = 0u64;
    for (i, c) in chars.iter().enumerate() {
        let slot = *index.get(c)? as u64 + 1;
        key |= slot << (SLOT_BITS * (MAX_KEY_CHARS - 1 - i) as u32);
    }
    Some(key)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn junction_sums_evidence_and_round_trips() {
        let lm = Collocations::build([
            ("时候到".to_string(), 15.65),
            ("候到".to_string(), 11.0),
            ("回复你".to_string(), 15.85),
        ]);
        let lm = Collocations::from_bytes(&lm.to_bytes()).unwrap();
        assert_eq!(lm.len(), 3);
        let q = |v: f32| dequantize(quantize(v)) - 8.0;
        // 候到 + 时候到 两条证据相加
        assert_eq!(lm.junction("什么时候", "到的", 8.0), q(11.0) + q(15.65));
        assert_eq!(lm.junction("什么时候", "道德", 8.0), 0.0);
        assert_eq!(lm.junction("尽快回复", "你", 8.0), q(15.85));
        assert_eq!(lm.junction("尽快", "回复你", 8.0), 0.0);
        assert_eq!(lm.junction("我会尽快回", "复你", 8.0), q(15.85));
    }

    #[test]
    fn wide_junction_uses_one_plus_three_and_three_plus_one() {
        let lm = Collocations::build([
            ("交物业费".to_string(), 16.8),
            ("下周再排".to_string(), 15.0),
            ("叫物业".to_string(), 13.6),
        ]);
        let lm = Collocations::from_bytes(&lm.to_bytes()).unwrap();
        let q = |v: f32| dequantize(quantize(v)) - 8.0;
        // 1 字上文 + 3 字词头：旧窗口（最多 2 字词头）命不中
        assert_eq!(lm.junction("明天记得交", "物业费", 8.0), 0.0);
        assert_eq!(lm.junction_wide("明天记得交", "物业费", 8.0), q(16.8));
        // 3 字上文 + 1 字词头：旧窗口（最多 2 字上文）命不中
        assert_eq!(lm.junction("下周再", "排气", 8.0), 0.0);
        assert_eq!(lm.junction_wide("下周再", "排气", 8.0), q(15.0));
        // 3+2 会超过 4 字键，跳过；不存在的片段不贡献分值
        assert_eq!(lm.junction_wide("下周再", "排期", 8.0), q(15.0));
    }

    #[test]
    fn lookups_across_many_blocks() {
        // 一千多条、跨很多块：每一条都能按原值查回来，不存在的查不到
        let base: Vec<char> =
            "的一是了我不人在他有这个上们来到时大地为子中你说生国年着就那和要她出也得里后自以会"
                .chars()
                .collect();
        let mut entries = Vec::new();
        for (i, a) in base.iter().enumerate() {
            for (j, b) in base.iter().enumerate() {
                if (i + j) % 3 != 0 {
                    entries.push((format!("{a}{b}"), 9.0 + ((i * 7 + j) % 100) as f32 / 10.0));
                }
            }
        }
        let lm =
            Collocations::from_bytes(&Collocations::build(entries.clone()).to_bytes()).unwrap();
        assert_eq!(lm.len(), entries.len());
        for (s, v) in &entries {
            let chars: Vec<char> = s.chars().collect();
            assert_eq!(lm.get(&chars), Some(dequantize(quantize(*v))), "{s}");
        }
        assert_eq!(lm.get(&[base[0], base[0]]), None);
    }

    #[test]
    fn from_file_mmap_matches_from_bytes() {
        let lm = Collocations::build([
            ("什么时候".to_string(), 14.5),
            ("时候到".to_string(), 15.65),
            ("候到".to_string(), 11.0),
            ("回复你".to_string(), 15.85),
        ]);
        let bytes = lm.to_bytes();
        let path = std::env::temp_dir().join(format!(
            "liana-lm-mmap-test-{}.lm",
            std::process::id()
        ));
        std::fs::write(&path, &bytes).unwrap();
        let mapped = Collocations::from_file(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        assert_eq!(mapped.len(), lm.len());
        assert_eq!(mapped.to_bytes(), bytes);
        assert_eq!(
            mapped.junction("什么时候", "到的", 8.0),
            lm.junction("什么时候", "到的", 8.0)
        );
        assert_eq!(
            mapped.junction("尽快回复", "你", 8.0),
            lm.junction("尽快回复", "你", 8.0)
        );
    }

    #[test]
    fn predict_next_finds_collocation_continuations() {
        let lm = Collocations::build([
            ("今天天".to_string(), 14.0),
            ("今天天气".to_string(), 16.5),
            ("今天下午".to_string(), 15.2),
            ("今天晚上".to_string(), 14.8),
            ("天真".to_string(), 12.0),
            ("明天见".to_string(), 15.0),
        ]);
        let preds = lm.predict_next("今天", 10);
        let texts: Vec<&str> = preds.iter().map(|(s, _)| s.as_str()).collect();
        assert_eq!(texts[0], "天气", "{preds:?}");
        assert!(texts.contains(&"下午"), "{preds:?}");
        assert!(texts.contains(&"晚上"), "{preds:?}");
        assert!(!texts.contains(&"见"), "不应串到明天: {preds:?}");
    }
}
