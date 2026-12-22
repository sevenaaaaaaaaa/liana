//! 会话编排：持有输入缓冲、组合态与用户词模型，是平台前端唯一需要打交道的对象。

use std::sync::{Arc, Mutex};

use liana_core::backup::{self, BackupError};
use liana_core::{
    Candidate, CandidateKind, Composition, Decoder, FeedPolicy, LanguagePack, Mode, Registry,
    UserModel,
};
use liana_dict::Dictionary;
use liana_emoji::EmojiDecoder;
use liana_en::EnDecoder;
use liana_ja::JaDecoder;
use liana_pinyin::{Layout, PinyinDecoder};
use liana_radix::RadixDecoder;
use liana_symbol::SymbolDecoder;

use evolution::EvolutionMemory;

#[cfg(feature = "rerank")]
use chinese_ime_lm::{Reranker, SentenceModel};

/// 重排模型句柄（rerank 特性）：FFI 与评测工具加载/共享权重用。
#[cfg(feature = "rerank")]
pub type SentenceModelHandle = SentenceModel;

pub mod app_mode;
pub mod script;
pub mod evolution;
pub mod feed;
pub mod stats;
pub use app_mode::AppModeMemory;

/// 单次组合态最多返回的候选数（前端分页展示；足够覆盖单音节全部常用同音字）。
pub const MAX_CANDIDATES: usize = 120;
/// 中英混输时最多掺入的英文候选数。
const MAX_MIXED_ENGLISH: usize = 5;
/// 候选栏里给目标语言留的格数（"打中文出英文"）：3 条够选，再多就把中文挤下去。
const MAX_TARGET_CANDIDATES: usize = 3;
/// 中英混输里「精确英文词」判定的最短长度（避免 `he`/`an` 这类拼音噪声；3 字词 get/run/map 放行）。
const MIN_EXACT_ENGLISH: usize = 3;
/// 神经重排的上文窗口：最近几段上屏拼接交给模型（上下文窗口强化，P1）。
const RERANK_CONTEXT_SEGMENTS: usize = 3;
/// 上文窗口最多保留几段（旧段淡出）。
const COMMITTED_WINDOW: usize = 8;
/// 神经重排的融合权重：模型分（去均值后）× 权重加进引擎分。与知你重排的
/// ±3 封顶同量级；后续用固定语料评测校准。
#[cfg(feature = "rerank")]
const NEURAL_WEIGHT: f64 = 2.0;
/// 停顿档（25M）的融合权重：高精度模型的意见更可信，权重更高。
#[cfg(feature = "rerank")]
const PAUSE_WEIGHT: f64 = 4.0;

// ——— AI 辅助短语（不做手动短语表，全部自动学习）———
/// 参与合并的最近上屏段数：窗口内的所有后缀组合都会被记一次。
const PHRASE_WINDOW: usize = 3;
/// 短语的按键序列上限，超出不再学（太长的句子复用率低）。
const MAX_PHRASE_KEYS: usize = 14;
/// 短语的字数上限。
const MAX_PHRASE_CHARS: usize = 8;
/// 触发短语补全的最短按键数。
const MIN_PHRASE_QUERY: usize = 3;
/// 按键完全命中时的最低学习次数。
const MIN_PHRASE_EXACT: u32 = 2;
/// 按键只是前缀（补全）时的最低学习次数——门槛更高，避免打一半就被抢。
const MIN_PHRASE_PREFIX: u32 = 3;
/// 短语候选的基础分（对齐整句候选的量级，见 `liana_pinyin` 的打分）。
const PHRASE_SCORE_EXACT: f64 = 18.0;
const PHRASE_SCORE_PREFIX: f64 = 12.0;

// ——— 知你教学层（ADR-0008）序列判定 ———
/// 上屏后多少秒内按下删除，算「选了又删」（强负信号）。
const DELETE_WINDOW_SECS: u64 = 10;
/// 删除后多少秒内的下一次选词，算「纠正后的真实意图」（+1.5）。
const RESELECT_WINDOW_SECS: u64 = 30;

/// 一次选词的评估记录（ADR-0008 E3）：傍晚小结拿它对比「学习开 vs 关」。
///
/// - `actual_top1`：选的是学习重排后的第 1 个候选吗；
/// - `base_top1`：剔除学习修正的基线排序里，这个词也是第 1 吗（反事实）；
///   两者之差就是今天学习的收益。学习关闭时基线 = 实际，收益读作 0。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SelectionEval {
    pub actual_top1: bool,
    pub base_top1: bool,
    pub reselect: bool,
    pub alt_rank: bool,
}

/// 内置英文包：会话共享词表包成语言包，分发不再按枚举分支。
struct EnglishPack {
    inner: Arc<EnDecoder>,
}

impl LanguagePack for EnglishPack {
    fn id(&self) -> &'static str {
        "en"
    }

    fn label(&self) -> &'static str {
        "English"
    }

    fn feed_policy(&self) -> FeedPolicy {
        FeedPolicy::Ascii
    }

    fn decode(&self, input: &str) -> Vec<Candidate> {
        self.inner.decode(input)
    }
}

/// 内置日文包：罗马字 → 假名。M1 的假名 → 汉字换的是这个 id 的实现，调用方不变。
struct JapanesePack;

impl LanguagePack for JapanesePack {
    fn id(&self) -> &'static str {
        "ja"
    }

    fn label(&self) -> &'static str {
        "日本語"
    }

    fn feed_policy(&self) -> FeedPolicy {
        FeedPolicy::Ascii
    }

    fn preedit(&self, input: &str) -> String {
        liana_ja::to_hiragana(input).unwrap_or_else(|| input.to_string())
    }

    fn decode(&self, input: &str) -> Vec<Candidate> {
        JaDecoder.decode(input)
    }
}

/// 内置表情包。
struct EmojiPack;

impl LanguagePack for EmojiPack {
    fn id(&self) -> &'static str {
        "emoji"
    }

    fn label(&self) -> &'static str {
        "表情"
    }

    fn feed_policy(&self) -> FeedPolicy {
        FeedPolicy::Ascii
    }

    fn decode(&self, input: &str) -> Vec<Candidate> {
        EmojiDecoder.candidates(input)
    }
}

/// 中文语言 id：走 PinyinDecoder 路径，其余语言一律走注册表。
const CHINESE_LANGS: [&str; 4] = ["pinyin", "flypy", "mspy", "zrm"];

/// 构造内置语言包表（与会话内的那张表同源）。
fn builtin_packs() -> Registry {
    let mut packs = Registry::new();
    packs.register(Box::new(EnglishPack {
        inner: EnDecoder::embedded_shared(),
    }));
    packs.register(Box::new(JapanesePack));
    packs.register(Box::new(liana_ko::KoreanPack));
    packs.register(Box::new(liana_es::SpanishPack));
    packs.register(Box::new(EmojiPack));
    packs
}

/// 内置语言清单：(id, 菜单名, 输入闸门)。
///
/// 中文四项是特例（走 PinyinDecoder），其余直接从注册表取——
/// 将来加语言只需注册一个包，这份清单自动跟上，前端菜单不必逐端改枚举。
pub fn builtin_languages() -> Vec<(&'static str, &'static str, &'static str)> {
    let mut out = vec![
        ("pinyin", "拼音", "ascii"),
        ("flypy", "小鹤双拼", "ascii"),
        ("mspy", "微软双拼", "ascii"),
        ("zrm", "自然码", "ascii"),
    ];
    let packs = builtin_packs();
    for id in packs.ids() {
        if let Some(p) = packs.get(id) {
            out.push((p.id(), p.label(), p.feed_policy().id()));
        }
    }
    out
}

pub struct Session {
    mode: Mode,
    /// 当前语言 id（真相源）。mode 只在四个内置枚举内有效，
    /// 自定义语言包由注册表承载，与 mode 无关。
    language: &'static str,
    /// 已注册语言包：分发只看这里，不看 match self.mode。
    packs: Registry,
    buffer: String,
    comp: Composition,
    dict: Arc<Dictionary>,
    en: Arc<EnDecoder>,
    symbol: SymbolDecoder,
    radix: RadixDecoder,
    user: UserModel,
    /// 上一个上屏内容，用于二元组预测（只在内存、进程退出即消失）。
    last_committed: Option<String>,
    /// 最近几段上屏的 `(按键, 文本)`，用于自动合成短语。
    recent: Vec<(String, String)>,
    /// 候选是否转成繁体显示（学习与重排始终用简体原文）。
    traditional: bool,
    /// 与 `comp.candidates` 同下标的简体原文，仅在繁体显示时非空。
    origins: Vec<String>,
    /// 目标语言候选（「打中文，候选里直接出英文」）：`Some("en")` 表示在中文候选
    /// 末尾追加英文词义。默认关闭——中文用户不该被英文候选打扰。
    target_language: Option<&'static str>,
    /// 知你账本（ADR-0008）：FFI 注入进程级共享实例，独立使用时是私有账本。
    evolution: Arc<Mutex<EvolutionMemory>>,
    /// 营养库（ADR-0008 喂食层）：营养词的加分与按键召回都从这里出，
    /// 忘记即移除全部效果；跨会话一致性由前端重导入保证。
    nutrition: feed::NutritionLibrary,
    /// 知你学习开关（前端在激活时按用户设置同步）。
    evolution_enabled: bool,
    /// 决策上下文：前台应用 bundle id（前端在激活时同步）。
    evolution_app: Option<String>,
    /// 决策上下文：本地时段桶用的小时（0-23）。
    evolution_hour: u32,
    /// 知你的「当前时刻」缓存：重排衰减用，精度到分钟级足够（半衰 14 天）。
    evolution_now: u64,
    /// 最近一次选词的 (词, 特征)：等前端确认（含越级/删除/重选）后记账。
    pending_selection: Option<(String, Vec<String>)>,
    /// 学习重排前的基线顺序（简体原文，反事实评估用）；无重排语境时为 None。
    base_order: Option<Vec<String>>,
    /// 本次选词待确认的评估：(实际首选命中, 反事实首选命中)。
    pending_eval: Option<(bool, bool)>,
    /// 最近一次确认过的选词评估，前端取走即清。
    last_eval: Option<SelectionEval>,
    /// 上一次已记账的选词与特征：删除负奖励要落回当初的上下文。
    last_selection: Option<(String, Vec<String>)>,
    last_selection_at: u64,
    /// 同一次选词只罚一次删除（连按删除不会叠加负奖励）。
    last_selection_deleted: bool,
    /// 删除已发生，等待重选；附带武装时刻用于过期判定。
    reselect_armed_at: Option<u64>,
    /// 最近提交的文本窗口（最旧在前）：神经重排的上文与后续语境特征用。
    committed_window: Vec<String>,
    /// 神经重排器（rerank 特性）：模型文件运行时加载，缺省不启用。
    #[cfg(feature = "rerank")]
    reranker: Option<Reranker>,
    /// 「停顿接手」档的高精度重排器（25M）：打字停顿时由前端触发一次。
    #[cfg(feature = "rerank")]
    pause_reranker: Option<Reranker>,
}

impl Session {
    pub fn new(dict: Arc<Dictionary>) -> Self {
        Self::with_mode(dict, Mode::Pinyin)
    }

    pub fn with_mode(dict: Arc<Dictionary>, mode: Mode) -> Self {
        let en = EnDecoder::embedded_shared();
        let mut session = Self {
            mode,
            language: mode.id(),
            packs: builtin_packs(),
            buffer: String::new(),
            comp: Composition::default(),
            dict,
            en,
            symbol: SymbolDecoder,
            radix: RadixDecoder,
            user: UserModel::new(),
            last_committed: None,
            recent: Vec::new(),
            traditional: false,
            origins: Vec::new(),
            target_language: None,
            evolution: Arc::new(Mutex::new(EvolutionMemory::new())),
            nutrition: feed::NutritionLibrary::new(),
            evolution_enabled: true,
            evolution_app: None,
            evolution_hour: 0,
            evolution_now: 0,
            pending_selection: None,
            base_order: None,
            pending_eval: None,
            last_eval: None,
            last_selection: None,
            last_selection_at: 0,
            last_selection_deleted: false,
            reselect_armed_at: None,
            committed_window: Vec::new(),
            #[cfg(feature = "rerank")]
            reranker: None,
            #[cfg(feature = "rerank")]
            pause_reranker: None,
        };
        session.refresh();
        session
    }

    /// 上一个上屏内容（候选预测上下文）。
    pub fn last_committed(&self) -> Option<&str> {
        self.last_committed.as_deref()
    }

    /// 清空预测上下文（例如前端切换焦点、退出输入状态时调用）。
    pub fn reset_context(&mut self) {
        self.last_committed = None;
        self.recent.clear();
        self.committed_window.clear();
    }

    pub fn mode(&self) -> Mode {
        self.mode
    }

