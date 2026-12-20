// Liana Windows 配置读写实现
#include "config.h"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <fstream>
#include <sstream>

#ifdef _WIN32
#include <windows.h>
#include <shlobj.h>
#endif

namespace liana {

namespace {

std::string Trim(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && std::isspace(static_cast<unsigned char>(s[start]))) ++start;
    size_t end = s.size();
    while (end > start && std::isspace(static_cast<unsigned char>(s[end - 1]))) --end;
    return s.substr(start, end - start);
}

std::string ToLowerAscii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

bool ParseBool(const std::string& v, bool fallback) {
    const std::string low = ToLowerAscii(Trim(v));
    if (low == "1" || low == "true" || low == "yes" || low == "on") return true;
    if (low == "0" || low == "false" || low == "no" || low == "off") return false;
    return fallback;
}

int ParseInt(const std::string& v, int fallback) {
    try {
        return std::stoi(Trim(v));
    } catch (...) {
        return fallback;
    }
}

double ParseDouble(const std::string& v, double fallback) {
    try {
        return std::stod(Trim(v));
    } catch (...) {
        return fallback;
    }
}

#ifdef _WIN32
std::wstring Utf8ToWide(const std::string& utf8) {
    if (utf8.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
    if (n <= 0) return {};
    std::wstring wide(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), &wide[0], n);
    return wide;
}

std::string WideToUtf8(const std::wstring& wide) {
    if (wide.empty()) return {};
    const int n = WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string utf8(static_cast<size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), &utf8[0], n, nullptr, nullptr);
    return utf8;
}
#endif

}  // namespace

void ClampConfig(LianaConfig& cfg) {
    cfg.page_size = (std::max)(5, (std::min)(9, cfg.page_size));
    cfg.font_size = (std::max)(13, (std::min)(24, cfg.font_size));
    if (cfg.mode.empty()) cfg.mode = "pinyin";
    if (cfg.last_chinese_mode.empty()) cfg.last_chinese_mode = "pinyin";
    if (cfg.target_language != "en") cfg.target_language = "off";
    if (cfg.theme != "light" && cfg.theme != "dark") cfg.theme = "system";
    if (cfg.colorway.empty()) cfg.colorway = "fog";
    if (cfg.translation_lang != "en" && cfg.translation_lang != "ja" &&
        cfg.translation_lang != "ko" && cfg.translation_lang != "fr" &&
        cfg.translation_lang != "de" && cfg.translation_lang != "es" &&
        cfg.translation_lang != "ru") {
        cfg.translation_lang = "en";
    }
    if (cfg.pet_style != "moss" && cfg.pet_style != "sakura" &&
        cfg.pet_style != "amber" && cfg.pet_style != "obsidian") {
        cfg.pet_style = "moss";
    }
    if (cfg.pet_size < 88) cfg.pet_size = 88;
    if (cfg.pet_size > 200) cfg.pet_size = 200;
    if (!(cfg.pet_zoom >= 0.05)) cfg.pet_zoom = 1.0;
    if (cfg.pet_zoom > 1.5) cfg.pet_zoom = 1.5;
    if (cfg.pet_framing != "bust") cfg.pet_framing = "full";
    if (cfg.voice_interpret_lang != "en" && cfg.voice_interpret_lang != "ja") {
        cfg.voice_interpret_lang = "off";
    }
    if (cfg.ai_server_url.empty()) {
        cfg.ai_server_url = "http://127.0.0.1:18731";
    }
}

