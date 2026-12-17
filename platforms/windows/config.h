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
bool EnsureDirectoryExistsUtf8(const std::string& dir_utf8);
uint64_t GetFileWriteTimeTicksUtf8(const std::string& path_utf8);
std::string GetModuleDirUtf8(void* hmodule);
std::string GetBundledBaseDictPathUtf8(void* hmodule);
std::string GetBundledDictPacksDirUtf8(void* hmodule);
void NotifyLianaConfigChanged();
void NotifyLianaDictChanged();
#endif

}  // namespace liana

#endif  // LIANA_WINDOWS_CONFIG_H