    /// 当前语言 id（真相源）。自定义语言包下与 mode() 可能不同。
    pub fn language(&self) -> &'static str {
        self.language
    }

    /// 注册一个语言包。注册即生效，不需要改引擎里的任何分发分支。
    pub fn register_language(&mut self, pack: Box<dyn LanguagePack>) -> bool {
        self.packs.register(pack)
    }

    /// 按语言 id 切换。内置 id 走枚举门面，其余走注册表。
    pub fn set_language(&mut self, id: &str) -> bool {
        if let Some(mode) = Mode::from_id(id) {
            self.set_mode(mode);
            return true;
        }
        match self.packs.get(id) {
            Some(pack) => {
                self.language = pack.id();
                self.clear();
                true
            }
            None => false,
        }
    }

    /// 目标语言候选开关：`Some("en")` 或 `None`。
    ///
    /// 这不是"翻译模式"，是候选能力：中文候选照常排在最前，英文词义追加在末尾，
    /// 用户想上英文就点它，想上中文照旧点第一个。目前只有中英词表（3 万条）。
    pub fn set_target_language(&mut self, code: &str) -> bool {
        let code = code.trim();
        if code.is_empty() || code.eq_ignore_ascii_case("off") || code == "zh" {
            self.target_language = None;
            self.refresh();
            return true;
        }
        if !code.eq_ignore_ascii_case("en") {
            // 其它语言还没有词表：明确拒绝，不要静默装作开了。
            return false;
        }
        self.target_language = Some("en");
        self.refresh();
        true
    }

    pub fn target_language(&self) -> Option<&'static str> {
        self.target_language
    }

    /// 是否走中文解码路径。只看语言 id，不看 mode：自定义包不继承中文行为。
    fn is_chinese(&self) -> bool {
        CHINESE_LANGS.contains(&self.language)
    }

    fn is_emoji(&self) -> bool {
        self.language == "emoji"
    }

    /// 候选是否以繁体呈现。
    pub fn traditional(&self) -> bool {
        self.traditional
    }

    /// 切换简/繁显示。只影响呈现与上屏文本，用户词与重排仍以简体为准。
    pub fn set_traditional(&mut self, on: bool) {
        if self.traditional != on {
            self.traditional = on;
            self.refresh();
        }
    }

    pub fn buffer(&self) -> &str {
        &self.buffer
    }

    pub fn composition(&self) -> &Composition {
        &self.comp
    }

    pub fn user_model(&self) -> &UserModel {
        &self.user
    }

    pub fn user_model_mut(&mut self) -> &mut UserModel {
        &mut self.user
    }

    /// 导出用户数据备份包（带版本头与 CRC32，见 `liana_core::backup`）。
    ///
    /// 包内是明文 TSV：写盘时由前端用本机密钥加密，导出明文须用户二次确认。
    pub fn export_backup(&self) -> String {
        let body = self.user.export_tsv();
        let items = body.lines().filter(|l| !l.is_empty()).count();
        backup::pack(backup::KIND_USERDATA, items, &body)
    }

    /// 导入备份包。`merge` 为真时同名条目取较大次数（重复导入不翻倍），
    /// 否则以备份为准覆盖。校验失败时**不改动**任何现有数据。
    pub fn import_backup(&mut self, text: &str, merge: bool) -> Result<usize, BackupError> {
        let b = backup::unpack(text)?;
        if b.kind != backup::KIND_USERDATA {
            return Err(BackupError::NotBackup);
        }
        let n = if merge {
            self.user.merge_tsv(&b.body)
        } else {
            self.user.import_tsv(&b.body)
        };
        Ok(n)
    }

    /// 前端按键入口。ASCII 字母与 `'`、`;`（微软双拼 ing 键）直接收；
    /// 非 ASCII 字符交给当前语言包的 `accepts`（变音符、谚文直打）；
    /// 下划线随时可入缓冲（代码标识符意图，getUser/get_user）；
    /// 英文串（纯字母组合解码不出中文）里允许续接网址/邮箱/版本号符号与数字；
    /// `@` 是无歧义的邮箱意图（缓冲非空即续接，张三@163.com 也能一路打完）；
    /// 学过网址习惯的字母段（原样上屏过 baidu.com）按「.」直接续接组合。
    pub fn feed(&mut self, ch: char) -> bool {
        let identifier_underscore = ch == '_' && (self.is_chinese() || self.language == "en");
        let ok = ch.is_ascii_alphabetic() || ch == '\'' || ch == ';' || identifier_underscore;
        if !ok {
            // 非 ASCII 由语言包自己决定收不收（变音符、谚文直打）。
            // 中文与英文不参与：它们的闸门固定是 ASCII，变音符不能污染拼音缓冲。
            if !self.is_chinese()
                && self.language != "en"
                && self
                    .packs
                    .get(self.language)
                    .is_some_and(|p| p.accepts(ch))
            {
                self.buffer.push(ch);
                self.refresh();
                return true;
            }
            // 英文串续接：example.ai、http://、someone@example.com、v1.2——
            // 符号与数字直接进组合，空格/回车由前端原样上屏。
            // url_prefix_like 额外放行 `www.`/`http:` 这类「首字符点」：否则 `www`
            // 会命中整词短拼候选（万维网）被当作中文，网址就打不下去。
            if (self.is_chinese() || self.language == "en")
                && (self.english_like() || self.url_prefix_like() || self.ascii_intent(ch))
                && (ch.is_ascii_punctuation() || ch.is_ascii_digit())
            {
                self.buffer.push(ch);
                self.refresh();
                return true;
            }
            return false;
        }
        // 中文与英文保留大小写：大写是「英文意图」信号，由解码器小写归一化；
        // 其余语言（假名、自定义包）统一小写。
        if self.is_chinese() || self.language == "en" {
            self.buffer.push(ch);
        } else {
            self.buffer.push(ch.to_ascii_lowercase());
        }
        self.refresh();
        true
    }

    /// 无歧义的 ASCII 意图续接：`@`（邮箱）与「学过习惯的 `.`」（网址/邮箱）。
    /// 中文组合照旧拒绝「.」——那是前端「首选 + 句号」的日常流；
    /// 只有用户原样上屏过同前缀令牌时才放行。
    fn ascii_intent(&self, ch: char) -> bool {
        if self.buffer.is_empty()
            || !self
                .buffer
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
        {
            return false;
        }
        if ch == '@' {
            return true;
        }
        if ch == '.' {
            let label: String = self
                .buffer
                .chars()
                .filter(|c| c.is_ascii_alphanumeric())
                .collect::<String>()
                .to_ascii_lowercase();
            return !label.is_empty() && self.user.dot_habit(&label) > 0;
        }
        false
    }

    /// 组合是否已是「英文串」：缓冲非空、模式可打中文、且没有任何**全覆盖**
    /// 的**含汉字真实候选**——整串解码不出中文（`example`；部分覆盖的零星单字与
    /// 带旁路音节的拼装句「e大mo了」因重罚 `score <= -15` 不算），或全覆盖只命中
    /// 纯 ASCII 英文/拉丁词（`hello`、`github`、`wifi`），或含下划线（`get_user`），
    /// 或已含网址/邮箱分隔符（`@` `.` 等，见 `url_prefix_like`）。
    /// 含汉字的中英混合句/词（`我家的Wi-Fi密码是`、`B 站`、`U 盘`）不是英文串，空格照常选候选。
    /// FFI 的 englishLike 与此同源。
    pub fn english_like(&self) -> bool {
        let raw_len = self.buffer.chars().count();
        !self.buffer.is_empty()
            && (self.is_chinese() || self.language == "en")
            && (self.buffer.contains('_')
                || self.url_prefix_like()
                || !self.comp.candidates.iter().any(|c| {
                    c.consumed == raw_len
                        && c.kind != CandidateKind::Literal
                        && c.score > -15.0
                        && c.text.chars().any(is_phrase_char)
                }))
    }

    /// 网址/邮箱常见前缀（`www`/`http`/`https`/`ftp`/`mailto`），或已含 `.` `/` `@` `:`
    /// 的纯 ASCII 串。用于让 `www.` 的首个 `.` 不被中文候选（万维网）阻断。
    fn url_prefix_like(&self) -> bool {
        if self.buffer.is_empty() || !self.buffer.is_ascii() {
            return false;
        }
        let b = self.buffer.to_ascii_lowercase();
        if b.contains(&['.', '/', '@', ':'][..]) {
            return true;
        }
        matches!(b.as_str(), "www" | "http" | "https" | "ftp" | "mailto")
    }

    pub fn backspace(&mut self) -> bool {
        if self.buffer.pop().is_some() {
            self.refresh();
            true
        } else {
            false
        }
    }

    pub fn clear(&mut self) {
        self.buffer.clear();
        self.comp = Composition::default();
        self.pending_selection = None;
        self.pending_eval = None;
        self.reselect_armed_at = None;
    }

    pub fn set_mode(&mut self, mode: Mode) {
        if self.mode != mode || self.language != mode.id() {
            self.mode = mode;
            self.language = mode.id();
            self.clear();
        }
    }

    /// 选择候选词上屏；返回提交文本，剩余缓冲继续解码。
    pub fn select(&mut self, index: usize) -> Option<String> {
        let cand = self.comp.candidates.get(index)?.clone();
        let keys: String = self.buffer.chars().take(cand.consumed).collect();
        // 学习始终记简体原文：繁体只是呈现层，换回简体显示时重排仍然生效。
        let learned = self
            .origins
            .get(index)
            .cloned()
            .unwrap_or_else(|| cand.text.clone());
        // 教学层：特征必须按「选择瞬间」的上下文捕获——后面 learn_context 会改写它。
        self.pending_selection = self.evolution_pending(&learned);
        // E3 反事实评估：这个词在学习重排前的基线排序里是不是首选？
        let actual_top1 = index == 0;
        let base_top1 = self
            .base_order
            .as_ref()
            .and_then(|order| order.first())
            .map(|top| top == &learned)
            .unwrap_or(actual_top1);
        self.pending_eval = Some((actual_top1, base_top1));
        self.consume(cand.consumed);
        if !self.is_emoji() {
            self.user.record(&learned);
            // 短语要用「上一段」的按键，必须排在 learn_context 之前
            self.learn_phrase(&keys, &learned, index > 0);
            self.learn_context(&learned);
        }
        Some(cand.text)
    }

    /// 把第 `index` 个候选提到第一位（前端用本机模型重排长句时调用）。
    ///
    /// 只在同一等价层内换位（覆盖的按键数相同、都不是原样上屏），不改学习记录；
    /// 返回是否换了位置。
    pub fn promote(&mut self, index: usize) -> bool {
        let cands = &self.comp.candidates;
        if index == 0 || index >= cands.len() || !same_tier(&cands[0], &cands[index]) {
            return false;
        }
        let cand = self.comp.candidates.remove(index);
        self.comp.candidates.insert(0, cand);
        if index < self.origins.len() {
            let origin = self.origins.remove(index);
            self.origins.insert(0, origin);
        }
        true
    }

    /// 原样上屏当前缓冲。
    pub fn commit_raw(&mut self) -> Option<String> {
        if self.buffer.is_empty() {
            return None;
        }
        let s = std::mem::take(&mut self.buffer);
        self.record_url_habits(&s);
        self.learn_context(&s);
        // 原样上屏不是选词：挂起的选词奖励、评估与重选期待一并作废。
        self.pending_selection = None;
        self.pending_eval = None;
        self.reselect_armed_at = None;
        self.refresh();
        Some(s)
    }

    /// 原样上屏的 ASCII 令牌里含网址/邮箱分隔符时，把字母段记进网址习惯
    /// （baidu.com → baidu；someone@example.com → someone、example；v1.2 → v1）。
    /// 下次打同样前缀按「.」就直接续接组合，而不是变成句号。
    fn record_url_habits(&mut self, token: &str) {
        if !token.is_ascii() || !token.contains(['.', '@', ':', '/']) {
            return;
        }
        for seg in token.split(['.', '@', ':', '/', '?', '=']) {
            self.user.record_dot_habit(seg);
        }
    }

    /// 外部上屏（语音识别结果等）的学习入口：记词 + 更新二元组上下文。
    ///
    /// 与 `select`/`commit_raw` 的区别：外部文本没有按键序列，不进短语库
    /// （短语必须绑定按键才能被拼音召回），但 unigram 与上下文对
    /// 「说完接着打字」同样有效——语音上屏的词会给下一个打的词二元组加分。
    pub fn commit_external(&mut self, text: &str) {
        let text = text.trim();
        if text.is_empty() {
            return;
        }
        self.user.record(text);
        self.learn_context(text);
    }

    /// 热切换当前会话使用的词典（用户导入新词库或开关词包后无需重启进程）。
    pub fn set_dictionary(&mut self, dict: Arc<Dictionary>) {
        self.dict = dict;
        self.refresh();
    }

    pub fn dictionary(&self) -> &Dictionary {
        &self.dict
    }

    /// 联想词预测（上屏后、组合缓冲为空时调用）：
    /// 融合三路纯离线信号：
    /// 1. 用户个人二元组（`UserModel::next_words`，最贴合个人表达习惯）；
    /// 2. 词典扩展词后缀（`Dictionary::associations`，如「人工」→「智能」「客服」，「候选」→「词」「人」）；
    /// 3. 字级搭配模型自然接续（`Collocations::predict_next`，如「今天」→「天气」「下午」「我们」）。
    ///
    /// 自动剔除屏蔽词（`is_banned`）、去重、结合用户词频与繁体显示模式。
    pub fn predictions(&self, limit: usize) -> Vec<Candidate> {
        use std::collections::HashMap;

        if limit == 0 || !self.is_chinese() || !self.buffer.is_empty() {
            return Vec::new();
        }
        let Some(prev) = self.last_committed.as_deref() else {
            return Vec::new();
        };
        if prev.is_empty() || !prev.chars().rev().next().is_some_and(is_phrase_char) {
            return Vec::new();
        }

        // 取最近提交上下文末尾最多 4 个连续汉字（供双字上下文与扩展词匹配）
        let context: String = {
            let joined = self
                .committed_window
                .iter()
                .rev()
                .take(3)
                .rev()
                .cloned()
                .collect::<String>();
            let chars: Vec<char> = joined.chars().collect();
            let start = chars.len().saturating_sub(4);
            chars[start..].iter().collect()
        };

        let mut scores: HashMap<String, f64> = HashMap::new();
        let mut push = |word: &str, score: f64| {
            if word.is_empty()
                || word == prev
                || !word.chars().all(is_phrase_char)
                || self.user.is_banned(word)
            {
                return;
            }
            let boosted = score + self.user.bonus(word) * 0.5;
            let slot = scores.entry(word.to_string()).or_insert(f64::NEG_INFINITY);
            if boosted > *slot {
                *slot = boosted;
            }
        };

        // 1) 用户个人二元组：
        //    - count >= 2（确认重复过的个人表达习惯）：最高优先级；
        //    - count == 1（单次偶发共现，可能是跨句残影）：仅温和加权，不抢夺高频自然搭配的首位。
        let mut weak_user_pairs: HashMap<String, f64> = HashMap::new();
        for (next, count) in self.user.next_words(prev, limit * 2) {
            if count >= 2 {
                let s = 50.0 + 4.0 * (count as f64).ln();
                push(next, s);
            } else if count == 1 {
                weak_user_pairs.insert(next.to_string(), 4.5);
                push(next, 16.0);
            }
        }

        // 2) 词典扩展词（以刚上屏词为前缀的更长词条：如「人工」→「智能」、「手机」→「号码」、「软件」→「下载」）
        let prev_chars = prev.chars().count();
        if (1..=4).contains(&prev_chars) {
            for (suffix, freq) in self.dict.associations(prev, limit * 4) {
                let suffix_len = suffix.chars().count();
                // 频次门槛：过滤生僻成语（如「开心见肠/猫脸/丸」「不过尔尔」）
                if prev_chars == 1 && freq < 1_500 {
                    continue;
                }
                if prev_chars >= 2 && freq < 500 {
                    continue;
                }
                // 2 字及以上词截出的 1 字后缀（如「大家→庭」「苹果→园」「不过→瘾」）
                // 仅保留极高频复合词，避免黏着语素单独上榜
                if prev_chars >= 2 && suffix_len == 1 && freq < 5_000 {
                    continue;
                }
                let len_bonus = if suffix_len >= 2 { 3.2 } else { 0.0 };
                let s = 22.0 + (freq as f64).ln() * 1.15 + len_bonus;
                push(&suffix, s);
            }
        }
        // 仅在刚上屏单字时启用「上下文末 2 字」扩展（如「人工」+「智」→「能」），
        // 避免 2+ 字词被跨词拼接或截尾误联想
        if prev_chars == 1 {
            let tail2: String = context
                .chars()
                .rev()
                .take(2)
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .collect();
            if tail2 != prev && tail2.chars().count() == 2 && tail2.chars().all(is_phrase_char) {
                for (suffix, freq) in self.dict.associations(&tail2, limit * 2) {
                    if freq < 1_200 {
                        continue;
                    }
                    let s = 20.0 + (freq as f64).ln() * 1.05;
                    push(&suffix, s);
                }
            }
        }

        // 3) 字级搭配模型自然接续（直接全范围流式过滤，绝不被长尾异常尖峰或非词残片挤占配额）
        if let Some(lm) = self.dict.collocations() {
            let lm_ctx: &str = if prev_chars >= 2 {
                prev
            } else if context.chars().count() >= 2 {
                context.as_str()
            } else {
                prev
            };
            // 按 n-gram 长度做归一化（实测 octagram 中高频 4-gram 集中在 18.0–18.4，18.5+ 多为异常长尾尖峰）
            let mut lm_best: HashMap<String, f64> = HashMap::new();
            lm.for_each_next(lm_ctx, |suffix, raw, ngram_len| {
                if suffix == prev
                    || !suffix.chars().all(is_phrase_char)
                    || self.user.is_banned(suffix)
                {
                    return;
                }
                let wf = self.dict.word_freq(suffix);
                let char_len = suffix.chars().count();
                let min_freq = if char_len == 1 { 10_000 } else { 1_500 };
                if wf < min_freq {
                    return;
                }
                // 过滤挂尾「的」的短残片（如「贵的/生的/长的/男的」），保留真正高频词（「好的/真的/我的/新的」）
                if char_len == 2 && suffix.ends_with('的') && wf < 40_000 {
                    return;
                }
                // 对 4-gram 中高于 18.45 的 octagram 长尾异常尖峰（如「如果律师=20.6」「可以那是=20.5」「时候不得=19.6」）
                // 主动降权而非抬权，让真正自然的高频搭配（18.0–18.4）稳居前排。
                let raw_f = f64::from(raw);
                let norm = match ngram_len {
                    4 => {
                        if raw_f > 18.55 {
                            // 异常长尾尖峰：大幅压低（压至弱搭配区间）
                            ((18.4 - (raw_f - 18.4) * 2.5 - 14.0) / 4.4).clamp(0.0, 0.55)
                        } else {
                            ((raw_f - 14.0) / 4.4).clamp(0.0, 1.0)
                        }
                    }
                    3 => {
                        if raw_f > 16.35 {
                            ((16.1 - (raw_f - 16.1) * 2.0 - 11.5) / 4.6).clamp(0.0, 0.55)
                        } else {
                            ((raw_f - 11.5) / 4.6).clamp(0.0, 1.0)
                        }
                    }
                    _ => ((raw_f.min(11.5) - 8.5) / 3.0).clamp(0.0, 1.0),
                };
                if norm <= 0.15 {
                    return;
                }
                let slot = lm_best.entry(suffix.to_string()).or_insert(0.0);
                if norm > *slot {
                    *slot = norm;
                }
            });

            for (suffix, norm) in lm_best {
                let wf = self.dict.word_freq(&suffix);
                let char_len = suffix.chars().count();
                // 词频取对数并在 6 万处平滑折弯：既不让「一个/我们」靠总词频霸榜，
                // 又保留高频词之间的真实排序梯度（避免封顶打平退化成 Unicode 码点序）。
                let wf_f = wf as f64;
                let wf_term = wf_f.min(60_000.0).ln() + (wf_f / 60_000.0).max(1.0).ln() * 0.25;
                let len_pref = if char_len >= 2 { 1.4 } else { 0.0 };
                let weak_bonus = weak_user_pairs.get(&suffix).copied().unwrap_or(0.0);
                if let Some(existing) = scores.get_mut(&suffix) {
                    // 词典扩展词 + 搭配模型双重印证（如「人工智能」「今天下午」「解决问题」）额外加分
                    *existing += norm * 5.0 + weak_bonus;
                } else {
                    let s = 12.0 + norm * 12.5 + wf_term * 0.55 + len_pref + weak_bonus;
                    let boosted = s + self.user.bonus(&suffix) * 0.5;
                    scores.insert(suffix, boosted);
                }
            }
        }

        let mut ranked: Vec<(String, f64)> = scores.into_iter().collect();
        ranked.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        ranked.truncate(limit);

        ranked
            .into_iter()
            .map(|(text, score)| {
                let shown = if self.traditional {
                    liana_zhconv::s2t(&text)
                } else {
                    text
                };
                Candidate::new(shown, 0, CandidateKind::Phrase, score).with_comment("联想")
            })
            .collect()
    }

    /// 确认选用一条联想词上屏：记词 + 更新二元组与提交上下文窗口（支持连续链式联想）。
    pub fn commit_prediction(&mut self, text: &str) {
        let text = text.trim();
        if text.is_empty() {
            return;
        }
        self.user.record(text);
        self.learn_context(text);
    }

    // ──────────── 知你喂食层（ADR-0008 E2 接线） ────────────

    /// 营养库只读访问（FFI 列举用）。
    pub fn nutrition(&self) -> &feed::NutritionLibrary {
        &self.nutrition
    }

    /// 喂入一条营养词：按键串由词典的单字读音派生（缺字的词只享受加分）。
    /// 返回是否写入。
    pub fn nutrition_add(&mut self, term: &str, source: &str, strength: u32, now: u64) -> bool {
        let keys = derive_nutrition_keys(term, &self.dict);
        self.nutrition.add(term, &keys, source, strength, now)
    }

    /// 忘记一条营养词（加分与按键召回一并消失）。返回是否存在。
    pub fn nutrition_forget(&mut self, term: &str) -> bool {
        self.nutrition.forget(term)
    }

    /// 清空营养库。
    pub fn nutrition_forget_all(&mut self) {
        self.nutrition.forget_all();
    }

    /// 营养库 TSV 导出（词\t按键串\t出处\t强度\t加入时间）。
    pub fn nutrition_export(&self) -> String {
        self.nutrition.export_tsv()
    }

    /// 营养库 TSV 导入（覆盖同名条目），返回成功行数。
    pub fn nutrition_import(&mut self, tsv: &str) -> usize {
        self.nutrition.import_tsv(tsv)
    }

    // ──────────── 知你教学层（ADR-0008 E1 接线） ────────────

    /// 注入共享账本（FFI 层用：进程内所有会话共享一份「越用越懂你」）。
    pub fn set_evolution_memory(&mut self, memory: Arc<Mutex<EvolutionMemory>>) {
        self.evolution = memory;
    }

    /// 同步决策上下文与开关（前端在会话激活时调用）；`now` 同时刷新重排时钟。
    pub fn set_evolution_context(
        &mut self,
        app: Option<&str>,
        hour: u32,
        enabled: bool,
        now: u64,
    ) {
        self.evolution_app = app.map(str::to_string).filter(|a| !a.is_empty());
        self.evolution_hour = hour;
        self.evolution_enabled = enabled;
        self.evolution_now = now;
    }

    pub fn evolution_enabled(&self) -> bool {
        self.evolution_enabled
    }

    /// 当前上下文特征：词法窗（上次上屏）+ 应用 + 时段 + 主题指纹。
    fn evolution_features(&self) -> Vec<String> {
        let lex = self.last_committed.clone().unwrap_or_default();
        let mut features = evolution::context_features(
            &lex,
            self.evolution_app.as_deref(),
            self.evolution_hour,
        );
        features.extend(evolution::topic_features(&lex, 3));
        features
    }

    /// 选择瞬间的待记账项：词 + 当时的上下文特征。表情模式不参与。
    fn evolution_pending(&self, word: &str) -> Option<(String, Vec<String>)> {
        if !self.evolution_enabled || self.is_emoji() || word.is_empty() {
            return None;
        }
        Some((word.to_string(), self.evolution_features()))
    }

    /// 前端确认了一次选词：`alt_rank` = 数字键选了第 2+ 候选；
    /// 删除后的窗口内重选记强正，其余按正常选词/越级选词记账。
    pub fn note_selection(&mut self, alt_rank: bool, now: u64) {
        let reselect = self
            .reselect_armed_at
            .is_some_and(|at| now.saturating_sub(at) <= RESELECT_WINDOW_SECS);
        // E3 评估：无论学习开关都产出——关闭时基线 = 实际，收益读作 0。
        if let Some((actual_top1, base_top1)) = self.pending_eval.take() {
            self.last_eval = Some(SelectionEval {
                actual_top1,
                base_top1,
                reselect,
                alt_rank,
            });
        }
        let Some((word, features)) = self.pending_selection.take() else {
            return;
        };
        if !self.evolution_enabled {
            return;
        }
        self.reselect_armed_at = None;
        let reward = if reselect {
            evolution::REWARD_RESELECT
        } else if alt_rank {
            evolution::REWARD_ALT_RANK
        } else {
            evolution::REWARD_SELECT
        };
        if let Ok(mut mem) = self.evolution.lock() {
            mem.reward(&word, &features, reward, now);
        }
        self.last_selection = Some((word, features));
        self.last_selection_at = now;
        self.last_selection_deleted = false;
    }

    /// 取走最近一次选词的评估（E3：前端记入统计即清除）；无待取时为 None。
    pub fn take_selection_eval(&mut self) -> Option<SelectionEval> {
        self.last_eval.take()
    }

    /// 前端看到「无组合态的删除键」：多半在删刚上屏的词——强负信号，
    /// 并武装重选期待。窗口外或已罚过的忽略。
    pub fn note_delete(&mut self, now: u64) {
        if !self.evolution_enabled || self.last_selection_deleted {
            return;
        }
        let Some((word, features)) = self.last_selection.clone() else {
            return;
        };
        if now.saturating_sub(self.last_selection_at) > DELETE_WINDOW_SECS {
            return;
        }
        if let Ok(mut mem) = self.evolution.lock() {
            mem.reward(&word, &features, evolution::REWARD_DELETED, now);
        }
        self.last_selection_deleted = true;
        self.reselect_armed_at = Some(now);
    }

    /// 导出知你账本 TSV（词\t特征\t亲和度\t观察数\t最后触摸）。
    pub fn export_evolution(&self) -> String {
        match self.evolution.lock() {
            Ok(mem) => mem.export_tsv(),
            Err(_) => String::new(),
        }
    }

    /// 导入知你账本 TSV，返回成功行数。
    pub fn import_evolution(&mut self, tsv: &str) -> usize {
        match self.evolution.lock() {
            Ok(mut mem) => mem.import_tsv(tsv),
            Err(_) => 0,
        }
    }

    /// 清空知你账本（权限中心的「一键忘记」）。
    pub fn forget_evolution(&mut self) {
        if let Ok(mut mem) = self.evolution.lock() {
            mem.forget_all();
        }
        self.last_selection = None;
        self.pending_selection = None;
        self.reselect_armed_at = None;
    }

    /// 自动学习短语：把最近几段上屏与本次拼接，窗口内的每个后缀组合各记一次。
    ///
    /// 这就是「AI 辅助短语」——没有手动短语表，用户重复打出来的搭配自己沉淀下来。
    /// remember_single（用户选了非首选）时，额外把「本次按键 → 本次词」单独记一条：
    /// 明确纠正过一次，同一个按键串下次就该先给这个词，而不是等第二、三次。
    fn learn_phrase(&mut self, keys: &str, text: &str, remember_single: bool) {
        if !self.is_chinese() {
            self.recent.clear();
            return;
        }
        let keys: String = keys
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .map(|c| c.to_ascii_lowercase())
            .collect();
        // 英文、符号、表情不进短语库：它们不是「打出来的词」。
        if keys.is_empty() || !text.chars().all(is_phrase_char) {
            self.recent.clear();
            return;
        }
        // start == recent.len() 就是「本次词单独成条」；只有用户明确选了非首选时才记，
        // 避免每一次上屏都把短语库塞满同义重复。
        for start in (0..=self.recent.len()).rev() {
            if start == self.recent.len() && !remember_single {
                continue;
            }
            // 两个单字连续上屏（的+以、的+一）会拼出与常用词同键的短语
            // （deyi→的以、diyi→的一），下次打 deyi 时反被短语顶到首位；
            // 这类两字组合交给词频/上下文，不进短语库。
            let combined_chars: usize = self.recent[start..]
                .iter()
                .map(|(_, pt)| pt.chars().count())
                .sum::<usize>()
                + text.chars().count();
            let all_single = self.recent[start..]
                .iter()
                .all(|(_, pt)| pt.chars().count() == 1)
                && text.chars().count() == 1;
            if start < self.recent.len() && all_single && combined_chars <= 2 {
                continue;
            }
            let mut k = String::new();
            let mut t = String::new();
            for (pk, pt) in &self.recent[start..] {
                k.push_str(pk);
                t.push_str(pt);
            }
            k.push_str(&keys);
            t.push_str(text);
            if k.chars().count() <= MAX_PHRASE_KEYS && t.chars().count() <= MAX_PHRASE_CHARS {
                if start == self.recent.len() {
                    // 明确纠正：同一个按键串的新选择要压过旧词，一次就生效
                    self.user.record_choice(&k, &t);
                    if let Some(init) = liana_core::syllables::pinyin_initials(&k) {
                        self.user.record_choice(&init, &t);
                    }
                } else {
                    self.user.record_phrase(&k, &t);
                    if let Some(init) = liana_core::syllables::pinyin_initials(&k) {
                        self.user.record_phrase(&init, &t);
                    }
                }
            }
        }
        self.recent.push((keys, text.to_string()));
        if self.recent.len() > PHRASE_WINDOW {
            self.recent.remove(0);
        }
    }

    fn learn_context(&mut self, text: &str) {
        if let Some(prev) = self.last_committed.take() {
            self.user.record_pair(&prev, text);
        }
        self.last_committed = Some(text.to_string());
        // 提交窗口：神经重排的上文（最近几段拼接）；过旧淡出。
        self.committed_window.push(text.to_string());
        if self.committed_window.len() > COMMITTED_WINDOW {
            self.committed_window.remove(0);
        }
    }

    fn consume(&mut self, n: usize) {
        let mut chars = self.buffer.chars();
        for _ in 0..n {
            if chars.next().is_none() {
                break;
            }
        }
        self.buffer = chars.as_str().to_string();
        while self.buffer.starts_with('\'') {
            self.buffer.remove(0);
        }
        self.refresh();
    }

    fn refresh(&mut self) {
        self.origins.clear();
        if self.buffer.is_empty() && !self.is_emoji() {
            self.comp = Composition::default();
            return;
        }
        // `u` 前缀进符号模式：普通话没有以 u 开头的音节，不会和拼音抢输入。
        // `uu` 前缀进拆字模式（部件读音拼字），优先于符号模式判定。
        if self.language == "pinyin" && self.buffer.starts_with(liana_radix::TRIGGER) {
            let cands = self.radix.decode_buffer(&self.buffer);
            if !cands.is_empty() {
                self.finish(cands, self.buffer.clone(), Vec::new());
                return;
            }
        }
        let symbol_hit =
            if self.language == "pinyin" && self.buffer.starts_with(liana_symbol::TRIGGER) {
                let c = self.symbol.decode_buffer(&self.buffer);
                (!c.is_empty()).then_some(c)
            } else {
                None
            };
        if let Some(cands) = symbol_hit {
            self.finish(cands, self.buffer.clone(), Vec::new());
            return;
        }
        let (mut cands, mut preedit) = if self.is_chinese() {
            let layout = match self.mode {
                Mode::Shuangpin(s) => Layout::Shuangpin(s),
                _ => Layout::Full,
            };
            let d = PinyinDecoder::new(self.dict.clone(), layout);
            // 个人词频与营养词进入整句解码（不只是事后重排）
            let user = &self.user;
            let nutrition = &self.nutrition;
            let boost = |w: &str| user.decode_bonus(w) + nutrition.bonus(w);
            (d.candidates_with(&self.buffer, &boost), d.preedit(&self.buffer))
        } else if let Some(pack) = self.packs.get(self.language) {
            // 语言包接管：英文、日文、表情与将来任何注册进来的语言走同一条路。
            (pack.decode(&self.buffer), pack.preedit(&self.buffer))
        } else {
            // 注册表里没有这个 id：不出候选，前端按 preedit 原样上屏。
            (Vec::new(), self.buffer.clone())
        };
        if !self.is_emoji() {
            // M2：不切模式也认另一种罗马字语言（拼音↔日文）。
            self.merge_detected_language(&mut cands, &mut preedit);
            for c in &mut cands {
                // 个人词频/搭配只作用于读音可信的候选：纠错/模糊读音本来就有
                // CORRECTED_PENALTY，若再叠加「的」这类高频单字的巨大个人加分，
                // 会出现 ci→的、douhao→多哈 这类错拼音词反超精确候选。
                let corrected = c.match_quality == liana_core::MatchQuality::Corrected;
                if !corrected {
                    c.score += self.user.bonus(&c.text);
                }
                c.score += self.nutrition.bonus(&c.text);
                if let Some(prev) = &self.last_committed {
                    if !corrected {
                        c.score += self.user.pair_bonus(prev, &c.text);
                    }
                }
            }
            if self.is_chinese() {
                self.push_phrase_candidates(&mut cands);
                self.push_nutrition_candidates(&mut cands);
                self.push_english_candidates(&mut cands);
                self.suppress_partial_corrections(&mut cands);
            }
        }
        let priority_symbols = if self.is_chinese() {
            self.direct_symbol_candidates(&preedit)
        } else {
            Vec::new()
        };
        self.finish(cands, preedit, priority_symbols);
    }

    /// 整串拼音正好是常用符号名（如 `douhao`、`xiangshang`、`jiahao`）时，
    /// 返回应强制置顶的符号。全拼看 preedit（`dou hao`）；双拼 preedit 已是全拼。
    fn direct_symbol_candidates(&self, preedit: &str) -> Vec<liana_core::Candidate> {
        let query: String = preedit
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .map(|c| c.to_ascii_lowercase())
            .collect();
        let consumed = self.buffer.chars().count();
        if query.is_empty() || consumed == 0 {
            return Vec::new();
        }
        self.symbol.word_candidates(&query, consumed)
    }

    /// 当前语言在脚本判定里的 id（中文四方案统一算 zh）。
    fn script_id(&self) -> &'static str {
        if self.is_chinese() {
            "zh"
        } else if self.language == "ja" {
            "ja"
        } else if self.language == "en" {
            "en"
        } else {
            ""
        }
    }

    /// M2：输入串明显更像另一门罗马字语言时，把那门语言的候选并进来。
    ///
    /// 只影响候选顺序与预编辑串，不改语言状态；用户选中文候选即照常上屏。
    /// 外语候选的分数被归一化到当前语言首选附近，避免两套打分尺度直接相撞。
    fn merge_detected_language(
        &self,
        cands: &mut Vec<liana_core::Candidate>,
        preedit: &mut String,
    ) {
        let raw = self.buffer.clone();
        let lower = raw.to_ascii_lowercase();
        let chars = raw.chars().count();
        if chars < 2
            || chars > 32
            || !raw
                .chars()
                .all(|c| c.is_ascii_alphabetic() || c == '\'')
        {
            return;
        }
        let active = self.script_id();
        if active.is_empty() {
            return;
        }
        // 只在「拼音↔日文」互判时调用日文词典；先做零成本早退，
        // 避免中文模式下第 2 个字母（如 `ni`）触发 6 万条日文 JMdict 常驻内存。
        if active == "zh" {
            if chars < 3 {
                return;
            }
            let zh_cov = script::pinyin_coverage(&lower);
            if chars <= 4 && zh_cov >= 0.99 {
                return;
            }
        } else if active != "ja" {
            // 当前语言既不是中文也不是日文（如 en），下方只处理 ja↔zh，直接跳过。
            return;
        }
        let exact = self.en.contains(&lower);
        let prefix = self.en.has_prefix(&lower);
        let scores = script::detect(&lower, exact, prefix);
        let active_score = scores.get(active);
        let (best, best_score) = scores.best();
        if best == active || best_score < 0.75 || best_score < active_score + 0.2 {
            return;
        }
        // 极短输入不切：wo -> を、ai -> 愛 这类单音节词两种语言都合法，
        // 切过去只会让预编辑串跳动。gao（高/好）也是完整拼音音节 + 日文 かお，
        // 4 字母以内且拼音能完整切分时，优先当前语言。
        if best == "ja" && chars < 3 {
            return;
        }
        if best == "ja" && chars <= 4 && active_score >= 0.99 {
            return;
        }
        let incoming = match best {
            "ja" if active == "zh" => match self.packs.get("ja") {
                Some(pack) => pack.decode(&raw),
                None => return,
            },
            "zh" if active == "ja" => {
                let d = PinyinDecoder::new(self.dict.clone(), Layout::Full);
                let user = &self.user;
                let nutrition = &self.nutrition;
                let boost = |w: &str| user.decode_bonus(w) + nutrition.bonus(w);
                d.candidates_with(&raw, &boost)
            }
            _ => return,
        };
        if incoming.is_empty() {
            return;
        }
        let top = cands.first().map(|c| c.score).unwrap_or(0.0);
        let delta = 1.0 + (best_score - active_score) * 4.0;
        for (rank, mut c) in incoming.into_iter().take(3).enumerate() {
            c.consumed = chars;
            c.score = top + delta - rank as f64 * 0.1;
            if c.comment.is_none() {
                c.comment = Some(if best == "ja" { "日本語".into() } else { "中文".into() });
            }
            cands.push(c);
        }
        if best == "ja" {
            if let Some(pack) = self.packs.get("ja") {
                *preedit = pack.preedit(&raw);
            }
        } else {
            *preedit = raw;
        }
    }

    /// 候选收尾：分层排序 → 屏蔽剔除 → 知你重排 → 神经重排 → 钉选置顶 →
    /// 截断 → 简繁转换 → 落到组合态。
    fn finish(
        &mut self,
        mut cands: Vec<liana_core::Candidate>,
        preedit: String,
        priority_symbols: Vec<liana_core::Candidate>,
    ) {
        // 分层排序：literal 垫底、覆盖输入多的优先，用户词只在同层内重排。
        cands.sort_by(liana_core::Candidate::rank_cmp);
        // 屏蔽的候选直接剔除（微信式「不再显示」）。
        cands.retain(|c| !self.user.is_banned(&c.text));
        // E3 反事实基线：重排前的顺序（简体原文空间，与 select 的 learned 同空间）。
        self.base_order = if self.evolution_enabled && !self.is_emoji() && !cands.is_empty()
        {
            Some(cands.iter().map(|c| c.text.clone()).collect())
        } else {
            None
        };
        self.apply_evolution_rerank(&mut cands);
        #[cfg(feature = "rerank")]
        self.apply_neural_rerank(&mut cands);
        self.apply_pins(&mut cands);
        // 常用符号直通：置顶并去重，确保拼音词名对应的符号永远在第一位，
        // 不被学习、钉选、整句或词频排序挤下去。屏蔽过的符号仍尊重用户。
        if !priority_symbols.is_empty() {
            let priority: Vec<liana_core::Candidate> = priority_symbols
                .into_iter()
                .filter(|c| !self.user.is_banned(&c.text))
                .collect();
            if !priority.is_empty() {
                let texts: Vec<String> = priority.iter().map(|c| c.text.clone()).collect();
                cands.retain(|c| !texts.contains(&c.text));
                let mut combined = priority;
                combined.append(&mut cands);
                cands = combined;
            }
        }
        cands.truncate(MAX_CANDIDATES);
        // 目标语言候选先按简体原文算好，再统一走繁体转换与 origins 对齐。
        let mut targets = self.target_candidates(&cands);
        if self.traditional {
            self.origins.clear();
            self.origins.reserve(cands.len());
            for c in &mut cands {
                let converted = liana_zhconv::s2t(&c.text);
                if converted == c.text {
                    self.origins.push(c.text.clone());
                } else {
                    self.origins.push(std::mem::replace(&mut c.text, converted));
                }
            }
        }
        if self.traditional {
            self.origins.extend(targets.iter().map(|c| c.text.clone()));
        }
        cands.append(&mut targets);
        self.comp = Composition {
            raw: self.buffer.clone(),
            preedit,
            candidates: cands,
        };
    }

    /// 知你重排：把学习修正施加在「等价层」内——同 literal 归属且同 consumed 的
    /// 连续段。封顶 ±3 加上只在层内换位，保证覆盖分层与「原样上屏垫底」的
    /// 不变式永不被学习打破（ADR-0008：学习只能微调，不能掀桌）。
    fn apply_evolution_rerank(&mut self, cands: &mut [Candidate]) {
        if !self.evolution_enabled || self.is_emoji() || cands.len() < 2 {
            return;
        }
        let features = self.evolution_features();
        let now = self.evolution_now;
        let Ok(mem) = self.evolution.lock() else {
            return;
        };
        let mut start = 0;
        while start < cands.len() {
            let mut end = start + 1;
            while end < cands.len() && same_tier(&cands[start], &cands[end]) {
                end += 1;
            }
            if end - start > 1 {
                let mut pool: Vec<Candidate> = cands[start..end].to_vec();
                let mut scored: Vec<(String, f32)> = pool
                    .iter()
                    .map(|c| (c.text.clone(), c.score as f32))
                    .collect();
                mem.adjust(&mut scored, &features, now);
                let mut reordered = Vec::with_capacity(pool.len());
                for (text, _) in scored {
                    if let Some(pos) = pool.iter().position(|c| c.text == text) {
                        reordered.push(pool.remove(pos));
                    }
                }
                // 兜底：adjust 不会增删条目，这里理论上是空的。
                reordered.extend(pool);
                cands[start..end].clone_from_slice(&reordered);
            }
            start = end;
        }
    }

    /// 注入逐键神经重排模型（4M 快速档）：运行时加载的 safetensors 权重，
    /// 会话内共享一份只读模型；不注入则完全不参与（内核零依赖默认态）。
    #[cfg(feature = "rerank")]
    pub fn set_sentence_reranker(&mut self, model: std::sync::Arc<SentenceModel>) {
        self.reranker = Some(Reranker::new(model));
    }

    /// 注入「停顿接手」档的高精度模型（25M）：打字停顿时由前端触发一次。
    #[cfg(feature = "rerank")]
    pub fn set_pause_reranker(&mut self, model: std::sync::Arc<SentenceModel>) {
        self.pause_reranker = Some(Reranker::new(model));
    }

    /// 停顿档模型是否已挂载（前端决定走进程内档还是 llama 兜底）。
    #[cfg(feature = "rerank")]
    pub fn pause_rerank_ready(&self) -> bool {
        self.pause_reranker.is_some()
    }

    /// 停顿接手：用高精度模型对当前组合态做一次层内融合重排。
    /// 返回 true 表示首选变了（前端据此刷新候选窗）。不改缓冲、不重解码。
    #[cfg(feature = "rerank")]
    pub fn pause_rerank(&mut self) -> bool {
        if !self.is_chinese() {
            return false;
        }
        let raw_len = self.buffer.chars().count();
        if raw_len == 0 || self.comp.candidates.is_empty() {
            return false;
        }
        // 常用符号直通时不让停顿重排把置顶符号挤走。
        if !self.direct_symbol_candidates(&self.comp.preedit).is_empty() {
            return false;
        }
        let mut cands = self.comp.candidates.clone();
        let before = cands.first().map(|c| c.text.clone()).unwrap_or_default();
        let context = match self.pause_reranker.as_ref() {
            Some(r) => Self::build_rerank_context(&self.committed_window, r.model()),
            None => return false,
        };
        let raw_len = self.buffer.chars().count();
        let origins_backup = self.origins.clone();
        let mut origins = origins_backup.clone();
        let mut changed = false;
        {
            let Some(reranker) = self.pause_reranker.as_mut() else {
                return false;
            };
            Self::rerank_tier(
                &self.dict,
                &self.committed_window,
                raw_len,
                &mut cands,
                reranker,
                PAUSE_WEIGHT,
                &mut origins,
                context,
            );
            changed = cands.first().map(|c| c.text.clone()).unwrap_or_default() != before;
        }
        self.comp.candidates = cands;
        if changed {
            self.origins = origins;
        }
        changed
    }

    /// 钉选候选（微信式「固定到首位」）：提到所在层首并持久化。
    pub fn pin_candidate(&mut self, text: &str) {
        self.user.pin(text);
        self.refresh();
    }

    /// 屏蔽候选（「不再显示这个词」）：只收多字词；同时清掉它的个人词频。
    /// 返回是否生效。
    pub fn ban_candidate(&mut self, text: &str) -> bool {
        let applied = self.user.ban(text);
        if applied {
            self.refresh();
        }
        applied
    }

    /// 钉选置顶：按钉选优先级（最近的最高）从低到高逐个提到所在层首，
    /// 最高优先级的最后落位。同层内换位，分层不变式不破。
    fn apply_pins(&mut self, cands: &mut Vec<liana_core::Candidate>) {
        let pins = self.user.pinned();
        if pins.is_empty() || cands.is_empty() {
            return;
        }
        for text in pins.iter().rev() {
            let Some(idx) = cands.iter().position(|c| c.text == *text) else {
                continue;
            };
            if idx == 0 {
                continue;
            }
            let picked = cands[idx].clone();
            let mut start = idx;
            while start > 0 && same_tier(&cands[start - 1], &picked) {
                start -= 1;
            }
            if start == idx {
                continue;
            }
            cands.remove(idx);
            cands.insert(start, picked);
            if self.origins.len() == cands.len() + 1 {
                let origin = self.origins.remove(idx);
                self.origins.insert(start, origin);
            }
        }
    }

    /// 神经重排的上文：最近几段上屏拼接，截到模型上下文长度（保留最近的）。
    #[cfg(feature = "rerank")]
    fn rerank_context(&self, model: &SentenceModel) -> String {
        Self::build_rerank_context(&self.committed_window, model)
    }

    #[cfg(feature = "rerank")]
    fn build_rerank_context(window: &[String], model: &SentenceModel) -> String {
        let segments = window
            .iter()
            .rev()
            .take(RERANK_CONTEXT_SEGMENTS)
            .rev()
            .cloned()
            .collect::<Vec<_>>();
        let mut joined = segments.join("");
        let limit = model.context_length();
        if joined.chars().count() > limit {
            let skip = joined.chars().count() - limit;
            joined = joined.chars().skip(skip).collect();
        }
        joined
    }

    /// 神经重排（精准度专项 P1）：把「解码器拼装」的整句候选用字级语言模型
    /// 的上文概率做层内融合重排，只在同覆盖层内换位，不动分层不变式。
    ///
    /// 融合而非独裁（与 `chinese-ime-lm::best_where` 的差别）：我们的拼装候选
    /// 已带词频与字级搭配证据（引擎分），模型分是**其中一项**——实测让 4M 模型
    /// 独裁会把「扩招→扩找」「信号→心好」这类词典/搭配赢下的句子翻错（-8pp）。
    /// 做法：取 `log_probabilities`（官方为此暴露的接口），层内去均值后乘
    /// NEURAL_WEIGHT 加到引擎分上重排；层首是词典整键命中时整层不动
    /// （词频证据决定性，见 2052 例实测 0.719 vs 0.690）。
    ///
    /// `trusted_dictionary_hit` 的映射：整键**单个词条**命中才算词典背书——
    /// 用候选读音反查词典验证；拼装句读音虽与所打一致，但整句不是词条。
    #[cfg(feature = "rerank")]
    fn apply_neural_rerank(&mut self, cands: &mut Vec<liana_core::Candidate>) {
        if !self.is_chinese() || cands.len() < 2 {
            return;
        }
        let weight = std::env::var("LIANA_NEURAL_WEIGHT")
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
            .unwrap_or(NEURAL_WEIGHT);
        let raw_len = self.buffer.chars().count();
        let context = match self.reranker.as_ref() {
            Some(r) => self.rerank_context(r.model()),
            None => return,
        };
        Self::rerank_tier(
            &self.dict,
            &self.committed_window,
            raw_len,
            cands,
            self.reranker.as_mut().expect("reranker 在上方已确认存在"),
            weight,
            &mut self.origins,
            context,
        );
    }

    /// 层内融合重排（逐键 4M 与停顿 25M 共用）：全覆盖层内，模型分（去均值）
    /// × 权重加到引擎分上重排；层首是词典整键命中时整层不动（词频证据决定
    /// 性，2052 例实测 0.719 vs 0.690）。
    #[cfg(feature = "rerank")]
    fn rerank_tier(
        dict: &liana_dict::Dictionary,
        committed_window: &[String],
        raw_len: usize,
        cands: &mut Vec<liana_core::Candidate>,
        reranker: &mut Reranker,
        weight: f64,
        origins: &mut Vec<String>,
        context: String,
    ) {
        use liana_core::CommentRole;

        if raw_len == 0 {
            return;
        }
        // 全覆盖层 = comparable 集（candidates 按 consumed 降序排列，故为连续段）。
        let Some(start) = cands.iter().position(|c| c.consumed == raw_len) else {
            return;
        };
        let mut end = start + 1;
        while end < cands.len() && same_tier(&cands[start], &cands[end]) {
            end += 1;
        }
        if end - start < 2 {
            return;
        }
        // 层首是词典整键命中 → 词频证据决定性，整层不动。
        let leader_trusted = cands[start].comment_role == CommentRole::ExactReading
            && cands[start]
                .comment
                .as_deref()
                .map(|reading| {
                    let key = reading
                        .split([' ', '\''])
                        .filter(|s| !s.is_empty())
                        .collect::<Vec<_>>()
                        .join("'");
                    dict.lookup(&key).iter().any(|e| e.word == cands[start].text)
                })
                .unwrap_or(false);
        if leader_trusted {
            return;
        }
        let tier_texts: Vec<&str> = cands[start..end].iter().map(|c| c.text.as_str()).collect();
        let scores = reranker.log_probabilities(&context, &tier_texts);
        if scores.len() != end - start {
            return;
        }
        let mean = scores.iter().sum::<f32>() / scores.len() as f32;
        let mut tier: Vec<liana_core::Candidate> = cands.drain(start..end).collect();
        for (c, s) in tier.iter_mut().zip(&scores) {
            let delta = ((*s - mean) * weight as f32).clamp(-3.0, 3.0);
            c.score += delta as f64;
        }
        tier.sort_by(|a, b| b.score.total_cmp(&a.score));
        cands.splice(start..start, tier);
        // 繁体显示时 origins 与候选同序。
        if origins.len() == cands.len() {
            let moved: Vec<String> = origins.drain(start..end).collect();
            origins.splice(start..start, moved);
        }
    }

    /// 短语补全：把学到的短语按当前按键前缀召回。
    ///
    /// 按键完全命中（学过 2 次）时按整句量级给分；只是前缀（学过 3 次）时给较低分，
    /// 让它出现在前几位但不抢正常整句的首位。
    fn push_phrase_candidates(&self, cands: &mut Vec<liana_core::Candidate>) {
        use liana_core::{Candidate, CandidateKind};
        let raw: String = self
            .buffer
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .map(|c| c.to_ascii_lowercase())
            .collect();
        let consumed = self.buffer.chars().count();
        if raw.chars().count() < MIN_PHRASE_QUERY {
            return;
        }
        // 候选里已有的最高分：明确选过的词要压过它，而不是再猜一个绝对分。
        let base_top = cands
            .iter()
            .filter(|c| c.consumed == consumed)
            .map(|c| c.score)
            .fold(f64::NEG_INFINITY, f64::max);
        // 同一个按键串只让「计数最高的那个词」（即最近一次明确选择）拿到置顶分。
        let mut overridden: Vec<&str> = Vec::new();
        for (keys, text, count) in self.user.phrase_matches(&raw, 5) {
            // 两字短语若不在词典（如旧版本沉淀下来的「的一」「的以」），
            // 不当作整词候选置顶；真正的多字短语与词典词照常保留。
            if text.chars().count() <= 2 && self.dict.word_freq(text) == 0 {
                continue;
            }
            let exact = keys.len() == raw.len();
            let min = if exact {
                MIN_PHRASE_EXACT
            } else {
                MIN_PHRASE_PREFIX
            };
            if count < min {
                continue;
            }
            let score = if exact {
                PHRASE_SCORE_EXACT
            } else {
                PHRASE_SCORE_PREFIX
            } + (count as f64).ln()
                // 短语候选是在用户词加分之后才生成的：这里补上，保证和普通候选同一把尺子
                + self.user.bonus(text);
            // 按键完全命中的「明确选择」：压过当前首选，保证同一个按键串先给用户选过的词。
            let score = if exact && !overridden.contains(&keys) && base_top.is_finite() {
                overridden.push(keys);
                score.max(base_top + 0.5)
            } else {
                score
            };
            // 解码器已经给出同样的词时只提分，不塞重复候选
            if let Some(existing) = cands
                .iter_mut()
                .find(|c| c.text == text && c.consumed == consumed)
            {
                existing.score = existing.score.max(score);
                continue;
            }
            let mut candidate =
                Candidate::new(text, consumed, CandidateKind::Phrase, score).with_comment("短语");
            if !exact {
                candidate.match_quality = liana_core::MatchQuality::Predictive;
            }
            cands.push(candidate);
        }
    }

    /// 营养词按键召回：喂过的词按派生拼音召回（教一次，处处可用）。
    ///
    /// 按键完全命中时给整句量级的分；只是前缀时给补全分。与短语候选同一套
    /// 去重规则：解码器已给出同样的词时只提分，不塞重复候选。
    fn push_nutrition_candidates(&self, cands: &mut Vec<liana_core::Candidate>) {
        use liana_core::{Candidate, CandidateKind};
        let raw: String = self
            .buffer
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .map(|c| c.to_ascii_lowercase())
            .collect();
        let consumed = self.buffer.chars().count();
        if raw.chars().count() < MIN_PHRASE_QUERY {
            return;
        }
        for (keys, term, strength) in self.nutrition.prefix_matches(&raw, 5) {
            let exact = keys.len() == raw.len();
            let score = if exact {
                feed::NUTRITION_SCORE_EXACT
            } else {
                feed::NUTRITION_SCORE_PREFIX
            } + (strength.max(1) as f64).ln();
            if let Some(existing) = cands
                .iter_mut()
                .find(|c| c.text == term && c.consumed == consumed)
            {
                existing.score = existing.score.max(score);
                continue;
            }
            let mut candidate =
                Candidate::new(term, consumed, CandidateKind::Phrase, score).with_comment("营养词");
            if !exact {
                candidate.match_quality = liana_core::MatchQuality::Predictive;
            }
            cands.push(candidate);
        }
    }

    /// 中英混输：中文模式里掺入英文候选。
    ///
    /// 触发条件：输入无法完整解成中文（有残余）、本身是长度 ≥3 的英文词、
    /// 是词库逐段命中的代码标识符（getUser / get_user）、或用户按了 Shift
    /// （大写意图）。两字母短拼（he/an）不触发，避免拼音噪声。
    ///
    /// 锚定插入：有全覆盖中文在场时，最优英文候选（精确词/标识符）的分数
    /// 顶到中文最高分之下 0.5——排进候选窗首屏（紧随中文首选），不再沉底
    /// 十几位开外。选过一次后 user.bonus 按文本加分，同前缀下次更靠前。
    /// 目标语言候选：把中文候选翻成目标语言的词，追加在候选栏末尾。
    ///
    /// 三条硬规则，都是为了不让它破坏中文输入：
    /// 1. 只查**整词命中**的词表（不做前缀、不做模糊），查不到就不给；
    /// 2. 只翻覆盖全部输入的中文候选，缺字的半截候选不翻；
    /// 3. 追加在末尾、分数低于对应中文候选，中文首选永远是第一条。
    fn target_candidates(&self, cands: &[liana_core::Candidate]) -> Vec<liana_core::Candidate> {
        use liana_core::CandidateKind;
        let Some(lang) = self.target_language else {
            return Vec::new();
        };
        if !self.is_chinese() || self.buffer.is_empty() {
            return Vec::new();
        }
        // 词表只有中英；别的语言在 set_target_language 就被拒了，这里再兜一次。
        if lang != "en" {
            return Vec::new();
        }
        let glossary = liana_gloss::EnGlossary::shared();
        let consumed = self.buffer.chars().count();
        let mut out: Vec<liana_core::Candidate> = Vec::new();
        let mut seen: Vec<&str> = cands.iter().map(|c| c.text.as_str()).collect();
        for c in cands {
            if c.consumed != consumed {
                continue;
            }
            let Some(word) = glossary.word(&c.text) else {
                continue;
            };
            if seen.contains(&word) {
                continue;
            }
            seen.push(word);
            out.push(
                liana_core::Candidate::new(
                    word.to_string(),
                    consumed,
                    CandidateKind::Word,
                    c.score - 0.5,
                )
                .with_comment(lang.to_uppercase()),
            );
            if out.len() >= MAX_TARGET_CANDIDATES {
                break;
            }
        }
        out
    }

    fn push_english_candidates(&self, cands: &mut Vec<liana_core::Candidate>) {
        use liana_core::CandidateKind;
        let raw = self.buffer.as_str();
        let has_real_zh = cands
            .iter()
            .any(|c| c.kind != CandidateKind::Literal && c.text.chars().any(is_phrase_char));
        let lower = raw.to_ascii_lowercase();
        let upper_intent = raw.chars().any(|c| c.is_ascii_uppercase());
        let identifier = self.en.decode_identifier(raw);
        let exact_word = lower.chars().count() >= MIN_EXACT_ENGLISH && self.en.contains(&lower);
        if has_real_zh && !exact_word && identifier.is_none() && !upper_intent {
            return;
        }
        let consumed = raw.chars().count();
        // 全覆盖中文候选的最高分（锚定插入的基准）
        let zh_top = cands
            .iter()
            .filter(|c| c.consumed == consumed && c.text.chars().any(is_phrase_char))
            .map(|c| c.score)
            .reduce(f64::max);
        let mut incoming: Vec<_> = self
            .en
            .decode_for_mix(raw)
            .into_iter()
            .take(MAX_MIXED_ENGLISH)
            .collect();
        // 标识符候选：词表里没有这种形态（getUser），单独立一条
        if let Some(text) = identifier {
            incoming.push(
                liana_core::Candidate::new(text, consumed, CandidateKind::Word, 9.0)
                    .with_comment("标识符"),
            );
        }
        for mut c in incoming {
            c.consumed = consumed;
            c.score = c.score.max(-100.0);
            if let Some(top) = zh_top {
                let is_best = c.text.to_lowercase() == lower
                    || c.comment.as_deref() == Some("标识符");
                if is_best && c.score < top {
                    if c.comment.is_none() {
                        c.comment = Some("英文".into());
                    }
                    c.score = top - 0.5;
                }
            }
            cands.push(c);
        }
    }

    /// 打得准就不出纠错：输入存在「全拼恰好覆盖的真实词候选」时（= 没打错），
    /// 丢掉部分覆盖的纠错候选——nihao 里的 里[li]/机[ji]、shuru 里的 是[shi]
    /// 这类噪声是候选注释的最大来源（用户反馈：只有常见错别字/特别发音才需要标注）。
    /// 整词纠错（gao→好、si→四，consumed == 输入全长）与补全（输入法 shu ru fa）
    /// 不受影响。kernel 层做不了这个判断（需要「真实词」信号），所以放在这里。
    fn suppress_partial_corrections(&self, cands: &mut Vec<liana_core::Candidate>) {
        use liana_core::CommentRole;
        let raw_len = self.buffer.chars().count();
        let well_typed = cands.iter().any(|c| {
            c.comment_role == CommentRole::ExactReading
                && c.consumed == raw_len
                && c.text.chars().any(is_phrase_char)
        });
        if well_typed {
            cands.retain(|c| {
                c.comment_role != CommentRole::CorrectedReading || c.consumed == raw_len
            });
        }
    }
}

    /// 能进短语库的字符：中日韩文字。英文、数字、符号、表情都排除在外。
