// Liana Windows 设置与词库管理中心（liana-settings.exe）
//
// 遵循 v0.43.0 前后端划界原则：输入法前端（TSF）保持轻盈即时，
// 所有偏好配置、外观换肤、官方领域词包启停、.scel/Rime/TSV 词库导入与备份恢复收口于此。
#include <windows.h>
#include <commctrl.h>
#include <commdlg.h>
#include <shellapi.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <string>
#include <vector>

#include "config.h"
#include "ime_core.h"
#include "liana.h"
#include "pet_core.h"
#include "theme_palette.h"

namespace {

using namespace liana;

std::wstring Utf8ToW(const std::string& s) {
    if (s.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return {};
    std::wstring out(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &out[0], n);
    return out;
}

std::string WToUtf8(const std::wstring& s) {
    if (s.empty()) return {};
    const int n = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                                      nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string out(static_cast<size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                        &out[0], n, nullptr, nullptr);
    return out;
}

std::string TakeStr(char* p) {
    if (!p) return {};
    std::string s(p);
    liana_free_string(p);
    return s;
}

bool FileExistsUtf8(const std::string& path) {
    const DWORD attr = GetFileAttributesW(Utf8ToW(path).c_str());
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY);
}

bool IsTsfRegistered() {
    HKEY hkey = nullptr;
    const LONG rc = RegOpenKeyExW(
        HKEY_CLASSES_ROOT,
        L"CLSID\\{B8A9F9A0-1C2D-4E3F-9A5B-A1B2C3D4E5F6}\\InprocServer32",
        0, KEY_READ, &hkey);
    if (rc == ERROR_SUCCESS && hkey) {
        RegCloseKey(hkey);
        return true;
    }
    return false;
}

bool EndsWithNoCase(const std::string& s, const std::string& suffix) {
    if (s.size() < suffix.size()) return false;
    const size_t off = s.size() - suffix.size();
    for (size_t i = 0; i < suffix.size(); ++i) {
        char a = s[off + i];
        char b = suffix[i];
        if (a >= 'A' && a <= 'Z') a = static_cast<char>(a - 'A' + 'a');
        if (b >= 'A' && b <= 'Z') b = static_cast<char>(b - 'A' + 'a');
        if (a != b) return false;
    }
    return true;
}

bool IsSupportedDictExt(const std::string& name) {
    return EndsWithNoCase(name, ".tsv") || EndsWithNoCase(name, ".txt") ||
           EndsWithNoCase(name, ".yaml") || EndsWithNoCase(name, ".yml") ||
           EndsWithNoCase(name, ".scel") || EndsWithNoCase(name, ".ifd");
}

struct UserDictEntry {
    std::string file_name;
    std::string full_path;
    bool enabled = true;
    std::string badge;
};

std::vector<UserDictEntry> EnumerateUserDicts() {
    std::vector<UserDictEntry> items;
    const std::string dir = GetUserDictsDirUtf8();
    const std::wstring pattern = Utf8ToW(dir + "\\*");
    WIN32_FIND_DATAW fd{};
    HANDLE h = FindFirstFileW(pattern.c_str(), &fd);
    if (h == INVALID_HANDLE_VALUE) return items;

    do {
        if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
        const std::string name = WToUtf8(fd.cFileName);
        if (name.empty() || name[0] == '.') continue;

        bool is_pack = false;
        for (const auto& p : OfficialDictPacks()) {
            if (name == InstalledPackFileName(p.id)) {
                is_pack = true;
                break;
            }
        }
        if (is_pack) continue;

        bool enabled = true;
        std::string effective = name;
        if (EndsWithNoCase(name, ".disabled")) {
            enabled = false;
            effective = name.substr(0, name.size() - 9);
        }
        if (!IsSupportedDictExt(effective)) continue;

        UserDictEntry entry;
        entry.file_name = name;
        entry.full_path = dir + "\\" + name;
        entry.enabled = enabled;
        entry.badge = FormatDictBadge(effective);
        items.push_back(std::move(entry));
    } while (FindNextFileW(h, &fd));
    FindClose(h);

    std::sort(items.begin(), items.end(), [](const UserDictEntry& a, const UserDictEntry& b) {
        return a.file_name < b.file_name;
    });
    return items;
}

bool SetOfficialPackEnabled(HINSTANCE hinst, const std::string& pack_id, bool enable) {
    const OfficialDictPack* found = nullptr;
    for (const auto& p : OfficialDictPacks()) {
        if (pack_id == p.id) {
            found = &p;
            break;
        }
    }
    if (!found) return false;

    const std::string dst = GetUserDictsDirUtf8() + "\\" + InstalledPackFileName(pack_id);
    if (enable) {
        const std::string src = GetBundledDictPacksDirUtf8(hinst) + "\\" + found->file_name;
        if (!FileExistsUtf8(src)) return false;
        if (!CopyFileW(Utf8ToW(src).c_str(), Utf8ToW(dst).c_str(), FALSE)) return false;
    } else {
        DeleteFileW(Utf8ToW(dst).c_str());
    }
    NotifyLianaDictChanged();
    return true;
}

DictStats QueryCurrentDictStats(HINSTANCE hinst) {
    const std::string base_dict = GetBundledBaseDictPathUtf8(hinst);
    const std::string layers_dir = GetUserDictsDirUtf8();
    LianaSession* s = liana_new_with_layers(
        "pinyin",
        FileExistsUtf8(base_dict) ? base_dict.c_str() : nullptr,
        layers_dir.c_str());
    if (!s) s = liana_new("pinyin");
    if (!s) return {};
    const std::string json = TakeStr(liana_dict_stats_json(s));
    liana_free(s);
    return ParseDictStatsJson(json);
}

DictImportReport ImportExternalDictFile(HINSTANCE hinst, const std::string& src_path) {
    const std::string stem = SanitizeImportedDictStem(src_path);
    const std::string dst = GetUserDictsDirUtf8() + "\\" + stem + ".tsv";
    const std::string base_dict = GetBundledBaseDictPathUtf8(hinst);
    const std::string report_json = TakeStr(liana_import_dict_file(
        src_path.c_str(),
        dst.c_str(),
        FileExistsUtf8(base_dict) ? base_dict.c_str() : nullptr));
    DictImportReport r = ParseImportReportJson(report_json);
    if (r.imported > 0) {
        DeleteFileW(Utf8ToW(dst + ".disabled").c_str());
        NotifyLianaDictChanged();
    }
    return r;
}

// ---- 控件 ID ----

constexpr int kIdTab = 100;
constexpr int kIdSaveBtn = 101;
constexpr int kIdCloseBtn = 102;

// Tab 0: 输入与习惯
constexpr int kIdModeCombo = 201;
constexpr int kIdTradCheck = 202;
constexpr int kIdMultiEnCheck = 203;
constexpr int kIdPredCheck = 204;
constexpr int kIdPredAutoHideCheck = 210;
constexpr int kIdPredDigitCheck = 205;
constexpr int kIdPunctCheck = 206;
constexpr int kIdShiftToggleCheck = 207;
constexpr int kIdAppModeCheck = 208;
constexpr int kIdEvoCheck = 209;

// Tab 1: 候选窗与外观
constexpr int kIdThemeCombo = 301;
constexpr int kIdColorwayCombo = 302;
constexpr int kIdHorizCheck = 303;
constexpr int kIdPageSizeCombo = 304;
constexpr int kIdFontSizeCombo = 305;
constexpr int kIdTransLineCheck = 306;
constexpr int kIdTransLangCombo = 307;

// Tab 2: 桌宠与伴打（与 macOS PetWindow / PetEmotion / PetChat 对齐）
constexpr int kIdPetEnabledCheck = 351;
constexpr int kIdPetStyleCombo = 352;
constexpr int kIdPetSizeCombo = 353;
constexpr int kIdPetQuietCheck = 354;
constexpr int kIdPetFollowCheck = 355;
constexpr int kIdPetRoamCheck = 356;
constexpr int kIdPetBreakCheck = 357;
constexpr int kIdPetStatsLabel = 358;
constexpr int kIdPetLaunchBtn = 359;
constexpr int kIdPetChatBtn = 360;
constexpr int kIdPetZoomCombo = 361;
constexpr int kIdPetFramingCombo = 362;
constexpr int kIdPetScenesCheck = 363;
constexpr int kIdPetScenePropsCheck = 364;
constexpr int kIdPetEntranceCheck = 365;
constexpr int kIdPetFollowWalkCheck = 366;
constexpr int kIdPetOpenDirBtn = 367;

// Tab 3: 词库管理
constexpr int kIdDictStatsLabel = 401;
constexpr int kIdPackCheckBase = 410;  // 6 个官方词包
constexpr int kIdImportDictBtn = 420;
constexpr int kIdUserDictList = 421;
constexpr int kIdToggleDictBtn = 422;
constexpr int kIdDeleteDictBtn = 423;
constexpr int kIdOpenDictDirBtn = 424;

// Tab 3: 备份与系统
constexpr int kIdExportBackupBtn = 501;
constexpr int kIdImportBackupBtn = 502;
constexpr int kIdStatusText = 503;
constexpr int kIdOpenFeedBtn = 504;
constexpr int kIdOpenPrivacyBtn = 505;
constexpr int kIdOpenClipboardBtn = 506;
constexpr int kIdCheckUpdateBtn = 507;
constexpr int kIdOpenAiModelsBtn = 508;
constexpr int kIdOpenVoiceBtn = 509;
constexpr int kIdOpenAgentBtn = 510;
constexpr int kIdOpenOpenFlowBtn = 511;
constexpr int kIdOpenPetLinkBtn = 512;

struct SettingsAppState {
    HINSTANCE hinst = nullptr;
    HWND hwnd = nullptr;
    HWND tab = nullptr;
    HFONT font = nullptr;
    HFONT font_bold = nullptr;

