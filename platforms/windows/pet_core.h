// Liana Windows 桌宠纯 C++17 核心大脑（零 Win32 依赖，可跨平台单测）
//
// 完整对标 macOS 桌宠体系：
// - PetStatsTracker：仅统计行为元数据（字数/键数/删字/回车/省键），绝不存储输入内容
// - PetEmotionEngine：好感度 0..100（4 档亲密度 + 5 心显示）与摸头/戳/删字安慰/回归/晃晕/久盯/休息提醒
// - PetKeyObserver：只看按键类别与节奏（手速/灵感/狂敲/刚上屏就删/连删/出错困惑/Ctrl+Z/S/C/V）
// - PetChatBrain：自然语言实时改输入法与桌宠设置 + 查统计 + 换形象 + 愿望单
// - PetGazeGate：ADR-0013 视线平滑与空闲降频（活跃 30fps → 空闲 4fps）
// - PetIpcEvent：TSF DLL → liana-pet.exe 无阻塞异步消息位打包协议
#ifndef LIANA_WINDOWS_PET_CORE_H
#define LIANA_WINDOWS_PET_CORE_H

#include <cstdint>
#include <initializer_list>
#include <map>
#include <string>
#include <vector>

#include "config.h"

namespace liana {

// ---- IPC 异步协议（WM_APP + 0x41，零内容泄露：只传类别与计数） ----

constexpr uint32_t kPetIpcMessageOffset = 0x41;

enum class PetIpcEventType : uint16_t {
    kNone = 0,
    kKey = 1,          // arg1 = virtual-key category / vk
    kCommit = 2,       // arg1 = committed char count, arg2 = keystrokes used
    kDelete = 3,       // arg1 = 1 (backspace/delete)
    kEnter = 4,
    kTab = 5,
    kEsc = 6,
    kArrow = 7,        // arg1 = 0:left 1:right 2:up 3:down
    kShortcut = 8,     // arg1 = 'z' | 's' | 'c' | 'v'
    kSelectFail = 9,
    kModeChange = 10,  // arg1 = 0:zh 1:en 2:other
    kShowWindow = 11,  // 唤出/置顶桌宠
    kOpenChat = 12,    // 直接打开桌宠对话窗
    kReloadConfig = 13,
    kQuit = 14,
};

struct PetIpcPayload {
    PetIpcEventType type = PetIpcEventType::kNone;
    uint16_t arg1 = 0;
    uint32_t arg2 = 0;
};

inline uintptr_t PackPetIpcWParam(PetIpcEventType type, uint16_t arg1 = 0) {
    return (static_cast<uintptr_t>(arg1) << 16) | static_cast<uintptr_t>(static_cast<uint16_t>(type));
}

inline intptr_t PackPetIpcLParam(uint32_t arg2 = 0) {
    return static_cast<intptr_t>(arg2);
}

inline PetIpcPayload UnpackPetIpc(uintptr_t wparam, intptr_t lparam) {
    PetIpcPayload p;
    p.type = static_cast<PetIpcEventType>(static_cast<uint16_t>(wparam & 0xFFFFu));
    p.arg1 = static_cast<uint16_t>((wparam >> 16) & 0xFFFFu);
    p.arg2 = static_cast<uint32_t>(lparam);
    return p;
}

// ---- 内置桌宠形象目录 ----

struct PetStyleSpec {
    std::string id;
    std::string name;
    std::string tagline;
    uint32_t body_argb = 0;
    uint32_t shade_argb = 0;
    uint32_t accent_argb = 0;
    uint32_t cheek_argb = 0;
    uint32_t eye_argb = 0;
};

const std::vector<PetStyleSpec>& AllPetStyles();
const PetStyleSpec& FindPetStyle(const std::string& id);

// 连续打字休息提醒分钟数（与 macOS PetWindow.breakMinutes 对齐）
constexpr int kPetBreakMinutes = 50;

// ---- 桌宠场景（对齐 macOS PetSceneDetector：只看前台应用名，不看窗口内容） ----

enum class PetSceneKind {
    kNone,
    kOffice,
    kCoding,
    kGame,
    kMusic,
    kVideo,
    kChat,
    kDesign,
    kMeeting,
    kReading,
    kBrowse,
};

PetSceneKind SceneForApp(const std::string& app_name);
const char* SceneId(PetSceneKind scene);
const char* SceneEmote(PetSceneKind scene);
bool SceneKeepsAwake(PetSceneKind scene);
std::string SceneLine(PetSceneKind scene, uint32_t& cursor);

// ---- 桌宠互动（对齐 macOS PetInteraction：部位点击 / 击掌 / 主动邀请 / 最常互动部位） ----

enum class PetTapRegion {
    kHead,
    kFace,
    kBody,
    kHand,
    kFeet,
    kMiss,
};

struct PetTapReaction {
    bool valid = false;
    std::string trigger;
    std::string line;
    std::string emote;
    double affection = 0.0;
    bool positive = false;
    PetTapRegion region = PetTapRegion::kMiss;
};

const char* TapRegionId(PetTapRegion region);
const char* TapRegionTitle(PetTapRegion region);

class PetInteractionEngine {
public:
    PetTapReaction Tapped(PetTapRegion region, int emotion_level, double now_secs);
    bool HighFiveMissed(double now_secs, PetTapReaction* out);
    bool Invite(double now_secs, PetTapReaction* out);
    bool HasFavorite() const;
    PetTapRegion FavoriteRegion() const;
    void Forget();

