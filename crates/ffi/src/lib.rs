//! C ABI。所有函数内部捕获 panic，绝不跨 FFI 边界展开。
//!
//! 安全契约（与 `include/liana.h` 一致）：传入的指针必须指向有效对象；
//! `liana_new*` 的字符串参数必须是 NUL 结尾的 UTF-8；返回的 `char*` 必须用
//! `liana_free_string` 释放。所有 `unsafe` 导出函数都在此契约下工作。
#![allow(clippy::missing_safety_doc)]

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use liana_core::Mode;
use liana_dict::Dictionary;
use liana_engine::Session;
use liana_engine::builtin_languages;
use liana_engine::app_mode::AppModeMemory;
use liana_engine::evolution::{self, EvolutionMemory};
use liana_plugin::Pack as PluginPack;
#[cfg(feature = "rerank")]
use liana_engine::SentenceModelHandle;

pub struct LianaSession {
    inner: Session,
}

/// 每应用中英模式记忆（独立于输入会话：跨应用共享一份）。
pub struct LianaAppMode {
    inner: AppModeMemory,
}

/// 知你自进化账本（ADR-0008 决策层）。
pub struct LianaEvolution {
    inner: EvolutionMemory,
}

/// 解析候选 JSON `[{"text":"现","score":10.5},...]` → (词, base 分) 列表。
/// 只认这个固定形状，宽容空白；坏对象跳过。
fn parse_candidates(json: &str) -> Vec<(String, f32)> {
    let mut out = Vec::new();
    let bytes = json.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] != b'{' {
            i += 1;
            continue;
        }
        let end = match json[i..].find('}') {
            Some(e) => i + e,
            None => break,
        };
        let obj = &json[i..=end];
        let text = obj
            .find("\"text\"")
            .and_then(|p| obj[p + 6..].find('"').map(|q| p + 6 + q + 1))
            .and_then(|s| obj[s..].find('"').map(|e| obj[s..s + e].to_string()));
        let score = obj
            .find("\"score\"")
            .and_then(|p| {
                let rest = &obj[p + 7..];
                let num: String = rest
                    .chars()
                    .skip_while(|c| !c.is_ascii_digit() && *c != '-')
                    .take_while(|c| c.is_ascii_digit() || *c == '.' || *c == '-' || *c == 'e')
                    .collect();
                num.parse::<f32>().ok()
            });
        if let (Some(t), Some(sc)) = (text, score) {
            out.push((t, sc));
        }
        i = end + 1;
    }
    out
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

impl LianaSession {
    fn new(dict: Arc<Dictionary>, mode: Mode, base_path: Option<&str>) -> Self {
        Self::finish(Session::with_mode(dict, mode), base_path)
    }

    /// 按注册表 id 建会话。
    ///
    /// `Mode` 只有四个中文枚举，`liana_new("ja")` 光靠它会被悄悄建成拼音会话——
    /// 于是「菜单能切、内核没切」这种假对齐。注册表 id 因此走 `set_language`，
    /// 与 `liana_set_mode` 同义：从建会话第一步起，语言就是真的。
    fn new_for(dict: Arc<Dictionary>, id: Option<&str>, base_path: Option<&str>) -> Self {
        let mut inner = Session::with_mode(dict, mode_of(id.map(str::to_string)));
        if let Some(id) = id {
            // 未注册的 id 保持 Mode 兜底（拼音），前端从 liana_languages() 看得到真相。
            inner.set_language(id);
        }
        Self::finish(inner, base_path)
    }

    fn finish(mut inner: Session, base_path: Option<&str>) -> Self {
        // 知你账本是进程级单例：IMK 下每个应用各有一个会话，
        // 学习必须跨应用沉淀才叫「越用越懂你」。
        inner.set_evolution_memory(shared_evolution());
        // 神经重排器（rerank 特性）：base.ifd 旁的 sentence-model.safetensors，
        // 找不到就是「不启用」，零行为差异。
        #[cfg(feature = "rerank")]
        attach_reranker(&mut inner, base_path);
        #[cfg(not(feature = "rerank"))]
        let _ = base_path;
        Self { inner }
    }
}

/// 进程级重排模型缓存（最多保留逐键档 + 停顿档 2 份）：文件签名不变即复用，
/// 避免逐键档与停顿档互相顶掉导致每次新建会话重复加载。
#[cfg(feature = "rerank")]
static RERANK_CACHE: Mutex<Vec<(String, std::sync::Arc<SentenceModelHandle>)>> = Mutex::new(Vec::new());

/// 找到并加载神经重排模型。查找顺序：环境变量（LIANA_RERANK_MODEL /
/// LIANA_PAUSE_RERANK_MODEL）→ base.ifd 同目录 → 同目录 models/rerank/。
/// 解析失败按「不存在」处理。
#[cfg(feature = "rerank")]
fn load_reranker(base_path: Option<&str>, env_key: &str, file_name: &str) -> Option<std::sync::Arc<SentenceModelHandle>> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(env_path) = std::env::var(env_key) {
        candidates.push(PathBuf::from(env_path));
    }
    if let Some(base) = base_path {
        if let Some(parent) = Path::new(base).parent() {
            candidates.push(parent.join(file_name));
            candidates.push(parent.join("models/rerank").join(file_name));
        }
    }
    let path = candidates.into_iter().find(|p| p.is_file())?;
    let signature = file_signature(&path);
    if let Ok(cache) = RERANK_CACHE.lock() {
        if let Some((_, model)) = cache.iter().find(|(sig, _)| *sig == signature) {
            return Some(model.clone());
        }
    }
    let bytes = std::fs::read(&path).ok()?;
    let model = std::sync::Arc::new(SentenceModelHandle::load(&bytes).ok()?);
    if let Ok(mut cache) = RERANK_CACHE.lock() {
        cache.retain(|(sig, _)| *sig != signature);
        if cache.len() >= 2 {
            cache.remove(0);
        }
        cache.push((signature, model.clone()));
    }
    Some(model)
}

/// 模型存在就挂到会话上：4M 逐键档 + 25M 停顿档（两档独立，缺哪个跳哪个）。
#[cfg(feature = "rerank")]
fn attach_reranker(inner: &mut Session, base_path: Option<&str>) {
    if let Some(model) = load_reranker(base_path, "LIANA_RERANK_MODEL", "sentence-model.safetensors") {
        inner.set_sentence_reranker(model);
    }
    if let Some(model) = load_reranker(base_path, "LIANA_PAUSE_RERANK_MODEL", "pause-model.safetensors") {
        inner.set_pause_reranker(model);
    }
}

/// 进程内共享的知你账本。会话构造时注入；`liana_evolution_session_*`
/// 系列经由任意会话读写同一份。E0 的独立句柄 API 不受影响（各自私有）。
fn shared_evolution() -> Arc<Mutex<EvolutionMemory>> {
    static LEDGER: OnceLock<Arc<Mutex<EvolutionMemory>>> = OnceLock::new();
    LEDGER
        .get_or_init(|| Arc::new(Mutex::new(EvolutionMemory::new())))
        .clone()
}

unsafe fn cstr(p: *const c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }
        .to_str()
        .ok()
        .map(str::to_string)
}

fn mode_of(s: Option<String>) -> Mode {
    s.as_deref().and_then(Mode::from_id).unwrap_or(Mode::Pinyin)
}

fn into_c(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

fn guard_ptr<F: FnOnce() -> *mut c_char>(f: F) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(std::ptr::null_mut())
}

fn guard_int<F: FnOnce() -> i32>(f: F) -> i32 {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_new(mode: *const c_char) -> *mut LianaSession {
    let mode = unsafe { cstr(mode) };
    catch_unwind(AssertUnwindSafe(|| {
        Box::into_raw(Box::new(LianaSession::new_for(
            Arc::new(Dictionary::embedded()),
            mode.as_deref(),
            None,
        )))
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_new_with_dict(
    mode: *const c_char,
    dict_path: *const c_char,
) -> *mut LianaSession {
    let mode = unsafe { cstr(mode) };
    let path = unsafe { cstr(dict_path) };
    catch_unwind(AssertUnwindSafe(|| {
        let dict = path
            .as_deref()
            .and_then(|p| std::fs::read(p).ok())
            .and_then(|b| Dictionary::from_bytes(&b).ok())
            .unwrap_or_else(Dictionary::embedded);
        Box::into_raw(Box::new(LianaSession::new_for(
            Arc::new(dict),
            mode.as_deref(),
            path.as_deref(),
        )))
    }))
    .unwrap_or(std::ptr::null_mut())
}

/// 词包里没写词频的词给的默认词频（与 base-large.tsv 同尺度，约等于中等常用词）。
const LAYER_DEFAULT_FREQ: u32 = 1000;

/// 进程级词库缓存：基础词库与词包文件（路径 + 大小 + 修改时间）都没变就复用同一份，
/// 每个输入会话不必各自重新解析几 MB 的词库。
static DICT_CACHE: Mutex<Option<(String, Arc<Dictionary>)>> = Mutex::new(None);

/// 词包目录里受支持的词库文件（按文件名排序；忽略 `.disabled` 等其他后缀）。
fn layer_files(dir: Option<&str>) -> Vec<std::path::PathBuf> {
    let Some(dir) = dir else { return Vec::new() };
    let Ok(read_dir) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut files: Vec<_> = read_dir
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.is_file()
                && p.extension()
                    .and_then(|x| x.to_str())
                    .is_some_and(|x| {
                        matches!(
                            x.to_ascii_lowercase().as_str(),
                            "tsv" | "txt" | "yaml" | "yml" | "scel" | "ifd"
                        )
                    })
        })
        .collect();
    files.sort();
    files
}

fn file_signature(path: &Path) -> String {
    let meta = std::fs::metadata(path).ok();
    let len = meta.as_ref().map(|m| m.len()).unwrap_or(0);
    let modified = meta
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("{}:{len}:{modified}", path.display())
}

/// 基础词库 + 词包目录：支持 `.tsv`/`.txt`（可自动注音）、Rime `.dict.yaml`/`.yaml`、
/// 搜狗细胞词库 `.scel` 及 `.ifd` 二进制词典；同词同音取较大词频（词包只补词、抬词频）。
fn load_layered(base_path: Option<&str>, layers_dir: Option<&str>) -> Arc<Dictionary> {
    let files = layer_files(layers_dir);
    // 字级搭配模型：基础词库旁边的 base.lm（没有就只用词频）
    let lm_path = base_path.map(|p| Path::new(p).with_file_name("base.lm"));
    let mut signature = base_path.map(|p| file_signature(Path::new(p))).unwrap_or_default();
    if let Some(lm) = &lm_path {
        signature.push('|');
        signature.push_str(&file_signature(lm));
    }
    for f in &files {
        signature.push('|');
        signature.push_str(&file_signature(f));
    }
    if let Ok(mut cache) = DICT_CACHE.lock() {
        if let Some((sig, dict)) = cache.as_ref() {
            if *sig == signature {
                return dict.clone();
            }
        }
        // 缓存失效时先释放旧词库，避免新旧两份同时驻留内存触发 iOS Jetsam 峰值。
        *cache = None;
    }
    let mut dict = base_path
        .and_then(|p| std::fs::read(p).ok())
        .and_then(|b| Dictionary::from_bytes(&b).ok())
        .unwrap_or_else(Dictionary::embedded);
    // 直接 mmap 只读映射 base.lm（零堆拷贝、零脏内存峰值）
    if let Some(lm) = lm_path
        .as_deref()
        .and_then(|p| liana_dict::lm::Collocations::from_file(p).ok())
    {
        dict.set_collocations(Some(Arc::new(lm)));
    }
    let mut merged = false;
    for f in &files {
        if let Ok(bytes) = std::fs::read(f) {
            let (layer, _) =
                liana_dict::import::parse_auto(f, &bytes, &dict, LAYER_DEFAULT_FREQ);
            if !layer.is_empty() {
                dict.merge(&layer);
                merged = true;
            }
        }
    }
    if merged {
        dict.compact();
    }
    let dict = Arc::new(dict);
    if let Ok(mut cache) = DICT_CACHE.lock() {
        *cache = Some((signature, dict.clone()));
    }
    dict
}

/// 释放进程级词典与重排模型缓存（供移动端 `didReceiveMemoryWarning` 调用；
/// 存活会话继续持有各自 `Arc` 直到会话释放）。
#[unsafe(no_mangle)]
pub extern "C" fn liana_clear_caches() {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Ok(mut cache) = DICT_CACHE.lock() {
            *cache = None;
        }
        #[cfg(feature = "rerank")]
        if let Ok(mut cache) = RERANK_CACHE.lock() {
            cache.clear();
            cache.shrink_to_fit();
        }
    }));
}