    LianaConfig cfg;
    std::vector<LanguageItem> langs;
    std::vector<UserDictEntry> user_dicts;

    std::vector<HWND> tab_controls[5];
    int active_tab = 0;
};

SettingsAppState g_app;

// ---- Per-monitor DPI 缩放（对齐 macOS 设置中心的清晰多屏字号与布局） ----

constexpr int kBaseClientW = 640;
constexpr int kBaseClientH = 566;
int g_dpi = 96;

int S(int v) { return MulDiv(v, g_dpi, 96); }

struct CtrlLayout {
    HWND hwnd = nullptr;
    int x = 0;
    int y = 0;
    int w = 0;
    int h = 0;
};
std::vector<CtrlLayout> g_controls;

using SetProcessDpiContextFn = BOOL(WINAPI*)(HANDLE);
using GetDpiForSystemFn = UINT(WINAPI*)();
using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
using AdjustWindowRectExForDpiFn = BOOL(WINAPI*)(LPRECT, DWORD, BOOL, DWORD, UINT);

void EnablePerMonitorDpiAwareness() {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (HANDLE)-4
    auto set_ctx = user32 ? reinterpret_cast<SetProcessDpiContextFn>(
                                GetProcAddress(user32, "SetProcessDpiAwarenessContext"))
                          : nullptr;
    if (set_ctx) {
        if (set_ctx(reinterpret_cast<HANDLE>(static_cast<intptr_t>(-4)))) return;
    }
    SetProcessDPIAware();
}

UINT QuerySystemDpi() {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    auto get_sys = user32 ? reinterpret_cast<GetDpiForSystemFn>(
                                GetProcAddress(user32, "GetDpiForSystem"))
                          : nullptr;
    if (get_sys) {
        const UINT dpi = get_sys();
        if (dpi >= 72) return dpi;
    }
    HDC hdc = GetDC(nullptr);
    const int dpi = hdc ? GetDeviceCaps(hdc, LOGPIXELSX) : 96;
    if (hdc) ReleaseDC(nullptr, hdc);
    return dpi >= 72 ? static_cast<UINT>(dpi) : 96;
}

HFONT MakeUiFont(bool bold) {
    const int height = -S(bold ? 16 : 15);
    return CreateFontW(height, 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, FALSE, FALSE, FALSE,
                       DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                       CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
}

void RecreateFonts() {
    HFONT old_font = g_app.font;
    HFONT old_bold = g_app.font_bold;
    g_app.font = MakeUiFont(false);
    g_app.font_bold = MakeUiFont(true);
    for (const auto& c : g_controls) {
        if (c.hwnd && g_app.font) {
            SendMessageW(c.hwnd, WM_SETFONT, reinterpret_cast<WPARAM>(g_app.font), TRUE);
        }
    }
    if (old_font) DeleteObject(old_font);
    if (old_bold) DeleteObject(old_bold);
}

void RelayoutControls() {
    for (const auto& c : g_controls) {
        if (!c.hwnd) continue;
        SetWindowPos(c.hwnd, nullptr, S(c.x), S(c.y), S(c.w), S(c.h), SWP_NOZORDER | SWP_NOACTIVATE);
    }
}

void AdjustWindowRectForDpi(RECT* rc, DWORD style, BOOL menu, UINT dpi) {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    auto fn = user32 ? reinterpret_cast<AdjustWindowRectExForDpiFn>(
                           GetProcAddress(user32, "AdjustWindowRectExForDpi"))
                     : nullptr;
    if (fn && fn(rc, style, menu, 0, dpi)) return;
    AdjustWindowRect(rc, style, menu);
}

HWND AddCtrl(int tab_idx, const wchar_t* cls, const wchar_t* text, DWORD style,
             int x, int y, int w, int h, int id, DWORD ex_style = 0) {
    HWND ctrl = CreateWindowExW(ex_style, cls, text, WS_CHILD | style,
                                S(x), S(y), S(w), S(h), g_app.hwnd,
                                reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                                g_app.hinst, nullptr);
    if (ctrl && g_app.font) {
        SendMessageW(ctrl, WM_SETFONT, reinterpret_cast<WPARAM>(g_app.font), TRUE);
    }
    if (ctrl) g_controls.push_back({ctrl, x, y, w, h});
    if (tab_idx >= 0 && tab_idx < 5 && ctrl) {
        g_app.tab_controls[tab_idx].push_back(ctrl);
    }
    return ctrl;
}

void ShowTabPage(int idx) {
    g_app.active_tab = idx;
    for (int t = 0; t < 5; ++t) {
        const int cmd = (t == idx) ? SW_SHOW : SW_HIDE;
        for (HWND h : g_app.tab_controls[t]) {
            ShowWindow(h, cmd);
        }
    }
}

void RefreshPetTabStatsUi() {
    PetStatsTracker st;
    std::string raw;
    if (ReadTextFileUtf8(GetPetStatsPathUtf8(), &raw)) st.LoadIni(raw);
    PetEmotionEngine emo;
    std::string state;
    if (ReadTextFileUtf8(GetPetStatePathUtf8(), &state)) emo.LoadIni(state);
    const std::string today = FormatDayKeyUtc(static_cast<int64_t>(std::time(nullptr)));
    const PetDayStats d = st.Today(today);
    char buf[256]{};
    std::snprintf(buf, sizeof(buf),
                  "今日伴打：%d 字 / %d 键（少敲 %d 键）  |  亲密度：%s %s",
                  d.chars, d.keys, d.saved, emo.LevelLabel().c_str(), emo.HeartsUtf8().c_str());
    SetDlgItemTextW(g_app.hwnd, kIdPetStatsLabel, Utf8ToW(buf).c_str());
}

void LaunchToolsExe(const wchar_t* arg) {
    const std::string exe = GetBundledToolsExePathUtf8(g_app.hinst);
    if (!exe.empty()) {
        ShellExecuteW(g_app.hwnd, L"open", Utf8ToW(exe).c_str(), arg,
                      Utf8ToW(GetModuleDirUtf8(g_app.hinst)).c_str(), SW_SHOWNORMAL);
    }
}

void LaunchAiExe(const wchar_t* arg) {
    const std::string exe = GetBundledAiExePathUtf8(g_app.hinst);
    if (!exe.empty()) {
        ShellExecuteW(g_app.hwnd, L"open", Utf8ToW(exe).c_str(), arg,
                      Utf8ToW(GetModuleDirUtf8(g_app.hinst)).c_str(), SW_SHOWNORMAL);
    }
}

void LaunchLinkExe(const wchar_t* arg) {
    const std::string exe = GetBundledLinkExePathUtf8(g_app.hinst);
    if (!exe.empty()) {
        ShellExecuteW(g_app.hwnd, L"open", Utf8ToW(exe).c_str(), arg,
                      Utf8ToW(GetModuleDirUtf8(g_app.hinst)).c_str(), SW_SHOWNORMAL);
    }
}

void LaunchPetExe(bool open_chat) {
    HWND existing = FindWindowW(L"LianaPetWindowClass", nullptr);
    if (existing) {
        PostMessageW(existing, WM_APP + kPetIpcMessageOffset,
                     static_cast<WPARAM>(PackPetIpcWParam(open_chat ? PetIpcEventType::kOpenChat : PetIpcEventType::kShowWindow)),
                     0);
        return;
    }
    const std::string exe = GetBundledPetExePathUtf8(g_app.hinst);
    if (!exe.empty()) {
        ShellExecuteW(g_app.hwnd, L"open", Utf8ToW(exe).c_str(),
                      open_chat ? L"--chat" : nullptr,
                      Utf8ToW(GetModuleDirUtf8(g_app.hinst)).c_str(),
                      SW_SHOWNOACTIVATE);
    }
}

void RefreshDictTabUi() {
    const DictStats st = QueryCurrentDictStats(g_app.hinst);
    char buf[256]{};
    std::snprintf(buf, sizeof(buf),
                  "\xE5\xBD\x93\xE5\x89\x8D\xE8\xAF\x8D\xE5\xBA\x93\xEF\xBC\x9A%d \xE8\xAF\x8D\xE6\x9D\xA1 / %d \xE9\x94\xAE  |  \xE6\x90\xAD\xE9\x85\x8D\xE6\xA8\xA1\xE5\x9E\x8B\xEF\xBC\x9A%s (%d \xE6\x9D\xA1)",
                  st.entries, st.keys,
                  st.has_lm ? "\xE5\xB7\xB2\xE5\x8A\xA0\xE8\xBD\xBD" : "\xE6\x9C\xAA\xE5\x8A\xA0\xE8\xBD\xBD",
                  st.lm_entries);
    SetDlgItemTextW(g_app.hwnd, kIdDictStatsLabel, Utf8ToW(buf).c_str());

    const auto& packs = OfficialDictPacks();
    const std::string user_dir = GetUserDictsDirUtf8();
    const std::string bundled_dir = GetBundledDictPacksDirUtf8(g_app.hinst);
    for (size_t i = 0; i < packs.size(); ++i) {
        HWND chk = GetDlgItem(g_app.hwnd, kIdPackCheckBase + static_cast<int>(i));
        if (!chk) continue;
        const bool enabled = FileExistsUtf8(user_dir + "\\" + InstalledPackFileName(packs[i].id));
        const bool available = FileExistsUtf8(bundled_dir + "\\" + packs[i].file_name);
        SendMessageW(chk, BM_SETCHECK, enabled ? BST_CHECKED : BST_UNCHECKED, 0);
        EnableWindow(chk, (enabled || available) ? TRUE : FALSE);
    }

    g_app.user_dicts = EnumerateUserDicts();
    HWND lb = GetDlgItem(g_app.hwnd, kIdUserDictList);
    if (lb) {
        SendMessageW(lb, LB_RESETCONTENT, 0, 0);
        for (const auto& d : g_app.user_dicts) {
            std::string label = (d.enabled ? "[\xE5\x90\xAF\xE7\x94\xA8] " : "[\xE5\x81\x9C\xE7\x94\xA8] ") +
                                d.file_name + "  (" + d.badge + ")";
            SendMessageW(lb, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(label).c_str()));
        }
    }
}

void LoadUiFromConfig() {
    HWND mode_cb = GetDlgItem(g_app.hwnd, kIdModeCombo);
    int mode_sel = 0;
    for (size_t i = 0; i < g_app.langs.size(); ++i) {
        if (g_app.langs[i].id == g_app.cfg.mode) {
            mode_sel = static_cast<int>(i);
            break;
        }
    }
    SendMessageW(mode_cb, CB_SETCURSEL, mode_sel, 0);

    SendMessageW(GetDlgItem(g_app.hwnd, kIdTradCheck), BM_SETCHECK, g_app.cfg.traditional ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdMultiEnCheck), BM_SETCHECK, g_app.cfg.target_language == "en" ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPredCheck), BM_SETCHECK, g_app.cfg.predictions_enabled ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPredAutoHideCheck), BM_SETCHECK, g_app.cfg.prediction_auto_hide ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPredDigitCheck), BM_SETCHECK, g_app.cfg.prediction_digit_select ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPunctCheck), BM_SETCHECK, g_app.cfg.full_width_punctuation ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdShiftToggleCheck), BM_SETCHECK, g_app.cfg.shift_toggle_en ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdAppModeCheck), BM_SETCHECK, g_app.cfg.app_mode_memory ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdEvoCheck), BM_SETCHECK, g_app.cfg.evolution_enabled ? BST_CHECKED : BST_UNCHECKED, 0);

    int theme_sel = 0;
    if (g_app.cfg.theme == "light") theme_sel = 1;
    else if (g_app.cfg.theme == "dark") theme_sel = 2;
    SendMessageW(GetDlgItem(g_app.hwnd, kIdThemeCombo), CB_SETCURSEL, theme_sel, 0);

    int cw_sel = 0;
    const auto& specs = AllColorways();
    for (size_t i = 0; i < specs.size(); ++i) {
        if (g_app.cfg.colorway == specs[i].id) {
            cw_sel = static_cast<int>(i);
            break;
        }
    }
    SendMessageW(GetDlgItem(g_app.hwnd, kIdColorwayCombo), CB_SETCURSEL, cw_sel, 0);

    SendMessageW(GetDlgItem(g_app.hwnd, kIdHorizCheck), BM_SETCHECK, g_app.cfg.horizontal_candidates ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPageSizeCombo), CB_SETCURSEL, (std::max)(0, (std::min)(4, g_app.cfg.page_size - 5)), 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdFontSizeCombo), CB_SETCURSEL, (std::max)(0, (std::min)(11, g_app.cfg.font_size - 13)), 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdTransLineCheck), BM_SETCHECK, g_app.cfg.show_translation_line ? BST_CHECKED : BST_UNCHECKED, 0);

    const char* kTransLangs[] = {"en", "ja", "ko", "fr", "de", "es", "ru"};
    int tl_sel = 0;
    for (int i = 0; i < 7; ++i) {
        if (g_app.cfg.translation_lang == kTransLangs[i]) {
            tl_sel = i;
            break;
        }
    }
    SendMessageW(GetDlgItem(g_app.hwnd, kIdTransLangCombo), CB_SETCURSEL, tl_sel, 0);

    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetEnabledCheck), BM_SETCHECK, g_app.cfg.pet_enabled ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetQuietCheck), BM_SETCHECK, g_app.cfg.pet_quiet ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetFollowCheck), BM_SETCHECK, g_app.cfg.pet_follow_mouse ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetRoamCheck), BM_SETCHECK, g_app.cfg.pet_roam ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetBreakCheck), BM_SETCHECK, g_app.cfg.pet_break_reminder ? BST_CHECKED : BST_UNCHECKED, 0);

    const auto& pstyles = AllPetStyles();
    int ps_sel = 0;
    for (size_t i = 0; i < pstyles.size(); ++i) {
        if (pstyles[i].id == g_app.cfg.pet_style) {
            ps_sel = static_cast<int>(i);
            break;
        }
    }
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetStyleCombo), CB_SETCURSEL, ps_sel, 0);

    const int kPetSizes[] = {96, 116, 132, 156, 184};
    int psz_sel = 2;
    for (int i = 0; i < 5; ++i) {
        if (std::abs(g_app.cfg.pet_size - kPetSizes[i]) <= 10) {
            psz_sel = i;
            break;
        }
    }
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetSizeCombo), CB_SETCURSEL, psz_sel, 0);

    const double kZooms[] = {0.5, 0.75, 1.0, 1.25, 1.5};
    int zoom_sel = 2;
    double best_diff = 1e9;
    for (int i = 0; i < 5; ++i) {
        const double diff = std::fabs(g_app.cfg.pet_zoom - kZooms[i]);
        if (diff < best_diff) {
            best_diff = diff;
            zoom_sel = i;
        }
    }
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetZoomCombo), CB_SETCURSEL, zoom_sel, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetFramingCombo), CB_SETCURSEL,
                 g_app.cfg.pet_framing == "bust" ? 1 : 0, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetScenesCheck), BM_SETCHECK, g_app.cfg.pet_scenes ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetScenePropsCheck), BM_SETCHECK, g_app.cfg.pet_scene_props ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetEntranceCheck), BM_SETCHECK, g_app.cfg.pet_entrance ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(GetDlgItem(g_app.hwnd, kIdPetFollowWalkCheck), BM_SETCHECK, g_app.cfg.pet_follow_walk ? BST_CHECKED : BST_UNCHECKED, 0);
}