LianaConfig ParseConfigIni(const std::string& content) {
    LianaConfig cfg;
    std::istringstream iss(content);
    std::string line;
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const std::string t = Trim(line);
        if (t.empty() || t[0] == '#' || t[0] == ';' || t[0] == '[') continue;
        const size_t eq = t.find('=');
        if (eq == std::string::npos) continue;
        const std::string key = ToLowerAscii(Trim(t.substr(0, eq)));
        const std::string val = Trim(t.substr(eq + 1));

        if (key == "mode") cfg.mode = val;
        else if (key == "last_chinese_mode") cfg.last_chinese_mode = val;
        else if (key == "traditional") cfg.traditional = ParseBool(val, cfg.traditional);
        else if (key == "target_language") cfg.target_language = ToLowerAscii(val);
        else if (key == "page_size") cfg.page_size = ParseInt(val, cfg.page_size);
        else if (key == "predictions_enabled") cfg.predictions_enabled = ParseBool(val, cfg.predictions_enabled);
        else if (key == "prediction_auto_hide") cfg.prediction_auto_hide = ParseBool(val, cfg.prediction_auto_hide);
        else if (key == "prediction_digit_select") cfg.prediction_digit_select = ParseBool(val, cfg.prediction_digit_select);
        else if (key == "full_width_punctuation") cfg.full_width_punctuation = ParseBool(val, cfg.full_width_punctuation);
        else if (key == "shift_toggle_en") cfg.shift_toggle_en = ParseBool(val, cfg.shift_toggle_en);
        else if (key == "app_mode_memory") cfg.app_mode_memory = ParseBool(val, cfg.app_mode_memory);
        else if (key == "evolution_enabled") cfg.evolution_enabled = ParseBool(val, cfg.evolution_enabled);
        else if (key == "horizontal_candidates") cfg.horizontal_candidates = ParseBool(val, cfg.horizontal_candidates);
        else if (key == "theme") cfg.theme = ToLowerAscii(val);
        else if (key == "colorway") cfg.colorway = ToLowerAscii(val);
        else if (key == "font_size") cfg.font_size = ParseInt(val, cfg.font_size);
        else if (key == "show_translation_line") cfg.show_translation_line = ParseBool(val, cfg.show_translation_line);
        else if (key == "translation_lang") cfg.translation_lang = ToLowerAscii(val);
        else if (key == "pet_enabled") cfg.pet_enabled = ParseBool(val, cfg.pet_enabled);
        else if (key == "pet_quiet") cfg.pet_quiet = ParseBool(val, cfg.pet_quiet);
        else if (key == "pet_follow_mouse") cfg.pet_follow_mouse = ParseBool(val, cfg.pet_follow_mouse);
        else if (key == "pet_roam") cfg.pet_roam = ParseBool(val, cfg.pet_roam);
        else if (key == "pet_break_reminder") cfg.pet_break_reminder = ParseBool(val, cfg.pet_break_reminder);
        else if (key == "pet_style") cfg.pet_style = ToLowerAscii(val);
        else if (key == "pet_pack") cfg.pet_pack = val;
        else if (key == "pet_size") cfg.pet_size = ParseInt(val, cfg.pet_size);
        else if (key == "pet_zoom") cfg.pet_zoom = ParseDouble(val, cfg.pet_zoom);
        else if (key == "pet_framing") cfg.pet_framing = ToLowerAscii(val);
        else if (key == "pet_scenes") cfg.pet_scenes = ParseBool(val, cfg.pet_scenes);
        else if (key == "pet_scene_props") cfg.pet_scene_props = ParseBool(val, cfg.pet_scene_props);
        else if (key == "pet_entrance") cfg.pet_entrance = ParseBool(val, cfg.pet_entrance);
        else if (key == "pet_follow_walk") cfg.pet_follow_walk = ParseBool(val, cfg.pet_follow_walk);
        else if (key == "pet_x") cfg.pet_x = ParseInt(val, cfg.pet_x);
        else if (key == "pet_y") cfg.pet_y = ParseInt(val, cfg.pet_y);
        else if (key == "clipboard_history_enabled") cfg.clipboard_history_enabled = ParseBool(val, cfg.clipboard_history_enabled);
        else if (key == "ai_rerank_enabled") cfg.ai_rerank_enabled = ParseBool(val, cfg.ai_rerank_enabled);
        else if (key == "ai_server_url") cfg.ai_server_url = val;
        else if (key == "ai_assist_model") cfg.ai_assist_model = val;
        else if (key == "ai_speech_model") cfg.ai_speech_model = val;
        else if (key == "voice_code_mode") cfg.voice_code_mode = ParseBool(val, cfg.voice_code_mode);
        else if (key == "voice_interpret_lang") cfg.voice_interpret_lang = ToLowerAscii(val);
    }
    ClampConfig(cfg);
    return cfg;
}