/// 基础词库 + 词包目录（如 `~/Library/Application Support/Liana/dicts`，里面是本机应用名等词包）。
/// 进程内共享同一份词库，文件变化后新建的会话自动用上新词库。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_new_with_layers(
    mode: *const c_char,
    dict_path: *const c_char,
    layers_dir: *const c_char,
) -> *mut LianaSession {
    let mode = unsafe { cstr(mode) };
    let path = unsafe { cstr(dict_path) };
    let layers = unsafe { cstr(layers_dir) };
    catch_unwind(AssertUnwindSafe(|| {
        let dict = load_layered(path.as_deref(), layers.as_deref());
        Box::into_raw(Box::new(LianaSession::new_for(
            dict,
            mode.as_deref(),
            path.as_deref(),
        )))
    }))
    .unwrap_or(std::ptr::null_mut())
}

/// 刷新共享词库缓存并热替换当前会话词典（词库启停/导入后立即生效，无需重启输入法）。
/// 返回重载后的总词条数；失败返回 -1。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_reload_dict(
    session: *mut LianaSession,
    dict_path: *const c_char,
    layers_dir: *const c_char,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let path = unsafe { cstr(dict_path) };
    let layers = unsafe { cstr(layers_dir) };
    guard_int(|| {
        let dict = load_layered(path.as_deref(), layers.as_deref());
        let count = dict.entry_count() as i32;
        let session = unsafe { &mut *session };
        session.inner.set_dictionary(dict);
        count
    })
}

/// 当前会话词典统计 JSON：`{"keys":...,"entries":...,"hasLm":true/false,"lmEntries":...}`。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_dict_stats_json(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        let dict = session.inner.dictionary();
        let lm_entries = dict.collocations().map(|lm| lm.len()).unwrap_or(0);
        let json = format!(
            "{{\"keys\":{},\"entries\":{},\"hasLm\":{},\"lmEntries\":{}}}",
            dict.key_count(),
            dict.entry_count(),
            if lm_entries > 0 { "true" } else { "false" },
            lm_entries
        );
        into_c(json)
    })
}

/// 导入/校验外部词库（支持 `.scel` / `.dict.yaml` / `.yaml` / `.tsv` / `.txt` / `.ifd`），
/// 若提供 `dest_tsv_path` 则以标准 TSV 落盘（加快后续启动加载速度）。
/// 返回 JSON 导入报告 `{"total":...,"imported":...,"skipped":...,"errors":[...]}`。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_import_dict_file(
    src_path: *const c_char,
    dest_tsv_path: *const c_char,
    base_dict_path: *const c_char,
) -> *mut c_char {
    let src = unsafe { cstr(src_path) };
    let dest = unsafe { cstr(dest_tsv_path) };
    let base_path = unsafe { cstr(base_dict_path) };
    guard_ptr(|| {
        let report_json = |total: usize, imported: usize, skipped: usize, errors: &[String]| {
            let mut out = format!(
                "{{\"total\":{total},\"imported\":{imported},\"skipped\":{skipped},\"errors\":["
            );
            for (i, e) in errors.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push('"');
                out.push_str(&json_escape(e));
                out.push('"');
            }
            out.push_str("]}");
            into_c(out)
        };
        let Some(src) = src else {
            return report_json(0, 0, 1, &["源文件路径为空".to_string()]);
        };
        let bytes = match std::fs::read(&src) {
            Ok(b) => b,
            Err(e) => {
                return report_json(0, 0, 1, &[format!("无法读取文件: {e}")]);
            }
        };
        // 若共享缓存已有主词典直接复用，避免无谓重读 10MB base.ifd。
        let cached_base = DICT_CACHE
            .lock()
            .ok()
            .and_then(|c| c.as_ref().map(|(_, d)| d.clone()));
        let base_dict = cached_base.unwrap_or_else(|| {
            Arc::new(
                base_path
                    .as_deref()
                    .and_then(|p| std::fs::read(p).ok())
                    .and_then(|b| Dictionary::from_bytes(&b).ok())
                    .unwrap_or_else(Dictionary::embedded),
            )
        });
        let (parsed, mut report) = liana_dict::import::parse_auto(
            Path::new(&src),
            &bytes,
            &base_dict,
            LAYER_DEFAULT_FREQ,
        );
        if let Some(dest) = dest.filter(|s| !s.is_empty()) {
            if parsed.is_empty() {
                if report.errors.is_empty() {
                    report.errors.push("未解析到任何有效词条".to_string());
                }
            } else {
                if let Some(parent) = Path::new(&dest).parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                if let Err(e) = std::fs::write(&dest, parsed.to_tsv()) {
                    report.errors.push(format!("写入词库失败: {e}"));
                }
            }
        }
        report_json(report.total, report.imported, report.skipped, &report.errors)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_free(session: *mut LianaSession) {
    if session.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(unsafe { Box::from_raw(session) });
    }));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_feed(
    session: *mut LianaSession,
    utf8_char: *const c_char,
) -> i32 {
    if session.is_null() {
        return 0;
    }
    let s = unsafe { cstr(utf8_char) };
    guard_int(|| {
        let Some(ch) = s.as_deref().and_then(|x| x.chars().next()) else {
            return 0;
        };
        let session = unsafe { &mut *session };
        i32::from(session.inner.feed(ch))
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_backspace(session: *mut LianaSession) -> i32 {
    if session.is_null() {
        return 0;
    }
    guard_int(|| {
        let session = unsafe { &mut *session };
        i32::from(session.inner.backspace())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_clear(session: *mut LianaSession) {
    if session.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let session = unsafe { &mut *session };
        session.inner.clear();
    }));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_reset_context(session: *mut LianaSession) {
    if session.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let session = unsafe { &mut *session };
        session.inner.reset_context();
    }));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_set_mode(
    session: *mut LianaSession,
    mode: *const c_char,
) -> i32 {
    if session.is_null() {
        return 0;
    }
    let id = unsafe { cstr(mode) };
    guard_int(|| {
        let Some(id) = id.as_deref() else {
            return 0;
        };
        let session = unsafe { &mut *session };
        if session.inner.set_language(id) { 1 } else { 0 }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_mode(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        into_c(session.inner.language().to_string())
    })
}

/// 内置语言清单（JSON 数组）：`[{"id","label","policy"}]`。
/// id 可直接交给 `liana_set_mode`；policy 是该语言的输入闸门（ascii/unicode）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_languages() -> *mut c_char {
    guard_ptr(|| {
        let mut out = String::from("[");
        for (i, (id, label, policy)) in builtin_languages().iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&format!(
                "{{\"id\":\"{}\",\"label\":\"{}\",\"policy\":\"{}\"}}",
                json_escape(id),
                json_escape(label),
                json_escape(policy)
            ));
        }
        out.push(']');
        into_c(out)
    })
}

/// 目标语言候选开关（目前只有 `en`；传空串或 `off` 关闭）。
///
/// 打开后中文候选照常排在最前，目标语言的词义追加在候选栏末尾——
/// 「打中文，候选里直接出英文」的那条通道。返回 1 表示设置成功。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_set_target_language(
    session: *mut LianaSession,
    lang: *const c_char,
) -> i32 {
    if session.is_null() {
        return 0;
    }
    let lang = unsafe { cstr(lang) };
    guard_int(|| {
        let session = unsafe { &mut *session };
        i32::from(
            session
                .inner
                .set_target_language(lang.as_deref().unwrap_or_default()),
        )
    })
}

/// 当前目标语言（"en" 或空串）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_target_language(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        into_c(session.inner.target_language().unwrap_or_default().to_string())
    })
}

/// 是否处于组合态：只读缓冲，不生成 JSON；前端每次按键的快路径。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_has_composition(session: *mut LianaSession) -> i32 {
    if session.is_null() {
        return 0;
    }
    guard_int(|| i32::from(!unsafe { &*session }.inner.buffer().is_empty()))
}

/// 简繁显示开关：非 0 表示候选转成繁体。返回 1 表示设置成功。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_set_traditional(session: *mut LianaSession, on: i32) -> i32 {
    if session.is_null() {
        return 0;
    }
    guard_int(|| {
        let session = unsafe { &mut *session };
        session.inner.set_traditional(on != 0);
        1
    })
}