fn is_phrase_char(c: char) -> bool {
    matches!(c, '\u{3400}'..='\u{9fff}' | '\u{f900}'..='\u{faff}')
}

/// 是否 CJK 表意文字（FFI 的 englishLike 判定与内核同源）。
pub fn is_cjk_char(c: char) -> bool {
    is_phrase_char(c)
}

/// 知你重排的等价层：literal 归属相同且覆盖的按键数相同。
/// 与 `Candidate::rank_cmp` 的层级键一致，层内换位永远不会跨层。
fn same_tier(a: &Candidate, b: &Candidate) -> bool {
    (a.kind == CandidateKind::Literal) == (b.kind == CandidateKind::Literal)
        && a.consumed == b.consumed
        && a.match_quality == b.match_quality
}

/// 给营养词派生按键串：逐字查词典里的最高频读音并拼接。
/// 含生僻字（词典无读音）时返回空串——该词不做按键召回，只享受加分。
fn derive_nutrition_keys(term: &str, dict: &Dictionary) -> String {
    let readings = dict.char_pinyin();
    let mut keys = String::new();
    for ch in term.trim().chars() {
        match readings.get(&ch) {
            Some(syl) => keys.push_str(syl),
            None => return String::new(),
        }
    }
    keys
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(mode: Mode) -> Session {
        Session::with_mode(Arc::new(Dictionary::embedded()), mode)
    }

    fn type_str(s: &mut Session, text: &str) {
        for ch in text.chars() {
            s.feed(ch);
        }
    }

    /// 外部语言包：注册即可用——引擎里没有为它写过任何分支。
    struct TestPack;

    impl liana_core::LanguagePack for TestPack {
        fn id(&self) -> &'static str {
            "es-test"
        }

        fn label(&self) -> &'static str {
            "Español (test)"
        }

        fn feed_policy(&self) -> liana_core::FeedPolicy {
            liana_core::FeedPolicy::Unicode
        }

        fn decode(&self, input: &str) -> Vec<Candidate> {
            vec![Candidate::new(
                format!("ES:{input}"),
                input.chars().count(),
                CandidateKind::Word,
                9.0,
            )]
        }
    }

    #[test]
    fn external_language_pack_needs_no_engine_branch() {
        let mut s = session(Mode::Pinyin);
        assert_eq!(s.language(), "pinyin");
        assert!(s.register_language(Box::new(TestPack)));

        assert!(s.set_language("es-test"));
        assert_eq!(s.language(), "es-test");
        type_str(&mut s, "hola");
        let cands = &s.composition().candidates;
        assert_eq!(cands.first().map(|c| c.text.as_str()), Some("ES:hola"));

        // 未知 id 不改现状。
        assert!(!s.set_language("nope"));
        assert_eq!(s.language(), "es-test");

        // 切回内置语言仍走原路径。
        assert!(s.set_language("pinyin"));
        assert_eq!(s.language(), "pinyin");
        type_str(&mut s, "nihao");
        assert_eq!(s.composition().candidates[0].text, "你好");
    }

    /// 注册表接管后，日文预编辑串仍由包提供（不再写死在 refresh 里）。
    #[test]
    fn japanese_preedit_comes_from_the_pack() {
        let mut s = session(Mode::Japanese);
        type_str(&mut s, "nihon");
        assert_eq!(s.composition().preedit, "にほん");
        // M1 起首选是汉字；假名仍保留在候选里，用户可回退原样上屏。
        assert_eq!(s.composition().candidates[0].text, "日本");
        assert!(s.composition().candidates.iter().any(|c| c.text == "にほん"));
    }

    /// ASCII 策略的包：非 ASCII 一律拒收，和中文/英文同一道闸门。
    struct AsciiPack;

    impl liana_core::LanguagePack for AsciiPack {
        fn id(&self) -> &'static str {
            "ascii-test"
        }

        fn label(&self) -> &'static str {
            "Ascii (test)"
        }

        fn feed_policy(&self) -> liana_core::FeedPolicy {
            liana_core::FeedPolicy::Ascii
        }

        fn decode(&self, input: &str) -> Vec<Candidate> {
            vec![Candidate::new(
                format!("A:{input}"),
                input.chars().count(),
                CandidateKind::Word,
                1.0,
            )]
        }
    }

    /// Unicode 包拿到的是「包自己说能收的键」，不是「引擎替它筛过的 ASCII」。
    #[test]
    fn unicode_pack_accepts_non_ascii_keystrokes() {
        let mut s = session(Mode::Pinyin);
        assert!(s.register_language(Box::new(TestPack)));
        assert!(s.set_language("es-test"));

        assert!(s.feed('ñ'), "Unicode 包应接受变音符");
        assert_eq!(s.buffer(), "ñ");
        assert_eq!(s.composition().candidates[0].text, "ES:ñ");

        s.clear();
        assert!(s.feed('한'), "Unicode 包应接受谚文");
        assert!(s.feed('국'));
        assert_eq!(s.buffer(), "한국");
        assert_eq!(s.composition().candidates[0].text, "ES:한국");
    }

    /// 守卫：放开 Unicode 不等于放开中文/英文——变音符不能污染拼音缓冲。
    #[test]
    fn chinese_and_english_still_reject_non_ascii() {
        let mut zh = session(Mode::Pinyin);
        assert!(!zh.feed('ñ'), "拼音缓冲不能被变音符污染");
        assert!(!zh.feed('한'), "拼音缓冲不能被谚文污染");
        assert!(zh.buffer().is_empty());

        let mut en = session(Mode::English);
        assert!(!en.feed('ñ'));
        assert!(en.buffer().is_empty());
    }

    /// Ascii 策略的包不因为「能注册」就得到 Unicode 权限。
    #[test]
    fn ascii_policy_pack_rejects_non_ascii() {
        let mut s = session(Mode::Pinyin);
        assert!(s.register_language(Box::new(AsciiPack)));
        assert!(s.set_language("ascii-test"));
        assert!(!s.feed('ñ'), "Ascii 策略的包不接受变音符");
        assert!(s.feed('x'));
        assert_eq!(s.buffer(), "x");
    }



    #[test]
    fn pinyin_type_and_commit() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "nihao");
        assert_eq!(s.composition().raw, "nihao");
        assert_eq!(s.composition().preedit, "ni hao");
        assert_eq!(s.composition().candidates[0].text, "你好");
        assert_eq!(s.select(0).as_deref(), Some("你好"));
        assert!(s.buffer().is_empty());
        assert!(s.composition().is_empty());
    }

    #[test]
    fn ai_promotion_cannot_cross_spelling_quality() {
        let mut s = session(Mode::Pinyin);
        let exact = Candidate::new("你好", 5, CandidateKind::Word, 1.0);
        let corrected =
            Candidate::new("利好", 5, CandidateKind::Word, 100.0).with_reading("li hao");
        s.comp.candidates = vec![exact, corrected];
        assert!(!s.promote(1));
        assert_eq!(s.comp.candidates[0].text, "你好");
        assert!(!same_tier(&s.comp.candidates[0], &s.comp.candidates[1]));
    }

    #[test]
    fn promote_moves_within_tier_only() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "shi");
        let comp = s.composition().clone();
        let same = comp
            .candidates
            .iter()
            .position(|c| {
                c.consumed == comp.candidates[0].consumed
                    && c.text != comp.candidates[0].text
                    && c.kind != CandidateKind::Literal
            });
        let i = same.expect("shi 应有同层的其他候选");
        {
            let text = comp.candidates[i].text.clone();
            assert!(s.promote(i));
            assert_eq!(s.composition().candidates[0].text, text);
            assert_eq!(s.select(0).as_deref(), Some(text.as_str()));
        }
        assert!(!s.promote(0));
    }

    #[test]
    fn select_keeps_remaining_buffer() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "ni");
        let c = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "你")
            .expect("应有「你」");
        assert_eq!(s.select(c).as_deref(), Some("你"));
        assert!(s.buffer().is_empty());

        type_str(&mut s, "nihao");
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "你" && c.consumed == 2)
            .expect("应有消费 2 字符的「你」");
        assert_eq!(s.select(idx).as_deref(), Some("你"));
        assert_eq!(s.buffer(), "hao");
        assert_eq!(s.composition().candidates[0].text, "好");
    }

    #[test]
    fn backspace_and_clear() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "ni");
        assert!(s.backspace());
        assert_eq!(s.buffer(), "n");
        assert!(s.backspace());
        assert!(!s.backspace());
        type_str(&mut s, "hao");
        s.clear();
        assert!(s.composition().is_empty());
    }

    #[test]
    fn ignores_non_letter_keys() {
        let mut s = session(Mode::Pinyin);
        assert!(!s.feed(' '));
        assert!(!s.feed('1'));
        assert!(s.feed('n'));
        assert!(s.feed('\''));
        assert!(s.feed(';'));
    }

    #[test]
    fn commit_raw_returns_typed_text() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "zzz");
        assert_eq!(s.commit_raw().as_deref(), Some("zzz"));
        assert!(s.commit_raw().is_none());
    }

    #[test]
    fn external_commit_feeds_voice_then_typing_context() {
        let mut s = session(Mode::Pinyin);
        // 语音上屏「北京」→ 记词
        s.commit_external("北京");
        assert_eq!(s.user_model().count("北京"), 1);

        // 接着打「世界」→ 二元组 北京→世界 被记录（语音喂给打字）
        type_str(&mut s, "shijie");
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "世界")
            .expect("应有「世界」");
        s.select(idx);

        // 反向：先打字后语音，同样形成二元组
        s.commit_external("啊");
        assert!(s.user_model().pair_count("世界", "啊") > 0, "先打字后语音也要形成二元组");
    }

    #[test]
    fn external_commit_ignores_blank() {
        let mut s = session(Mode::Pinyin);
        s.commit_external("");
        s.commit_external(" \n\t");
        assert!(s.user_model().is_empty(), "空白文本不该进用户词库");
        assert_eq!(s.last_committed(), None, "空白文本不该改上下文");
    }

    #[test]
    fn shuangpin_modes_work() {
        let mut s = session(Mode::Shuangpin(liana_core::Scheme::Flypy));
        type_str(&mut s, "nihc");
        assert_eq!(s.composition().candidates[0].text, "你好");
        assert_eq!(s.composition().preedit, "ni hao");

        s.set_mode(Mode::Shuangpin(liana_core::Scheme::Mspy));
        type_str(&mut s, "hk");
        assert!(s.composition().candidates.iter().any(|c| c.text == "好"));
    }

    #[test]
    /// 「打中文，候选里直接出英文」：中文首选不许被顶掉，英文追加在末尾，关掉就消失。
    #[test]
    fn target_language_appends_english_candidates() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "nihao");
        let zh_top = s.composition().candidates.first().unwrap().text.clone();
        assert_eq!(zh_top, "你好");
        assert!(
            s.composition().candidates.iter().all(|c| c.comment.as_deref() != Some("EN")),
            "默认不该有英文候选：用户没开"
        );

        assert!(s.set_target_language("en"));
        let cands = &s.composition().candidates;
        let en: Vec<_> = cands
            .iter()
            .filter(|c| c.comment.as_deref() == Some("EN"))
            .collect();
        assert_eq!(en.len(), 1, "nihao 应给一条英文候选：{:?}", cands.iter().map(|c| (&c.text, &c.comment)).collect::<Vec<_>>());
        assert_eq!(en[0].text, "hello");
        assert_eq!(cands.first().unwrap().text, "你好", "中文首选被英文顶掉了");
        assert_eq!(cands.last().unwrap().text, "hello", "英文候选必须排在末尾");

        // 选中英文候选要真能上屏（索引与候选栏一致）。
        let index = cands.iter().position(|c| c.text == "hello").unwrap();
        assert_eq!(s.select(index).as_deref(), Some("hello"));

        assert!(s.set_target_language("off"));
        assert!(
            s.composition().candidates.iter().all(|c| c.comment.as_deref() != Some("EN")),
            "关掉以后英文候选应立即消失"
        );
        // 没有词表的语言必须明确拒绝，不能装作开了。
        assert!(!s.set_target_language("ja"));
        assert_eq!(s.target_language(), None);
    }

    fn candidates_keep_coverage_tiers() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "nihao");
        let c = &s.composition().candidates;
        let zh: Vec<_> = c
            .iter()
            .filter(|x| x.kind != liana_core::CandidateKind::Literal)
            .collect();
        let first_partial = zh.iter().position(|x| x.consumed < 5).unwrap_or(zh.len());
        assert!(first_partial > 0, "应有覆盖全部输入的候选");
        assert!(
            zh[..first_partial].iter().all(|x| x.consumed == 5),
            "覆盖全部的候选必须排在最前: {:?}",
            zh.iter().map(|x| (&x.text, x.consumed)).collect::<Vec<_>>()
        );
        assert!(
            zh[first_partial..].iter().all(|x| x.consumed < 5),
            "部分覆盖的候选不能插队: {:?}",
            zh.iter().map(|x| (&x.text, x.consumed)).collect::<Vec<_>>()
        );
        assert_eq!(
            c.last().map(|x| x.kind),
            Some(liana_core::CandidateKind::Literal),
            "原样上屏永远垫底"
        );
    }

    #[test]
    fn bigram_context_boosts_next_word() {
        let mut s = session(Mode::Pinyin);

        // 训练「北京 → 世界」：两次上屏形成二元组
        for _ in 0..3 {
            type_str(&mut s, "beijing");
            let idx = s
                .composition()
                .candidates
                .iter()
                .position(|c| c.text == "北京")
                .expect("应有「北京」");
            s.select(idx);
            type_str(&mut s, "shijie");
            let idx = s
                .composition()
                .candidates
                .iter()
                .position(|c| c.text == "世界")
                .expect("应有「世界」");
            s.select(idx);
        }
        assert!(s.user_model().pair_count("北京", "世界") > 0);

        // 上下文是「北京」时，世界应得到加分
        type_str(&mut s, "beijing");
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "北京")
            .expect("应有「北京」");
        s.select(idx);
        assert_eq!(s.last_committed(), Some("北京"));
        type_str(&mut s, "shijie");
        let with_ctx = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.text == "世界")
            .expect("应有「世界」")
            .score;

        // 上下文换成别的词后，同一候选分数应更低
        s.reset_context();
        s.clear();
        type_str(&mut s, "nihao");
        s.select(0);
        type_str(&mut s, "shijie");
        let without_ctx = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.text == "世界")
            .expect("应有「世界」")
            .score;
        assert!(
            with_ctx > without_ctx,
            "有上下文 {with_ctx} 应高于无上下文 {without_ctx}"
        );
    }

    /// 用户明确选了非首选：同一个按键串下一次就该先给这个词；改回来也要一次生效。
    #[test]
    fn deliberate_correction_binds_exact_keys_once() {
        let mut dict = Dictionary::embedded();
        dict.insert("gong'shi", "公示", 200_000);
        dict.insert("gong'shi", "攻势", 20_000);
        let mut s = Session::with_mode(Arc::new(dict), Mode::Pinyin);
        s.set_evolution_context(Some("dev.test"), 10, true, 1_000);

        type_str(&mut s, "gongshi");
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "攻势")
            .expect("应有「攻势」");
        assert!(idx > 0, "初始首选应是更常用的「公示」");
        s.select(idx);
        s.reset_context();
        type_str(&mut s, "gongshi");
        assert_eq!(
            s.composition().candidates[0].text,
            "攻势",
            "一次明确纠正后应首选「攻势」"
        );

        // 又改回「公示」：同样一次生效，并且压过上一次的选择
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "公示")
            .expect("应有「公示」");
        assert!(idx > 0);
        s.select(idx);
        s.reset_context();
        type_str(&mut s, "gongshi");
        assert_eq!(
            s.composition().candidates[0].text,
            "公示",
            "再次纠正也应立刻生效"
        );
    }

    #[test]
    fn mixed_input_completes_english_word() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "hello");
        let c = &s.composition().candidates;
        assert_eq!(c[0].text, "hello", "{c:?}");
        assert_eq!(c[0].consumed, 5);
        assert_eq!(s.select(0).as_deref(), Some("hello"));
    }

    #[test]
    fn mixed_input_keeps_case_intent() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "Hello");
        let c = &s.composition().candidates;
        assert_eq!(c[0].text, "Hello", "{c:?}");
    }

    #[test]
    fn mixed_input_does_not_noise_short_pinyin() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "he");
        let c = &s.composition().candidates;
        assert_ne!(c[0].text, "he", "短拼音不应被英文词抢占: {c:?}");
        assert_eq!(s.composition().preedit, "he");
    }

    #[test]
    fn mixed_input_exact_long_word_beats_partial_chinese() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "test");
        let c = &s.composition().candidates;
        assert_eq!(c[0].text, "test", "{c:?}");
    }

    #[test]
    fn mixed_input_pinyin_solvable_english_near_top() {
        // date：da'te 拼音可解，但 date 也是词库英文词——应进候选窗首屏
        // （旧实现沉底十几位开外，用户看不见，只能切模式）
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "date");
        let c = &s.composition().candidates;
        let pos = c.iter().position(|x| x.text.to_lowercase() == "date");
        assert!(pos.is_some_and(|p| p <= 3), "date 应在首屏（≤第 4 位）: {c:?}");
    }

    #[test]
    fn mixed_input_three_letter_word_mixes() {
        // get：3 字母英文词也要触发（此前 ≥4 才行，get/run/map 全被挡）
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "get");
        let c = &s.composition().candidates;
        assert!(
            c.iter().take(4).any(|x| x.text.to_lowercase() == "get"),
            "get 应进首屏: {c:?}"
        );
    }

    #[test]
    fn identifier_snake_case_candidate() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "get_user");
        let c = &s.composition().candidates;
        assert!(
            c.iter().take(4).any(|x| x.text == "get_user"),
            "get_user 应以标识符候选出现在首屏: {c:?}"
        );
    }

    #[test]
    fn identifier_camel_case_candidate() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "getUser");
        let c = &s.composition().candidates;
        assert!(
            c.iter().take(4).any(|x| x.text == "getUser"),
            "getUser 应以标识符候选出现在首屏: {c:?}"
        );
    }

    #[test]
    fn underscore_feeds_into_buffer_anytime() {
        let mut s = session(Mode::Pinyin);
        assert!(s.feed('_'), "下划线是标识符意图，应随时入缓冲");
        type_str(&mut s, "get");
        assert_eq!(s.buffer(), "_get");
    }

    #[test]
    fn emoji_mode_featured_and_filter() {
        let mut s = session(Mode::Emoji);
        let c = &s.composition().candidates;
        assert!(!c.is_empty());
        assert_eq!(c[0].text, "😀");

        type_str(&mut s, "daku");
        let c = &s.composition().candidates;
        assert_eq!(c[0].text, "😭", "{c:?}");
        assert_eq!(s.select(0).as_deref(), Some("😭"));
        assert!(s.buffer().is_empty());
        assert_eq!(s.user_model().count("😭"), 0, "表情不进用户词库");
    }

    #[test]
    fn english_mode_keeps_case() {
        let mut s = session(Mode::English);
        type_str(&mut s, "Hel");
        assert_eq!(s.composition().candidates[0].text, "Help");
    }

    #[test]
    fn japanese_mode_previews_kana() {
        let mut s = session(Mode::Japanese);
        type_str(&mut s, "nihon");
        assert_eq!(s.composition().preedit, "にほん");
        assert_eq!(s.composition().candidates[0].text, "日本");
        assert!(s.composition().candidates.iter().any(|c| c.text == "にほん"));
    }

    #[test]
    fn pinyin_mode_detects_japanese_romaji() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "nihon");
        assert_eq!(s.composition().candidates[0].text, "日本");
        assert_eq!(s.composition().preedit, "にほん");
        assert_eq!(s.language(), "pinyin", "自动识别不改语言状态");
    }

    #[test]
    fn pinyin_mode_detects_gakkou() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "gakkou");
        assert_eq!(s.composition().candidates[0].text, "学校");
    }

    #[test]
    fn japanese_mode_detects_pinyin() {
        let mut s = session(Mode::Japanese);
        type_str(&mut s, "nihao");
        assert_eq!(s.composition().candidates[0].text, "你好");
        assert_eq!(s.language(), "ja");
    }

    #[test]
    fn pinyin_mode_keeps_pure_chinese() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "zhongguo");
        assert_eq!(s.composition().candidates[0].text, "中国");
    }

    #[test]
    fn user_model_reranks_after_repeated_selection() {
        let mut s = session(Mode::Pinyin);
        s.clear();
        type_str(&mut s, "shi");
        assert_ne!(s.composition().candidates[0].text, "时", "初始不应是「时」");
        for _ in 0..12 {
            s.clear();
            type_str(&mut s, "shi");
            let idx = s
                .composition()
                .candidates
                .iter()
                .position(|c| c.text == "时")
                .expect("应有「时」");
            s.select(idx);
        }
        s.clear();
        type_str(&mut s, "shi");
        assert_eq!(
            s.composition().candidates[0].text,
            "时",
            "重复选择后应被重排到首位（当前首位: {}）",
            s.composition().candidates[0].text
        );
    }

    #[test]
    fn traditional_converts_candidates_but_learns_simplified() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "xuexi");
        let simplified = s.composition().candidates[0].text.clone();
        assert_eq!(simplified, "学习");
        s.clear();

        s.set_traditional(true);
        assert!(s.traditional());
        type_str(&mut s, "xuexi");
        assert_eq!(s.composition().candidates[0].text, "學習");
        assert_eq!(s.select(0).as_deref(), Some("學習"));
        assert_eq!(s.user_model().count("学习"), 1, "学习应记在简体词条上");
        assert_eq!(s.user_model().count("學習"), 0);

        // 关掉开关后回到简体，之前的学习仍然生效
        s.set_traditional(false);
        type_str(&mut s, "xuexi");
        assert_eq!(s.composition().candidates[0].text, "学习");
    }

    #[test]
    fn traditional_keeps_english_and_emoji_untouched() {
        let mut s = session(Mode::Pinyin);
        s.set_traditional(true);
        type_str(&mut s, "hello");
        assert_eq!(s.composition().candidates[0].text, "hello");

        s.set_mode(Mode::Emoji);
        type_str(&mut s, "daku");
        assert_eq!(s.composition().candidates[0].text, "😭");
    }

    #[test]
    fn symbol_mode_triggers_on_u_prefix() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "u");
        let c = &s.composition().candidates;
        assert!(!c.is_empty());
        assert!(
            c.iter()
                .all(|x| x.kind == liana_core::CandidateKind::Symbol),
            "{c:?}"
        );

        s.clear();
        type_str(&mut s, "uduihao");
        assert_eq!(s.composition().candidates[0].text, "✓");
        assert_eq!(s.select(0).as_deref(), Some("✓"));
        assert!(s.buffer().is_empty(), "符号上屏后应吃掉整个缓冲");
    }

    #[test]
    fn direct_pinyin_symbol_names_rank_first() {
        let cases = [
            ("douhao", "，"),
            ("juhao", "。"),
            ("pozhehao", "——"),
            ("xiangshang", "↑"),
            ("xiangxia", "↓"),
            ("xiangzuo", "←"),
            ("xiangyou", "→"),
            ("zuobian", "←"),
            ("youbian", "→"),
            ("shangbian", "↑"),
            ("xiabian", "↓"),
            ("jia", "+"),
            ("jiahao", "+"),
            ("jian", "-"),
            ("jianhao", "-"),
            ("cheng", "×"),
            ("chenghao", "×"),
            ("chu", "÷"),
            ("chuhao", "÷"),
            ("baifen", "%"),
            ("baifenhao", "%"),
        ];
        for (query, glyph) in cases {
            let mut s = session(Mode::Pinyin);
            type_str(&mut s, query);
            let c = &s.composition().candidates;
            assert_eq!(c.first().map(|x| x.text.as_str()), Some(glyph), "{query}: {c:?}");
            assert_eq!(c[0].kind, liana_core::CandidateKind::Symbol, "{query}");
            assert_eq!(c[0].consumed, query.chars().count(), "{query}");
            assert!(c.iter().any(|x| x.kind == liana_core::CandidateKind::Word || x.kind == liana_core::CandidateKind::Char || x.kind == liana_core::CandidateKind::Sentence), "普通候选仍保留: {c:?}");
            assert_eq!(s.select(0).as_deref(), Some(glyph), "{query}");
            assert!(s.buffer().is_empty(), "符号上屏后应吃掉整个缓冲: {query}");
        }
        // 不是完整符号名时维持普通拼音候选，不误触发。
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "douha");
        assert_ne!(s.composition().candidates[0].text, "，");

        // 双拼同样按会话 preedit 的全拼（dou hao）直通符号。
        let mut sp = session(Mode::Shuangpin(liana_core::Scheme::Flypy));
        type_str(&mut sp, "dzhc");
        assert_eq!(sp.composition().preedit, "dou hao");
        assert_eq!(sp.composition().candidates[0].text, "，", "{:?}", sp.composition().candidates);
        assert_eq!(sp.select(0).as_deref(), Some("，"));
        assert!(sp.buffer().is_empty());
    }

    #[test]
    fn symbol_prefix_falls_back_to_pinyin_when_no_match() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "uzzzz");
        let c = &s.composition().candidates;
        assert!(
            c.iter()
                .all(|x| x.kind != liana_core::CandidateKind::Symbol),
            "无命中应退回普通管线: {c:?}"
        );
        assert!(!c.is_empty());
    }

    #[test]
    fn symbol_prefix_does_not_break_normal_pinyin() {
        let mut s = session(Mode::Pinyin);
        // wu / nu 等以 u 结尾或含 u 的音节不受影响
        type_str(&mut s, "wu");
        assert!(
            s.composition()
                .candidates
                .iter()
                .any(|c| c.kind == liana_core::CandidateKind::Char
                    || c.kind == liana_core::CandidateKind::Word),
            "{:?}",
            s.composition().candidates
        );
    }

    #[test]
    fn phrase_is_learned_from_consecutive_commits() {
        let mut s = session(Mode::Pinyin);
        let sequence = [("beijing", "北京"), ("shijie", "世界")];
        for _ in 0..2 {
            s.reset_context();
            for (keys, text) in sequence {
                type_str(&mut s, keys);
                let idx = s
                    .composition()
                    .candidates
                    .iter()
                    .position(|c| c.text == text)
                    .unwrap_or_else(|| panic!("应有「{text}」"));
                s.select(idx);
            }
        }
        assert_eq!(
            s.user_model().phrase_count("beijingshijie", "北京世界"),
            2,
            "连续上屏应沉淀成短语"
        );

        // 窗口是最近 3 段：第三段进来后，两段与三段组合都要记上
        s.reset_context();
        for (keys, text) in [("nihao", "你好"), ("beijing", "北京"), ("shijie", "世界")] {
            type_str(&mut s, keys);
            let idx = s
                .composition()
                .candidates
                .iter()
                .position(|c| c.text == text)
                .unwrap_or_else(|| panic!("应有「{text}」"));
            s.select(idx);
        }
        assert_eq!(s.user_model().phrase_count("nihaobeijing", "你好北京"), 1);
        assert_eq!(
            s.user_model().phrase_count("nhbj", "你好北京"),
            1,
            "全拼短语应同时记下简拼，方便下次少打几个字母"
        );
        assert_eq!(
            s.user_model()
                .phrase_count("nihaobeijingshijie", "你好北京世界"),
            0,
            "超过字数/按键上限的组合不学"
        );
    }

    #[test]
    fn learned_phrase_completes_on_prefix() {
        let mut s = session(Mode::Pinyin);
        // 手工灌入一个学过 4 次的短语，避免依赖具体词库候选
        for _ in 0..4 {
            s.user_model_mut().record_phrase("zaoshanghao", "早上好");
        }
        type_str(&mut s, "zaosh");
        let c = &s.composition().candidates;
        let hit = c
            .iter()
            .find(|x| x.text == "早上好")
            .expect("前缀应补全出短语");
        assert_eq!(hit.kind, liana_core::CandidateKind::Phrase);
        assert_eq!(hit.comment.as_deref(), Some("短语"));
        assert_eq!(
            hit.comment_role,
            liana_core::CommentRole::Label,
            "标签注释不受「仅纠错时显示拼音」影响"
        );
        assert_eq!(hit.consumed, 5, "短语候选吃掉当前全部按键");
    }

    #[test]
    fn rare_phrase_does_not_surface() {
        let mut s = session(Mode::Pinyin);
        s.user_model_mut().record_phrase("zaoshanghao", "早上好");
        type_str(&mut s, "zaosh");
        assert!(
            !s.composition()
                .candidates
                .iter()
                .any(|x| x.kind == liana_core::CandidateKind::Phrase),
            "只学过一次不应冒出来: {:?}",
            s.composition().candidates
        );
    }

    #[test]
    fn english_and_symbol_commits_do_not_pollute_phrases() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "hello");
        s.select(0);
        type_str(&mut s, "uduihao");
        s.select(0);
        type_str(&mut s, "nihao");
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "你好")
            .expect("应有「你好」");
        s.select(idx);
        assert_eq!(s.user_model().phrase_len(), 0, "非中文上屏不该进短语库");
    }

    #[test]
    fn backup_roundtrip_and_rejects_damaged_package() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "nihao");
        s.select(0);
        s.user_model_mut().record_phrase("nihaoshijie", "你好世界");
        let pack = s.export_backup();
        assert!(pack.contains("#kind: userdata"), "{pack}");

        let mut fresh = session(Mode::Pinyin);
        let n = fresh.import_backup(&pack, false).expect("应能导入");
        assert!(n >= 2, "导入条目数: {n}");
        assert_eq!(fresh.user_model().count("你好"), 1);
        assert_eq!(
            fresh.user_model().phrase_count("nihaoshijie", "你好世界"),
            1
        );

        // 重复合并不翻倍
        fresh.import_backup(&pack, true).unwrap();
        assert_eq!(fresh.user_model().count("你好"), 1);

        // 损坏的包一律拒绝，且不动现有数据
        let broken = pack.replace("你好\t1", "你好\t999");
        assert!(fresh.import_backup(&broken, false).is_err());
        assert!(fresh.import_backup("随便一段文本", false).is_err());
        assert_eq!(fresh.user_model().count("你好"), 1);
    }

    #[test]
    fn switching_mode_clears_buffer() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "ni");
        s.set_mode(Mode::English);
        assert!(s.buffer().is_empty());
        assert_eq!(s.mode(), Mode::English);
    }

    /// 钉选：同层内置顶并持久化；屏蔽：候选消失、单字拒屏蔽（微信式候选管理）。
    #[test]
    fn pin_and_ban_manage_candidates() {
        let mut dict = Dictionary::embedded();
        dict.insert("gong'si", "公私", 500);
        dict.insert("gong'si", "共思", 400);
        let dict = Arc::new(dict);
        let mut s = Session::with_mode(dict.clone(), Mode::Pinyin);
        type_str(&mut s, "gongsi");
        let comp = s.composition().clone();
        assert_eq!(comp.candidates[0].text, "公司");
        // 钉选一个同层可见候选（菜单只能对可见候选操作）
        let pinned = comp.candidates[1].text.clone();
        s.pin_candidate(&pinned);
        assert_eq!(
            s.composition().candidates[0].text,
            pinned,
            "钉选后应提到所在层首位: {:?}",
            s.composition().candidates.iter().take(3).map(|c| &c.text).collect::<Vec<_>>()
        );

        // 屏蔽另一个可见多字词：从候选消失
        let banned = comp.candidates[2].text.clone();
        assert!(s.ban_candidate(&banned));
        assert!(
            !s.composition().candidates.iter().any(|c| c.text == banned),
            "屏蔽后不应再出现"
        );
        // 单字拒屏蔽（输入结构不可屏蔽）
        assert!(!s.ban_candidate("的"));

        // TSV 持久化往返
        let tsv = s.user_model().export_tsv();
        assert!(tsv.contains("@pin\t"), "{tsv}");
        assert!(tsv.contains(&format!("@ban\t{banned}")), "{tsv}");
        let mut s2 = Session::with_mode(dict.clone(), Mode::Pinyin);
        s2.pin_candidate(&pinned);
        s2.ban_candidate(&banned);
        let mut fresh = Session::with_mode(dict, Mode::Pinyin);
        fresh.import_backup(&s2.export_backup(), false);
        type_str(&mut fresh, "gongsi");
        assert_eq!(fresh.composition().candidates[0].text, pinned, "导入后钉选仍生效");
        assert!(
            !fresh.composition().candidates.iter().any(|c| c.text == banned),
            "导入后屏蔽仍生效"
        );
    }

    // ──────────── 知你教学层接线（E1） ────────────

    /// 同层内重排：奖励把「先」顶到「现」前面；不同 consumed 的层纹丝不动。
    #[test]
    fn evolution_rerank_moves_learned_word_within_tier() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("com.apple.Notes"), 10, true, 1_000);
        let mut cands = vec![
            Candidate::new("现", 4, CandidateKind::Word, 10.0),
            Candidate::new("先", 4, CandidateKind::Word, 9.0),
            Candidate::new("县", 2, CandidateKind::Char, 8.0),
            Candidate::new("xian", 4, CandidateKind::Literal, -1000.0),
        ];
        // 同一上下文里两次选「先」：奖励写进每个特征，跨特征求和越过 1.0 分差
        let feats = s.evolution_features();
        for t in [1_000u64, 1_100] {
            s.evolution
                .lock()
                .unwrap()
                .reward("先", &feats, evolution::REWARD_SELECT, t);
        }
        s.apply_evolution_rerank(&mut cands);
        assert_eq!(cands[0].text, "先", "{cands:?}");
        assert_eq!(cands[1].text, "现");
        // 部分覆盖层与 literal 层顺序不动
        assert_eq!(cands[2].text, "县");
        assert_eq!(cands[3].text, "xian");
    }

    /// 选词 → 删除的完整序列：上屏 +1 记账、删除 −2 翻负、重选 +1.5。
    #[test]
    fn select_delete_reselect_sequence_is_rewarded() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("com.apple.Notes"), 10, true, 1_000);
        type_str(&mut s, "shi");
        let top = s.composition().candidates[0].text.clone();
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == top)
            .unwrap();
        s.select(idx);
        s.note_selection(false, 1_005);

        // 选后立刻删除（窗口内）：强负
        s.note_delete(1_008);
        let tsv = s.export_evolution();
        let neg: Vec<_> = tsv
            .lines()
            .filter(|l| {
                l.starts_with(&(top.clone() + "\t"))
                    && l.split('\t').nth(2).unwrap().parse::<f32>().unwrap() < 0.0
            })
            .collect();
        assert!(!neg.is_empty(), "删除应给 {top} 留下负亲和度: {tsv}");

        // 删除后换个词重选：强正 1.5（v = 0.35 * 1.5 = 0.525）
        type_str(&mut s, "shi");
        let alt_idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text != top)
            .unwrap();
        let alt = s.composition().candidates[alt_idx].text.clone();
        s.select(alt_idx);
        s.note_selection(false, 1_020);
        let tsv = s.export_evolution();
        let reselected = tsv
            .lines()
            .filter(|l| l.starts_with(&alt))
            .any(|l| l.split('\t').nth(2).unwrap().parse::<f32>().unwrap() > 0.5);
        assert!(reselected, "重选应记 1.5 强正（0.5250）: {tsv}");
    }

    /// 删除窗口外：删除键只是普通编辑，不产生负奖励、也不武装重选。
    #[test]
    fn delete_outside_window_is_ignored() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("com.apple.Notes"), 10, true, 1_000);
        type_str(&mut s, "shi");
        s.select(0);
        s.note_selection(false, 1_000);
        s.note_delete(1_000 + DELETE_WINDOW_SECS + 1);
        let tsv = s.export_evolution();
        assert!(
            !tsv.lines().any(|l| l
                .split('\t')
                .nth(2)
                .and_then(|v| v.parse::<f32>().ok())
                .is_some_and(|v| v < 0.0)),
            "窗口外的删除不该有负奖励: {tsv}"
        );
        // 重选期待未武装：下一次选词按普通 +1 记账（0.3500 而非 0.5250）
        type_str(&mut s, "shi");
        s.select(0);
        s.note_selection(false, 2_000);
        let tsv = s.export_evolution();
        assert!(
            !tsv.lines().any(|l| l.contains("\t0.5250\t")),
            "重选期待应在窗口外过期: {tsv}"
        );
    }

    /// 关闭知你：不重排、不记账。
    #[test]
    fn disabled_evolution_is_identity() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("com.apple.Notes"), 10, false, 1_000);
        let mut cands = vec![
            Candidate::new("现", 4, CandidateKind::Word, 10.0),
            Candidate::new("先", 4, CandidateKind::Word, 9.0),
        ];
        let feats = s.evolution_features();
        s.evolution
            .lock()
            .unwrap()
            .reward("先", &feats, evolution::REWARD_SELECT, 1_000);
        s.evolution
            .lock()
            .unwrap()
            .reward("先", &feats, evolution::REWARD_SELECT, 1_100);
        s.apply_evolution_rerank(&mut cands);
        assert_eq!(cands[0].text, "现", "关闭时不得重排");

        type_str(&mut s, "shi");
        let before = s.export_evolution();
        s.select(0);
        s.note_selection(false, 1_200);
        s.note_delete(1_300);
        assert_eq!(s.export_evolution(), before, "关闭时不得记账（直接注入的底账保持原样）");
    }

    /// 覆盖分层不变式：对部分覆盖候选狂加奖励也不能让它越级。
    #[test]
    fn coverage_tiers_survive_heavy_rewards() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("com.apple.Terminal"), 22, true, 1_000);
        type_str(&mut s, "nihao");
        let partial = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.consumed < 5 && c.kind != CandidateKind::Literal)
            .expect("应有部分覆盖候选");
        for i in 0..6u64 {
            let idx = s
                .composition()
                .candidates
                .iter()
                .position(|c| c.consumed < 5 && c.kind != CandidateKind::Literal)
                .unwrap_or(partial);
            s.select(idx);
            s.note_selection(true, 1_000 + i * 10);
            // 重新打出同样的输入（select 会消费缓冲）
            s.clear();
            type_str(&mut s, "nihao");
        }
        let c = &s.composition().candidates;
        let zh: Vec<_> = c
            .iter()
            .filter(|x| x.kind != CandidateKind::Literal)
            .collect();
        let first_partial = zh.iter().position(|x| x.consumed < 5).unwrap_or(zh.len());
        assert!(first_partial > 0);
        assert!(
            zh[..first_partial].iter().all(|x| x.consumed == 5),
            "全覆盖候选必须仍在最前: {:?}",
            zh.iter().map(|x| (x.text.clone(), x.consumed)).collect::<Vec<_>>()
        );
        assert_eq!(c.last().map(|x| x.kind), Some(CandidateKind::Literal));
    }

    // ──────────── 知你喂食层接线（E2） ────────────

    /// 营养词加分：喂过的词在候选里分数变高；忘记后回落。
    #[test]
    fn nutrition_bonus_lifts_candidate() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "beijing");
        let baseline = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.text == "北京")
            .expect("应有「北京」")
            .score;

        assert!(s.nutrition_add("北京", "会议纪要.txt", 3, 1_000));
        s.clear();
        type_str(&mut s, "beijing");
        let fed = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.text == "北京")
            .expect("应有「北京」")
            .score;
        assert!(fed > baseline, "营养词应获得词典级加分: {baseline} → {fed}");

        s.nutrition_forget("北京");
        s.clear();
        type_str(&mut s, "beijing");
        let forgotten = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.text == "北京")
            .unwrap()
            .score;
        assert_eq!(forgotten, baseline, "忘记后加分应完全消失");
    }

    /// 按键串派生：词典有的字拼出音节串；含缺字的词派生为空（只加分不召回）。
    #[test]
    fn nutrition_keys_derive_from_dict() {
        let mut s = session(Mode::Pinyin);
        assert!(s.nutrition_add("北京高", "测试文档", 2, 1_000));
        let entry = s.nutrition().get("北京高").expect("应已入库");
        assert_eq!(entry.keys, "beijinggao", "{entry:?}");

        // 「界」不在内置小词典里：含它的词派生失败，但词本身仍入库享受加分
        assert!(s.nutrition_add("世界级", "测试文档", 2, 1_100));
        let entry = s.nutrition().get("世界级").expect("应已入库");
        assert_eq!(entry.keys, "", "缺字词不做按键召回: {entry:?}");
        assert!(s.nutrition().bonus("世界级") > 0.0);
    }

    /// 喂过的词按派生拼音整键召回（解码器已能给出同一词时只提分、不重复出候选）。
    #[test]
    fn nutrition_phrase_recall_on_exact_keys() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "beijinggao");
        let baseline = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.text == "北京高" && c.consumed == 10)
            .expect("单字组合应给出「北京高」")
            .score;
        s.clear();

        assert!(s.nutrition_add("北京高", "会议纪要", 2, 1_000));
        type_str(&mut s, "beijinggao");
        let hit = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.text == "北京高" && c.consumed == 10)
            .expect("整键输入应召回营养词");
        let expected_lift = feed::NUTRIENT_BONUS + 2.0f64.ln();
        assert!(
            hit.score >= baseline + expected_lift - 1e-9,
            "营养词应吃到词典级加分: {baseline} → {}",
            hit.score
        );
    }

    /// 营养库 TSV 走 Session 导入导出闭环；清空即全忘。
    #[test]
    fn nutrition_tsv_roundtrip_via_session() {
        let mut s = session(Mode::Pinyin);
        assert!(s.nutrition_add("北京高", "会议纪要", 2, 1_000));
        let tsv = s.nutrition_export();
        assert!(tsv.contains("北京高\t"), "{tsv}");

        let mut fresh = session(Mode::Pinyin);
        assert_eq!(fresh.nutrition_import(&tsv), 1);
        assert!(fresh.nutrition().bonus("北京高") > 0.0);
        assert_eq!(fresh.nutrition().get("北京高").unwrap().keys, "beijinggao");

        fresh.nutrition_forget_all();
        assert!(fresh.nutrition().is_empty());
    }

    // ──────────── 英文串续接（网址/邮箱/版本号直打） ────────────

    /// 纯字母串解码不出中文 → . : / @ 数字全部续进组合，原样上屏。
    #[test]
    fn english_string_continues_with_url_chars() {
        let mut s = session(Mode::Pinyin);
        for ch in "example.ai/corp?v=1.2".chars() {
            assert!(s.feed(ch), "{ch}");
        }
        assert_eq!(s.buffer(), "example.ai/corp?v=1.2");
        // 组合里全是字面候选，没有任何全覆盖汉字
        assert_eq!(s.commit_raw().as_deref(), Some("example.ai/corp?v=1.2"));
    }

    /// 邮箱：字母 + @ + 域名一路续接；中文组合则拒绝符号（走前端首选+标点）。
    #[test]
    fn email_continues_but_chinese_composition_rejects() {
        let mut s = session(Mode::Pinyin);
        for ch in "someone@example.com".chars() {
            assert!(s.feed(ch), "{ch}");
        }
        assert_eq!(s.commit_raw().as_deref(), Some("someone@example.com"));

        let mut t = session(Mode::Pinyin);
        type_str(&mut t, "nihao");
        assert!(
            !t.feed('.'),
            "中文组合（有全覆盖汉字候选）必须拒绝符号，交给前端首选+标点"
        );
    }

    /// 拼音用户名的邮箱也要能一路直打：zhangsan@163.com 不再被「张三」阻断，
    /// @ 是无歧义的邮箱意图（缓冲非空即续接）。
    #[test]
    fn email_with_pinyin_username_types_through() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "zhangsan");
        assert!(s.feed('@'), "@ 是邮箱意图，即使缓冲解出中文也应续接");
        for ch in "163.com".chars() {
            assert!(s.feed(ch), "{ch}");
        }
        assert_eq!(s.commit_raw().as_deref(), Some("zhangsan@163.com"));
    }

    /// 网址习惯：原样上屏过 www.baidu.com 后，打 baidu 再按「.」直接续接
    /// 组合成 baidu.com，而不是被当成句号；没学过的前缀仍然拒绝。
    #[test]
    fn dot_habit_lets_known_domain_continue() {
        let mut s = session(Mode::Pinyin);
        // 先通过 www 前缀完整打一遍网址（www. 本就放行）
        for ch in "www.baidu.com".chars() {
            assert!(s.feed(ch), "{ch}");
        }
        assert_eq!(s.commit_raw().as_deref(), Some("www.baidu.com"));

        // 新会话语境下直接打 baidu：这次「.」应放行（学过习惯）
        s.clear();
        type_str(&mut s, "baidu");
        assert!(s.feed('.'), "学过 baidu.com 后「.」应直接续接");
        for ch in "com".chars() {
            assert!(s.feed(ch), "{ch}");
        }
        assert_eq!(s.commit_raw().as_deref(), Some("baidu.com"));

        // 没学过的前缀照旧拒绝（日常句号流不受影响）——用内置词典里
        // 有全覆盖候选的「nihao」验证
        let mut t = session(Mode::Pinyin);
        type_str(&mut t, "nihao");
        assert!(!t.feed('.'), "没学过的前缀仍按句号处理");
    }

    /// 部分覆盖的零星单字不算中文读法：`lov`→咯(consumed 2) 不阻断续接。
    #[test]
    fn partial_cjk_candidates_do_not_block_continuation() {
        let mut s = session(Mode::Pinyin);
        for ch in "lov".chars() {
            s.feed(ch);
        }
        assert!(s.feed('.'), "lov 只剩字面候选，应视为英文串");
        assert_eq!(s.buffer(), "lov.");
    }

    /// `www` 会命中整词短拼候选（万维网），但仍应能续接 `.` 打成网址。
    #[test]
    fn www_prefix_continues_as_url() {
        let mut s = session(Mode::Pinyin);
        type_str(&mut s, "www");
        assert!(s.feed('.'), "www 后应可续接 .（网址意图）");
        assert_eq!(s.buffer(), "www.");
        for ch in "nownexts.com".chars() {
            assert!(s.feed(ch), "{ch}");
        }
        assert_eq!(s.buffer(), "www.nownexts.com");
        assert_eq!(s.commit_raw().as_deref(), Some("www.nownexts.com"));
    }

    /// 无重排语境：选中首选 → 实际/反事实都命中；选非首选 → 都不命中。
    #[test]
    fn selection_eval_without_rerank_is_consistent() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("eval.test"), 10, true, 1_000);
        type_str(&mut s, "nihao");
        let top = s.composition().candidates[0].text.clone();
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == top)
            .unwrap();
        s.select(idx);
        s.note_selection(false, 1_010);
        let eval = s.take_selection_eval().expect("应产出评估");
        assert!(eval.actual_top1);
        assert!(eval.base_top1, "无学习影响时基线 = 实际");
        assert!(!eval.reselect && !eval.alt_rank);
        assert!(s.take_selection_eval().is_none(), "取走即清");

        // 数字键选非首选：alt_rank=true，首选双双不命中
        type_str(&mut s, "nihao");
        let alt_idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text != top && c.kind != CandidateKind::Literal)
            .expect("应有非首选候选");
        s.select(alt_idx);
        s.note_selection(true, 1_020);
        let eval = s.take_selection_eval().unwrap();
        assert!(!eval.actual_top1);
        assert!(!eval.base_top1);
        assert!(eval.alt_rank);
    }

    /// 核心场景：学习把 A 顶到首选（基线首选是别的词）→ 反事实不命中，
    /// 收益 = 基线纠错率 − 实际纠错率 > 0。
    #[test]
    fn selection_eval_detects_learning_gain() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("eval.test"), 10, true, 1_000);
        // 建立词法窗：上屏「你好」，让后续选词的重排特征里有 lex 项
        type_str(&mut s, "nihao");
        s.select(0);
        s.note_selection(false, 1_010);
        assert!(s.take_selection_eval().unwrap().base_top1);

        // 基线首选（账本还只有 1 次观察，不参与重排）
        type_str(&mut s, "shi");
        let base_top = s.composition().candidates[0].text.clone();
        let consumed = s.composition().candidates[0].consumed;
        // 找同层（同 consumed）里离首选最近的其他候选，把账本灌满让它翻上去
        let challenger = s
            .composition()
            .candidates
            .iter()
            .find(|c| c.consumed == consumed && c.text != base_top)
            .map(|c| c.text.clone())
            .expect("同层应有其他候选");
        let feats = s.evolution_features();
        {
            let mut mem = s.evolution.lock().unwrap();
            for i in 0..6u64 {
                mem.reward(&challenger, &feats, evolution::REWARD_SELECT, 1_020 + i);
            }
        }
        s.clear();
        type_str(&mut s, "shi");
        assert_eq!(
            s.composition().candidates[0].text,
            challenger,
            "灌满账本后 challenger 应被重排到首选（基线首选是 {base_top}）"
        );
        s.select(0);
        s.note_selection(false, 1_100);
        let eval = s.take_selection_eval().unwrap();
        assert!(eval.actual_top1, "用户选的就是重排后的首选");
        assert!(!eval.base_top1, "基线排序里它不是首选——这就是学习收益");
        assert!(!eval.reselect);
    }

    /// 学习关闭：基线 = 实际，评估照常产出（收益读作 0）。
    #[test]
    fn selection_eval_when_disabled_equals_baseline() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("eval.test"), 10, false, 1_000);
        type_str(&mut s, "nihao");
        s.select(0);
        s.note_selection(false, 1_010);
        let eval = s.take_selection_eval().unwrap();
        assert_eq!(eval.actual_top1, eval.base_top1);
    }

    /// 原样上屏与清空会作废挂起的评估。
    #[test]
    fn selection_eval_invalidated_by_raw_commit_and_clear() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("eval.test"), 10, true, 1_000);
        type_str(&mut s, "nihao");
        s.select(0); // 挂起评估
        let _ = s.commit_raw();
        assert!(s.take_selection_eval().is_none(), "commit_raw 不产出评估");

        type_str(&mut s, "nihao");
        s.select(0);
        s.clear();
        assert!(s.take_selection_eval().is_none(), "clear 应作废挂起评估");
    }

    /// 账本 TSV 走 Session 导出/导入闭环。
    #[test]
    fn evolution_tsv_roundtrip_via_session() {
        let mut s = session(Mode::Pinyin);
        s.set_evolution_context(Some("com.apple.Notes"), 10, true, 1_000);
        let mut cands = vec![
            Candidate::new("现", 4, CandidateKind::Word, 10.0),
            Candidate::new("先", 4, CandidateKind::Word, 9.0),
        ];
        let feats = s.evolution_features();
        for t in [1_000u64, 1_100] {
            s.evolution
                .lock()
                .unwrap()
                .reward("先", &feats, evolution::REWARD_SELECT, t);
        }
        let tsv = s.export_evolution();
        assert!(tsv.contains("先\t"));

        let mut fresh = session(Mode::Pinyin);
        fresh.set_evolution_context(Some("com.apple.Notes"), 10, true, 1_200);
        assert!(fresh.import_evolution(&tsv) >= 2, "每个特征一行");
        fresh.apply_evolution_rerank(&mut cands);
        assert_eq!(cands[0].text, "先");

        fresh.forget_evolution();
        assert!(fresh.export_evolution().is_empty());
    }

