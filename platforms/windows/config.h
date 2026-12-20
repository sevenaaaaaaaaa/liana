// Liana Windows 配置与持久化路径（跨平台纯逻辑 + Win32 路径解析）
#ifndef LIANA_WINDOWS_CONFIG_H
#define LIANA_WINDOWS_CONFIG_H

#include <cstdint>
#include <string>

namespace liana {

struct LianaConfig {
    // 输入方案（来自内核 liana_languages() 注册表）
    std::string mode = "pinyin";
    std::string last_chinese_mode = "pinyin";

    // 核心输入行为（与 macOS v0.43.0 默认值保持一致）
    bool traditional = false;
    std::string target_language = "off";  // "off" | "en"（支持中文态三击 l 切换）
    int page_size = 9;                    // 5..9
    bool predictions_enabled = true;      // 离线多源链式联想
    bool prediction_auto_hide = true;     // 无操作自动收起联想窗（与 macOS 一致）
    bool prediction_digit_select = false; // 默认不劫持数字键，避免误触
    bool full_width_punctuation = true;   // 中文全角标点
    bool shift_toggle_en = true;          // 单击 Shift 切换中英文
    bool app_mode_memory = true;          // 按应用记忆中英文
    bool evolution_enabled = true;        // 知你自进化学习

    // 候选窗外观
    bool horizontal_candidates = true;
    std::string theme = "system";         // "system" | "light" | "dark"
    std::string colorway = "fog";         // fog/pine/celadon/seasalt/sakura/matcha/amber/obsidian
    int font_size = 16;                   // 13..24
    bool show_translation_line = false;   // 候选窗下方离线译文行
    std::string translation_lang = "en";  // en/ja/ko/fr/de/es/ru

    // 桌宠与伴打（与 macOS PetWindow / PetEmotion / PetChat 对齐）
    bool pet_enabled = true;              // 启动并展示桌面伴打桌宠
    bool pet_quiet = false;               // 安静模式（只做动作与表情，不主动冒泡说话）
    bool pet_follow_mouse = true;         // 目光跟随鼠标
    bool pet_roam = true;                 // 空闲时偶尔溜达
    bool pet_break_reminder = true;       // 连续打字 50 分钟休息提醒
    std::string pet_style = "moss";       // moss / sakura / amber / obsidian
    std::string pet_pack;                 // 自定义图片形象包 id（空 = 使用内置矢量形象）
    int pet_size = 132;                   // 88..200 px（基准尺寸，实际再乘 pet_zoom）
    double pet_zoom = 1.0;                // 5%..150% 无级缩放（对齐 macOS PetWindow）
    std::string pet_framing = "full";     // full 全身 / bust 半身
    bool pet_scenes = true;               // 场景跟随前台应用（游戏/写代码/听歌…）
    bool pet_scene_props = false;         // 显示场景道具（默认只让角色自己表演）
    bool pet_entrance = true;             // 入场 / 离场动画
    bool pet_follow_walk = false;         // 鼠标停在远处时走过去
    int pet_x = -1;                       // -1 表示自动停靠工作区右下角
    int pet_y = -1;

    // 桌面效率工具（剪贴板历史默认关闭，遵循 macOS 隐私基线，用户显式开启才记录）
    bool clipboard_history_enabled = false;

    // 本地 AI 增强（遵循 ADR-0004：仅本机 127.0.0.1 推理，用户显式下载模型）
    bool ai_rerank_enabled = true;
    std::string ai_server_url = "http://127.0.0.1:18731";
    std::string ai_assist_model;
    std::string ai_speech_model;
    bool voice_code_mode = false;
    std::string voice_interpret_lang = "off";  // off / en / ja
};

// 纯 C++ INI 解析与序列化（跨平台单测可用）
LianaConfig ParseConfigIni(const std::string& content);
std::string SerializeConfigIni(const LianaConfig& cfg);
void ClampConfig(LianaConfig& cfg);

// 简单 UTF-8 文件读写工具
bool ReadTextFileUtf8(const std::string& path, std::string* out);
bool WriteTextFileUtf8(const std::string& path, const std::string& content);

LianaConfig LoadConfigFromPath(const std::string& path);
bool SaveConfigToPath(const std::string& path, const LianaConfig& cfg);

#ifdef _WIN32
// Windows 运行期路径（%APPDATA%\Liana\* 与 DLL/EXE 同目录）
std::string GetAppDataDirUtf8();
std::string GetUserDictsDirUtf8();
std::string GetConfigFilePathUtf8();
std::string GetUserModelPathUtf8();
std::string GetAppModePathUtf8();
std::string GetEvolutionPathUtf8();
std::string GetNutritionPathUtf8();
std::string GetDictVersionStampPathUtf8();
std::string GetPetStatsPathUtf8();
std::string GetPetStatePathUtf8();
std::string GetWishlistPathUtf8();
std::string GetClipboardHistoryPathUtf8();
std::string GetStagingShelfDirUtf8();
std::string GetAiModelsDirUtf8();
std::string GetOpenFlowConfigPathUtf8();
std::string GetPetLinkConfigPathUtf8();
std::string GetPetLinkInboxDirUtf8();
std::string GetPetPluginsDirUtf8();
bool EnsureDirectoryExistsUtf8(const std::string& dir_utf8);
uint64_t GetFileWriteTimeTicksUtf8(const std::string& path_utf8);
std::string GetModuleDirUtf8(void* hmodule);
std::string GetBundledBaseDictPathUtf8(void* hmodule);
std::string GetBundledDictPacksDirUtf8(void* hmodule);
std::string GetBundledPetExePathUtf8(void* hmodule);
std::string GetBundledToolsExePathUtf8(void* hmodule);
std::string GetBundledAiExePathUtf8(void* hmodule);
std::string GetBundledLinkExePathUtf8(void* hmodule);
void NotifyLianaConfigChanged();
void NotifyLianaDictChanged();
#endif

}  // namespace liana

#endif  // LIANA_WINDOWS_CONFIG_H