std::string SerializeConfigIni(const LianaConfig& in_cfg) {
    LianaConfig cfg = in_cfg;
    ClampConfig(cfg);
    std::ostringstream oss;
    oss << "# Liana Windows Configuration\n";
    oss << "mode=" << cfg.mode << "\n";
    oss << "last_chinese_mode=" << cfg.last_chinese_mode << "\n";
    oss << "traditional=" << (cfg.traditional ? "1" : "0") << "\n";
    oss << "target_language=" << cfg.target_language << "\n";
    oss << "page_size=" << cfg.page_size << "\n";
    oss << "predictions_enabled=" << (cfg.predictions_enabled ? "1" : "0") << "\n";
    oss << "prediction_auto_hide=" << (cfg.prediction_auto_hide ? "1" : "0") << "\n";
    oss << "prediction_digit_select=" << (cfg.prediction_digit_select ? "1" : "0") << "\n";
    oss << "full_width_punctuation=" << (cfg.full_width_punctuation ? "1" : "0") << "\n";
    oss << "shift_toggle_en=" << (cfg.shift_toggle_en ? "1" : "0") << "\n";
    oss << "app_mode_memory=" << (cfg.app_mode_memory ? "1" : "0") << "\n";
    oss << "evolution_enabled=" << (cfg.evolution_enabled ? "1" : "0") << "\n";
    oss << "horizontal_candidates=" << (cfg.horizontal_candidates ? "1" : "0") << "\n";
    oss << "theme=" << cfg.theme << "\n";
    oss << "colorway=" << cfg.colorway << "\n";
    oss << "font_size=" << cfg.font_size << "\n";
    oss << "show_translation_line=" << (cfg.show_translation_line ? "1" : "0") << "\n";
    oss << "translation_lang=" << cfg.translation_lang << "\n";
    oss << "pet_enabled=" << (cfg.pet_enabled ? "1" : "0") << "\n";
    oss << "pet_quiet=" << (cfg.pet_quiet ? "1" : "0") << "\n";
    oss << "pet_follow_mouse=" << (cfg.pet_follow_mouse ? "1" : "0") << "\n";
    oss << "pet_roam=" << (cfg.pet_roam ? "1" : "0") << "\n";
    oss << "pet_break_reminder=" << (cfg.pet_break_reminder ? "1" : "0") << "\n";
    oss << "pet_style=" << cfg.pet_style << "\n";
    oss << "pet_pack=" << cfg.pet_pack << "\n";
    oss << "pet_size=" << cfg.pet_size << "\n";
    {
        char z[32]{};
        std::snprintf(z, sizeof(z), "%.4f", cfg.pet_zoom);
        oss << "pet_zoom=" << z << "\n";
    }
    oss << "pet_framing=" << cfg.pet_framing << "\n";
    oss << "pet_scenes=" << (cfg.pet_scenes ? "1" : "0") << "\n";
    oss << "pet_scene_props=" << (cfg.pet_scene_props ? "1" : "0") << "\n";
    oss << "pet_entrance=" << (cfg.pet_entrance ? "1" : "0") << "\n";
    oss << "pet_follow_walk=" << (cfg.pet_follow_walk ? "1" : "0") << "\n";
    oss << "pet_x=" << cfg.pet_x << "\n";
    oss << "pet_y=" << cfg.pet_y << "\n";
    oss << "clipboard_history_enabled=" << (cfg.clipboard_history_enabled ? "1" : "0") << "\n";
    oss << "ai_rerank_enabled=" << (cfg.ai_rerank_enabled ? "1" : "0") << "\n";
    oss << "ai_server_url=" << cfg.ai_server_url << "\n";
    oss << "ai_assist_model=" << cfg.ai_assist_model << "\n";
    oss << "ai_speech_model=" << cfg.ai_speech_model << "\n";
    oss << "voice_code_mode=" << (cfg.voice_code_mode ? "1" : "0") << "\n";
    oss << "voice_interpret_lang=" << cfg.voice_interpret_lang << "\n";
    return oss.str();
}

bool ReadTextFileUtf8(const std::string& path, std::string* out) {
    if (!out || path.empty()) return false;
#ifdef _WIN32
    const std::wstring wpath = Utf8ToWide(path);
    HANDLE h = CreateFileW(wpath.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER size{};
    if (!GetFileSizeEx(h, &size) || size.QuadPart < 0 || size.QuadPart > 64LL * 1024 * 1024) {
        CloseHandle(h);
        return false;
    }
    std::string buf(static_cast<size_t>(size.QuadPart), '\0');
    DWORD total = 0;
    while (total < static_cast<DWORD>(buf.size())) {
        DWORD chunk = 0;
        if (!ReadFile(h, &buf[total], static_cast<DWORD>(buf.size()) - total, &chunk, nullptr) || chunk == 0) {
            break;
        }
        total += chunk;
    }
    CloseHandle(h);
    buf.resize(total);
    *out = std::move(buf);
    return true;
#else
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs.is_open()) return false;
    std::ostringstream oss;
    oss << ifs.rdbuf();
    *out = oss.str();
    return true;
#endif
}