/// 「打得准就不出纠错」端到端守卫：完整全拼解码出真实词后，
    /// 部分覆盖的纠错候选整体消失（候选注释噪声的最大来源）。
    #[test]
    fn well_typed_input_drops_partial_corrections() {
        let mut s = session(Mode::Pinyin);
        for input in ["nihao", "shuru", "diannao", "xihuan"] {
            s.clear();
            type_str(&mut s, input);
            let raw_len = input.chars().count();
            let cands = &s.composition().candidates;
            let well_typed = cands.iter().any(|c| {
                c.comment_role == liana_core::CommentRole::ExactReading
                    && c.consumed == raw_len
                    && c.text.chars().any(is_phrase_char)
            });
            assert!(well_typed, "{input} 应是打得准的输入: {cands:?}");
            let noise: Vec<_> = cands
                .iter()
                .filter(|c| {
                    c.comment_role == liana_core::CommentRole::CorrectedReading
                        && c.consumed < raw_len
                })
                .collect();
            assert!(noise.is_empty(), "{input} 不应再有部分覆盖纠错候选: {noise:?}");
        }
    }

    /// 整词纠错（gao→好）与补全（输入法 shu ru fa）不受抑制影响。
    #[test]
    fn whole_word_corrections_survive() {
        let mut s = session(Mode::Pinyin);
        // 整词纠错：gao 打成想要 hao——候选全长、词典词，保留
        s.clear();
        type_str(&mut s, "gao");
        let cands = &s.composition().candidates;
        assert!(
            cands.iter().take(4).any(|c| c.text == "好"),
            "gao 的整词纠错「好」应保留在首屏: {cands:?}"
        );
        // 补全：shur → 输入法（全长 consumed，词典词），保留
        s.clear();
        type_str(&mut s, "shur");
        let cands = &s.composition().candidates;
        assert!(
            cands.iter().any(|c| c.text == "输入法"),
            "补全候选「输入法」应保留: {cands:?}"
        );
    }

    /// 中英混合句/词（含汉字 + 拉丁片段）不该被判成 english_like（空格必须正常选词上屏），
    /// 而独立纯 ASCII 词（github/wifi）与英文前缀（proj）保持英文串行为。
    #[test]
    fn mixed_latin_sentence_is_not_english_like_and_does_not_block_english() {
        let mut dict = Dictionary::embedded();
        let (mixed, report) = liana_dict::import::parse_tsv(concat!(
            "Wi-Fi\twifi\t20000\n",
            "GitHub\tgithub\t6000\n",
            "Pro\tpro\t6000\n",
            "Lightning\tlightning\t2500\n",
            "B 站\tbzhan\t5000\n",
        ));
        assert_eq!(report.skipped, 0);
        dict.merge(&mixed);
        let mut s = Session::with_mode(Arc::new(dict), Mode::Pinyin);

        // 含汉字的中英混合句：首选中英混排，且 english_like 为 false
        type_str(&mut s, "wodewifi");
        assert_eq!(s.composition().candidates[0].text, "我的Wi-Fi");
        assert!(!s.english_like(), "含汉字混合句不应按纯英文串直出");

        // 含汉字的混合词（B 站）：english_like 为 false
        s.clear();
        type_str(&mut s, "bzhan");
        assert_eq!(s.composition().candidates[0].text, "B 站");
        assert!(!s.english_like());

        // 独立纯 ASCII 拉丁词（github）：仍判 english_like，确保 github.com 续打不被句号打断
        s.clear();
        type_str(&mut s, "github");
        assert!(s.english_like());
        assert!(s.feed('.'), "github 后按 . 应能续打网址");

        // 精确英文词 light 不被 Lightning 前缀抢占
        s.clear();
        type_str(&mut s, "light");
        assert_eq!(s.composition().candidates[0].text, "light");

        // 英文前缀 proj 不被 Pro 词条阻断英文补全
        s.clear();
        type_str(&mut s, "proj");
        assert!(
            s.composition().candidates.iter().any(|c| c.text == "project"),
            "proj 应仍能补全 project: {:?}",
            s.composition().candidates
        );
    }

    #[test]
    fn predictions_combine_user_dict_and_lm_and_chain() {
        let mut dict = Dictionary::new();
        dict.insert("ren'gong", "人工", 10_000);
        dict.insert("ren'gong'zhi'neng", "人工智能", 50_000);
        dict.insert("ren'gong'ke'fu", "人工客服", 12_000);
        dict.insert("zhi'neng", "智能", 40_000);
        dict.insert("shi'dai", "时代", 30_000);
        dict.insert("jin'tian", "今天", 80_000);
        dict.insert("tian'qi", "天气", 60_000);
        dict.set_collocations(Some(Arc::new(liana_dict::lm::Collocations::build([
            ("智能时代".to_string(), 16.0),
            ("今天天气".to_string(), 16.2),
        ]))));
        dict.compact();

        let mut s = Session::with_mode(Arc::new(dict), Mode::Pinyin);
        // 1) 上屏「人工」→ 词典扩展词联想「智能」「客服」
        s.commit_external("人工");
        let preds = s.predictions(5);
        assert_eq!(preds[0].text, "智能", "{preds:?}");
        assert!(preds.iter().any(|c| c.text == "客服"), "{preds:?}");

        // 2) 链式联想：选中「智能」→ LMC2 搭配模型继续联想「时代」
        s.commit_prediction("智能");
        let chained = s.predictions(5);
        assert_eq!(chained[0].text, "时代", "{chained:?}");

        // 3) 用户个人二元组：单次偶发共现不应劫持高频自然搭配首位；重复 >= 2 次确认个人习惯后才登顶
        s.commit_external("今天");
        s.commit_external("客服");
        s.commit_external("今天");
        let once_preds = s.predictions(5);
        assert_eq!(once_preds[0].text, "天气", "单次偶发跨句共现不应压过高频自然搭配: {once_preds:?}");

        s.commit_external("客服");
        s.commit_external("今天");
        let user_preds = s.predictions(5);
        assert_eq!(user_preds[0].text, "客服", "重复 >=2 次的用户个人二元组应排第一: {user_preds:?}");
        assert!(user_preds.iter().any(|c| c.text == "天气"), "{user_preds:?}");

        // 4) reset_context 清空上下文，避免跨句/切换应用污染二元组与联想
        s.reset_context();
        assert!(s.predictions(5).is_empty());

        // 5) 屏蔽词不出现在联想里
        s.commit_external("今天");
        assert!(s.ban_candidate("客服"));
        let after_ban = s.predictions(5);
        assert!(!after_ban.iter().any(|c| c.text == "客服"), "{after_ban:?}");
    }

    fn quality_regression_dict() -> Dictionary {
        let mut d = Dictionary::new();
        d.insert("de", "的", 10_000_000);
        d.insert("di", "的", 9_636);
        d.insert("di", "地", 307_047);
        d.insert("di", "第", 136_962);
        d.insert("yi", "一", 647_414);
        d.insert("yi", "以", 500_662);
        d.insert("ci", "此", 104_009);
        d.insert("ci", "次", 67_776);
        d.insert("di'yi", "第一", 43_665);
        d.insert("de'yi", "得意", 2_181);
        d.insert("de'yi", "得以", 2_574);
        d.insert("dou'hao", "都好", 884);
        d.insert("dou'hao", "逗号", 239);
        d.insert("duo'hao", "多好", 720);
        d.insert("duo'ha", "多哈", 369);
        d.insert("ju'hao", "句号", 474);
        d.insert("ju'bao", "举报", 8_829);
        d.insert("ji'hao", "记号", 1_018);
        d.insert("shang'bian", "上边", 632);
        d.insert("shang'ban", "上班", 8_748);
        d.insert("shuang'bian", "双边", 1_570);
        d.insert("shang'bi", "上臂", 500);
        d.insert("xia'bian", "下边", 557);
        d.insert("xia'ban", "下班", 2_899);
        d.insert("xi'bian", "西边", 1_148);
        d.insert("zuo'bian", "左边", 2_705);
        d.insert("zhu'bian", "主编", 4_981);
        d.insert("zou'bian", "走遍", 424);
        d.insert("zuo'bi", "作弊", 2_000);
        d.insert("you'bian", "右边", 2_000);
        d.insert("you'bian", "有变", 800);
        d.insert("you'ban", "有伴", 300);
        d.insert("yu'ban", "淤斑", 100);
        d
    }

    /// 用户高频打「的/一/以」后，不能再让个人词频把「的一」「的以」或错拼音词
    /// 顶成首选（用户反馈：ci→的、diyi→的一、deyi→的以）。
    #[test]
    fn high_frequency_user_chars_do_not_promote_wrong_pinyin() {
        let mut s = Session::with_mode(Arc::new(quality_regression_dict()), Mode::Pinyin);
        for _ in 0..500 {
            s.user_model_mut().record("的");
            s.user_model_mut().record("一");
            s.user_model_mut().record("以");
        }
        s.clear();
        type_str(&mut s, "ci");
        let cands = &s.composition().candidates;
        assert_eq!(cands[0].text, "此", "{cands:?}");
        assert!(!cands.iter().any(|c| c.text == "的"), "ci 不应出 的: {cands:?}");

        s.clear();
        type_str(&mut s, "diyi");
        let cands = &s.composition().candidates;
        assert_eq!(cands[0].text, "第一", "{cands:?}");
        assert!(!cands.iter().any(|c| c.text == "的一"), "diyi 不应出 的一: {cands:?}");

        s.clear();
        type_str(&mut s, "deyi");
        let cands = &s.composition().candidates;
        assert!(
            ["得意", "得以"].contains(&cands[0].text.as_str()),
            "{cands:?}"
        );
        assert!(!cands.iter().any(|c| c.text == "的以"), "deyi 不应出 的以: {cands:?}");
        assert!(!cands.iter().any(|c| c.text == "的一"), "deyi 不应出 的一: {cands:?}");
    }

    /// 旧版本已沉淀的两字伪短语不再能靠短语层强制置顶；符号名查询只留同音精确词。
    #[test]
    fn legacy_bad_phrases_and_symbol_queries_stay_clean() {
        let mut s = Session::with_mode(Arc::new(quality_regression_dict()), Mode::Pinyin);
        s.user_model_mut().record_choice("deyi", "的以");
        s.user_model_mut().record_choice("diyi", "的一");
        s.clear();
        type_str(&mut s, "deyi");
        let cands = &s.composition().candidates;
        assert!(
            ["得意", "得以"].contains(&cands[0].text.as_str()),
            "{cands:?}"
        );
        assert!(!cands.iter().any(|c| c.text == "的以"), "{cands:?}");
        s.clear();
        type_str(&mut s, "diyi");
        let cands = &s.composition().candidates;
        assert_eq!(cands[0].text, "第一", "{cands:?}");
        assert!(!cands.iter().any(|c| c.text == "的一"), "{cands:?}");

        let cases: [(&str, &str, &[&str], &[&str]); 6] = [
            ("douhao", "，", &["逗号"], &["多好", "多哈"]),
            ("juhao", "。", &["句号"], &["举报", "记号"]),
            ("shangbian", "↑", &["上边"], &["上班", "双边", "上臂"]),
            ("xiabian", "↓", &["下边"], &["下班", "西边"]),
            ("zuobian", "←", &["左边"], &["主编", "走遍", "作弊"]),
            ("youbian", "→", &["右边"], &["有伴", "淤斑"]),
        ];
        for (input, symbol, keep, banned) in cases {
            s.clear();
            type_str(&mut s, input);
            let cands = &s.composition().candidates;
            assert_eq!(cands[0].text, symbol, "{input} 首选应为符号: {cands:?}");
            for word in keep {
                assert!(cands.iter().any(|c| c.text == *word), "{input} 应保留 {word}: {cands:?}");
            }
            for word in banned {
                assert!(
                    !cands.iter().any(|c| c.text == *word),
                    "{input} 不应出现错拼音词 {word}: {cands:?}"
                );
            }
        }
    }

    /// 连续上屏两个单字（的+一/的+以）不应拼出与常用词同键的两字短语。
    #[test]
    fn single_char_commits_do_not_create_two_char_phrase_collision() {
        let mut dict = Dictionary::new();
        dict.insert("de", "的", 10_000_000);
        dict.insert("yi", "一", 647_414);
        dict.insert("yi", "以", 500_662);
        let mut s = Session::with_mode(Arc::new(dict), Mode::Pinyin);
        type_str(&mut s, "de");
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "的")
            .expect("应有 的");
        s.select(idx);
        type_str(&mut s, "yi");
        let idx = s
            .composition()
            .candidates
            .iter()
            .position(|c| c.text == "以")
            .expect("应有 以");
        s.select(idx);
        assert_eq!(s.user_model().phrase_count("deyi", "的以"), 0);
        assert_eq!(s.user_model().phrase_count("deyi", "的一"), 0);
    }
}