    std::string SerializeIni() const;
    void LoadIni(const std::string& content);

private:
    struct TapSample {
        PetTapRegion region = PetTapRegion::kMiss;
        double at = 0.0;
    };
    std::string PickLine(std::initializer_list<const char*> options);

    std::map<std::string, int> region_counts_;
    std::vector<TapSample> taps_;
    double high_five_until_ = -1.0;
    PetTapRegion invited_region_ = PetTapRegion::kMiss;
    double invited_until_ = -1.0;
    double last_invite_secs_ = -1e9;
    double last_touch_secs_ = -1e9;
    uint32_t line_cursor_ = 0;
};

// ---- 桌宠反馈事件 ----

struct PetReaction {
    bool valid = false;
    std::string trigger;   // commit / typing_fast / eureka / noisy / oops / deleting / confused / love / angry / comfort / welcome / dizzy / shy / break / save / undo
    std::string emote;     // UTF-8 emoji badge
    std::string line;      // 可选冒泡台词
    bool proactive = false;
};

// ---- 1. 输入统计（仅计数，保留最近 7 天） ----

struct PetDayStats {
    int chars = 0;
    int keys = 0;
    int deletes = 0;
    int enters = 0;
    int saved = 0;
    double active_secs = 0.0;
};

class PetStatsTracker {
public:
    void RecordKey(const std::string& day_key, double now_secs);
    void RecordCommit(const std::string& day_key, int chars, int keys, double now_secs);
    void RecordDelete(const std::string& day_key, double now_secs);
    void RecordEnter(const std::string& day_key, double now_secs);

    PetDayStats Today(const std::string& day_key) const;
    int TotalChars() const;
    void PruneToRecentDays(size_t max_days = 7);
    void Clear();

    std::string SerializeIni() const;
    void LoadIni(const std::string& content);

private:
    void TouchActivity(PetDayStats& day, double now_secs);

    std::map<std::string, PetDayStats> days_;
    double last_active_secs_ = -1.0;
};

// ---- 2. 长期好感度 + 短期情绪引擎 ----

class PetEmotionEngine {
public:
    double Affection() const { return affection_; }
    void SetAffection(double v);

    // 0 生疏 / 1 熟悉 / 2 亲近 / 3 最喜欢
    int Level() const;
    std::string LevelLabel() const;
    std::string HeartsUtf8() const;

    void ApplyDailyDecay(const std::string& today_key);

    // 上屏陪伴：每天最多 +5 好感（每字 +0.05）
    void OnCommitted(const std::string& day_key);
    void Reward(double delta);
    // 每秒节律：深夜提醒 + 长时间冷落；typing_recently 为最近两分钟在打字
    PetReaction OnTick(bool typing_recently,
                       int hour,
                       const std::string& today_key,
                       double now_secs);