bool WriteTextFileUtf8(const std::string& path, const std::string& content) {
    if (path.empty()) return false;
#ifdef _WIN32
    const std::wstring wpath = Utf8ToWide(path);
    const std::wstring wtmp = wpath + L".tmp";
    HANDLE h = CreateFileW(wtmp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    const BOOL ok = content.empty()
        ? TRUE
        : WriteFile(h, content.data(), static_cast<DWORD>(content.size()), &written, nullptr);
    CloseHandle(h);
    if (!ok || written != static_cast<DWORD>(content.size())) {
        DeleteFileW(wtmp.c_str());
        return false;
    }
    if (!MoveFileExW(wtmp.c_str(), wpath.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(wtmp.c_str());
        return false;
    }
    return true;
#else
    std::ofstream ofs(path, std::ios::binary | std::ios::trunc);
    if (!ofs.is_open()) return false;
    ofs.write(content.data(), static_cast<std::streamsize>(content.size()));
    return ofs.good();
#endif
}

LianaConfig LoadConfigFromPath(const std::string& path) {
    std::string content;
    if (!ReadTextFileUtf8(path, &content)) return LianaConfig{};
    return ParseConfigIni(content);
}

bool SaveConfigToPath(const std::string& path, const LianaConfig& cfg) {
    return WriteTextFileUtf8(path, SerializeConfigIni(cfg));
}

#ifdef _WIN32

bool EnsureDirectoryExistsUtf8(const std::string& dir_utf8) {
    if (dir_utf8.empty()) return false;
    const std::wstring wdir = Utf8ToWide(dir_utf8);
    if (wdir.empty()) return false;
    const int res = SHCreateDirectoryExW(nullptr, wdir.c_str(), nullptr);
    return res == ERROR_SUCCESS || res == ERROR_ALREADY_EXISTS || res == ERROR_FILE_EXISTS;
}

std::string GetAppDataDirUtf8() {
    wchar_t buf[MAX_PATH]{};
    if (SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_APPDATA, nullptr, SHGFP_TYPE_CURRENT, buf))) {
        std::wstring dir(buf);
        if (!dir.empty() && dir.back() != L'\\' && dir.back() != L'/') dir.push_back(L'\\');
        dir += L"Liana";
        const std::string utf8 = WideToUtf8(dir);
        EnsureDirectoryExistsUtf8(utf8);
        return utf8;
    }
    return ".";
}

std::string GetUserDictsDirUtf8() {
    std::string dir = GetAppDataDirUtf8() + "\\dicts";
    EnsureDirectoryExistsUtf8(dir);
    return dir;
}

std::string GetConfigFilePathUtf8() { return GetAppDataDirUtf8() + "\\config.ini"; }
std::string GetUserModelPathUtf8() { return GetAppDataDirUtf8() + "\\user_model.tsv"; }
std::string GetAppModePathUtf8() { return GetAppDataDirUtf8() + "\\app_mode.tsv"; }
std::string GetEvolutionPathUtf8() { return GetAppDataDirUtf8() + "\\evolution.tsv"; }
std::string GetNutritionPathUtf8() { return GetAppDataDirUtf8() + "\\nutrition.tsv"; }
std::string GetDictVersionStampPathUtf8() { return GetAppDataDirUtf8() + "\\.dict_version"; }
std::string GetPetStatsPathUtf8() { return GetAppDataDirUtf8() + "\\pet_stats.ini"; }
std::string GetPetStatePathUtf8() { return GetAppDataDirUtf8() + "\\pet_state.ini"; }
std::string GetWishlistPathUtf8() { return GetAppDataDirUtf8() + "\\wishlist.txt"; }
std::string GetClipboardHistoryPathUtf8() { return GetAppDataDirUtf8() + "\\clipboard_history.tsv"; }
std::string GetStagingShelfDirUtf8() {
    std::string dir = GetAppDataDirUtf8() + "\\shelf";
    EnsureDirectoryExistsUtf8(dir);
    return dir;
}
std::string GetAiModelsDirUtf8() {
    std::string dir = GetAppDataDirUtf8() + "\\models";
    EnsureDirectoryExistsUtf8(dir);
    return dir;
}
std::string GetOpenFlowConfigPathUtf8() { return GetAppDataDirUtf8() + "\\openflow-kb-config.ini"; }
std::string GetPetLinkConfigPathUtf8() { return GetAppDataDirUtf8() + "\\petlink.ini"; }
std::string GetPetPluginsDirUtf8() {
    std::string dir = GetAppDataDirUtf8() + "\\plugins";
    EnsureDirectoryExistsUtf8(dir);
    return dir;
}
std::string GetPetLinkInboxDirUtf8() {
    wchar_t* profile = nullptr;
    size_t len = 0;
    std::string dir;
    if (_wdupenv_s(&profile, &len, L"USERPROFILE") == 0 && profile && *profile) {
        std::wstring ws(profile);
        free(profile);
        if (!ws.empty() && ws.back() != L'\\' && ws.back() != L'/') ws.push_back(L'\\');
        ws += L"Downloads\\\x677E\x841D\x6536\x4EF6\x7BB1";
        dir = WideToUtf8(ws);
    } else {
        if (profile) free(profile);
        dir = GetAppDataDirUtf8() + "\\inbox";
    }
    EnsureDirectoryExistsUtf8(dir);
    return dir;
}