void SaveConfigFromUi() {
    const int mode_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdModeCombo), CB_GETCURSEL, 0, 0));
    if (mode_sel >= 0 && mode_sel < static_cast<int>(g_app.langs.size())) {
        g_app.cfg.mode = g_app.langs[static_cast<size_t>(mode_sel)].id;
        if (IsChineseMode(g_app.cfg.mode)) g_app.cfg.last_chinese_mode = g_app.cfg.mode;
    }

    g_app.cfg.traditional = (SendMessageW(GetDlgItem(g_app.hwnd, kIdTradCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.target_language = (SendMessageW(GetDlgItem(g_app.hwnd, kIdMultiEnCheck), BM_GETCHECK, 0, 0) == BST_CHECKED) ? "en" : "off";
    g_app.cfg.predictions_enabled = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPredCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.prediction_auto_hide = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPredAutoHideCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.prediction_digit_select = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPredDigitCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.full_width_punctuation = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPunctCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.shift_toggle_en = (SendMessageW(GetDlgItem(g_app.hwnd, kIdShiftToggleCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.app_mode_memory = (SendMessageW(GetDlgItem(g_app.hwnd, kIdAppModeCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.evolution_enabled = (SendMessageW(GetDlgItem(g_app.hwnd, kIdEvoCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);

    const int theme_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdThemeCombo), CB_GETCURSEL, 0, 0));
    g_app.cfg.theme = (theme_sel == 1) ? "light" : ((theme_sel == 2) ? "dark" : "system");

    const int cw_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdColorwayCombo), CB_GETCURSEL, 0, 0));
    const auto& specs = AllColorways();
    if (cw_sel >= 0 && cw_sel < static_cast<int>(specs.size())) {
        g_app.cfg.colorway = specs[static_cast<size_t>(cw_sel)].id;
    }

    g_app.cfg.horizontal_candidates = (SendMessageW(GetDlgItem(g_app.hwnd, kIdHorizCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.page_size = 5 + (std::max)(0, static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdPageSizeCombo), CB_GETCURSEL, 0, 0)));
    g_app.cfg.font_size = 13 + (std::max)(0, static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdFontSizeCombo), CB_GETCURSEL, 0, 0)));
    g_app.cfg.show_translation_line = (SendMessageW(GetDlgItem(g_app.hwnd, kIdTransLineCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);

    const char* kTransLangs[] = {"en", "ja", "ko", "fr", "de", "es", "ru"};
    const int tl_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdTransLangCombo), CB_GETCURSEL, 0, 0));
    if (tl_sel >= 0 && tl_sel < 7) g_app.cfg.translation_lang = kTransLangs[tl_sel];

    g_app.cfg.pet_enabled = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetEnabledCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_quiet = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetQuietCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_follow_mouse = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetFollowCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_roam = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetRoamCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_break_reminder = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetBreakCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_scenes = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetScenesCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_scene_props = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetScenePropsCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_entrance = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetEntranceCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);
    g_app.cfg.pet_follow_walk = (SendMessageW(GetDlgItem(g_app.hwnd, kIdPetFollowWalkCheck), BM_GETCHECK, 0, 0) == BST_CHECKED);

    const double kZooms[] = {0.5, 0.75, 1.0, 1.25, 1.5};
    const int zoom_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdPetZoomCombo), CB_GETCURSEL, 0, 0));
    if (zoom_sel >= 0 && zoom_sel < 5) g_app.cfg.pet_zoom = kZooms[zoom_sel];
    const int framing_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdPetFramingCombo), CB_GETCURSEL, 0, 0));
    g_app.cfg.pet_framing = framing_sel == 1 ? "bust" : "full";

    const auto& pstyles = AllPetStyles();
    const int ps_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdPetStyleCombo), CB_GETCURSEL, 0, 0));
    if (ps_sel >= 0 && ps_sel < static_cast<int>(pstyles.size())) {
        g_app.cfg.pet_style = pstyles[static_cast<size_t>(ps_sel)].id;
    }
    const int kPetSizes[] = {96, 116, 132, 156, 184};
    const int psz_sel = static_cast<int>(SendMessageW(GetDlgItem(g_app.hwnd, kIdPetSizeCombo), CB_GETCURSEL, 0, 0));
    if (psz_sel >= 0 && psz_sel < 5) g_app.cfg.pet_size = kPetSizes[psz_sel];

    SaveConfigToPath(GetConfigFilePathUtf8(), g_app.cfg);
    NotifyLianaConfigChanged();
    if (g_app.cfg.pet_enabled) {
        LaunchPetExe(false);
    }
}

