// Liana Windows IME 核心逻辑（纯 C++17 + liana.h C ABI，零 Win32 依赖，可在 macOS/Linux/Windows 全量单测）
#ifndef LIANA_WINDOWS_IME_CORE_H
#define LIANA_WINDOWS_IME_CORE_H

#include <cstdint>
#include <string>
#include <vector>

#include "config.h"
#include "liana.h"

namespace liana {

struct LanguageItem {
    std::string id;
    std::string label;
    std::string policy;  // "ascii" | "unicode"
};

struct CandidateItem {
    std::string text;
    int consumed = 0;
    std::string kind;
    std::string comment;
    std::string reading;  // "" | "exact" | "corrected"
};

struct CompositionState {
    std::string mode = "pinyin";
    std::string raw;
    std::string preedit;
    bool english_like = false;
    std::vector<CandidateItem> candidates;
};

struct DictStats {
    int keys = 0;
    int entries = 0;
    bool has_lm = false;
    int lm_entries = 0;
};

struct DictImportReport {
    int total = 0;
    int imported = 0;
    int skipped = 0;
    std::vector<std::string> errors;
};

struct OfficialDictPack {
    const char* id;
    const char* title_utf8;
    const char* detail_utf8;
    const char* file_name;
};

// ---- 内核语言注册表与官方词包 ----

std::vector<LanguageItem> FallbackLanguages();
std::vector<LanguageItem> ParseLanguagesJson(const std::string& json);
std::vector<LanguageItem> LoadKernelLanguages();
bool IsChineseMode(const std::string& mode);
std::string ModeShortLabel(const std::string& mode, bool traditional);

const std::vector<OfficialDictPack>& OfficialDictPacks();
std::string InstalledPackFileName(const std::string& pack_id);
std::string SanitizeImportedDictStem(const std::string& file_name);
std::string FormatDictBadge(const std::string& file_name);

// ---- JSON 解析（支持 UTF-8 与 \uXXXX / 代理对 emoji） ----

CompositionState ParseCompositionJson(const std::string& json);
std::vector<CandidateItem> ParseCandidatesJson(const std::string& json);
DictStats ParseDictStatsJson(const std::string& json);
DictImportReport ParseImportReportJson(const std::string& json);

// ---- 快速三连按检测器（移植自 macOS TripleTapGesture.swift） ----

class TripleTapDetector {
public:
    explicit TripleTapDetector(char target_key = 'l', double max_interval_sec = 0.35);

    void Reset();
    int TapCount() const { return tap_count_; }

    // 在按键喂入引擎前调用；返回 true 表示完成三连按，调用方应清空前两键并切换开关。
    bool Process(char key, bool is_repeat, const std::string& raw_buffer, double now_sec);

private:
    char target_key_ = 'l';
    double max_interval_sec_ = 0.35;
    int tap_count_ = 0;
    double last_tap_sec_ = 0.0;
};

// ---- 中文全角标点映射（支持成对引号与数字小数点保留） ----

class PunctuationMapper {
public:
    void Reset();
    // 给定 ASCII 标点字符，返回对应的全角中文标点（UTF-8）；不映射返回空串。
    std::string Map(char ascii, bool after_ascii_digit);

private:
    bool open_double_quote_ = true;
    bool open_single_quote_ = true;
};

// ---- 平台无关按键模型 ----

enum class KeyCode {
    kNone = 0,
    kChar,       // 可打印 ASCII 字符（含字母、数字、标点，ch 字段有效）
    kSpace,
    kBackspace,
    kReturn,
    kEscape,
    kTab,
    kLeft,
    kRight,
    kUp,
    kDown,
    kPageUp,
    kPageDown,
    kShift,
    kOther
};

struct KeyEvent {
    KeyCode code = KeyCode::kNone;
    char ch = 0;          // kChar 时为实际输出字符（已考虑 Shift/CapsLock）
    uint32_t vk = 0;      // 原始虚拟键码（用于快捷键判定）
    bool ctrl = false;
    bool alt = false;
    bool shift = false;
    bool caps_lock = false;
    bool is_repeat = false;
    double now_sec = 0.0;
    uint64_t unix_sec = 0;
};

struct KeyAction {
    bool eaten = false;
    bool has_commit = false;
    std::string commit_text;
    bool update_preedit = false;
    std::string preedit;
    bool clear_preedit = false;
    bool refresh_ui = false;
    bool show_toast = false;
    std::string toast_text;
    bool save_config = false;
    bool save_user_data = false;
};

// 候选窗渲染快照（同时覆盖组合候选与离线链式联想两种模式）
struct CandidateViewModel {
    bool visible = false;
    bool is_prediction = false;
    std::string mode_badge;     // "中" / "繁" / "英" / "双拼" / "日" / "韩" / "西" / "表情"
    std::string raw;
    std::string preedit;
    std::string translation;    // 可选离线译文
    bool target_en_active = false;
    int page_index = 0;         // 0-based
    int total_pages = 1;
    int highlight_in_page = -1; // -1 表示联想待选态不高亮
    std::vector<CandidateItem> page_items;
    std::vector<int> global_indices;
};

// ---- Windows IME 状态机（直接驱动 LianaSession / LianaAppMode） ----

class ImeControllerCore {
public:
    ImeControllerCore();
    ~ImeControllerCore();