uint64_t GetFileWriteTimeTicksUtf8(const std::string& path_utf8) {
    if (path_utf8.empty()) return 0;
    const std::wstring wpath = Utf8ToWide(path_utf8);
    WIN32_FILE_ATTRIBUTE_DATA fad{};
    if (!GetFileAttributesExW(wpath.c_str(), GetFileExInfoStandard, &fad)) return 0;
    ULARGE_INTEGER ui{};
    ui.LowPart = fad.ftLastWriteTime.dwLowDateTime;
    ui.HighPart = fad.ftLastWriteTime.dwHighDateTime;
    return ui.QuadPart;
}

std::string GetModuleDirUtf8(void* hmodule) {
    wchar_t path[MAX_PATH]{};
    if (!GetModuleFileNameW(static_cast<HMODULE>(hmodule), path, MAX_PATH)) return {};
    std::wstring dir(path);
    const size_t slash = dir.find_last_of(L"\\/");
    if (slash == std::wstring::npos) return {};
    dir.resize(slash);
    return WideToUtf8(dir);
}

std::string GetBundledBaseDictPathUtf8(void* hmodule) {
    const std::string dir = GetModuleDirUtf8(hmodule);
    if (dir.empty()) return {};
    return dir + "\\base.ifd";
}

std::string GetBundledDictPacksDirUtf8(void* hmodule) {
    const std::string dir = GetModuleDirUtf8(hmodule);
    if (dir.empty()) return {};
    return dir + "\\DictPacks";
}

std::string GetBundledPetExePathUtf8(void* hmodule) {
    const std::string dir = GetModuleDirUtf8(hmodule);
    if (dir.empty()) return {};
    return dir + "\\liana-pet.exe";
}

std::string GetBundledToolsExePathUtf8(void* hmodule) {
    const std::string dir = GetModuleDirUtf8(hmodule);
    if (dir.empty()) return {};
    return dir + "\\liana-tools.exe";
}

std::string GetBundledAiExePathUtf8(void* hmodule) {
    const std::string dir = GetModuleDirUtf8(hmodule);
    if (dir.empty()) return {};
    return dir + "\\liana-ai.exe";
}

std::string GetBundledLinkExePathUtf8(void* hmodule) {
    const std::string dir = GetModuleDirUtf8(hmodule);
    if (dir.empty()) return {};
    return dir + "\\liana-link.exe";
}

void NotifyLianaConfigChanged() {
    const UINT msg = RegisterWindowMessageW(L"LianaConfigReload");
    if (msg != 0) {
        PostMessageW(HWND_BROADCAST, msg, 0, 0);
    }
}

void NotifyLianaDictChanged() {
    const std::string stamp = GetDictVersionStampPathUtf8();
    WriteTextFileUtf8(stamp, std::to_string(GetTickCount64()) + "\n");
    const UINT msg = RegisterWindowMessageW(L"LianaDictReload");
    if (msg != 0) {
        PostMessageW(HWND_BROADCAST, msg, 0, 0);
    }
}

#endif  // _WIN32

}  // namespace liana