void HandleImportDictDialog() {
    wchar_t file_buf[MAX_PATH]{};
    OPENFILENAMEW ofn{};
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = g_app.hwnd;
    ofn.lpstrFilter = L"\x8BCD\x5E93\x6587\x4EF6 (*.scel;*.yaml;*.yml;*.tsv;*.txt;*.ifd)\0*.scel;*.yaml;*.yml;*.tsv;*.txt;*.ifd\0All Files (*.*)\0*.*\0";
    ofn.lpstrFile = file_buf;
    ofn.nMaxFile = MAX_PATH;
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
    if (!GetOpenFileNameW(&ofn)) return;

    const DictImportReport r = ImportExternalDictFile(g_app.hinst, WToUtf8(file_buf));
    char msg[512]{};
    std::snprintf(msg, sizeof(msg),
                  "\xE5\xAF\xBC\xE5\x85\xA5\xE5\xAE\x8C\xE6\x88\x90\xEF\xBC\x9A\xE6\x80\xBB\xE8\xAE\xA1 %d \xE8\xA1\x8C\xEF\xBC\x8C\xE6\x88\x90\xE5\x8A\x9F\xE5\xAF\xBC\xE5\x85\xA5 %d \xE6\x9D\xA1\xEF\xBC\x8C\xE8\xB7\xB3\xE8\xBF\x87 %d \xE6\x9D\xA1\xE3\x80\x82",
                  r.total, r.imported, r.skipped);
    MessageBoxW(g_app.hwnd, Utf8ToW(msg).c_str(), L"\x677E\x841D\x8BCD\x5E93\x5BFC\x5165", MB_OK | MB_ICONINFORMATION);
    RefreshDictTabUi();
}

void HandleExportBackupDialog() {
    wchar_t file_buf[MAX_PATH] = L"liana-backup.txt";
    OPENFILENAMEW ofn{};
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = g_app.hwnd;
    ofn.lpstrFilter = L"Liana Backup (*.txt)\0*.txt\0All Files (*.*)\0*.*\0";
    ofn.lpstrFile = file_buf;
    ofn.nMaxFile = MAX_PATH;
    ofn.lpstrDefExt = L"txt";
    ofn.Flags = OFN_OVERWRITEPROMPT;
    if (!GetSaveFileNameW(&ofn)) return;

    LianaSession* s = liana_new("pinyin");
    if (!s) return;
    std::string user_tsv;
    if (ReadTextFileUtf8(GetUserModelPathUtf8(), &user_tsv) && !user_tsv.empty()) {
        liana_user_import(s, user_tsv.c_str());
    }
    const std::string backup = TakeStr(liana_backup_export(s));
    liana_free(s);

    const bool ok = !backup.empty() && WriteTextFileUtf8(WToUtf8(file_buf), backup);
    MessageBoxW(g_app.hwnd,
                ok ? L"\x5DF2\x5BFC\x51FA\x7528\x6237\x8BCD\x5E93\x5907\x4EFD\x3002"
                   : L"\x5BFC\x51FA\x5931\x8D25\x3002",
                L"\x677E\x841D\x5907\x4EFD", MB_OK | (ok ? MB_ICONINFORMATION : MB_ICONERROR));
}