    ImeControllerCore(const ImeControllerCore&) = delete;
    ImeControllerCore& operator=(const ImeControllerCore&) = delete;

    // 初始化会话（支持多词库目录层叠加载）
    bool Init(const LianaConfig& config,
              const std::string& base_dict_path,
              const std::string& layers_dir);
    void Shutdown();

    bool IsReady() const { return session_ != nullptr; }
    LianaSession* Session() const { return session_; }
    LianaAppMode* AppModeMemory() const { return app_mode_; }

    const LianaConfig& Config() const { return config_; }
    void ApplyConfig(const LianaConfig& config);

    // 热重载词典（词库启停/导入后调用）
    int ReloadDictionary(const std::string& base_dict_path, const std::string& layers_dir);
    DictStats GetDictStats() const;

    // 用户数据持久化导入/导出
    void ImportUserData(const std::string& user_tsv,
                        const std::string& app_mode_tsv,
                        const std::string& evolution_tsv,
                        const std::string& nutrition_tsv);
    std::string ExportUserModel() const;
    std::string ExportAppMode() const;
    std::string ExportEvolution() const;
    std::string ExportNutrition() const;

    // 焦点应用切换：同步知你学习上下文 & 按应用自动切语言
    KeyAction OnAppFocusChanged(const std::string& app_id, uint32_t hour, uint64_t unix_sec);

    // 失去焦点 / 会话被外部打断时清理组合态
    KeyAction OnFocusLost();
    KeyAction OnCompositionTerminated();

    // 按键探测与处理（对应 TSF OnTestKeyDown / OnKeyDown / OnTestKeyUp / OnKeyUp）
    bool ShouldEatKeyDown(const KeyEvent& ev) const;
    KeyAction OnKeyDown(const KeyEvent& ev);
    bool ShouldEatKeyUp(const KeyEvent& ev) const;
    KeyAction OnKeyUp(const KeyEvent& ev);

    // 候选窗交互（鼠标点击、滚轮、右键钉选/屏蔽、停顿重排）
    KeyAction SelectVisibleCandidate(int slot_in_page, uint64_t unix_sec);
    KeyAction PinVisibleCandidate(int slot_in_page);
    KeyAction BanVisibleCandidate(int slot_in_page);
    KeyAction PageDelta(int delta);
    KeyAction TriggerPauseRerank();

    // 快捷动作（供状态栏菜单 / 快捷键调用）
    KeyAction ToggleChineseEnglish(uint64_t unix_sec);
    KeyAction ToggleTraditional();
    KeyAction ToggleTargetLanguageEnglish();
    KeyAction TogglePunctuation();
    KeyAction SwitchMode(const std::string& mode_id, bool announce, bool learn, uint64_t unix_sec);
    KeyAction CycleMode(uint64_t unix_sec);

    // 当前状态查询
    bool HasComposition() const;
    bool HasPredictions() const { return !predictions_.empty() && !HasComposition(); }
    CandidateViewModel BuildCandidateViewModel() const;

private:
    void RefreshCompositionFromEngine();
    void ClearPredictions();
    void LoadPredictionsAfterCommit();
    KeyAction CommitCandidateAtGlobalIndex(int global_index, uint64_t unix_sec);
    KeyAction CommitPredictionAtGlobalIndex(int global_index, uint64_t unix_sec);
    void ClampSelectionAndPage();
    void RecordCommitContext(const std::string& text, uint64_t unix_sec);

    LianaSession* session_ = nullptr;
    LianaAppMode* app_mode_ = nullptr;
    LianaConfig config_;

    std::string current_app_id_;
    uint32_t current_hour_ = 12;

    CompositionState comp_;
    int page_ = 0;
    int selected_index_ = 0;

    std::vector<CandidateItem> predictions_;
    int prediction_selected_index_ = -1;  // -1 = 待选态，不劫持空格/回车/数字

    TripleTapDetector triple_l_tap_;
    PunctuationMapper punct_mapper_;

    bool shift_armed_ = false;
    bool shift_used_ = false;
    bool last_commit_ended_with_digit_ = false;
    std::string pause_reranked_raw_;
};

}  // namespace liana

#endif  // LIANA_WINDOWS_IME_CORE_H