/// 当前是否繁体显示。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_traditional(session: *mut LianaSession) -> i32 {
    if session.is_null() {
        return 0;
    }
    guard_int(|| {
        let session = unsafe { &*session };
        i32::from(session.inner.traditional())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_composition_json(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        into_c(composition_json(&session.inner))
    })
}

/// 上屏后的离线联想词 JSON 数组（格式与 `composition.candidates` 一致）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_predictions_json(
    session: *mut LianaSession,
    limit: u32,
) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        let preds = session.inner.predictions(limit.clamp(1, 30) as usize);
        let mut out = String::with_capacity(16 + preds.len() * 48);
        append_candidates_json(&preds, &mut out);
        into_c(out)
    })
}

/// 把中文候选翻成一行目标语言（en/ja/ko/fr/de/es/ru）。
/// 返回的字符串由调用方用 `liana_free_string` 释放；语言码不认识或文本为空时返回空串。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_translate(text: *const c_char, lang: *const c_char) -> *mut c_char {
    if text.is_null() || lang.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let text = unsafe { std::ffi::CStr::from_ptr(text) }.to_string_lossy();
        let code = unsafe { std::ffi::CStr::from_ptr(lang) }.to_string_lossy();
        match liana_gloss::Lang::from_code(&code) {
            Some(lang) => into_c(liana_gloss::Glossary::shared().translate(&text, lang)),
            None => into_c(String::new()),
        }
    })
}

/// 把第 `index` 个候选提到第一位（同层内换位，不改学习记录）；返回 1 表示换了位置。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_promote(session: *mut LianaSession, index: u32) -> i32 {
    if session.is_null() {
        return 0;
    }
    guard_int(|| {
        let session = unsafe { &mut *session };
        i32::from(session.inner.promote(index as usize))
    })
}

/// 钉选候选（微信式「固定到首位」）：同层内置顶并持久化。返回 1 表示已记录。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_pin_candidate(session: *mut LianaSession, text: *const c_char) -> i32 {
    if session.is_null() {
        return 0;
    }
    let text = unsafe { cstr(text) };
    guard_int(|| {
        let session = unsafe { &mut *session };
        let Some(text) = text else { return 0 };
        session.inner.pin_candidate(&text);
        1
    })
}

/// 屏蔽候选（「不再显示这个词」）：多字词才生效；同时清除其个人词频。
/// 返回 1 表示已屏蔽。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_ban_candidate(session: *mut LianaSession, text: *const c_char) -> i32 {
    if session.is_null() {
        return 0;
    }
    let text = unsafe { cstr(text) };
    guard_int(|| {
        let session = unsafe { &mut *session };
        let Some(text) = text else { return 0 };
        i32::from(session.inner.ban_candidate(&text))
    })
}

/// 停顿档模型是否已挂载。返回 1 表示 liana_pause_rerank 可用。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_pause_rerank_ready(session: *mut LianaSession) -> i32 {
    if session.is_null() {
        return 0;
    }
    #[cfg(feature = "rerank")]
    return guard_int(|| {
        let session = unsafe { &*session };
        i32::from(session.inner.pause_rerank_ready())
    });
    #[cfg(not(feature = "rerank"))]
    {
        0
    }
}

/// 停顿接手：用 25M 高精度模型对当前组合态做一次层内融合重排。
/// 返回 1 表示首选变了（前端据此刷新候选窗）；没挂模型/没变化返回 0。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_pause_rerank(session: *mut LianaSession) -> i32 {
    if session.is_null() {
        return 0;
    }
    #[cfg(feature = "rerank")]
    return guard_int(|| {
        let session = unsafe { &mut *session };
        i32::from(session.inner.pause_rerank())
    });
    #[cfg(not(feature = "rerank"))]
    {
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_select(
    session: *mut LianaSession,
    index: u32,
) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &mut *session };
        match session.inner.select(index as usize) {
            Some(text) => into_c(text),
            None => std::ptr::null_mut(),
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_commit_raw(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &mut *session };
        match session.inner.commit_raw() {
            Some(text) => into_c(text),
            None => std::ptr::null_mut(),
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_user_export(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        into_c(session.inner.user_model().export_tsv())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_user_import(
    session: *mut LianaSession,
    tsv: *const c_char,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let tsv = unsafe { cstr(tsv) };
    guard_int(|| {
        let Some(tsv) = tsv else { return -1 };
        let session = unsafe { &mut *session };
        session.inner.user_model_mut().import_tsv(&tsv) as i32
    })
}

/// 外部文本上屏（语音等）的学习入口：记词并更新二元组上下文。
/// 成功返回 0，参数无效返回 -1。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_record_commit(
    session: *mut LianaSession,
    text: *const c_char,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let text = unsafe { cstr(text) };
    guard_int(|| {
        let Some(text) = text else { return -1 };
        let session = unsafe { &mut *session };
        session.inner.commit_external(&text);
        0
    })
}

/// 导出用户数据备份包（明文 TSV + 版本头 + CRC32）。前端负责加密落盘。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_backup_export(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        into_c(session.inner.export_backup())
    })
}

/// 导入备份包。`merge` 非 0 时同名条目取较大次数；返回条目数，失败返回 -1。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_backup_import(
    session: *mut LianaSession,
    text: *const c_char,
    merge: i32,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let text = unsafe { cstr(text) };
    guard_int(|| {
        let Some(text) = text else { return -1 };
        let session = unsafe { &mut *session };
        match session.inner.import_backup(&text, merge != 0) {
            Ok(n) => n as i32,
            Err(_) => -1,
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_free_string(s: *mut c_char) {
    if s.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(unsafe { CString::from_raw(s) });
    }));
}

#[unsafe(no_mangle)]
pub extern "C" fn liana_version() -> *const c_char {
    static VERSION: &str = concat!(env!("CARGO_PKG_VERSION"), "\0");
    VERSION.as_ptr().cast()
}


fn append_candidates_json(candidates: &[liana_core::Candidate], out: &mut String) {
    out.push('[');
    for (i, c) in candidates.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"text\":\"");
        out.push_str(&json_escape(&c.text));
        out.push_str("\",\"consumed\":");
        out.push_str(&c.consumed.to_string());
        out.push_str(",\"kind\":\"");
        out.push_str(c.kind.id());
        out.push('"');
        if let Some(comment) = &c.comment {
            out.push_str(",\"comment\":\"");
            out.push_str(&json_escape(comment));
            out.push('"');
        }
        if let Some(reading) = c.comment_role.reading_id() {
            out.push_str(",\"reading\":\"");
            out.push_str(reading);
            out.push('"');
        }
        out.push('}');
    }
    out.push(']');
}

fn composition_json(session: &Session) -> String {
    let comp = session.composition();
    // 英文串判定与内核同源（Session::english_like：无全覆盖汉字候选 /
    // 英文词命中 / 标识符 / 网址邮箱分隔符）→ 前端空格原样上屏、
    // 数字键不再选候选（网址/邮箱/版本号直打）。
    let english_like = session.english_like();
    let mut out = String::with_capacity(96 + comp.candidates.len() * 48);
    out.push_str("{\"mode\":\"");
    out.push_str(&json_escape(session.language()));
    out.push_str("\",\"raw\":\"");
    out.push_str(&json_escape(&comp.raw));
    out.push_str("\",\"preedit\":\"");
    out.push_str(&json_escape(&comp.preedit));
    out.push_str("\",\"englishLike\":");
    out.push_str(if english_like { "true" } else { "false" });
    out.push_str(",\"candidates\":");
    append_candidates_json(&comp.candidates, &mut out);
    out.push('}');
    out
}

/// 本地 AI 增强：模型目录 JSON（静态信息，前端用于渲染选择列表）。
#[unsafe(no_mangle)]
pub extern "C" fn liana_ai_catalog_json() -> *mut c_char {
    guard_ptr(|| into_c(liana_ai::catalog_json()))
}

/// 本地 AI 增强：按系统总内存给出每个用途的推荐模型 JSON。
#[unsafe(no_mangle)]
pub extern "C" fn liana_ai_recommend_json(total_ram_mb: u64) -> *mut c_char {
    guard_ptr(|| into_c(liana_ai::recommend_json(total_ram_mb)))
}

/// —— 跨设备同步载荷（liana-sync CRDT 内核）——
/// 前端把同步线文本（PetLink kind 3 帧）灌进 Store，合并后导出用户词频 TSV
/// 直接喂 `liana_user_import`。Store 不持锁：前端单线程顺序调用。

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_new() -> *mut liana_sync::Store {
    catch_unwind(AssertUnwindSafe(|| {
        Box::into_raw(Box::new(liana_sync::Store::new()))
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_free(store: *mut liana_sync::Store) {
    if !store.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| {
            drop(unsafe { Box::from_raw(store) });
        }));
    }
}

/// 应用一段同步线文本，返回成功应用的行数；解析失败返回 -1（内容不变）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_apply_wire(
    store: *mut liana_sync::Store,
    wire: *const c_char,
) -> i32 {
    if store.is_null() {
        return -1;
    }
    let wire = unsafe { cstr(wire) };
    guard_int(|| {
        let Some(wire) = wire else { return -1 };
        let store = unsafe { &mut *store };
        match liana_sync::ops_from_wire(&wire) {
            Ok(ops) => {
                let count = ops.len();
                for op in &ops {
                    store.apply(op);
                }
                count as i32
            }
            Err(_) => -1,
        }
    })
}

/// 导出整个 Store 的线文本（作为回给对端的增量载荷）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_export_wire(store: *mut liana_sync::Store) -> *mut c_char {
    if store.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let store = unsafe { &*store };
        into_c(liana_sync::ops_to_wire(&store.ops()))
    })
}

/// 合并后的用户词频：`word\tfreq` 行，可直接喂 `liana_user_import`。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_wordfreq_tsv(store: *mut liana_sync::Store) -> *mut c_char {
    if store.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let store = unsafe { &*store };
        into_c(store.wordfreq_tsv())
    })
}

/// 合并后的配置快照：JSON 对象 `{"key":"value",...}`，由调用方用 `liana_free_string` 释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_settings_json(store: *mut liana_sync::Store) -> *mut c_char {
    if store.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let store = unsafe { &*store };
        let mut out = String::from("{");
        for (i, (k, v)) in store.settings().into_iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push('"');
            out.push_str(&json_escape(k));
            out.push_str("\":\"");
            out.push_str(&json_escape(v));
            out.push('"');
        }
        out.push('}');
        into_c(out)
    })
}