void HandleImportBackupDialog() {
    wchar_t file_buf[MAX_PATH]{};
    OPENFILENAMEW ofn{};
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = g_app.hwnd;
    ofn.lpstrFilter = L"Liana Backup (*.txt)\0*.txt\0All Files (*.*)\0*.*\0";
    ofn.lpstrFile = file_buf;
    ofn.nMaxFile = MAX_PATH;
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
    if (!GetOpenFileNameW(&ofn)) return;

    std::string text;
    if (!ReadTextFileUtf8(WToUtf8(file_buf), &text)) return;

    LianaSession* s = liana_new("pinyin");
    if (!s) return;
    std::string existing;
    if (ReadTextFileUtf8(GetUserModelPathUtf8(), &existing) && !existing.empty()) {
        liana_user_import(s, existing.c_str());
    }
    const int32_t imported = liana_backup_import(s, text.c_str(), 1);
    if (imported >= 0) {
        const std::string merged = TakeStr(liana_user_export(s));
        WriteTextFileUtf8(GetUserModelPathUtf8(), merged);
    }
    liana_free(s);

    char msg[128]{};
    if (imported >= 0) {
        std::snprintf(msg, sizeof(msg), "\xE5\xB7\xB2\xE5\x90\x88\xE5\xB9\xB6\xE6\x81\xA2\xE5\xA4\x8D %d \xE6\x9D\xA1\xE4\xB8\xAA\xE4\xBA\xBA\xE8\xAF\x8D\xE9\xA2\x91\xE3\x80\x82", imported);
    } else {
        std::snprintf(msg, sizeof(msg), "\xE5\xA4\x87\xE4\xBB\xBD\xE6\xA0\xA1\xE9\xAA\x8C\xE5\xA4\xB1\xE8\xB4\xA5\xEF\xBC\x8C\xE6\x9C\xAA\xE4\xBF\xAE\xE6\x94\xB9\xE7\x8E\xB0\xE6\x9C\x89\xE6\x95\xB0\xE6\x8D\xAE\xE3\x80\x82");
    }
    MessageBoxW(g_app.hwnd, Utf8ToW(msg).c_str(), L"\x677E\x841D\x5907\x4EFD", MB_OK | MB_ICONINFORMATION);
}