    PetReaction OnPetted(double now_secs);
    PetReaction OnPoked(double now_secs);
    PetReaction OnDeleted(double now_secs);
    PetReaction OnResumed(double idle_secs, double now_secs);
    PetReaction OnShaken(double now_secs);
    PetReaction OnStared(double now_secs);
    PetReaction OnBreakReminder(double continuous_secs, double now_secs);
    void OnTouched(double now_secs);

    // 安静模式过滤：主动发起的台词置空，保留动作与符号
    static PetReaction ApplyQuietMode(PetReaction r, bool quiet_mode);

    std::string SerializeIni() const;
    void LoadIni(const std::string& content);

private:
    bool Ready(const std::string& key, double cooldown_secs, double now_secs);
    void Adjust(double delta);

    double affection_ = 50.0;
    std::string last_day_;
    std::string typing_day_;
    double typing_gained_ = 0.0;
    std::string night_noticed_;
    double last_touch_secs_ = -1e9;
    std::vector<double> pets_;
    std::vector<double> pokes_;
    std::vector<double> deletes_;
    std::map<std::string, double> cooldowns_;
    uint32_t line_cursor_ = 0;
};

// ---- 3. 伴打节奏观察者 ----

class PetKeyObserver {
public:
    PetReaction OnKey(uint16_t vk_code, double now_secs);
    PetReaction OnShortcut(char lower_ch, double now_secs);
    PetReaction OnDelete(double now_secs);
    PetReaction OnEnter(double now_secs);
    PetReaction OnTab(double now_secs);
    PetReaction OnEsc(double now_secs);
    PetReaction OnArrow(uint16_t dir, double now_secs);
    PetReaction OnSelectFailed(double now_secs);
    void NoteCommit(double now_secs);

    double IdleSeconds(double now_secs) const;
    double ContinuousTypingSeconds(double now_secs) const;

private:
    PetReaction NoteError(double now_secs);
    bool Ready(const std::string& key, double cooldown_secs, double now_secs);

    std::vector<double> key_times_;
    std::vector<double> delete_times_;
    uint16_t same_key_code_ = 0;
    std::vector<double> same_key_times_;
    double last_commit_secs_ = -1e9;
    double last_key_secs_ = -1e9;
    double session_start_secs_ = -1e9;
    double resumed_secs_ = -1e9;
    std::vector<double> error_times_;
    std::map<std::string, double> cooldowns_;
    uint32_t line_cursor_ = 0;
};

// ---- 4. 桌宠对话与自然语言偏好大脑 ----

struct PetChatReply {
    std::string text;
    std::string trigger = "chat";
    std::string emote;
    bool config_changed = false;
    bool wish_recorded = false;
    std::string wish_line;
};

class PetChatBrain {
public:
    static PetChatReply Reply(const std::string& message_utf8,
                              LianaConfig& cfg,
                              const PetStatsTracker& stats,
                              const PetEmotionEngine& emotion,
                              const std::string& today_key,
                              const std::string& timestamp_text);
};

// ---- 5. ADR-0013 视线平滑与空闲降频门控 ----

struct PetGazeState {
    double eye_x = 0.0;      // -1..+1
    double eye_y = 0.0;      // -1..+1
    bool idle_throttled = false;
    int recommended_fps = 30;
};

class PetGazeGate {
public:
    PetGazeState Update(double cursor_dx,
                        double cursor_dy,
                        bool follow_mouse,
                        bool has_active_anim,
                        double now_secs);

private:
    double cur_x_ = 0.0;
    double cur_y_ = 0.0;
    double last_dx_ = 0.0;
    double last_dy_ = 0.0;
    double last_move_secs_ = 0.0;
};

// 日期键工具（YYYY-MM-DD）
std::string FormatDayKeyUtc(int64_t unix_secs);
std::string FormatTimestampUtc(int64_t unix_secs);

}  // namespace liana

#endif  // LIANA_WINDOWS_PET_CORE_H