/// —— 载荷构建：Swift 只传原始值，转义/线格式规则单一留在 Rust ——

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_push_wordfreq(
    store: *mut liana_sync::Store,
    key: *const c_char,
    word: *const c_char,
    delta: i64,
    wall_ms: u64,
    device: *const c_char,
) -> i32 {
    if store.is_null() {
        return -1;
    }
    let (key, word, device) = unsafe { (cstr(key), cstr(word), cstr(device)) };
    guard_int(|| {
        let (Some(key), Some(word), Some(device)) = (key, word, device) else {
            return -1;
        };
        let store = unsafe { &mut *store };
        store.apply(&liana_sync::Op::WordFreq {
            key,
            word,
            delta,
            at: liana_sync::Hlc::new(wall_ms, device),
        });
        1
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_push_setting(
    store: *mut liana_sync::Store,
    key: *const c_char,
    value: *const c_char,
    wall_ms: u64,
    device: *const c_char,
) -> i32 {
    if store.is_null() {
        return -1;
    }
    let (key, value, device) = unsafe { (cstr(key), cstr(value), cstr(device)) };
    guard_int(|| {
        let (Some(key), Some(value), Some(device)) = (key, value, device) else {
            return -1;
        };
        let store = unsafe { &mut *store };
        store.apply(&liana_sync::Op::Setting {
            key,
            value,
            at: liana_sync::Hlc::new(wall_ms, device),
        });
        1
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_sync_push_wordbook(
    store: *mut liana_sync::Store,
    key: *const c_char,
    word: *const c_char,
    freq: u32,
    wall_ms: u64,
    device: *const c_char,
) -> i32 {
    if store.is_null() {
        return -1;
    }
    let (key, word, device) = unsafe { (cstr(key), cstr(word), cstr(device)) };
    guard_int(|| {
        let (Some(key), Some(word), Some(device)) = (key, word, device) else {
            return -1;
        };
        let store = unsafe { &mut *store };
        store.apply(&liana_sync::Op::WordBookAdd {
            key,
            word,
            freq,
            at: liana_sync::Hlc::new(wall_ms, device),
        });
        1
    })
}

/// 扫描插件目录（皮肤/桌宠/词典数据包），返回目录 JSON：
/// `{"packs":[{"id","name","version","kind","authors","description","license","permissions","dir"}],
///   "errors":[{"dir","error"}]}`。坏包跳过不中断。调用方释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_plugin_scan_json(dir: *const c_char) -> *mut c_char {
    let dir = unsafe { cstr(dir) };
    guard_ptr(|| {
        let Some(dir) = dir else {
            return std::ptr::null_mut();
        };
        let (packs, errors) = PluginPack::scan(Path::new(&dir));
        into_c(PluginPack::catalog_json(&packs, &errors))
    })
}

/// 输入统计总结（全为计数，零内容）：返回指标 JSON：
/// `{"speed_cpm","accuracy","kcal","saved_keys","voice_chars","deletes","enters",
///   "stare_max_secs","top1_rate","base_top1_rate","reselect_rate"}`。
/// 后四项为 E3 评估层：首选命中率 / 反事实首选命中率 / 重选率（百分数，
/// 无选词时为 0；反事实 = 剔除学习修正的基线排序，两者之差即学习收益）。
#[unsafe(no_mangle)]
pub extern "C" fn liana_stats_digest_json(
    chars: u64,
    keys: u64,
    deletes: u64,
    enters: u64,
    saved_keys: u64,
    voice_chars: u64,
    active_secs: u64,
    stare_max_secs: u64,
    selections: u64,
    top1_hits: u64,
    base_top1_hits: u64,
    reselects: u64,
) -> *mut c_char {
    guard_ptr(|| {
        let digest = liana_engine::stats::Digest::compute(&liana_engine::stats::DayStats {
            chars,
            keys,
            deletes,
            enters,
            saved_keys,
            voice_chars,
            active_secs,
            stare_max_secs,
            selections,
            top1_hits,
            base_top1_hits,
            reselects,
        });
        into_c(digest.to_json())
    })
}

// ──────────────────── 知你自进化（ADR-0008 决策层） ────────────────────

#[unsafe(no_mangle)]
pub extern "C" fn liana_evolution_new() -> *mut LianaEvolution {
    catch_unwind(AssertUnwindSafe(|| {
        Box::into_raw(Box::new(LianaEvolution {
            inner: EvolutionMemory::new(),
        }))
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_free(memory: *mut LianaEvolution) {
    if memory.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(unsafe { Box::from_raw(memory) });
    }));
}

/// 记录一次奖励：reward_x100 ∈ {100 选词, 150 重选, -200 删除, 60 次选}。
/// lex_window 为最近上屏文本；app 可为空串；hour 0-23；now Unix 秒。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_reward(
    memory: *mut LianaEvolution,
    word: *const c_char,
    lex_window: *const c_char,
    app: *const c_char,
    hour: u32,
    reward_x100: i32,
    now: u64,
) -> i32 {
    if memory.is_null() {
        return 0;
    }
    let (word, lex, app) = unsafe { (cstr(word), cstr(lex_window), cstr(app)) };
    guard_int(|| {
        let Some(word) = word else { return 0 };
        let lex = lex.unwrap_or_default();
        let app = app.unwrap_or_default();
        let features = evolution::context_features(&lex, if app.is_empty() { None } else { Some(&app) }, hour);
        let features = [features, evolution::topic_features(&lex, 3)].concat();
        let memory = unsafe { &mut *memory };
        memory.inner.reward(&word, &features, reward_x100 as f32 / 100.0, now);
        1
    })
}

/// 候选重排：输入 `[{"text":"现","score":10.5},...]`，
/// 输出按修正后分数降序的 `[{"text":..,"score":..,"delta":..},...]`。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_adjust_json(
    memory: *mut LianaEvolution,
    candidates_json: *const c_char,
    lex_window: *const c_char,
    app: *const c_char,
    hour: u32,
    now: u64,
) -> *mut c_char {
    if memory.is_null() {
        return std::ptr::null_mut();
    }
    let (cands, lex, app) = unsafe { (cstr(candidates_json), cstr(lex_window), cstr(app)) };
    guard_ptr(|| {
        let Some(cands) = cands else { return std::ptr::null_mut() };
        let lex = lex.unwrap_or_default();
        let app = app.unwrap_or_default();
        let mut features =
            evolution::context_features(&lex, if app.is_empty() { None } else { Some(&app) }, hour);
        features.extend(evolution::topic_features(&lex, 3));
        let ranked = unsafe { &*memory }.inner.rank(&parse_candidates(&cands), &features, now);
        let mut out = String::from("[");
        for (i, (text, score, delta)) in ranked.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            let safe_score = if score.is_finite() { *score } else { 0.0 };
            let safe_delta = if delta.is_finite() { *delta } else { 0.0 };
            out.push_str(&format!(
                "{{\"text\":\"{}\",\"score\":{:.3},\"delta\":{:.3}}}",
                json_escape(text),
                safe_score,
                safe_delta
            ));
        }
        out.push(']');
        into_c(out)
    })
}

/// 决策轨道：这个词在该上下文里的贡献特征 [{"feature":..,"affinity":..},...]。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_explain_json(
    memory: *mut LianaEvolution,
    word: *const c_char,
    lex_window: *const c_char,
    app: *const c_char,
    hour: u32,
    now: u64,
) -> *mut c_char {
    if memory.is_null() {
        return std::ptr::null_mut();
    }
    let (word, lex, app) = unsafe { (cstr(word), cstr(lex_window), cstr(app)) };
    guard_ptr(|| {
        let Some(word) = word else { return std::ptr::null_mut() };
        let lex = lex.unwrap_or_default();
        let app = app.unwrap_or_default();
        let mut features =
            evolution::context_features(&lex, if app.is_empty() { None } else { Some(&app) }, hour);
        features.extend(evolution::topic_features(&lex, 3));
        let trail = unsafe { &*memory }.inner.explain(&word, &features, now);
        let mut out = String::from("[");
        for (i, (f, a)) in trail.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            let safe_a = if a.is_finite() { *a } else { 0.0 };
            out.push_str(&format!(
                "{{\"feature\":\"{}\",\"affinity\":{:.3}}}",
                json_escape(f),
                safe_a
            ));
        }
        out.push(']');
        into_c(out)
    })
}

/// 学习账本 TSV 导出/导入（词\t特征\t亲和度\t观察数\t最后触摸）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_export(memory: *mut LianaEvolution) -> *mut c_char {
    if memory.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let memory = unsafe { &*memory };
        into_c(memory.inner.export_tsv())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_import(
    memory: *mut LianaEvolution,
    tsv: *const c_char,
) -> i32 {
    if memory.is_null() {
        return -1;
    }
    let tsv = unsafe { cstr(tsv) };
    guard_int(|| {
        let Some(tsv) = tsv else { return -1 };
        let memory = unsafe { &mut *memory };
        memory.inner.import_tsv(&tsv) as i32
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_forget_all(memory: *mut LianaEvolution) {
    if memory.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        unsafe { &mut *memory }.inner.forget_all();
    }));
}

// ──────────── 知你教学层接线（ADR-0008 E1，会话侧共享账本） ────────────

/// 同步决策上下文与开关：`app` 可为空串；`hour` 0-23；`enabled` 非 0 开学习；
/// `now`（Unix 秒）同时刷新重排衰减时钟。返回 1 表示已设置。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_set_evolution_context(
    session: *mut LianaSession,
    app: *const c_char,
    hour: u32,
    enabled: i32,
    now: u64,
) -> i32 {
    if session.is_null() {
        return 0;
    }
    let app = unsafe { cstr(app) };
    guard_int(|| {
        let session = unsafe { &mut *session };
        session
            .inner
            .set_evolution_context(app.as_deref(), hour, enabled != 0, now);
        1
    })
}

/// 前端确认一次选词：`alt_rank` 非 0 表示数字键选了第 2+ 候选（+0.6），
/// 否则正常选词（+1.0）；删除后的窗口内重选自动升级为强正（+1.5）。
/// 必须在 `liana_select` 成功后调用一次；返回 1 表示已记账。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_note_selection(
    session: *mut LianaSession,
    alt_rank: i32,
    now: u64,
) -> i32 {
    if session.is_null() {
        return 0;
    }
    guard_int(|| {
        let session = unsafe { &mut *session };
        session.inner.note_selection(alt_rank != 0, now);
        1
    })
}

/// 前端看到无组合态的删除键：按「选了又删」记强负（−2）并武装重选期待。
/// 窗口外、重复删除或无上次选词时静默忽略。返回 1 表示已记账。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_note_delete(session: *mut LianaSession, now: u64) -> i32 {
    if session.is_null() {
        return 0;
    }
    guard_int(|| {
        let session = unsafe { &mut *session };
        session.inner.note_delete(now);
        1
    })
}