void BuildControls() {
    g_controls.clear();
    g_app.tab = AddCtrl(-1, WC_TABCONTROLW, L"", WS_VISIBLE | WS_CLIPSIBLINGS,
                        12, 12, 616, 486, kIdTab);

    const wchar_t* kTabTitles[] = {
        L"\x8F93\x5165\x4E0E\x4E60\x60EF",   // 输入与习惯
        L"\x5019\x9009\x7A97\x5916\x89C2",   // 候选窗外观
        L"\x684C\x5BA0\x4E0E\x4F34\x6253",   // 桌宠与伴打
        L"\x8BCD\x5E93\x7BA1\x7406",         // 词库管理
        L"\x5907\x4EFD\x4E0E\x7CFB\x7EDF"    // 备份与系统
    };
    for (int i = 0; i < 5; ++i) {
        TCITEMW ti{};
        ti.mask = TCIF_TEXT;
        ti.pszText = const_cast<wchar_t*>(kTabTitles[i]);
        TabCtrl_InsertItem(g_app.tab, i, &ti);
    }

    // ---- Tab 0: 输入与习惯 ----
    AddCtrl(0, L"STATIC", L"\x9ED8\x8BA4\x8F93\x5165\x65B9\x6848\xFF1A", 0, 32, 54, 120, 22, 0);
    HWND mode_cb = AddCtrl(0, L"COMBOBOX", L"", CBS_DROPDOWNLIST | WS_VSCROLL, 160, 50, 240, 220, kIdModeCombo);
    for (const auto& lang : g_app.langs) {
        SendMessageW(mode_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(lang.label + " (" + lang.id + ")").c_str()));
    }
    AddCtrl(0, L"BUTTON", L"\x7E41\x4F53\x8F93\x51FA\xFF08\x5FEB\x6377\x952E Ctrl+Shift+F\xFF09", BS_AUTOCHECKBOX, 32, 86, 540, 24, kIdTradCheck);
    AddCtrl(0, L"BUTTON", L"\x591A\x8BED\x8A00\x5019\x9009\xFF1A\x4E2D\x6587\x5019\x9009\x672B\x5C3E\x9644\x5E26\x82F1\x6587\x8BCD\x4E49\xFF08\x4E2D\x6587\x6001\x4E09\x51FB l \x5FEB\x901F\x5207\x6362\xFF09", BS_AUTOCHECKBOX, 32, 116, 560, 24, kIdMultiEnCheck);
    AddCtrl(0, L"BUTTON", L"\x542F\x7528\x79BB\x7EBF\x94FE\x5F0F\x8054\x60F3\x8BCD\xFF08\x4E0A\x5C4F\x540E\x975E\x4FB5\x5165\x5F0F\x5C55\x793A\xFF0C\x6309 \x2193 / Tab \x6FC0\x6D3B\xFF09", BS_AUTOCHECKBOX, 32, 146, 560, 24, kIdPredCheck);
    AddCtrl(0, L"BUTTON", Utf8ToW("无操作 1.8 秒自动收起联想窗（4 字以上完整词组不自动弹出）").c_str(), BS_AUTOCHECKBOX, 52, 174, 530, 24, kIdPredAutoHideCheck);
    AddCtrl(0, L"BUTTON", L"\x8054\x60F3\x6761\x5141\x8BB8\x6570\x5B57\x952E 1-9 \x76F4\x9009\xFF08\x9ED8\x8BA4\x5173\x95ED\x9632\x8BEF\x89E6\xFF09", BS_AUTOCHECKBOX, 52, 202, 530, 24, kIdPredDigitCheck);
    AddCtrl(0, L"BUTTON", L"\x4E2D\x6587\x6A21\x5F0F\x4F7F\x7528\x5168\x89D2\x6807\x70B9\xFF08\x6570\x5B57\x540E\x5C0F\x6570\x70B9\x81EA\x52A8\x4FDD\x7559\x534A\x89D2\xFF0C" L"Ctrl+. \x5207\x6362\xFF09", BS_AUTOCHECKBOX, 32, 232, 560, 24, kIdPunctCheck);
    AddCtrl(0, L"BUTTON", L"\x5355\x51FB Shift \x952E\x5FEB\x901F\x5207\x6362\x4E2D / \x82F1\x6587", BS_AUTOCHECKBOX, 32, 264, 540, 24, kIdShiftToggleCheck);
    AddCtrl(0, L"BUTTON", L"\x6309\x5E94\x7528\x81EA\x52A8\x8BB0\x5FC6\x4E2D\x82F1\x6587\x6A21\x5F0F\xFF08\x5168\x672C\x5730\x7EDF\x8BA1\xFF09", BS_AUTOCHECKBOX, 32, 296, 540, 24, kIdAppModeCheck);
    AddCtrl(0, L"BUTTON", L"\x542F\x7528\x300C\x77E5\x4F60\x300D\x81EA\x8FDB\x5316\x5B66\x4E60\xFF08\x6839\x636E\x9009\x8BCD\x4E0E\x5220\x6539\x4F18\x5316\x540C\x5C42\x6392\x5E8F\xFF09", BS_AUTOCHECKBOX, 32, 328, 560, 24, kIdEvoCheck);

    // ---- Tab 1: 候选窗外观 ----
    AddCtrl(1, L"STATIC", L"\x6DF1\x6D45\x5916\x89C2\xFF1A", 0, 32, 58, 120, 22, 0);
    HWND theme_cb = AddCtrl(1, L"COMBOBOX", L"", CBS_DROPDOWNLIST, 160, 54, 210, 140, kIdThemeCombo);
    SendMessageW(theme_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"\x8DDF\x968F Windows \x7CFB\x7EDF"));
    SendMessageW(theme_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"\x6D45\x8272"));
    SendMessageW(theme_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"\x6DF1\x8272"));

    AddCtrl(1, L"STATIC", L"\x4E3B\x9898\x914D\x8272\xFF1A", 0, 32, 98, 120, 22, 0);
    HWND cw_cb = AddCtrl(1, L"COMBOBOX", L"", CBS_DROPDOWNLIST | WS_VSCROLL, 160, 94, 210, 200, kIdColorwayCombo);
    for (const auto& spec : AllColorways()) {
        SendMessageW(cw_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(spec.title_utf8).c_str()));
    }

    AddCtrl(1, L"BUTTON", L"\x6A2A\x5411\x5019\x9009\x680F\xFF08\x53D6\x6D88\x52FE\x9009\x5207\x6362\x4E3A\x7AD6\x6392\x5019\x9009\x7A97\xFF09", BS_AUTOCHECKBOX, 32, 140, 540, 24, kIdHorizCheck);

    AddCtrl(1, L"STATIC", L"\x6BCF\x9875\x5019\x9009\x6570\xFF1A", 0, 32, 182, 120, 22, 0);
    HWND ps_cb = AddCtrl(1, L"COMBOBOX", L"", CBS_DROPDOWNLIST, 160, 178, 110, 160, kIdPageSizeCombo);
    for (int n = 5; n <= 9; ++n) {
        SendMessageW(ps_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(std::to_wstring(n).c_str()));
    }

    AddCtrl(1, L"STATIC", L"\x5019\x9009\x5B57\x53F7\xFF1A", 0, 32, 220, 120, 22, 0);
    HWND fs_cb = AddCtrl(1, L"COMBOBOX", L"", CBS_DROPDOWNLIST | WS_VSCROLL, 160, 216, 110, 200, kIdFontSizeCombo);
    for (int n = 13; n <= 24; ++n) {
        SendMessageW(fs_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(std::to_wstring(n).c_str()));
    }

    AddCtrl(1, L"BUTTON", L"\x5019\x9009\x7A97\x5E95\x90E8\x663E\x793A\x79BB\x7EBF\x8BD1\x6587\x884C", BS_AUTOCHECKBOX, 32, 262, 400, 24, kIdTransLineCheck);
    AddCtrl(1, L"STATIC", L"\x8BD1\x6587\x76EE\x6807\x8BED\x8A00\xFF1A", 0, 32, 300, 120, 22, 0);
    HWND tl_cb = AddCtrl(1, L"COMBOBOX", L"", CBS_DROPDOWNLIST, 160, 296, 180, 180, kIdTransLangCombo);
    const wchar_t* kLangLabels[] = {L"English (en)", L"\x65E5\x672C\x8A9E (ja)", L"\xD55C\xAD6D\xC5B4 (ko)", L"Fran\x00E7" L"ais (fr)", L"Deutsch (de)", L"Espa\x00F1ol (es)", L"\x0420\x0443\x0441\x0441\x043A\x0438\x0439 (ru)"};
    for (const auto* lbl : kLangLabels) {
        SendMessageW(tl_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(lbl));
    }

    // ---- Tab 2: 桌宠与伴打（缩放/画幅/场景/入场等与 macOS 对齐） ----
    AddCtrl(2, L"STATIC", L"", 0, 32, 54, 570, 22, kIdPetStatsLabel);
    AddCtrl(2, L"BUTTON", Utf8ToW("启用桌面伴打桌宠（仅接收按键节奏计数，绝不读取输入内容）").c_str(), BS_AUTOCHECKBOX, 32, 84, 570, 24, kIdPetEnabledCheck);
    AddCtrl(2, L"STATIC", Utf8ToW("桌宠形象：").c_str(), 0, 32, 120, 110, 22, 0);
    HWND pstyle_cb = AddCtrl(2, L"COMBOBOX", L"", CBS_DROPDOWNLIST, 150, 116, 300, 180, kIdPetStyleCombo);
    for (const auto& st : AllPetStyles()) {
        SendMessageW(pstyle_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW(st.name + " — " + st.tagline).c_str()));
    }
    AddCtrl(2, L"STATIC", Utf8ToW("尺寸：").c_str(), 0, 32, 152, 70, 22, 0);
    HWND psize_cb = AddCtrl(2, L"COMBOBOX", L"", CBS_DROPDOWNLIST, 150, 148, 130, 160, kIdPetSizeCombo);
    const wchar_t* kPetSizeLabels[] = {L"\x5C0F\x5DE7 (96)", L"\x7D27\x51D1 (116)", L"\x6807\x51C6 (132)", L"\x8212\x9002 (156)", L"\x5927\x53F7 (184)"};
    for (const auto* lbl : kPetSizeLabels) {
        SendMessageW(psize_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(lbl));
    }
    AddCtrl(2, L"STATIC", Utf8ToW("缩放：").c_str(), 0, 320, 152, 70, 22, 0);
    HWND pzoom_cb = AddCtrl(2, L"COMBOBOX", L"", CBS_DROPDOWNLIST, 400, 148, 120, 160, kIdPetZoomCombo);
    const wchar_t* kPetZoomLabels[] = {L"50%", L"75%", L"100%", L"125%", L"150%"};
    for (const auto* lbl : kPetZoomLabels) {
        SendMessageW(pzoom_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(lbl));
    }
    AddCtrl(2, L"STATIC", Utf8ToW("画幅：").c_str(), 0, 32, 184, 70, 22, 0);
    HWND pframing_cb = AddCtrl(2, L"COMBOBOX", L"", CBS_DROPDOWNLIST, 150, 180, 130, 120, kIdPetFramingCombo);
    SendMessageW(pframing_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW("全身").c_str()));
    SendMessageW(pframing_cb, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Utf8ToW("半身").c_str()));
    AddCtrl(2, L"BUTTON", Utf8ToW("打开形象包目录…").c_str(), BS_PUSHBUTTON, 320, 180, 180, 28, kIdPetOpenDirBtn);

    AddCtrl(2, L"BUTTON", Utf8ToW("安静模式（只做伴打动作与情绪符号，不主动冒泡说话）").c_str(), BS_AUTOCHECKBOX, 32, 214, 570, 24, kIdPetQuietCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("目光跟随鼠标光标（空闲自动降至 4 FPS 省电）").c_str(), BS_AUTOCHECKBOX, 32, 240, 570, 24, kIdPetFollowCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("空闲时偶尔在屏幕底部溜达").c_str(), BS_AUTOCHECKBOX, 32, 266, 570, 24, kIdPetRoamCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("场景跟随应用（打游戏 / 写代码 / 听歌…）").c_str(), BS_AUTOCHECKBOX, 32, 292, 570, 24, kIdPetScenesCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("显示场景道具（默认只让角色自己表演）").c_str(), BS_AUTOCHECKBOX, 32, 318, 570, 24, kIdPetScenePropsCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("入场 / 离场动画").c_str(), BS_AUTOCHECKBOX, 32, 344, 570, 24, kIdPetEntranceCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("跟着鼠标走（鼠标停在远处时走过去）").c_str(), BS_AUTOCHECKBOX, 32, 370, 570, 24, kIdPetFollowWalkCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("连续打字 50 分钟温馨提醒休息").c_str(), BS_AUTOCHECKBOX, 32, 396, 570, 24, kIdPetBreakCheck);
    AddCtrl(2, L"BUTTON", Utf8ToW("启动 / 唤出桌宠").c_str(), BS_PUSHBUTTON, 32, 438, 150, 32, kIdPetLaunchBtn);
    AddCtrl(2, L"BUTTON", Utf8ToW("和桌宠聊天（改设置）").c_str(), BS_PUSHBUTTON, 196, 438, 175, 32, kIdPetChatBtn);

    // ---- Tab 3: 词库管理 ----
    AddCtrl(3, L"STATIC", L"", 0, 28, 52, 570, 22, kIdDictStatsLabel);
    AddCtrl(3, L"STATIC", L"\x5B98\x65B9\x9886\x57DF\x8BCD\x5305\xFF08\x52FE\x9009\x5373\x523B\x70ED\x91CD\x8F7D\xFF0C\x65E0\x9700\x91CD\x542F\x5E94\x7528\xFF09\xFF1A", 0, 28, 82, 560, 20, 0);

    const auto& packs = OfficialDictPacks();
    for (size_t i = 0; i < packs.size(); ++i) {
        const int col = static_cast<int>(i % 2);
        const int row = static_cast<int>(i / 2);
        AddCtrl(3, L"BUTTON", Utf8ToW(packs[i].title_utf8).c_str(), BS_AUTOCHECKBOX,
                28 + col * 285, 108 + row * 28, 270, 22, kIdPackCheckBase + static_cast<int>(i));
    }

    AddCtrl(3, L"STATIC", L"\x7528\x6237\x81EA\x5B9A\x4E49\x8BCD\x5E93\xFF08\x652F\x6301\x641C\x72D7 .scel / Rime .dict.yaml / TSV / TXT / IFD\xFF09\xFF1A", 0, 28, 204, 570, 20, 0);
    AddCtrl(3, L"LISTBOX", L"", WS_BORDER | WS_VSCROLL | LBS_NOTIFY, 28, 228, 570, 150, kIdUserDictList, WS_EX_CLIENTEDGE);
    AddCtrl(3, L"BUTTON", L"\x5BFC\x5165\x8BCD\x5E93...", BS_PUSHBUTTON, 28, 388, 125, 30, kIdImportDictBtn);
    AddCtrl(3, L"BUTTON", L"\x542F\x7528 / \x505C\x7528", BS_PUSHBUTTON, 162, 388, 115, 30, kIdToggleDictBtn);
    AddCtrl(3, L"BUTTON", L"\x5220\x9664\x8BCD\x5E93", BS_PUSHBUTTON, 286, 388, 105, 30, kIdDeleteDictBtn);
    AddCtrl(3, L"BUTTON", L"\x6253\x5F00\x8BCD\x5E93\x76EE\x5F55", BS_PUSHBUTTON, 400, 388, 150, 30, kIdOpenDictDirBtn);

    // ---- Tab 4: 备份与系统 ----
    AddCtrl(4, L"BUTTON", L"\x5BFC\x51FA\x7528\x6237\x8BCD\x9891\x5907\x4EFD...", BS_PUSHBUTTON, 32, 54, 170, 30, kIdExportBackupBtn);
    AddCtrl(4, L"BUTTON", L"\x5BFC\x5165\x5E76\x5408\x5E76\x5907\x4EFD...", BS_PUSHBUTTON, 212, 54, 170, 30, kIdImportBackupBtn);
    AddCtrl(4, L"BUTTON", Utf8ToW("检查新版本...").c_str(), BS_PUSHBUTTON, 392, 54, 180, 30, kIdCheckUpdateBtn);

    AddCtrl(4, L"BUTTON", Utf8ToW("剪贴板历史").c_str(), BS_PUSHBUTTON, 32, 92, 170, 28, kIdOpenClipboardBtn);
    AddCtrl(4, L"BUTTON", Utf8ToW("喂食学习 (OCR/术语)").c_str(), BS_PUSHBUTTON, 212, 92, 170, 28, kIdOpenFeedBtn);
    AddCtrl(4, L"BUTTON", Utf8ToW("知你隐私账本").c_str(), BS_PUSHBUTTON, 392, 92, 180, 28, kIdOpenPrivacyBtn);

    AddCtrl(4, L"BUTTON", Utf8ToW("本地 AI 模型与重排...").c_str(), BS_PUSHBUTTON, 32, 128, 264, 28, kIdOpenAiModelsBtn);
    AddCtrl(4, L"BUTTON", Utf8ToW("离线语音 / 同传 / 代码口述").c_str(), BS_PUSHBUTTON, 308, 128, 264, 28, kIdOpenVoiceBtn);
    AddCtrl(4, L"BUTTON", Utf8ToW("剪贴板意图助手").c_str(), BS_PUSHBUTTON, 32, 164, 170, 28, kIdOpenAgentBtn);
    AddCtrl(4, L"BUTTON", Utf8ToW("OpenFlow 知识库同步").c_str(), BS_PUSHBUTTON, 212, 164, 170, 28, kIdOpenOpenFlowBtn);
    AddCtrl(4, L"BUTTON", Utf8ToW("PetLink 跨端收件箱").c_str(), BS_PUSHBUTTON, 392, 164, 180, 28, kIdOpenPetLinkBtn);

    std::string info = "\xE6\x9D\xBE\xE8\x90\x9D\xE8\xBE\x93\xE5\x85\xA5\xE6\xB3\x95 (Liana) Windows\r\n";
    info += "\xE5\x86\x85\xE6\xA0\xB8\xE7\x89\x88\xE6\x9C\xAC\xEF\xBC\x9A";
    info += (liana_version() ? liana_version() : "unknown");
    info += "\r\nTSF \xE6\xB3\xA8\xE5\x86\x8C\xE7\x8A\xB6\xE6\x80\x81\xEF\xBC\x9A";
    info += IsTsfRegistered() ? "\xE5\xB7\xB2\xE6\xB3\xA8\xE5\x86\x8C (HKCR CLSID \xE5\xB0\xB1\xE7\xBB\xAA)" : "\xE6\x9C\xAA\xE6\xB3\xA8\xE5\x86\x8C\xEF\xBC\x88\xE8\xAF\xB7\xE7\xAE\xA1\xE7\x90\x86\xE5\x91\x98\xE8\xBF\x90\xE8\xA1\x8C install.cmd\xEF\xBC\x89";
    info += "\r\n\xE9\x85\x8D\xE7\xBD\xAE\xE7\x9B\xAE\xE5\xBD\x95\xEF\xBC\x9A" + GetAppDataDirUtf8();
    info += "\r\n\r\n\xE5\xB8\xB8\xE7\x94\xA8\xE5\xBF\xAB\xE6\x8D\xB7\xE9\x94\xAE\xEF\xBC\x9A\r\n"
            "  \xE2\x80\xA2 Shift \xE5\x8D\x95\xE5\x87\xBB\xEF\xBC\x9A\xE5\x88\x87\xE6\x8D\xA2\xE4\xB8\xAD / \xE8\x8B\xB1\xE6\x96\x87\r\n"
            "  \xE2\x80\xA2 Ctrl+Shift+F\xEF\xBC\x9A\xE7\xAE\x80\xE4\xBD\x93 / \xE7\xB9\x81\xE4\xBD\x93\xE5\x88\x87\xE6\x8D\xA2\r\n"
            "  \xE2\x80\xA2 Ctrl+Shift+M\xEF\xBC\x9A\xE5\xBE\xAA\xE7\x8E\xAF\xE5\x88\x87\xE6\x8D\xA2\xE8\xBE\x93\xE5\x85\xA5\xE6\x96\xB9\xE6\xA1\x88\r\n"
            "  \xE2\x80\xA2 Ctrl+.\xEF\xBC\x9A\xE5\x85\xA8\xE8\xA7\x92 / \xE5\x8D\x8A\xE8\xA7\x92\xE6\xA0\x87\xE7\x82\xB9\xE5\x88\x87\xE6\x8D\xA2\r\n"
            "  \xE2\x80\xA2 \xE5\xBF\xAB\xE9\x80\x9F\xE4\xB8\x89\xE8\xBF\x9E\xE6\x8C\x89 l (lll)\xEF\xBC\x9A\xE5\xBC\x80\xE5\x85\xB3\xE5\xA4\x9A\xE8\xAF\xAD\xE8\xA8\x80\xE8\x8B\xB1\xE6\x96\x87\xE5\x80\x99\xE9\x80\x89\r\n"
            "  \xE2\x80\xA2 Ctrl+Shift+1..9 / \xE5\x80\x99\xE9\x80\x89\xE5\x8F\xB3\xE9\x94\xAE\xEF\xBC\x9A\xE9\x92\x89\xE9\x80\x89\xE6\x88\x96\xE5\xB1\x8F\xE8\x94\xBD\xE5\x80\x99\xE9\x80\x89\xE8\xAF\x8D\r\n"
            "  \xE2\x80\xA2 Ctrl+Alt+V\xEF\xBC\x9A\xE6\x8B\x89\xE5\x8F\x96\xE5\xB1\x80\xE5\x9F\x9F\xE7\xBD\x91 Mac \xE5\x89\xAA\xE8\xB4\xB4\xE6\x9D\xBF\xE5\xB9\xB6\xE7\x9B\xB4\xE6\x8E\xA5\xE4\xB8\x8A\xE5\xB1\x8F\r\n"
            "  \xE2\x80\xA2 \xE9\x9A\x90\xE7\xA7\x81\xE6\x89\xBF\xE8\xAF\xBA\xEF\xBC\x9A\xE5\x85\xA8\xE6\x9C\xAC\xE5\x9C\xB0\xE7\xA6\xBB\xE7\xBA\xBF\xE6\x9E\xB6\xE6\x9E\x84\xEF\xBC\x8C\xE6\x97\xA0\xE4\xBA\x91\xE7\xAB\xAF\xE4\xB8\x8A\xE6\x8A\xA5";
    AddCtrl(4, L"EDIT", Utf8ToW(info).c_str(), ES_MULTILINE | ES_READONLY | WS_VSCROLL | WS_BORDER,
            32, 194, 496, 210, kIdStatusText);

    // 底部公共按钮
    AddCtrl(-1, L"BUTTON", L"\x4FDD\x5B58\x5E76\x7ACB\x5373\x751F\x6548",
            BS_DEFPUSHBUTTON, 388, 510, 128, 32, kIdSaveBtn);
    AddCtrl(-1, L"BUTTON", L"\x5173\x95ED",
            BS_PUSHBUTTON, 528, 510, 88, 32, kIdCloseBtn);

    LoadUiFromConfig();
    RefreshPetTabStatsUi();
    RefreshDictTabUi();
    ShowTabPage(0);
}

LRESULT CALLBACK SettingsWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_NOTIFY: {
            auto* nm = reinterpret_cast<NMHDR*>(lp);
            if (nm && nm->idFrom == kIdTab && nm->code == TCN_SELCHANGE) {
                const int sel = TabCtrl_GetCurSel(g_app.tab);
                ShowTabPage(sel);
                if (sel == 2) RefreshPetTabStatsUi();
                if (sel == 3) RefreshDictTabUi();
            }
            return 0;
        }

        case WM_COMMAND: {
            const int id = LOWORD(wp);
            if (id == kIdSaveBtn) {
                SaveConfigFromUi();
                MessageBoxW(hwnd,
                            L"\x8BBE\x7F6E\x5DF2\x4FDD\x5B58\x5E76\x540C\x6B65\x5230\x6240\x6709\x6D3B\x8DC3\x7A97\x53E3\x3002",
                            L"\x677E\x841D\x8BBE\x7F6E", MB_OK | MB_ICONINFORMATION);
                return 0;
            }
            if (id == kIdCloseBtn) {
                DestroyWindow(hwnd);
                return 0;
            }
            if (id == kIdPetLaunchBtn) {
                LaunchPetExe(false);
                return 0;
            }
            if (id == kIdPetChatBtn) {
                LaunchPetExe(true);
                return 0;
            }
            if (id == kIdPetOpenDirBtn) {
                ShellExecuteW(hwnd, L"open", Utf8ToW(GetPetPluginsDirUtf8()).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                return 0;
            }
            if (id >= kIdPackCheckBase && id < kIdPackCheckBase + static_cast<int>(OfficialDictPacks().size())) {
                const size_t idx = static_cast<size_t>(id - kIdPackCheckBase);
                const bool checked = (SendMessageW(GetDlgItem(hwnd, id), BM_GETCHECK, 0, 0) == BST_CHECKED);
                SetOfficialPackEnabled(g_app.hinst, OfficialDictPacks()[idx].id, checked);
                RefreshDictTabUi();
                return 0;
            }
            if (id == kIdImportDictBtn) {
                HandleImportDictDialog();
                return 0;
            }
            if (id == kIdToggleDictBtn) {
                const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kIdUserDictList), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_app.user_dicts.size())) {
                    const auto& d = g_app.user_dicts[static_cast<size_t>(sel)];
                    std::string dst = d.enabled
                        ? (d.full_path + ".disabled")
                        : d.full_path.substr(0, d.full_path.size() - 9);
                    MoveFileExW(Utf8ToW(d.full_path).c_str(), Utf8ToW(dst).c_str(), MOVEFILE_REPLACE_EXISTING);
                    NotifyLianaDictChanged();
                    RefreshDictTabUi();
                }
                return 0;
            }
            if (id == kIdDeleteDictBtn) {
                const int sel = static_cast<int>(SendMessageW(GetDlgItem(hwnd, kIdUserDictList), LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g_app.user_dicts.size())) {
                    const auto& d = g_app.user_dicts[static_cast<size_t>(sel)];
                    DeleteFileW(Utf8ToW(d.full_path).c_str());
                    NotifyLianaDictChanged();
                    RefreshDictTabUi();
                }
                return 0;
            }
            if (id == kIdOpenDictDirBtn) {
                ShellExecuteW(hwnd, L"open", Utf8ToW(GetUserDictsDirUtf8()).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                return 0;
            }
            if (id == kIdExportBackupBtn) {
                HandleExportBackupDialog();
                return 0;
            }
            if (id == kIdImportBackupBtn) {
                HandleImportBackupDialog();
                return 0;
            }
            if (id == kIdOpenClipboardBtn) {
                LaunchToolsExe(L"--clipboard");
                return 0;
            }
            if (id == kIdOpenFeedBtn) {
                LaunchToolsExe(L"--feed");
                return 0;
            }
            if (id == kIdOpenPrivacyBtn) {
                LaunchToolsExe(L"--privacy");
                return 0;
            }
            if (id == kIdCheckUpdateBtn) {
                LaunchToolsExe(L"--update");
                return 0;
            }
            if (id == kIdOpenAiModelsBtn) {
                LaunchAiExe(L"--models");
                return 0;
            }
            if (id == kIdOpenVoiceBtn) {
                LaunchAiExe(L"--voice");
                return 0;
            }
            if (id == kIdOpenAgentBtn) {
                LaunchLinkExe(L"--agent");
                return 0;
            }
            if (id == kIdOpenOpenFlowBtn) {
                LaunchLinkExe(L"--openflow");
                return 0;
            }
            if (id == kIdOpenPetLinkBtn) {
                LaunchLinkExe(L"--petlink");
                return 0;
            }
            return 0;
        }

        case WM_DPICHANGED: {
            const UINT new_dpi = HIWORD(wp);
            if (new_dpi >= 72) g_dpi = static_cast<int>(new_dpi);
            RecreateFonts();
            RelayoutControls();
            const RECT* suggested = reinterpret_cast<const RECT*>(lp);
            const DWORD style = static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_STYLE));
            RECT wr{0, 0, S(kBaseClientW), S(kBaseClientH)};
            AdjustWindowRectForDpi(&wr, style, FALSE, static_cast<UINT>(g_dpi));
            const int x = suggested ? suggested->left : 0;
            const int y = suggested ? suggested->top : 0;
            SetWindowPos(hwnd, nullptr, x, y, wr.right - wr.left, wr.bottom - wr.top,
                         SWP_NOZORDER | SWP_NOACTIVATE);
            return 0;
        }

        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;

        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