/// 取走最近一次选词的评估（E3 反事实对比）：
/// `{"actualTop1":bool,"baseTop1":bool,"reselect":bool,"altRank":bool}`；
/// 无待取评估时返回 NULL。必须在 note_selection 之后调用。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_eval_json(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &mut *session };
        let Some(e) = session.inner.take_selection_eval() else {
            return std::ptr::null_mut();
        };
        into_c(format!(
            "{{\"actualTop1\":{},\"baseTop1\":{},\"reselect\":{},\"altRank\":{}}}",
            e.actual_top1, e.base_top1, e.reselect, e.alt_rank
        ))
    })
}

/// 共享账本 TSV 导出/导入/清空（与 E0 独立句柄同格式，经会话访问进程单例）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_session_export(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        into_c(session.inner.export_evolution())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_session_import(
    session: *mut LianaSession,
    tsv: *const c_char,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let tsv = unsafe { cstr(tsv) };
    guard_int(|| {
        let Some(tsv) = tsv else { return -1 };
        let session = unsafe { &mut *session };
        session.inner.import_evolution(&tsv) as i32
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_evolution_session_forget(session: *mut LianaSession) {
    if session.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        unsafe { &mut *session }.inner.forget_evolution();
    }));
}

// ──────────── 知你喂食层（ADR-0008 E2）：术语提炼 + 营养库 ────────────

/// 术语提炼（纯函数）：输入文档文本，输出
/// `[{"term":"县政府","count":5},...]`（次数降序，上限 50）。调用方释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_feed_extract_json(text: *const c_char) -> *mut c_char {
    let text = unsafe { cstr(text) };
    guard_ptr(|| {
        let Some(text) = text else {
            return std::ptr::null_mut();
        };
        let terms = liana_engine::feed::extract_terms(&text);
        let mut out = String::from("[");
        for (i, (term, count)) in terms.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&format!(
                "{{\"term\":\"{}\",\"count\":{}}}",
                json_escape(term),
                count
            ));
        }
        out.push(']');
        into_c(out)
    })
}

/// 喂入一条营养词：按键串由内核按词典读音派生；返回 1 表示已入库。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_nutrition_add(
    session: *mut LianaSession,
    term: *const c_char,
    source: *const c_char,
    strength: u32,
    now: u64,
) -> i32 {
    if session.is_null() {
        return 0;
    }
    let (term, source) = unsafe { (cstr(term), cstr(source)) };
    guard_int(|| {
        let Some(term) = term else { return 0 };
        let session = unsafe { &mut *session };
        i32::from(session.inner.nutrition_add(&term, source.as_deref().unwrap_or(""), strength, now))
    })
}

/// 营养库列举（按加入时间倒序）：
/// `[{"term":..,"keys":..,"source":..,"strength":..,"addedAt":..},...]`。调用方释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_nutrition_list_json(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        let mut out = String::from("[");
        for (i, (term, e)) in session.inner.nutrition().list().iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&format!(
                "{{\"term\":\"{}\",\"keys\":\"{}\",\"source\":\"{}\",\"strength\":{},\"addedAt\":{}}}",
                json_escape(term),
                json_escape(&e.keys),
                json_escape(&e.source),
                e.strength,
                e.added_at
            ));
        }
        out.push(']');
        into_c(out)
    })
}

/// 忘记一条营养词：返回 1 表示存在过并已删除。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_nutrition_forget(
    session: *mut LianaSession,
    term: *const c_char,
) -> i32 {
    if session.is_null() {
        return 0;
    }
    let term = unsafe { cstr(term) };
    guard_int(|| {
        let Some(term) = term else { return 0 };
        let session = unsafe { &mut *session };
        i32::from(session.inner.nutrition_forget(&term))
    })
}

/// 清空营养库。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_nutrition_forget_all(session: *mut LianaSession) {
    if session.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        unsafe { &mut *session }.inner.nutrition_forget_all();
    }));
}

/// 营养库 TSV 导出/导入（词\t按键串\t出处\t强度\t加入时间）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_nutrition_export(session: *mut LianaSession) -> *mut c_char {
    if session.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let session = unsafe { &*session };
        into_c(session.inner.nutrition_export())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_nutrition_import(
    session: *mut LianaSession,
    tsv: *const c_char,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let tsv = unsafe { cstr(tsv) };
    guard_int(|| {
        let Some(tsv) = tsv else { return -1 };
        let session = unsafe { &mut *session };
        session.inner.nutrition_import(&tsv) as i32
    })
}

// ──────────────────── 每应用中英模式记忆 ────────────────────
#[unsafe(no_mangle)]
pub extern "C" fn liana_app_mode_new() -> *mut LianaAppMode {
    catch_unwind(AssertUnwindSafe(|| {
        Box::into_raw(Box::new(LianaAppMode {
            inner: AppModeMemory::new(),
        }))
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_free(memory: *mut LianaAppMode) {
    if memory.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(unsafe { Box::from_raw(memory) });
    }));
}

/// 记录一次信号：`zh` 非 0 表示中文侧，`strong` 非 0 表示手动切换（Shift/菜单），
/// 否则为上屏弱信号；`now` 为 Unix 秒。返回 1 表示已记录（应用 id 非法时为 0）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_observe(
    memory: *mut LianaAppMode,
    app_id: *const c_char,
    zh: i32,
    strong: i32,
    now: u64,
) -> i32 {
    if memory.is_null() {
        return 0;
    }
    let app = unsafe { cstr(app_id) };
    guard_int(|| {
        let Some(app) = app else { return 0 };
        let memory = unsafe { &mut *memory };
        i32::from(memory.inner.observe_chinese(&app, zh != 0, strong != 0, now))
    })
}

/// 记录一次信号（按语言 id）：lang 为 zh/ja/en/ko/es...；strong 非 0 为手动切换。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_observe_lang(
    memory: *mut LianaAppMode,
    app_id: *const c_char,
    lang: *const c_char,
    strong: i32,
    now: u64,
) -> i32 {
    if memory.is_null() {
        return 0;
    }
    let app = unsafe { cstr(app_id) };
    let lang = unsafe { cstr(lang) };
    guard_int(|| {
        let (Some(app), Some(lang)) = (app, lang) else { return 0 };
        let memory = unsafe { &mut *memory };
        i32::from(memory.inner.observe(&app, &lang, strong != 0, now))
    })
}

/// 该应用现在最该用哪种语言？返回语言 id（调用方释放），NULL = 样本不足不干预。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_decide_lang(
    memory: *mut LianaAppMode,
    app_id: *const c_char,
    now: u64,
) -> *mut c_char {
    if memory.is_null() {
        return std::ptr::null_mut();
    }
    let app = unsafe { cstr(app_id) };
    guard_ptr(|| {
        let Some(app) = app else { return std::ptr::null_mut() };
        let memory = unsafe { &*memory };
        match memory.inner.decide(&app, now) {
            Some(lang) => into_c(lang.to_string()),
            None => std::ptr::null_mut(),
        }
    })
}

/// 该应用现在该用中文还是英文？返回 1 = 中文，0 = 英文，-1 = 样本不足不干预。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_decide(
    memory: *mut LianaAppMode,
    app_id: *const c_char,
    now: u64,
) -> i32 {
    if memory.is_null() {
        return -1;
    }
    let app = unsafe { cstr(app_id) };
    guard_int(|| {
        let Some(app) = app else { return -1 };
        let memory = unsafe { &*memory };
        match memory.inner.decide_chinese(&app, now) {
            Some(true) => 1,
            Some(false) => 0,
            None => -1,
        }
    })
}

/// 忘记单个应用的偏好。返回 1 表示存在过并已删除。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_forget(
    memory: *mut LianaAppMode,
    app_id: *const c_char,
) -> i32 {
    if memory.is_null() {
        return 0;
    }
    let app = unsafe { cstr(app_id) };
    guard_int(|| {
        let Some(app) = app else { return 0 };
        let memory = unsafe { &mut *memory };
        i32::from(memory.inner.forget(&app))
    })
}

/// 清空全部学习结果（关闭学习开关时调用，不留数据）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_forget_all(memory: *mut LianaAppMode) {
    if memory.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let memory = unsafe { &mut *memory };
        memory.inner.forget_all();
    }));
}

/// 导出学习结果 TSV（前端负责持久化；只含 bundle id 与票数，无按键内容）。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_export(memory: *mut LianaAppMode) -> *mut c_char {
    if memory.is_null() {
        return std::ptr::null_mut();
    }
    guard_ptr(|| {
        let memory = unsafe { &*memory };
        into_c(memory.inner.export_tsv())
    })
}