// 命令行模式（支持 --stats / --import <file> / --enable-pack <id> / --disable-pack <id>）
int RunCliIfRequested(HINSTANCE hinst) {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (!argv) return -1;
    if (argc <= 1) {
        LocalFree(argv);
        return -1;
    }

    const std::string cmd = WToUtf8(argv[1]);
    int exit_code = 0;
    if (cmd == "--stats") {
        const DictStats st = QueryCurrentDictStats(hinst);
        std::printf("keys=%d entries=%d has_lm=%d lm_entries=%d\n",
                    st.keys, st.entries, st.has_lm ? 1 : 0, st.lm_entries);
    } else if (cmd == "--import" && argc >= 3) {
        const DictImportReport r = ImportExternalDictFile(hinst, WToUtf8(argv[2]));
        std::printf("total=%d imported=%d skipped=%d\n", r.total, r.imported, r.skipped);
        exit_code = r.imported > 0 ? 0 : 1;
    } else if (cmd == "--enable-pack" && argc >= 3) {
        exit_code = SetOfficialPackEnabled(hinst, WToUtf8(argv[2]), true) ? 0 : 1;
    } else if (cmd == "--disable-pack" && argc >= 3) {
        exit_code = SetOfficialPackEnabled(hinst, WToUtf8(argv[2]), false) ? 0 : 1;
    } else {
        exit_code = -1;
    }
    LocalFree(argv);
    return exit_code;
}

}  // namespace

int WINAPI wWinMain(HINSTANCE hinst, HINSTANCE, PWSTR, int show_cmd) {
    const int cli = RunCliIfRequested(hinst);
    if (cli >= 0) return cli;

    EnablePerMonitorDpiAwareness();
    g_dpi = static_cast<int>(QuerySystemDpi());
    INITCOMMONCONTROLSEX icc{sizeof(icc), ICC_TAB_CLASSES | ICC_STANDARD_CLASSES};
    InitCommonControlsEx(&icc);

    g_app.hinst = hinst;
    g_app.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());
    g_app.langs = LoadKernelLanguages();
    g_app.font = MakeUiFont(false);
    g_app.font_bold = MakeUiFont(true);

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = SettingsWndProc;
    wc.hInstance = hinst;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    wc.lpszClassName = L"LianaSettingsWindowClass";
    RegisterClassExW(&wc);

    const DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;
    RECT rc{0, 0, S(kBaseClientW), S(kBaseClientH)};
    AdjustWindowRectForDpi(&rc, style, FALSE, static_cast<UINT>(g_dpi));
    const int ww = rc.right - rc.left;
    const int wh = rc.bottom - rc.top;
    RECT work{};
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
    if (work.right <= work.left || work.bottom <= work.top) {
        work = RECT{0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)};
    }
    const int wx = work.left + (std::max)(0, static_cast<int>((work.right - work.left - ww) / 2));
    const int wy = work.top + (std::max)(0, static_cast<int>((work.bottom - work.top - wh) / 2));
    g_app.hwnd = CreateWindowExW(
        0, wc.lpszClassName,
        L"\x677E\x841D\x8F93\x5165\x6CD5 \x00B7 \x8BBE\x7F6E\x4E0E\x8BCD\x5E93\x7BA1\x7406",
        style, wx, wy, ww, wh,
        nullptr, nullptr, hinst, nullptr);
    if (!g_app.hwnd) return 1;

    BuildControls();
    ShowWindow(g_app.hwnd, show_cmd);
    UpdateWindow(g_app.hwnd);

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        if (!IsDialogMessageW(g_app.hwnd, &msg)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }

    if (g_app.font) DeleteObject(g_app.font);
    if (g_app.font_bold) DeleteObject(g_app.font_bold);
    return 0;
}