/// 导入学习结果 TSV，返回导入行数。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_app_mode_import(
    memory: *mut LianaAppMode,
    tsv: *const c_char,
) -> i32 {
    if memory.is_null() {
        return -1;
    }
    let tsv = unsafe { cstr(tsv) };
    guard_int(|| {
        let Some(tsv) = tsv else { return -1 };
        let memory = unsafe { &mut *memory };
        memory.inner.import_tsv(&tsv) as i32
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe fn call_str(f: impl FnOnce() -> *mut c_char) -> Option<String> {
        let p = f();
        if p.is_null() {
            return None;
        }
        let s = unsafe { CStr::from_ptr(p) }.to_str().ok()?.to_string();
        unsafe { liana_free_string(p) };
        Some(s)
    }

    #[test]
    fn end_to_end_via_c_abi() {
        let session = unsafe { liana_new(c"pinyin".as_ptr()) };
        assert!(!session.is_null());
        unsafe {
            for ch in ["n", "i", "h", "a", "o"] {
                let c = CString::new(ch).unwrap();
                assert_eq!(liana_feed(session, c.as_ptr()), 1);
            }
            let json = call_str(|| liana_composition_json(session)).unwrap();
            assert!(json.contains("\"preedit\":\"ni hao\""), "{json}");
            assert!(json.contains("你好"), "{json}");
            assert!(
                json.contains("\"comment\":\"ni hao\",\"reading\":\"exact\""),
                "精确读音应标记 exact: {json}"
            );
            let text = call_str(|| liana_select(session, 0)).unwrap();
            assert_eq!(text, "你好");
            let json = call_str(|| liana_composition_json(session)).unwrap();
            assert!(json.contains("\"raw\":\"\""), "{json}");
            liana_free(session);
        }
    }

    #[test]
    fn null_and_bad_args_are_safe() {
        unsafe {
            assert!(liana_composition_json(std::ptr::null_mut()).is_null());
            assert_eq!(liana_feed(std::ptr::null_mut(), c"a".as_ptr()), 0);
            assert!(liana_select(std::ptr::null_mut(), 0).is_null());
            assert_eq!(liana_set_mode(std::ptr::null_mut(), c"en".as_ptr()), 0);
        }
    }

    #[test]
    fn languages_json_lists_every_builtin() {
        let json = unsafe { call_str(|| liana_languages()) }.unwrap();
        assert!(json.starts_with('[') && json.ends_with(']'), "{json}");
        assert_eq!(json.matches("\"id\":").count(), 9, "{json}");
        for id in ["pinyin", "flypy", "mspy", "zrm", "en", "ja", "ko", "es", "emoji"] {
            assert!(
                json.contains(&format!("\"id\":\"{id}\"")),
                "清单缺 {id}: {json}"
            );
        }
        assert!(json.contains("\"label\":\"日本語\""), "{json}");
        assert!(json.contains("\"label\":\"한국어\""), "{json}");
        assert!(json.contains("\"label\":\"Español\""), "{json}");
        assert!(json.contains("\"id\":\"es\",\"label\":\"Español\",\"policy\":\"unicode\""), "{json}");
        assert!(json.contains("\"policy\":\"ascii\""), "{json}");
    }

    /// 菜单只切界面、内核没切，是这一层最容易犯的错：
    /// `liana_new("ja")` 过去会静默建成拼音会话（Mode 只有四个中文枚举）。
    #[test]
    fn new_honours_registry_language() {
        for id in ["ja", "ko", "es", "en", "flypy", "zrm"] {
            let c = CString::new(id).unwrap();
            let session = unsafe { liana_new(c.as_ptr()) };
            assert!(!session.is_null(), "{id} 建会话失败");
            let mode = unsafe { call_str(|| liana_mode(session)) }.unwrap();
            assert_eq!(mode, id, "liana_new({id}) 建出来的会话语言不是 {id}");
            unsafe { liana_free(session) };
        }
        // 未注册的 id 不该 panic，也不该谎称自己是那门语言：保持拼音兜底。
        let unknown = CString::new("nope").unwrap();
        let session = unsafe { liana_new(unknown.as_ptr()) };
        assert!(!session.is_null());
        let mode = unsafe { call_str(|| liana_mode(session)) }.unwrap();
        assert_eq!(mode, "pinyin", "未知 id 应回落到拼音");
        unsafe { liana_free(session) };
    }

    /// 「打中文，候选里直接出英文」走完 C ABI 全链路。
    #[test]
    fn target_language_via_c_abi() {
        let session = unsafe { liana_new(c"pinyin".as_ptr()) };
        assert!(!session.is_null());
        unsafe {
            for ch in ["n", "i", "h", "a", "o"] {
                let c = CString::new(ch).unwrap();
                liana_feed(session, c.as_ptr());
            }
            let before = call_str(|| liana_composition_json(session)).unwrap();
            assert!(!before.contains("\"comment\":\"EN\""), "默认不该有英文候选");

            assert_eq!(liana_set_target_language(session, c"en".as_ptr()), 1);
            assert_eq!(
                call_str(|| liana_target_language(session)).as_deref(),
                Some("en")
            );
            let after = call_str(|| liana_composition_json(session)).unwrap();
            assert!(after.contains("\"text\":\"hello\""), "没出 hello: {after}");
            assert!(after.contains("\"comment\":\"EN\""), "英文候选没打标签: {after}");
            assert!(after.contains("\"text\":\"你好\""), "中文候选丢了: {after}");

            // 没有词表的语言必须拒绝
            assert_eq!(liana_set_target_language(session, c"ja".as_ptr()), 0);
            assert_eq!(liana_set_target_language(session, c"off".as_ptr()), 1);
            let off = call_str(|| liana_composition_json(session)).unwrap();
            assert!(!off.contains("\"comment\":\"EN\""));
            liana_free(session);
        }
    }

    /// 建出来的日文会话必须真的走日文解码，而不是只有一个正确的 id。
    #[test]
    fn japanese_session_decodes_romaji() {
        let id = CString::new("ja").unwrap();
        let session = unsafe { liana_new(id.as_ptr()) };
        assert!(!session.is_null());
        unsafe {
            for ch in ["n", "i", "h", "o", "n"] {
                let c = CString::new(ch).unwrap();
                assert_eq!(liana_feed(session, c.as_ptr()), 1, "{ch} 未进组合");
            }
            let json = call_str(|| liana_composition_json(session)).unwrap();
            assert!(
                json.contains("日本"),
                "日文会话打 nihon 没出「日本」: {json}"
            );
            liana_free(session);
        }
    }

    #[test]
    fn set_mode_accepts_language_ids_and_reports_them() {
        let session = unsafe { liana_new(c"pinyin".as_ptr()) };
        unsafe {
            assert_eq!(liana_set_mode(session, c"ja".as_ptr()), 1);
            assert_eq!(call_str(|| liana_mode(session)).unwrap(), "ja");
            assert_eq!(liana_set_mode(session, c"nope".as_ptr()), 0, "未注册 id 应失败");
            assert_eq!(call_str(|| liana_mode(session)).unwrap(), "ja");
            liana_free(session);
        }
    }

    #[test]
    fn mode_switch_and_user_tsv_roundtrip() {
        let session = unsafe { liana_new(c"en".as_ptr()) };
        unsafe {
            let m = call_str(|| liana_mode(session)).unwrap();
            assert_eq!(m, "en");
            assert_eq!(liana_set_mode(session, c"flypy".as_ptr()), 1);
            assert_eq!(call_str(|| liana_mode(session)).unwrap(), "flypy");
            assert_eq!(liana_user_import(session, c"你好\t3\n".as_ptr()), 1);
            let tsv = call_str(|| liana_user_export(session)).unwrap();
            assert_eq!(tsv, "你好\t3\n");
            liana_free(session);
        }
    }

    #[test]
    fn traditional_toggle_via_c_abi() {
        let session = unsafe { liana_new(c"pinyin".as_ptr()) };
        unsafe {
            assert_eq!(liana_traditional(session), 0);
            assert_eq!(liana_set_traditional(session, 1), 1);
            assert_eq!(liana_traditional(session), 1);
            for ch in ["x", "u", "e", "x", "i"] {
                let c = CString::new(ch).unwrap();
                liana_feed(session, c.as_ptr());
            }
            let json = call_str(|| liana_composition_json(session)).unwrap();
            assert!(json.contains("學習"), "{json}");
            liana_free(session);
        }
    }

    #[test]
    fn backup_roundtrip_via_c_abi() {
        let a = unsafe { liana_new(c"pinyin".as_ptr()) };
        let b = unsafe { liana_new(c"pinyin".as_ptr()) };
        unsafe {
            assert_eq!(liana_user_import(a, c"你好\t3\n".as_ptr()), 1);
            let pack = call_str(|| liana_backup_export(a)).unwrap();
            assert!(pack.starts_with("#IFBAK1"), "{pack}");

            let c_pack = CString::new(pack).unwrap();
            assert_eq!(liana_backup_import(b, c_pack.as_ptr(), 0), 1);
            assert_eq!(call_str(|| liana_user_export(b)).unwrap(), "你好\t3\n");

            assert_eq!(liana_backup_import(b, c"坏包".as_ptr(), 0), -1);
            assert_eq!(
                liana_backup_import(std::ptr::null_mut(), c_pack.as_ptr(), 0),
                -1
            );
            liana_free(a);
            liana_free(b);
        }
    }

    #[test]
    fn version_is_not_null() {
        let p = liana_version();
        assert!(!p.is_null());
        let v = unsafe { CStr::from_ptr(p) }.to_str().unwrap();
        assert!(!v.is_empty());
    }

    #[test]
    fn ai_catalog_and_recommend_json() {
        let cat = unsafe { call_str(|| liana_ai_catalog_json()) }.unwrap();
        assert!(cat.contains("\"id\":\"whisper-base\""), "{cat}");

        let rec = unsafe { call_str(|| liana_ai_recommend_json(16 * 1024)) }.unwrap();
        assert!(rec.contains("\"kind\":\"speech\""), "{rec}");
        assert!(rec.contains("\"level\":\"suggested\""), "{rec}");
    }

    #[test]
    fn app_mode_memory_via_c_abi() {
        let mem = liana_app_mode_new();
        assert!(!mem.is_null());
        unsafe {
            // 手动切到英文（强信号）→ 判英文；换应用 → 不干预
            assert_eq!(
                liana_app_mode_observe(mem, c"com.apple.Terminal".as_ptr(), 0, 1, 1_000),
                1
            );
            assert_eq!(
                liana_app_mode_decide(mem, c"com.apple.Terminal".as_ptr(), 1_000),
                0
            );
            assert_eq!(
                liana_app_mode_decide(mem, c"com.other.app".as_ptr(), 1_000),
                -1
            );

            // 非法应用 id 被忽略
            assert_eq!(
                liana_app_mode_observe(mem, c"".as_ptr(), 1, 1, 1_000),
                0
            );
            assert_eq!(
                liana_app_mode_observe(mem, c"a\tb".as_ptr(), 1, 1, 1_000),
                0
            );

            // 导出 → 导入另一个实例 → 判定一致
            let tsv = call_str(|| liana_app_mode_export(mem)).unwrap();
            let other = liana_app_mode_new();
            let c_tsv = CString::new(tsv).unwrap();
            assert_eq!(liana_app_mode_import(other, c_tsv.as_ptr()), 1);
            assert_eq!(
                liana_app_mode_decide(other, c"com.apple.Terminal".as_ptr(), 1_000),
                0
            );

            // 忘记后不再判定
            assert_eq!(
                liana_app_mode_forget(other, c"com.apple.Terminal".as_ptr()),
                1
            );
            assert_eq!(
                liana_app_mode_decide(other, c"com.apple.Terminal".as_ptr(), 1_000),
                -1
            );
            liana_app_mode_free(other);
            liana_app_mode_free(mem);
        }
    }

    #[test]
    fn app_mode_null_and_bad_args_are_safe() {
        unsafe {
            assert_eq!(
                liana_app_mode_observe(std::ptr::null_mut(), c"a".as_ptr(), 1, 1, 0),
                0
            );
            assert_eq!(
                liana_app_mode_decide(std::ptr::null_mut(), c"a".as_ptr(), 0),
                -1
            );
            assert_eq!(
                liana_app_mode_forget(std::ptr::null_mut(), c"a".as_ptr()),
                0
            );
            assert!(liana_app_mode_export(std::ptr::null_mut()).is_null());
            assert_eq!(
                liana_app_mode_import(std::ptr::null_mut(), c"x".as_ptr()),
                -1
            );
            liana_app_mode_free(std::ptr::null_mut());
        }
    }

    #[test]
    fn evolution_via_c_abi() {
        let mem = liana_evolution_new();
        assert!(!mem.is_null());
        unsafe {
            let word = CString::new("先").unwrap();
            let lex = CString::new("优先").unwrap();
            let app = CString::new("com.apple.Notes").unwrap();
            let cands = CString::new(
                r#"[{"text":"现","score":10.5},{"text":"先","score":9.0}]"#,
            )
            .unwrap();

            // 一次奖励不足置信
            liana_evolution_reward(mem, word.as_ptr(), lex.as_ptr(), app.as_ptr(), 10, 100, 1_000);
            let out = call_str(|| {
                liana_evolution_adjust_json(mem, cands.as_ptr(), lex.as_ptr(), app.as_ptr(), 10, 1_100)
            })
            .unwrap();
            assert!(out.starts_with("\"text\":\"现\"") || out.contains("\"text\":\"现\""), "{out}");

            // 两次奖励后上浮
            liana_evolution_reward(mem, word.as_ptr(), lex.as_ptr(), app.as_ptr(), 10, 100, 1_200);
            let out = call_str(|| {
                liana_evolution_adjust_json(mem, cands.as_ptr(), lex.as_ptr(), app.as_ptr(), 10, 1_300)
            })
            .unwrap();
            assert!(out.find("\"text\":\"先\"").unwrap() < out.find("\"text\":\"现\"").unwrap(), "{out}");
            assert!(out.contains("\"delta\""), "{out}");

            // 决策轨道
            let trail = call_str(|| {
                liana_evolution_explain_json(mem, word.as_ptr(), lex.as_ptr(), app.as_ptr(), 10, 1_400)
            })
            .unwrap();
            assert!(trail.contains("\"feature\":\"lex:"), "{trail}");

            // 导出/导入回环
            let tsv = call_str(|| liana_evolution_export(mem)).unwrap();
            let other = liana_evolution_new();
            let c_tsv = CString::new(tsv).unwrap();
            assert!(liana_evolution_import(other, c_tsv.as_ptr()) >= 1);
            liana_evolution_forget_all(other);
            liana_evolution_free(other);
            liana_evolution_free(mem);
        }
    }

    #[test]
    fn evolution_null_args_are_safe() {
        unsafe {
            let w = c"先".as_ptr();
            assert_eq!(
                liana_evolution_reward(std::ptr::null_mut(), w, w, w, 0, 100, 0),
                0
            );
            assert!(liana_evolution_adjust_json(std::ptr::null_mut(), w, w, w, 0, 0).is_null());
            assert!(liana_evolution_explain_json(std::ptr::null_mut(), w, w, w, 0, 0).is_null());
            assert!(liana_evolution_export(std::ptr::null_mut()).is_null());
            assert_eq!(liana_evolution_import(std::ptr::null_mut(), w), -1);
            liana_evolution_free(std::ptr::null_mut());
            liana_evolution_forget_all(std::ptr::null_mut());
        }
    }

    /// 取当前组合态首个候选文本（E1 教学序列测试用）。
    unsafe fn first_candidate_text(session: *mut LianaSession) -> Option<String> {
        let json = unsafe { call_str(|| unsafe { liana_composition_json(session) }) }?;
        let key = "\"text\":\"";
        let start = json.find(key)? + key.len();
        let end = json[start..].find('"')? + start;
        Some(json[start..end].to_string())
    }

    unsafe fn feed_str(session: *mut LianaSession, text: &str) {
        for ch in text.chars() {
            let c = CString::new(ch.to_string()).unwrap();
            assert_eq!(unsafe { liana_feed(session, c.as_ptr()) }, 1, "{ch}");
        }
    }

    /// E1 接线：选词奖励跨会话共享（进程单例账本）、删除负奖励、开关、TSV 回环。
    #[test]
    fn evolution_session_wiring_via_c_abi() {
        unsafe {
            let s1 = liana_new(b"pinyin\0".as_ptr().cast());
            let s2 = liana_new(b"pinyin\0".as_ptr().cast());
            assert!(!s1.is_null() && !s2.is_null());
            let app = CString::new("evo.session.test").unwrap();

            // 会话 B 也能看到会话 A 学到的东西：账本是进程单例
            assert_eq!(liana_set_evolution_context(s1, app.as_ptr(), 10, 1, 1_000), 1);
            feed_str(s1, "nihao");
            let top = first_candidate_text(s1).expect("应有候选");

            for t in [1_005u64, 1_010] {
                assert!(!liana_select(s1, 0).is_null());
                assert_eq!(liana_evolution_note_selection(s1, 0, t), 1);
                // E3：每次确认都产出评估，取走即清
                let eval = call_str(|| unsafe { liana_evolution_eval_json(s1) });
                assert!(eval.is_some(), "note_selection 后应有评估");
                assert!(eval.unwrap().contains("\"actualTop1\""));
                feed_str(s1, "nihao");
            }
            assert!(unsafe { liana_evolution_eval_json(s1) }.is_null(), "取走即清");
            let shared = call_str(|| liana_evolution_session_export(s2)).unwrap();
            assert!(
                shared.lines().any(|l| l.starts_with(&format!("{top}\t"))),
                "会话 B 应读到会话 A 的学习: {shared}"
            );

            // 选了又删：负亲和度落账
            assert!(!liana_select(s1, 0).is_null());
            assert_eq!(liana_evolution_note_selection(s1, 0, 1_015), 1);
            assert_eq!(liana_evolution_note_delete(s1, 1_018), 1);
            let tsv = call_str(|| liana_evolution_session_export(s1)).unwrap();
            assert!(
                tsv.lines().any(|l| {
                    l.starts_with(&format!("{top}\t"))
                        && l.split('\t').nth(2).unwrap().parse::<f32>().unwrap() < 0.0
                }),
                "删除应留负亲和度: {tsv}"
            );

            // 关闭学习：选择与删除都不再记账
            let frozen = call_str(|| liana_evolution_session_export(s1)).unwrap();
            assert_eq!(liana_set_evolution_context(s1, app.as_ptr(), 10, 0, 2_000), 1);
            feed_str(s1, "nihao");
            assert!(!liana_select(s1, 0).is_null());
            assert_eq!(liana_evolution_note_selection(s1, 0, 2_005), 1);
            assert_eq!(liana_evolution_note_delete(s1, 2_008), 1);
            assert_eq!(
                call_str(|| liana_evolution_session_export(s1)).unwrap(),
                frozen,
                "关闭后不得新增账目"
            );
            assert_eq!(liana_set_evolution_context(s1, app.as_ptr(), 10, 1, 2_100), 1);

            // 清空 + TSV 导入回环
            let saved = frozen.clone();
            liana_evolution_session_forget(s2);
            assert!(call_str(|| liana_evolution_session_export(s1)).unwrap().is_empty());
            let c_tsv = CString::new(saved).unwrap();
            assert!(liana_evolution_session_import(s1, c_tsv.as_ptr()) >= 1);

            // 空会话指针安全
            assert_eq!(liana_set_evolution_context(std::ptr::null_mut(), app.as_ptr(), 0, 1, 0), 0);
            assert_eq!(liana_evolution_note_selection(std::ptr::null_mut(), 0, 0), 0);
            assert_eq!(liana_evolution_note_delete(std::ptr::null_mut(), 0), 0);
            assert!(liana_evolution_session_export(std::ptr::null_mut()).is_null());
            assert_eq!(liana_evolution_session_import(std::ptr::null_mut(), c_tsv.as_ptr()), -1);
            liana_evolution_session_forget(std::ptr::null_mut());
            assert!(liana_evolution_eval_json(std::ptr::null_mut()).is_null());

            liana_free(s1);
            liana_free(s2);
        }
    }

    /// E2 喂食层：术语提炼 JSON → 喂入营养词 → 按键召回 → 列举/忘记/回环。
    #[test]
    fn nutrition_feed_via_c_abi() {
        unsafe {
            let session = liana_new(b"pinyin\0".as_ptr().cast());
            assert!(!session.is_null());

            // 纯函数提炼：反复出现的词浮出，只出现一次的不给
            let text = CString::new("县政府发布通知，县政府要求落实。").unwrap();
            let json = call_str(|| liana_feed_extract_json(text.as_ptr())).unwrap();
            assert!(json.contains("\"term\":\"县政府\""), "{json}");
            assert!(!json.contains("通知"), "只出现一次不成词: {json}");

            // 喂入营养词（词典单字读音派生按键串）
            let term = CString::new("北京高").unwrap();
            let source = CString::new("会议纪要.txt").unwrap();
            assert_eq!(liana_nutrition_add(session, term.as_ptr(), source.as_ptr(), 2, 1_000), 1);

            // 列举
            let list = call_str(|| liana_nutrition_list_json(session)).unwrap();
            assert!(list.contains("\"term\":\"北京高\""), "{list}");
            assert!(list.contains("\"keys\":\"beijinggao\""), "{list}");
            assert!(list.contains("\"source\":\"会议纪要.txt\""), "{list}");

            // 按键召回：打 beijinggao 应出现北京高
            feed_str(session, "beijinggao");
            let comp = call_str(|| liana_composition_json(session)).unwrap();
            assert!(comp.contains("北京高"), "{comp}");
            liana_clear(session);

            // TSV 回环
            let tsv = call_str(|| liana_nutrition_export(session)).unwrap();
            assert!(tsv.contains("北京高\tbeijinggao"), "{tsv}");
            let c_tsv = CString::new(tsv).unwrap();
            let fresh = liana_new(b"pinyin\0".as_ptr().cast());
            assert_eq!(liana_nutrition_import(fresh, c_tsv.as_ptr()), 1);
            let list2 = call_str(|| liana_nutrition_list_json(fresh)).unwrap();
            assert!(list2.contains("\"term\":\"北京高\""), "{list2}");

            // 忘记
            assert_eq!(liana_nutrition_forget(fresh, term.as_ptr()), 1);
            assert_eq!(liana_nutrition_forget(fresh, term.as_ptr()), 0);
            liana_nutrition_forget_all(fresh);
            assert!(call_str(|| liana_nutrition_list_json(fresh)).unwrap() == "[]");

            // 空指针安全
            let bad = CString::new("x").unwrap();
            assert!(liana_feed_extract_json(std::ptr::null()).is_null());
            assert_eq!(liana_nutrition_add(std::ptr::null_mut(), bad.as_ptr(), bad.as_ptr(), 1, 0), 0);
            assert!(liana_nutrition_list_json(std::ptr::null_mut()).is_null());
            assert_eq!(liana_nutrition_forget(std::ptr::null_mut(), bad.as_ptr()), 0);
            liana_nutrition_forget_all(std::ptr::null_mut());
            assert!(liana_nutrition_export(std::ptr::null_mut()).is_null());
            assert_eq!(liana_nutrition_import(std::ptr::null_mut(), bad.as_ptr()), -1);

            liana_free(session);
            liana_free(fresh);
        }
    }

    #[test]
    fn plugin_scan_via_c_abi() {
        let root = std::env::temp_dir().join(format!("iffi-plugin-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let pack = root.join("skin-x");
        std::fs::create_dir_all(&pack).unwrap();
        std::fs::write(
            pack.join("plugin.json"),
            r#"{"id":"skin-x","name":"X","version":"1.0.0","kind":"skin","permissions":[]}"#,
        )
        .unwrap();
        std::fs::write(pack.join("theme.json"), "{}").unwrap();

        let c_dir = CString::new(root.to_str().unwrap()).unwrap();
        let json = unsafe { call_str(|| liana_plugin_scan_json(c_dir.as_ptr())) }.unwrap();
        assert!(json.contains("\"id\":\"skin-x\""), "{json}");
        assert!(json.contains("\"errors\":[]"), "{json}");

        let c_missing = CString::new("/nonexistent-liana-plugins").unwrap();
        let empty = unsafe { call_str(|| liana_plugin_scan_json(c_missing.as_ptr())) }.unwrap();
        assert!(empty.contains("\"packs\":[]"), "{empty}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn layered_dict_adds_words_and_is_shared() {
        let dir = std::env::temp_dir().join(format!("liana-layers-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("apps.tsv"), "钉钉\tding ding\t3000\n你好世界\n").unwrap();
        let d = dir.to_str().unwrap();
        let a = load_layered(None, Some(d));
        assert!(a.lookup("ding'ding").iter().any(|e| e.word == "钉钉" && e.freq == 3000));
        assert!(a.lookup("ni'hao'shi'jie").iter().any(|e| e.word == "你好世界"));
        // 文件没变：同一份词库
        let b = load_layered(None, Some(d));
        assert!(Arc::ptr_eq(&a, &b));
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// 卡片：把一段文字排成卡片，返回自包含的 HTML（内联 CSS、亮暗跟随系统）。
///
/// 不需要任何模型：规则拆分（编号行 → 事项），所以录完一段话就能出一张卡。
/// 返回的字符串由调用方用 liana_free_string 释放；文本为空时返回空串。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_card_html(text: *const c_char, meta: *const c_char) -> *mut c_char {
    let text = unsafe { cstr(text) };
    let meta = unsafe { cstr(meta) };
    guard_ptr(|| {
        let Some(text) = text else {
            return std::ptr::null_mut();
        };
        let card = liana_card::Card::from_transcript(&text, meta.as_deref());
        into_c(card.to_html())
    })
}

/// 卡片：同一棵树导出的 Markdown。由调用方用 liana_free_string 释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn liana_card_markdown(
    text: *const c_char,
    meta: *const c_char,
) -> *mut c_char {
    let text = unsafe { cstr(text) };
    let meta = unsafe { cstr(meta) };
    guard_ptr(|| {
        let Some(text) = text else {
            return std::ptr::null_mut();
        };
        let card = liana_card::Card::from_transcript(&text, meta.as_deref());
        into_c(card.to_markdown())
    })
}


#[cfg(test)]
mod card_ffi_tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn card_html_round_trips_through_the_c_abi() {
        let text = CString::new("今晚对账\n1. 先注册广告后台\n2. 清点票据").unwrap();
        let meta = CString::new("2026-11-16").unwrap();
        let ptr = unsafe { liana_card_html(text.as_ptr(), meta.as_ptr()) };
        assert!(!ptr.is_null());
        let html = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        unsafe { liana_free_string(ptr) };
        assert!(html.starts_with("<!doctype html>"));
        assert!(html.contains("今晚对账"));
        assert!(html.contains("清点票据"));
        assert!(html.contains("2026-11-16"));
    }

    #[test]
    fn card_markdown_round_trips_through_the_c_abi() {
        let text = CString::new("周会\n- 登录\n- 支付").unwrap();
        let ptr = unsafe { liana_card_markdown(text.as_ptr(), std::ptr::null()) };
        assert!(!ptr.is_null());
        let md = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        unsafe { liana_free_string(ptr) };
        assert!(md.contains("# 周会"));
        assert!(md.contains("## 01 登录"));
        assert!(md.contains("## 02 支付"));
    }

    #[test]
    fn null_text_is_rejected_without_crashing() {
        let ptr = unsafe { liana_card_html(std::ptr::null(), std::ptr::null()) };
        assert!(ptr.is_null());
    }

    #[test]
    fn sync_store_c_abi_round_trips_wordfreq_and_settings() {
        unsafe fn take(ptr: *mut c_char) -> String {
            assert!(!ptr.is_null());
            let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
            unsafe { liana_free_string(ptr) };
            s
        }
        unsafe {
            let a = liana_sync_new();
            let b = liana_sync_new();
            assert!(!a.is_null() && !b.is_null());

            assert_eq!(
                liana_sync_push_wordfreq(
                    a,
                    c"lex".as_ptr(),
                    c"松萝".as_ptr(),
                    3,
                    1000,
                    c"mac".as_ptr()
                ),
                1
            );
            assert_eq!(
                liana_sync_push_setting(
                    a,
                    c"liana.theme".as_ptr(),
                    c"celadon".as_ptr(),
                    1000,
                    c"mac".as_ptr()
                ),
                1
            );
            assert_eq!(
                liana_sync_push_wordfreq(
                    b,
                    c"lex".as_ptr(),
                    c"松萝".as_ptr(),
                    2,
                    2000,
                    c"iphone".as_ptr()
                ),
                1
            );
            assert_eq!(
                liana_sync_push_setting(
                    b,
                    c"liana.theme".as_ptr(),
                    c"pine".as_ptr(),
                    2000,
                    c"iphone".as_ptr()
                ),
                1
            );
            assert_eq!(
                liana_sync_push_wordbook(
                    b,
                    c"songluo".as_ptr(),
                    c"松萝".as_ptr(),
                    800,
                    2000,
                    c"iphone".as_ptr()
                ),
                1
            );

            let wire_a = take(liana_sync_export_wire(a));
            let wire_b = take(liana_sync_export_wire(b));

            let c_wire_b = CString::new(wire_b).unwrap();
            let c_wire_a = CString::new(wire_a).unwrap();
            assert_eq!(liana_sync_apply_wire(a, c_wire_b.as_ptr()), 3);
            assert_eq!(liana_sync_apply_wire(b, c_wire_a.as_ptr()), 2);

            let tsv_a = take(liana_sync_wordfreq_tsv(a));
            let tsv_b = take(liana_sync_wordfreq_tsv(b));
            assert_eq!(tsv_a, "松萝\t5");
            assert_eq!(tsv_b, "松萝\t5");

            let cfg_a = take(liana_sync_settings_json(a));
            let cfg_b = take(liana_sync_settings_json(b));
            assert_eq!(cfg_a, "{\"liana.theme\":\"pine\"}");
            assert_eq!(cfg_b, "{\"liana.theme\":\"pine\"}");

            // 非法线文本与空指针安全拒绝
            assert_eq!(liana_sync_apply_wire(a, c"BAD\tline\n".as_ptr()), -1);
            assert_eq!(
                liana_sync_apply_wire(std::ptr::null_mut(), c"".as_ptr()),
                -1
            );
            assert!(liana_sync_settings_json(std::ptr::null_mut()).is_null());

            liana_sync_free(a);
            liana_sync_free(b);
        }
    }

    #[test]
    fn predictions_reload_stats_and_import_c_abi() {
        let take = |ptr: *mut c_char| -> String {
            assert!(!ptr.is_null());
            let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
            unsafe { liana_free_string(ptr) };
            s
        };
        unsafe {
            let tmp = std::env::temp_dir().join(format!(
                "liana_ffi_dict_test_{}",
                std::process::id()
            ));
            let _ = std::fs::remove_dir_all(&tmp);
            std::fs::create_dir_all(&tmp).unwrap();

            let dir_c = CString::new(tmp.to_str().unwrap()).unwrap();
            let s = liana_new_with_layers(c"pinyin".as_ptr(), std::ptr::null(), dir_c.as_ptr());
            assert!(!s.is_null());

            // 1) 词库统计 JSON
            let stats_before = take(liana_dict_stats_json(s));
            assert!(stats_before.contains("\"entries\":"), "{stats_before}");
            assert!(stats_before.contains("\"hasLm\":"), "{stats_before}");

            // 2) 导入 Rime .dict.yaml 写入层叠目录
            let src_rime = tmp.join("source.dict.yaml.raw");
            std::fs::write(
                &src_rime,
                "---\nname: med\n...\n松萝联想词\tsong luo lian xiang ci\t900\n松萝词库\tsong luo ci ku\t800\n",
            )
            .unwrap();
            let src_yaml = tmp.join("source.dict.yaml");
            std::fs::rename(&src_rime, &src_yaml).unwrap();
            let dest_tsv = tmp.join("med.tsv");
            let src_c = CString::new(src_yaml.to_str().unwrap()).unwrap();
            let dest_c = CString::new(dest_tsv.to_str().unwrap()).unwrap();
            let report = take(liana_import_dict_file(
                src_c.as_ptr(),
                dest_c.as_ptr(),
                std::ptr::null(),
            ));
            assert!(report.contains("\"imported\":2"), "{report}");
            let _ = std::fs::remove_file(&src_yaml);

            // 3) 热重载后立即生效（同一会话即可查到新导入的词并产生联想）
            let count = liana_reload_dict(s, std::ptr::null(), dir_c.as_ptr());
            assert!(count > 0);
            assert_eq!(liana_record_commit(s, c"松萝".as_ptr()), 0);
            let preds = take(liana_predictions_json(s, 9));
            assert!(preds.contains("联想词"), "应联想到刚热重载的新词: {preds}");
            assert!(preds.contains("词库"), "{preds}");

            liana_free(s);
            let _ = std::fs::remove_dir_all(&tmp);
        }
    }
}
