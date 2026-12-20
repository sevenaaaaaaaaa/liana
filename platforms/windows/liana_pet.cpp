// Liana Windows 独立桌面伴打桌宠进程（liana-pet.exe）
//
// 架构：
// - 单实例互斥锁（Local\LianaDesktopPetSingleInstance）
// - 逐像素透明置顶窗口（WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE）
// - GDI+ 抗锯齿矢量渲染（4 款松萝角色 + 呼吸/眨眼/目光追随/打字小爪/情绪反应/玻璃气泡）
// - 接收来自 liana_tsf.dll 的零内容泄露异步伴打 IPC，支持自然语言偏好对话窗与托盘菜单
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <gdiplus.h>
#include <shellapi.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <map>
#include <string>
#include <vector>

#include "config.h"
#include "pet_core.h"

namespace {

using namespace liana;

constexpr wchar_t kPetWindowClass[] = L"LianaPetWindowClass";
constexpr wchar_t kChatWindowClass[] = L"LianaPetChatClass";
constexpr wchar_t kSingleInstanceMutex[] = L"Local\\LianaDesktopPetSingleInstance";

constexpr UINT kWmPetEvent = WM_APP + kPetIpcMessageOffset;
constexpr UINT kWmTrayIcon = WM_APP + 0x50;
constexpr UINT kTrayIconId = 1001;

constexpr UINT_PTR kTimerAnim = 1;
constexpr UINT_PTR kTimerPersist = 2;

constexpr int kCanvasPadX = 86;
constexpr int kCanvasTopBubble = 124;
constexpr int kCanvasBottomPad = 14;

enum MenuId : UINT {
    kMenuChat = 2001,
    kMenuStats = 2002,
    kMenuStyleBase = 2010,   // 4 built-in styles
    kMenuPackBase = 2040,    // 自定义形象包（最多 24 个）
    kMenuQuiet = 2020,
    kMenuFollowMouse = 2021,
    kMenuRoam = 2022,
    kMenuBreakReminder = 2023,
    kMenuScenes = 2024,
    kMenuSceneProps = 2025,
    kMenuEntrance = 2026,
    kMenuFollowWalk = 2027,
    kMenuZoomBase = 2060,    // 50/75/100/125/150
    kMenuZoomIn = 2066,
    kMenuZoomOut = 2067,
    kMenuZoomReset = 2068,
    kMenuToggleLang = 2070,
    kMenuTogglePunct = 2071,
    kMenuStatsToday = 2072,
    kMenuStatsYesterday = 2073,
    kMenuForgetInteraction = 2074,
    kMenuMediaPlay = 2080,
    kMenuMediaPrev = 2081,
    kMenuMediaNext = 2082,
    kMenuMediaVolUp = 2083,
    kMenuMediaVolDown = 2084,
    kMenuMediaMute = 2085,
    kMenuOpenPluginsDir = 2090,
    kMenuReloadPacks = 2091,
    kMenuOpenTools = 2092,
    kMenuOpenLink = 2093,
    kMenuOpenInbox = 2094,
    kMenuSettings = 2030,
    kMenuResetPos = 2031,
    kMenuShowHide = 2032,
    kMenuQuit = 2099,
};

constexpr UINT kPackMenuMax = 16;
constexpr UINT kMenuPackNone = 2056;
constexpr UINT kMenuFramingFull = 2075;
constexpr UINT kMenuFramingBust = 2076;

enum ChatCtrlId : int {
    kChatHistory = 3001,
    kChatInput = 3002,
    kChatSend = 3003,
};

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

double NowSecs() {
    return static_cast<double>(GetTickCount64()) / 1000.0;
}

int64_t CurrentUnixSecs() {
    return static_cast<int64_t>(std::time(nullptr));
}

int g_ui_dpi = 96;

int QueryUiDpi() {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    using GetDpiForSystemFn = UINT(WINAPI*)();
    auto fn = user32 ? reinterpret_cast<GetDpiForSystemFn>(GetProcAddress(user32, "GetDpiForSystem"))
                     : nullptr;
    if (fn) {
        const UINT dpi = fn();
        if (dpi >= 72) return static_cast<int>(dpi);
    }
    HDC dc = GetDC(nullptr);
    const int dpi = dc ? GetDeviceCaps(dc, LOGPIXELSX) : 96;
    if (dc) ReleaseDC(nullptr, dc);
    return dpi >= 72 ? dpi : 96;
}

int Px(int v) { return MulDiv(v, g_ui_dpi, 96); }

struct PetApp {
    HINSTANCE hinst = nullptr;
    HWND hwnd = nullptr;
    HWND chat_hwnd = nullptr;
    HFONT ui_font = nullptr;
    HICON tray_icon = nullptr;
    UINT wm_config_reload = 0;

    LianaConfig cfg;
    PetStatsTracker stats;
    PetEmotionEngine emotion;
    PetKeyObserver observer;
    PetGazeGate gaze_gate;
    PetGazeState gaze;
    PetInteractionEngine interaction;

    // 自定义图片形象包（%APPDATA%\Liana\plugins\<id>\pet.json）
    struct PackInfo {
        std::string id;
        std::string name;
        int size = 0;
        std::string idle_path;
        std::string composing_path;
        std::string commit_path;
    };
    std::vector<PackInfo> packs;
    std::string loaded_pack_id;
    Gdiplus::Image* pack_idle = nullptr;
    Gdiplus::Image* pack_composing = nullptr;
    Gdiplus::Image* pack_commit = nullptr;

    // 场景 / 入场 / 生命节律
    PetSceneKind scene = PetSceneKind::kNone;
    double next_scene_poll = 0.0;
    double next_scene_line_at = 0.0;
    uint32_t scene_line_cursor = 0;
    double entrance_start = -1e9;
    int entrance_kind = 0;
    bool sleeping = false;
    uint32_t life_line_cursor = 0;
    double next_life_check = 0.0;
    double last_activity_secs = 0.0;
    double next_invite_check = 0.0;
    double next_battery_check = 0.0;
    double next_battery_warn = 0.0;
    int next_milestone = 1000;
    int last_level = 0;
    bool greeted = false;

    bool visible = true;
    bool state_dirty = false;
    int current_timer_ms = 33;

    // 窗口几何与拖拽
    int win_x = 0;
    int win_y = 0;
    int win_w = 0;
    int win_h = 0;
    bool dragging = false;
    bool drag_moved = false;
    bool show_quick = false;
    int quick_pressed = -1;
    POINT drag_start_screen{};
    int drag_start_win_x = 0;
    int drag_start_win_y = 0;

    // 鼠标互动（晃晕 / 久盯）
    double hover_start_secs = -1.0;
    int last_hover_x = 0;
    int shake_dir = 0;
    int shake_flips = 0;
    double shake_window_start = 0.0;

    // 动画与冒泡状态
    double start_secs = 0.0;
    double last_typing_secs = -1e9;
    double last_commit_bounce = -1e9;
    double blink_until = 0.0;
    double next_blink_at = 3.2;

    std::string active_trigger;
    double trigger_until = 0.0;

    std::string bubble_text;
    double bubble_until = 0.0;

    std::string emote_text;
    double emote_until = 0.0;

    // 空闲漫步
    double next_roam_at = 25.0;
    bool roaming = false;
    int roam_target_x = 0;

    // 对话记录（仅存于内存，关窗即忘，对齐 macOS 隐私边界）
    std::wstring chat_transcript;
};

PetApp g_pet;

// ---- 工具：尺寸与多屏工作区 ----

int EffectiveBodySize() {
    double z = g_pet.cfg.pet_zoom;
    if (!(z >= 0.05)) z = 1.0;
    if (z > 1.5) z = 1.5;
    const int base = (std::max)(48, (std::min)(200, g_pet.cfg.pet_size));
    return (std::max)(16, (std::min)(360, static_cast<int>(std::lround(base * z))));
}

void RecomputeWindowSize() {
    const int body = EffectiveBodySize();
    g_pet.win_w = (std::max)(300, body + kCanvasPadX * 2);
    g_pet.win_h = body + kCanvasTopBubble + kCanvasBottomPad;
}

RECT GetWorkAreaForPoint(POINT pt) {
    HMONITOR mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (mon && GetMonitorInfoW(mon, &mi)) {
        return mi.rcWork;
    }
    RECT rc{};
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &rc, 0);
    return rc;
}

void ClampPetPositionToWorkArea() {
    POINT center{g_pet.win_x + g_pet.win_w / 2, g_pet.win_y + g_pet.win_h / 2};
    RECT work = GetWorkAreaForPoint(center);
    const int min_x = work.left - kCanvasPadX + 8;
    const int max_x = work.right - g_pet.win_w + kCanvasPadX - 8;
    const int min_y = work.top - kCanvasTopBubble + 16;
    const int max_y = work.bottom - g_pet.win_h + kCanvasBottomPad - 4;
    if (min_x <= max_x) {
        g_pet.win_x = (std::max)(min_x, (std::min)(max_x, g_pet.win_x));
    }
    if (min_y <= max_y) {
        g_pet.win_y = (std::max)(min_y, (std::min)(max_y, g_pet.win_y));
    }
}

void ResetPetToDefaultCorner() {
    POINT pt{0, 0};
    RECT work = GetWorkAreaForPoint(pt);
    g_pet.win_x = work.right - g_pet.win_w + kCanvasPadX - 36;
    g_pet.win_y = work.bottom - g_pet.win_h + kCanvasBottomPad - 12;
    ClampPetPositionToWorkArea();
}

RECT PetBodyLocalRect() {
    const int body = EffectiveBodySize();
    const int left = (g_pet.win_w - body) / 2;
    const int top = kCanvasTopBubble;
    return RECT{left, top, left + body, top + body};
}


// ---- 持久化 ----

void PersistPetState(bool force) {
    if (!force && !g_pet.state_dirty) return;
    g_pet.state_dirty = false;
    g_pet.stats.PruneToRecentDays(7);
    WriteTextFileUtf8(GetPetStatsPathUtf8(), g_pet.stats.SerializeIni());
    WriteTextFileUtf8(GetPetStatePathUtf8(), g_pet.emotion.SerializeIni());
    WriteTextFileUtf8(GetPetStatePathUtf8() + ".social", g_pet.interaction.SerializeIni());
}

void SaveConfigAndBroadcast() {
    SaveConfigToPath(GetConfigFilePathUtf8(), g_pet.cfg);
    NotifyLianaConfigChanged();
}

void AppendWishlistLine(const std::string& line) {
    if (line.empty()) return;
    const std::string path = GetWishlistPathUtf8();
    std::string content;
    ReadTextFileUtf8(path, &content);
    content += line + "\n";
    WriteTextFileUtf8(path, content);
}

// ---- 反应应用 ----

void ApplyReaction(const PetReaction& raw_r) {
    if (!raw_r.valid) return;
    const PetReaction r = PetEmotionEngine::ApplyQuietMode(raw_r, g_pet.cfg.pet_quiet);
    const double now = NowSecs();
    if (!r.trigger.empty()) {
        g_pet.active_trigger = r.trigger;
        g_pet.trigger_until = now + 2.2;
    }
    if (!r.emote.empty()) {
        g_pet.emote_text = r.emote;
        g_pet.emote_until = now + 2.4;
    }
    if (!r.line.empty()) {
        g_pet.bubble_text = r.line;
        g_pet.bubble_until = now + 4.2;
    }
}

void ShowBubble(const std::string& text, const std::string& emote, const std::string& trigger, double secs = 4.2) {
    const double now = NowSecs();
    if (!text.empty()) {
        g_pet.bubble_text = text;
        g_pet.bubble_until = now + secs;
    }
    if (!emote.empty()) {
        g_pet.emote_text = emote;
        g_pet.emote_until = now + 2.6;
    }
    if (!trigger.empty()) {
        g_pet.active_trigger = trigger;
        g_pet.trigger_until = now + 2.2;
    }
}

void RenderPetFrame();

// ---- 形象包 / 场景 / 缩放 / 小工具 ----

std::string ReadJsonString(const std::string& json, const std::string& key, size_t from = 0) {
    const std::string needle = "\"" + key + "\"";
    size_t pos = json.find(needle, from);
    if (pos == std::string::npos) return {};
    pos = json.find(':', pos + needle.size());
    if (pos == std::string::npos) return {};
    ++pos;
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t' || json[pos] == '\r' || json[pos] == '\n')) ++pos;
    if (pos >= json.size() || json[pos] != '"') return {};
    ++pos;
    std::string out;
    while (pos < json.size() && json[pos] != '"') {
        if (json[pos] == '\\' && pos + 1 < json.size()) {
            const char n = json[pos + 1];
            if (n == 'n') out.push_back('\n');
            else if (n == 't') out.push_back('\t');
            else if (n == '"' || n == '\\' || n == '/') out.push_back(n);
            else out.push_back(n);
            pos += 2;
        } else {
            out.push_back(json[pos++]);
        }
    }
    return out;
}

int ReadJsonInt(const std::string& json, const std::string& key, int fallback, size_t from = 0) {
    const std::string needle = "\"" + key + "\"";
    size_t pos = json.find(needle, from);
    if (pos == std::string::npos) return fallback;
    pos = json.find(':', pos + needle.size());
    if (pos == std::string::npos) return fallback;
    int v = fallback;
    if (std::sscanf(json.c_str() + pos + 1, "%d", &v) != 1) return fallback;
    return v;
}

std::string JoinPathUtf8(const std::string& dir, const std::string& name) {
    if (dir.empty()) return name;
    if (name.empty()) return dir;
    if (name.size() > 1 && (name[1] == ':')) return name;
    if (name[0] == '\\' || name[0] == '/') return name;
    const char back = dir.back();
    if (back == '\\' || back == '/') return dir + name;
    return dir + "\\" + name;
}

void ScanPetPacks() {
    g_pet.packs.clear();
    const std::string root = GetPetPluginsDirUtf8();
    const std::wstring wroot = Utf8ToW(root);
    WIN32_FIND_DATAW fd{};
    HANDLE h = FindFirstFileW((wroot + L"\\*").c_str(), &fd);
    if (h == INVALID_HANDLE_VALUE) return;
    do {
        if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
        if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
        const std::string id = WToUtf8(fd.cFileName);
        const std::string pdir = JoinPathUtf8(root, id);
        std::string raw;
        if (!ReadTextFileUtf8(JoinPathUtf8(pdir, "pet.json"), &raw)) continue;
        PetApp::PackInfo info;
        info.id = id;
        info.name = ReadJsonString(raw, "name");
        if (info.name.empty()) info.name = id;
        const int size = ReadJsonInt(raw, "size", 0);
        if (size >= 48 && size <= 256) info.size = size;
        const size_t states_pos = raw.find("\"states\"");
        const size_t o = (states_pos == std::string::npos) ? 0 : states_pos;
        const std::string idle = ReadJsonString(raw, "idle", o);
        if (idle.empty()) continue;
        info.idle_path = JoinPathUtf8(pdir, idle);
        const std::string comp = ReadJsonString(raw, "composing", o);
        const std::string commit = ReadJsonString(raw, "commit", o);
        info.composing_path = JoinPathUtf8(pdir, comp.empty() ? idle : comp);
        info.commit_path = JoinPathUtf8(pdir, commit.empty() ? idle : commit);
        g_pet.packs.push_back(info);
    } while (FindNextFileW(h, &fd));
    FindClose(h);
    std::sort(g_pet.packs.begin(), g_pet.packs.end(),
              [](const PetApp::PackInfo& a, const PetApp::PackInfo& b) { return a.name < b.name; });
}

Gdiplus::Image* LoadGdiImage(const std::string& path) {
    if (path.empty()) return nullptr;
    Gdiplus::Image* img = new Gdiplus::Image(Utf8ToW(path).c_str());
    if (!img || img->GetLastStatus() != Gdiplus::Ok) {
        delete img;
        return nullptr;
    }
    return img;
}

void ClearPackImages() {
    delete g_pet.pack_idle;
    delete g_pet.pack_composing;
    delete g_pet.pack_commit;
    g_pet.pack_idle = g_pet.pack_composing = g_pet.pack_commit = nullptr;
    g_pet.loaded_pack_id.clear();
}

void EnsurePackLoaded() {
    const std::string want = g_pet.cfg.pet_pack;
    if (want == g_pet.loaded_pack_id) return;
    ClearPackImages();
    if (want.empty()) return;
    for (const auto& pack : g_pet.packs) {
        if (pack.id != want) continue;
        g_pet.pack_idle = LoadGdiImage(pack.idle_path);
        g_pet.pack_composing = LoadGdiImage(pack.composing_path);
        g_pet.pack_commit = LoadGdiImage(pack.commit_path);
        if (!g_pet.pack_idle) ClearPackImages();
        else g_pet.loaded_pack_id = want;
        return;
    }
}

std::string ForegroundAppName() {
    HWND fg = GetForegroundWindow();
    if (!fg) return {};
    DWORD pid = 0;
    GetWindowThreadProcessId(fg, &pid);
    if (pid == 0 || pid == GetCurrentProcessId()) return {};
    HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!proc) return {};
    wchar_t buf[1024]{};
    DWORD size = 1024;
    std::string out;
    if (QueryFullProcessImageNameW(proc, 0, buf, &size)) {
        out = WToUtf8(std::wstring(buf, size));
    }
    CloseHandle(proc);
    return out;
}

void ApplyZoom(double zoom) {
    if (!(zoom >= 0.05)) zoom = 0.05;
    if (zoom > 1.5) zoom = 1.5;
    if (std::fabs(zoom - g_pet.cfg.pet_zoom) < 0.0005) return;
    const RECT old_body = PetBodyLocalRect();
    const int anchor_x = g_pet.win_x + (old_body.left + old_body.right) / 2;
    const int anchor_y = g_pet.win_y + old_body.bottom;
    g_pet.cfg.pet_zoom = zoom;
    RecomputeWindowSize();
    const RECT new_body = PetBodyLocalRect();
    g_pet.win_x = anchor_x - (new_body.left + new_body.right) / 2;
    g_pet.win_y = anchor_y - new_body.bottom;
    ClampPetPositionToWorkArea();
    if (g_pet.hwnd) {
        SetWindowPos(g_pet.hwnd, HWND_TOPMOST, g_pet.win_x, g_pet.win_y,
                     g_pet.win_w, g_pet.win_h, SWP_NOACTIVATE);
    }
    SaveConfigAndBroadcast();
    ShowBubble("大小调到 " + std::to_string(static_cast<int>(std::lround(zoom * 100.0))) + "% 啦",
               "", "chat", 1.8);
    RenderPetFrame();
}

void ReloadPetConfigFromDisk() {
    g_pet.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());
    if (!g_pet.cfg.pet_enabled) {
        PersistPetState(true);
        if (g_pet.hwnd) DestroyWindow(g_pet.hwnd);
        return;
    }
    RecomputeWindowSize();
    const RECT body = PetBodyLocalRect();
    const int anchor_x = g_pet.win_x + (body.left + body.right) / 2;
    const int anchor_y = g_pet.win_y + body.bottom;
    const RECT new_body = PetBodyLocalRect();
    g_pet.win_x = anchor_x - (new_body.left + new_body.right) / 2;
    g_pet.win_y = anchor_y - new_body.bottom;
    ClampPetPositionToWorkArea();
    if (g_pet.hwnd) {
        SetWindowPos(g_pet.hwnd, HWND_TOPMOST, g_pet.win_x, g_pet.win_y,
                     g_pet.win_w, g_pet.win_h, SWP_NOACTIVATE);
    }
    if (!g_pet.cfg.pet_scenes) g_pet.scene = PetSceneKind::kNone;
    EnsurePackLoaded();
    RenderPetFrame();
}

void SelectPetPack(const std::string& id) {
    g_pet.cfg.pet_pack = id;
    if (!id.empty()) {
        for (const auto& pack : g_pet.packs) {
            if (pack.id == id && pack.size > 0) {
                g_pet.cfg.pet_size = pack.size;
                break;
            }
        }
    }
    RecomputeWindowSize();
    ClampPetPositionToWorkArea();
    if (g_pet.hwnd) {
        SetWindowPos(g_pet.hwnd, HWND_TOPMOST, g_pet.win_x, g_pet.win_y,
                     g_pet.win_w, g_pet.win_h, SWP_NOACTIVATE);
    }
    EnsurePackLoaded();
    SaveConfigAndBroadcast();
    if (id.empty()) ShowBubble("换回内置形象啦～", "✨", "love", 2.8);
    else {
        std::string name = id;
        for (const auto& pack : g_pet.packs) {
            if (pack.id == id) { name = pack.name; break; }
        }
        ShowBubble("换上「" + name + "」啦！", "✨", "love", 2.8);
    }
    RenderPetFrame();
}

std::string FormatStatsCard(bool yesterday) {
    const int64_t unix_now = CurrentUnixSecs() - (yesterday ? 86400 : 0);
    const std::string key = FormatDayKeyUtc(unix_now);
    const PetDayStats d = g_pet.stats.Today(key);
    const double speed = d.active_secs > 1.0 ? (static_cast<double>(d.chars) / d.active_secs) * 60.0 : 0.0;
    int accuracy = 100;
    if (d.keys > 0) {
        accuracy = 100 - (d.deletes * 100) / (std::max)(1, d.keys);
        accuracy = (std::max)(0, (std::min)(100, accuracy));
    }
    char buf[512]{};
    std::snprintf(buf, sizeof(buf),
                  "%s输入 %d 字 · 节省 %d 键\n速度 %.0f 字/分 · 准确 %d%%\n删字 %d · 回车 %d\n亲密度 Lv.%d %s %.0f%%",
                  yesterday ? "昨日" : "今日", d.chars, d.saved, speed, accuracy,
                  d.deletes, d.enters, g_pet.emotion.Level(),
                  g_pet.emotion.LevelLabel().c_str(), g_pet.emotion.Affection());
    return buf;
}

void ShowStatsCard(bool yesterday) {
    ShowBubble(FormatStatsCard(yesterday), "📊", "stats", 8.0);
}

void ToggleLanguageQuick() {
    if (g_pet.cfg.mode == "en") {
        g_pet.cfg.mode = g_pet.cfg.last_chinese_mode.empty() ? "pinyin" : g_pet.cfg.last_chinese_mode;
    } else {
        g_pet.cfg.last_chinese_mode = g_pet.cfg.mode;
        g_pet.cfg.mode = "en";
    }
    SaveConfigAndBroadcast();
    ShowBubble(g_pet.cfg.mode == "en" ? "English mode" : "切回中文输入啦", "", "chat", 1.8);
    RenderPetFrame();
}

void TogglePunctuationQuick() {
    g_pet.cfg.full_width_punctuation = !g_pet.cfg.full_width_punctuation;
    SaveConfigAndBroadcast();
    ShowBubble(g_pet.cfg.full_width_punctuation ? "切换为全角标点" : "切换为半角标点", "", "chat", 1.8);
    RenderPetFrame();
}

void SendMediaKey(WORD vk) {
    INPUT in[2]{};
    in[0].type = INPUT_KEYBOARD;
    in[0].ki.wVk = vk;
    in[1] = in[0];
    in[1].ki.dwFlags = KEYEVENTF_KEYUP;
    SendInput(2, in, sizeof(INPUT));
}

void OpenPathWithShell(const std::string& path) {
    if (path.empty()) return;
    ShellExecuteW(nullptr, L"open", Utf8ToW(path).c_str(), nullptr, nullptr, SW_SHOWNORMAL);
}

void LaunchSiblingExe(const char* name) {
    const std::string exe = JoinPathUtf8(GetModuleDirUtf8(g_pet.hinst), name);
    OpenPathWithShell(exe);
}

void PlayEntrance() {
    if (!g_pet.cfg.pet_entrance) return;
    g_pet.entrance_start = NowSecs();
    g_pet.entrance_kind = static_cast<int>(static_cast<uint64_t>(g_pet.entrance_start * 1000.0) % 4);
}

void MaybeGreetByTime() {
    if (g_pet.greeted) return;
    g_pet.greeted = true;
    time_t tt = std::time(nullptr);
    struct tm lt{};
    localtime_s(&lt, &tt);
    const int hour = lt.tm_hour;
    PetReaction r;
    r.valid = true;
    r.trigger = "greet";
    r.proactive = true;
    if (hour >= 5 && hour < 11) {
        r.line = "早上好！今天也要元气满满～";
        r.emote = "🌅";
    } else if (hour >= 11 && hour < 18) {
        r.line = "下午好～累了就歇一会儿";
        r.emote = "☀️";
    } else if (hour >= 18 && hour < 23) {
        r.line = "晚上好，今天辛苦啦";
        r.emote = "🌙";
    } else {
        r.line = "夜深了，早点休息哦";
        r.emote = "🌙";
    }
    ApplyReaction(r);
}

void CheckBattery(double now) {
    if (now < g_pet.next_battery_check) return;
    g_pet.next_battery_check = now + 60.0;
    SYSTEM_POWER_STATUS sp{};
    if (!GetSystemPowerStatus(&sp)) return;
    if (sp.BatteryFlag == 255 || (sp.BatteryFlag & 128)) return;  // 无电池 / 未知
    if (sp.BatteryLifePercent > 100) return;
    const bool charging = (sp.ACLineStatus == 1) || ((sp.BatteryFlag & 8) != 0);
    if (!charging && sp.BatteryLifePercent < 15 && now >= g_pet.next_battery_warn) {
        g_pet.next_battery_warn = now + 1800.0;
        char buf[128]{};
        std::snprintf(buf, sizeof(buf), "电量只剩 %d%% 了，记得充电哦", static_cast<int>(sp.BatteryLifePercent));
        PetReaction r;
        r.valid = true;
        r.trigger = "battery";
        r.emote = "🔋";
        r.line = buf;
        r.proactive = true;
        ApplyReaction(r);
    }
}

void ApplyTapReaction(const PetTapReaction& tr) {
    if (!tr.valid) return;
    const double now = NowSecs();
    g_pet.last_activity_secs = now;
    g_pet.emotion.Reward(tr.affection);
    if (tr.affection != 0.0) g_pet.state_dirty = true;
    PetReaction r;
    r.valid = true;
    r.trigger = tr.trigger;
    r.emote = tr.emote;
    r.line = tr.line;
    r.proactive = false;
    ApplyReaction(r);
}

void LifeTick(double now) {
    if (now < g_pet.next_life_check) return;
    g_pet.next_life_check = now + 1.0;

    if (g_pet.cfg.pet_scenes) {
        if (now >= g_pet.next_scene_poll) {
            g_pet.next_scene_poll = now + 1.2;
            const PetSceneKind ns = SceneForApp(ForegroundAppName());
            if (ns != g_pet.scene) {
                g_pet.scene = ns;
                if (ns != PetSceneKind::kNone && now >= g_pet.next_scene_line_at) {
                    g_pet.next_scene_line_at = now + 1800.0;
                    const std::string line = SceneLine(ns, g_pet.scene_line_cursor);
                    if (!line.empty()) {
                        PetReaction r;
                        r.valid = true;
                        r.trigger = "scene";
                        r.emote = SceneEmote(ns);
                        r.line = line;
                        r.proactive = true;
                        ApplyReaction(r);
                    }
                }
            }
        }
    } else {
        g_pet.scene = PetSceneKind::kNone;
    }

    const bool scene_awake = g_pet.cfg.pet_scenes && SceneKeepsAwake(g_pet.scene);
    const double last_touch = (std::max)(g_pet.last_activity_secs, g_pet.last_typing_secs);
    g_pet.sleeping = !scene_awake && (now - last_touch) > 90.0;

    const bool typing_recently = (now - g_pet.last_typing_secs) < 120.0;
    time_t tt = std::time(nullptr);
    struct tm lt{};
    localtime_s(&lt, &tt);
    const std::string night_key = FormatDayKeyUtc(CurrentUnixSecs() - 6 * 3600);
    ApplyReaction(g_pet.emotion.OnTick(typing_recently, lt.tm_hour, night_key, now));

    PetTapReaction missed;
    if (g_pet.interaction.HighFiveMissed(now, &missed)) ApplyTapReaction(missed);

    if (now >= g_pet.next_invite_check) {
        g_pet.next_invite_check = now + 60.0;
        if (!typing_recently && !g_pet.sleeping && now >= g_pet.bubble_until &&
            (now - last_touch) > 120.0) {
            PetTapReaction invite;
            if (g_pet.interaction.Invite(now, &invite)) ApplyTapReaction(invite);
        }
    }

    CheckBattery(now);
}

PetTapRegion ResolveTapRegion(POINT pt) {
    const RECT body = PetBodyLocalRect();
    const double bw = static_cast<double>(body.right - body.left);
    const double bh = static_cast<double>(body.bottom - body.top);
    if (bw <= 0.0 || bh <= 0.0) return PetTapRegion::kMiss;
    const double rx = (pt.x - body.left) / bw;
    const double ry = (pt.y - body.top) / bh;
    if (rx < 0.0 || rx > 1.0 || ry < 0.0 || ry > 1.0) return PetTapRegion::kMiss;
    if (ry < 0.34) {
        if (ry > 0.10 && rx > 0.28 && rx < 0.72) return PetTapRegion::kFace;
        return PetTapRegion::kHead;
    }
    if (ry > 0.86) return PetTapRegion::kFeet;
    if (ry > 0.42 && ry < 0.80 && ((rx > 0.74 && rx < 0.99) || (rx > 0.01 && rx < 0.26))) {
        return PetTapRegion::kHand;
    }
    return PetTapRegion::kBody;
}

RECT QuickButtonRect(int index) {
    const RECT body = PetBodyLocalRect();
    const int size = 28;
    const int step = 32;
    const int row_w = step * 2 + size;  // 92
    int x0 = body.right - row_w;
    x0 = (std::max)(4, (std::min)(g_pet.win_w - row_w - 4, x0));
    const int y0 = (std::max)(4, static_cast<int>(body.top) - 38);
    const int x = x0 + index * step;
    return RECT{x, y0, x + size, y0 + size};
}

int HitTestQuickButton(POINT pt) {
    for (int i = 0; i < 3; ++i) {
        const RECT r = QuickButtonRect(i);
        if (PtInRect(&r, pt)) return i;
    }
    return -1;
}

// ---- GDI+ 抗锯齿矢量桌宠渲染 ----

void AddRoundedRectPath(Gdiplus::GraphicsPath& path, float x, float y, float w, float h, float r) {
    const float d = r * 2.0f;
    path.AddArc(x, y, d, d, 180.0f, 90.0f);
    path.AddArc(x + w - d, y, d, d, 270.0f, 90.0f);
    path.AddArc(x + w - d, y + h - d, d, d, 0.0f, 90.0f);
    path.AddArc(x, y + h - d, d, d, 90.0f, 90.0f);
    path.CloseFigure();
}

void RenderPetFrame() {
    if (!g_pet.hwnd || !g_pet.visible) return;
    const int w = g_pet.win_w;
    const int h = g_pet.win_h;
    if (w <= 0 || h <= 0) return;

    HDC screen_dc = GetDC(nullptr);
    HDC mem_dc = CreateCompatibleDC(screen_dc);

    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h;  // top-down
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    void* bits = nullptr;
    HBITMAP dib = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!dib || !bits) {
        if (dib) DeleteObject(dib);
        DeleteDC(mem_dc);
        ReleaseDC(nullptr, screen_dc);
        return;
    }
    HGDIOBJ old_bmp = SelectObject(mem_dc, dib);

    {
        Gdiplus::Graphics g(mem_dc);
        g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
        g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAliasGridFit);
        g.Clear(Gdiplus::Color(0, 0, 0, 0));

        const double now = NowSecs();
        const double t = now - g_pet.start_secs;
        const PetStyleSpec& style = FindPetStyle(g_pet.cfg.pet_style);
        const float body_size = static_cast<float>(EffectiveBodySize());
        const bool bust = (g_pet.cfg.pet_framing == "bust");
        const RECT body_local = PetBodyLocalRect();

        // 呼吸、上屏弹跳、情绪抖动
        float bounce_y = static_cast<float>(std::sin(t * 2.6)) * 2.8f;
        float scale_x = 1.0f + static_cast<float>(std::sin(t * 2.6)) * 0.02f;
        float scale_y = 1.0f - static_cast<float>(std::sin(t * 2.6)) * 0.02f;
        float shake_x = 0.0f;

        // 入场动画（下落 / 升起 / 走入 / 弹出）
        float entrance_dx = 0.0f;
        float entrance_dy = 0.0f;
        float entrance_scale = 1.0f;
        if (g_pet.cfg.pet_entrance) {
            const double ep = (now - g_pet.entrance_start) / 0.82;
            if (ep >= 0.0 && ep < 1.0) {
                const float p = static_cast<float>(ep);
                const float ease = 1.0f - (1.0f - p) * (1.0f - p) * (1.0f - p);
                switch (g_pet.entrance_kind) {
                    case 0:  // drop
                        entrance_dy = -(1.0f - ease) * static_cast<float>(body_size) * 1.1f;
                        entrance_dy -= std::sin(p * 3.1415926f) * 8.0f * (1.0f - p);
                        break;
                    case 1:  // rise
                        entrance_dy = (1.0f - ease) * static_cast<float>(body_size) * 0.8f;
                        break;
                    case 2:  // walk in
                        entrance_dx = -(1.0f - ease) * static_cast<float>(w) * 0.45f;
                        bounce_y += std::fabs(std::sin(p * 18.0f)) * 5.0f * (1.0f - p);
                        break;
                    default:  // pop
                        entrance_scale = 0.35f + 0.65f * (1.0f + 2.2f * std::pow(p - 1.0f, 3.0f) + 1.2f * std::pow(p - 1.0f, 2.0f));
                        break;
                }
            }
        }
        const bool sleeping_now = g_pet.sleeping && !(now < g_pet.trigger_until);

        if ((now - g_pet.last_commit_bounce) < 0.28) {
            const float p = static_cast<float>((now - g_pet.last_commit_bounce) / 0.28);
            bounce_y -= std::sin(p * 3.1415926f) * 9.0f;
            scale_y += std::sin(p * 3.1415926f) * 0.07f;
            scale_x -= std::sin(p * 3.1415926f) * 0.04f;
        }
        const bool trig_active = now < g_pet.trigger_until;
        const std::string& trig = trig_active ? g_pet.active_trigger : std::string();
        if (trig == "angry" || trig == "noisy" || trig == "dizzy") {
            shake_x = static_cast<float>(std::sin(t * 36.0)) * 3.5f;
        } else if (trig == "love" || trig == "eureka" || trig == "welcome") {
            bounce_y -= std::fabs(static_cast<float>(std::sin(t * 10.0))) * 6.0f;
        }

        const float frame_bottom_y = static_cast<float>(kCanvasTopBubble) +
                                     (bust ? body_size * 0.72f : body_size) - 6.0f;
        const float cx = static_cast<float>(w) * 0.5f + shake_x + entrance_dx;
        const float bottom_y = frame_bottom_y + entrance_dy;
        const float draw_size = body_size * (bust ? 1.32f : 1.0f) * entrance_scale;
        const float bw = draw_size * 0.78f * scale_x;
        const float bh = draw_size * 0.72f * scale_y;
        const float bx = cx - bw * 0.5f;
        const float by = bottom_y - bh + bounce_y;

        const bool has_pack = (g_pet.pack_idle != nullptr &&
                               g_pet.loaded_pack_id == g_pet.cfg.pet_pack);
        auto char_state = g.Save();
        if (bust || has_pack) {
            const float clip_h = (bust ? body_size * 0.72f : body_size) + 14.0f;
            g.SetClip(Gdiplus::RectF(static_cast<float>(body_local.left) - 30.0f,
                                     static_cast<float>(body_local.top) - 34.0f,
                                     static_cast<float>(body_local.right - body_local.left) + 60.0f,
                                     clip_h + 34.0f));
        }

        // 地面柔和投影
        {
            Gdiplus::SolidBrush shadow(Gdiplus::Color(48, 18, 24, 20));
            const float sw = bw * 0.76f;
            g.FillEllipse(&shadow, cx - sw * 0.5f, bottom_y - 6.0f, sw, 11.0f);
        }

        if (has_pack) {
            Gdiplus::Image* img = g_pet.pack_idle;
            if ((now - g_pet.last_commit_bounce) < 0.32 && g_pet.pack_commit) img = g_pet.pack_commit;
            else if ((now - g_pet.last_typing_secs) < 0.6 && g_pet.pack_composing) img = g_pet.pack_composing;
            const float iw = static_cast<float>(img->GetWidth());
            const float ih = static_cast<float>(img->GetHeight());
            const float box_w = static_cast<float>(body_local.right - body_local.left);
            const float box_h = frame_bottom_y - static_cast<float>(kCanvasTopBubble);
            if (iw > 0.0f && ih > 0.0f) {
                const float fit = (std::min)(box_w / iw, box_h / ih);
                const float dw = iw * fit;
                const float dh = ih * fit;
                const float dx = cx - dw * 0.5f;
                const float dy = frame_bottom_y + entrance_dy - dh + bounce_y;
                g.DrawImage(img, dx, dy, dw, dh);
            }
        } else {
        const Gdiplus::Color c_body(style.body_argb);
        const Gdiplus::Color c_shade(style.shade_argb);
        const Gdiplus::Color c_accent(style.accent_argb);
        const Gdiplus::Color c_cheek(style.cheek_argb);
        const Gdiplus::Color c_eye(style.eye_argb);

        // 角色专属头饰 / 耳朵
        if (style.id == "moss") {
            // 松萝双嫩芽
            Gdiplus::Pen stem(c_shade, 3.0f);
            stem.SetStartCap(Gdiplus::LineCapRound);
            stem.SetEndCap(Gdiplus::LineCapRound);
            const float sway = static_cast<float>(std::sin(t * 3.4)) * 3.0f;
            g.DrawLine(&stem, cx, by + 4.0f, cx - 8.0f + sway, by - 14.0f);
            g.DrawLine(&stem, cx, by + 4.0f, cx + 10.0f + sway, by - 12.0f);
            Gdiplus::SolidBrush leaf(c_accent);
            Gdiplus::SolidBrush leaf_dark(c_body);
            g.FillEllipse(&leaf, cx - 22.0f + sway, by - 22.0f, 18.0f, 11.0f);
            g.FillEllipse(&leaf_dark, cx + 5.0f + sway, by - 20.0f, 17.0f, 10.0f);
        } else if (style.id == "sakura") {
            // 樱花团子双圆耳 + 花瓣徽章
            Gdiplus::SolidBrush ear(c_body);
            Gdiplus::SolidBrush inner(c_accent);
            g.FillEllipse(&ear, bx + bw * 0.08f, by - 11.0f, bw * 0.26f, bw * 0.26f);
            g.FillEllipse(&ear, bx + bw * 0.66f, by - 11.0f, bw * 0.26f, bw * 0.26f);
            g.FillEllipse(&inner, bx + bw * 0.14f, by - 6.0f, bw * 0.14f, bw * 0.14f);
            g.FillEllipse(&inner, bx + bw * 0.72f, by - 6.0f, bw * 0.14f, bw * 0.14f);
        } else if (style.id == "amber" || style.id == "obsidian") {
            // 柴柴 / 猫猫尖耳
            Gdiplus::PointF left_ear[3] = {
                {bx + bw * 0.12f, by + bh * 0.24f},
                {bx + bw * 0.16f, by - bh * 0.22f},
                {bx + bw * 0.40f, by + bh * 0.08f},
            };
            Gdiplus::PointF right_ear[3] = {
                {bx + bw * 0.88f, by + bh * 0.24f},
                {bx + bw * 0.84f, by - bh * 0.22f},
                {bx + bw * 0.60f, by + bh * 0.08f},
            };
            Gdiplus::SolidBrush ear(c_body);
            g.FillPolygon(&ear, left_ear, 3);
            g.FillPolygon(&ear, right_ear, 3);
            Gdiplus::PointF li[3] = {
                {bx + bw * 0.17f, by + bh * 0.18f},
                {bx + bw * 0.19f, by - bh * 0.11f},
                {bx + bw * 0.34f, by + bh * 0.08f},
            };
            Gdiplus::PointF ri[3] = {
                {bx + bw * 0.83f, by + bh * 0.18f},
                {bx + bw * 0.81f, by - bh * 0.11f},
                {bx + bw * 0.66f, by + bh * 0.08f},
            };
            Gdiplus::SolidBrush ear_in(c_accent);
            g.FillPolygon(&ear_in, li, 3);
            g.FillPolygon(&ear_in, ri, 3);
        }

        // 圆润身体（径向渐变 + 高光描边）
        {
            Gdiplus::GraphicsPath body_path;
            AddRoundedRectPath(body_path, bx, by, bw, bh, bw * 0.42f);
            Gdiplus::LinearGradientBrush grad(
                Gdiplus::PointF(cx, by),
                Gdiplus::PointF(cx, by + bh),
                c_body, c_shade);
            g.FillPath(&grad, &body_path);

            Gdiplus::Pen outline(Gdiplus::Color(70, 255, 255, 255), 1.6f);
            g.DrawPath(&outline, &body_path);

            // 顶部柔光
            Gdiplus::SolidBrush gloss(Gdiplus::Color(48, 255, 255, 255));
            g.FillEllipse(&gloss, bx + bw * 0.18f, by + bh * 0.08f, bw * 0.54f, bh * 0.24f);
        }

        // 柴柴奶油肚兜/腮帮
        if (style.id == "amber") {
            Gdiplus::SolidBrush cream(c_accent);
            g.FillEllipse(&cream, cx - bw * 0.32f, by + bh * 0.46f, bw * 0.64f, bh * 0.44f);
        }

        // 腮红（害羞 / 心动时加重）
        {
            const BYTE cheek_alpha = (trig == "shy" || trig == "love") ? 185 : 110;
            Gdiplus::SolidBrush cheek(Gdiplus::Color(cheek_alpha, c_cheek.GetR(), c_cheek.GetG(), c_cheek.GetB()));
            const float cy_cheek = by + bh * 0.56f;
            g.FillEllipse(&cheek, cx - bw * 0.34f, cy_cheek, bw * 0.17f, bh * 0.11f);
            g.FillEllipse(&cheek, cx + bw * 0.17f, cy_cheek, bw * 0.17f, bh * 0.11f);
        }

        // 眼睛（支持眨眼 / 目光追随 / 晕 / 生气 / 心动）
        const float eye_y = by + bh * 0.42f;
        const float eye_dx = bw * 0.19f;
        const float eye_r = (std::max)(4.5f, bw * 0.078f);
        const float look_x = static_cast<float>(g_pet.gaze.eye_x) * (eye_r * 0.55f);
        const float look_y = static_cast<float>(g_pet.gaze.eye_y) * (eye_r * 0.45f);
        const bool blinking = now < g_pet.blink_until;

        if (blinking || sleeping_now || trig == "love" || trig == "chat_happy") {
            Gdiplus::Pen arc_pen(c_eye, 2.4f);
            arc_pen.SetStartCap(Gdiplus::LineCapRound);
            arc_pen.SetEndCap(Gdiplus::LineCapRound);
            g.DrawArc(&arc_pen, cx - eye_dx - eye_r, eye_y - eye_r * 0.4f, eye_r * 2.0f, eye_r * 1.4f, 195.0f, 150.0f);
            g.DrawArc(&arc_pen, cx + eye_dx - eye_r, eye_y - eye_r * 0.4f, eye_r * 2.0f, eye_r * 1.4f, 195.0f, 150.0f);
        } else if (trig == "dizzy") {
            Gdiplus::Pen xp(c_eye, 2.2f);
            for (float side : {-1.0f, 1.0f}) {
                const float ex = cx + side * eye_dx;
                g.DrawLine(&xp, ex - eye_r * 0.7f, eye_y - eye_r * 0.7f, ex + eye_r * 0.7f, eye_y + eye_r * 0.7f);
                g.DrawLine(&xp, ex + eye_r * 0.7f, eye_y - eye_r * 0.7f, ex - eye_r * 0.7f, eye_y + eye_r * 0.7f);
            }
        } else {
            Gdiplus::SolidBrush eye_b(c_eye);
            Gdiplus::SolidBrush sparkle(Gdiplus::Color(240, 255, 255, 255));
            for (float side : {-1.0f, 1.0f}) {
                const float ex = cx + side * eye_dx + look_x;
                const float ey = eye_y + look_y;
                g.FillEllipse(&eye_b, ex - eye_r, ey - eye_r, eye_r * 2.0f, eye_r * 2.0f);
                g.FillEllipse(&sparkle, ex - eye_r * 0.45f, ey - eye_r * 0.55f, eye_r * 0.65f, eye_r * 0.65f);
            }
            if (trig == "angry") {
                Gdiplus::Pen brow(c_eye, 2.3f);
                g.DrawLine(&brow, cx - eye_dx - eye_r, eye_y - eye_r * 1.5f, cx - eye_dx + eye_r * 0.8f, eye_y - eye_r * 0.8f);
                g.DrawLine(&brow, cx + eye_dx + eye_r, eye_y - eye_r * 1.5f, cx + eye_dx - eye_r * 0.8f, eye_y - eye_r * 0.8f);
            }
        }

        // 嘴巴
        {
            Gdiplus::Pen mouth(c_eye, 2.0f);
            mouth.SetStartCap(Gdiplus::LineCapRound);
            mouth.SetEndCap(Gdiplus::LineCapRound);
            const float my = by + bh * 0.56f;
            if (trig == "angry" || trig == "confused") {
                g.DrawArc(&mouth, cx - 6.0f, my + 2.0f, 12.0f, 8.0f, 200.0f, 140.0f);
            } else if (trig == "oops" || trig == "dizzy") {
                g.DrawEllipse(&mouth, cx - 3.5f, my, 7.0f, 7.0f);
            } else {
                g.DrawArc(&mouth, cx - 7.5f, my - 3.0f, 15.0f, 10.0f, 20.0f, 140.0f);
            }
        }

        // 打字伴打小爪（敲键时交替拍打）
        if ((now - g_pet.last_typing_secs) < 0.45) {
            const float paw_l = static_cast<float>(std::sin(t * 28.0)) * 4.0f;
            const float paw_r = -paw_l;
            Gdiplus::SolidBrush paw(c_accent);
            Gdiplus::Pen paw_line(c_shade, 1.4f);
            g.FillEllipse(&paw, cx - bw * 0.34f, by + bh * 0.72f + paw_l, 15.0f, 11.0f);
            g.DrawEllipse(&paw_line, cx - bw * 0.34f, by + bh * 0.72f + paw_l, 15.0f, 11.0f);
            g.FillEllipse(&paw, cx + bw * 0.34f - 15.0f, by + bh * 0.72f + paw_r, 15.0f, 11.0f);
            g.DrawEllipse(&paw_line, cx + bw * 0.34f - 15.0f, by + bh * 0.72f + paw_r, 15.0f, 11.0f);
        }

        }  // end builtin character

        // 心形 / 星星粒子（亲密互动与上屏时）
        if (trig == "love" || trig == "chat_happy" || trig == "eureka" ||
            (now - g_pet.last_commit_bounce) < 0.5) {
            for (int i = 0; i < 4; ++i) {
                const float phase = static_cast<float>(std::fmod(t * 1.7 + i * 0.37, 1.0));
                const float px = cx + (i % 2 == 0 ? -1.0f : 1.0f) * bw * (0.32f + 0.12f * i);
                const float py = by + bh * 0.25f - phase * bh * 0.55f;
                const BYTE alpha = static_cast<BYTE>((1.0f - phase) * 220.0f);
                Gdiplus::Font pf(L"Segoe UI Emoji", 11.0f + static_cast<float>(i % 2), Gdiplus::FontStyleRegular, Gdiplus::UnitPoint);
                Gdiplus::SolidBrush pb(Gdiplus::Color(alpha, 255, 120, 150));
                const wchar_t* glyph = (i % 2 == 0) ? L"\x2665" : L"\x2726";
                g.DrawString(glyph, -1, &pf, Gdiplus::PointF(px, py), &pb);
            }
        }

        g.Restore(char_state);

        // 场景道具（默认关闭；开启后按当前前台应用摆放小道具）
        if (g_pet.cfg.pet_scenes && g_pet.cfg.pet_scene_props && g_pet.scene != PetSceneKind::kNone) {
            const char* prop = "";
            const char* prop2 = "";
            switch (g_pet.scene) {
                case PetSceneKind::kGame: prop = "🎮"; prop2 = "🕹️"; break;
                case PetSceneKind::kCoding: prop = "💻"; prop2 = "⌨️"; break;
                case PetSceneKind::kOffice: prop = "☕"; prop2 = "📎"; break;
                case PetSceneKind::kMusic: prop = "🎧"; prop2 = "🎵"; break;
                case PetSceneKind::kVideo: prop = "🍿"; prop2 = "📺"; break;
                case PetSceneKind::kChat: prop = "💬"; prop2 = "📱"; break;
                case PetSceneKind::kDesign: prop = "🎨"; prop2 = "🖌️"; break;
                case PetSceneKind::kMeeting: prop = "🎤"; prop2 = "📋"; break;
                case PetSceneKind::kReading: prop = "📖"; prop2 = "💡"; break;
                case PetSceneKind::kBrowse: prop = "🌐"; prop2 = "🖱️"; break;
                default: break;
            }
            Gdiplus::Font prop_font(L"Segoe UI Emoji", 16.0f, Gdiplus::FontStyleRegular, Gdiplus::UnitPoint);
            Gdiplus::SolidBrush prop_brush(Gdiplus::Color(235, 255, 255, 255));
            const std::wstring wp1 = Utf8ToW(prop);
            const std::wstring wp2 = Utf8ToW(prop2);
            if (!wp1.empty()) {
                g.DrawString(wp1.c_str(), -1, &prop_font,
                             Gdiplus::PointF(body_local.left - 6.0f, frame_bottom_y - 34.0f), &prop_brush);
            }
            if (!wp2.empty()) {
                g.DrawString(wp2.c_str(), -1, &prop_font,
                             Gdiplus::PointF(static_cast<float>(body_local.right) - 14.0f, frame_bottom_y - 58.0f), &prop_brush);
            }
        }

        // 睡觉 💤
        if (sleeping_now) {
            Gdiplus::Font zf(L"Segoe UI Emoji", 13.0f, Gdiplus::FontStyleRegular, Gdiplus::UnitPoint);
            Gdiplus::SolidBrush zb(Gdiplus::Color(230, 255, 255, 255));
            const float zr = static_cast<float>(std::fmod(t * 6.0, 10.0));
            g.DrawString(L"\xD83D\xDCA4", -1, &zf,
                         Gdiplus::PointF(body_local.right - 16.0f, static_cast<float>(body_local.top) - 8.0f - zr), &zb);
        }

        // 场景持续表情（没有临时表情时显示）
        if (now >= g_pet.emote_until && g_pet.cfg.pet_scenes &&
            g_pet.scene != PetSceneKind::kNone) {
            const char* se = SceneEmote(g_pet.scene);
            if (se && *se) {
                Gdiplus::Font sf(L"Segoe UI Emoji", 13.0f, Gdiplus::FontStyleRegular, Gdiplus::UnitPoint);
                Gdiplus::SolidBrush sb(Gdiplus::Color(220, 255, 255, 255));
                const std::wstring ws = Utf8ToW(se);
                g.DrawString(ws.c_str(), -1, &sf,
                             Gdiplus::PointF(static_cast<float>(body_local.right) - 12.0f,
                                             static_cast<float>(body_local.top) - 12.0f), &sb);
            }
        }

        // 浮空情绪徽章（头顶右侧）
        if (now < g_pet.emote_until && !g_pet.emote_text.empty()) {
            const float fade = static_cast<float>((std::min)(1.0, (g_pet.emote_until - now) / 0.4));
            const float rise = (1.0f - fade) * 10.0f;
            Gdiplus::Font emote_font(L"Segoe UI Emoji", 14.0f, Gdiplus::FontStyleRegular, Gdiplus::UnitPoint);
            Gdiplus::SolidBrush eb(Gdiplus::Color(static_cast<BYTE>(fade * 255.0f), 255, 255, 255));
            const std::wstring wem = Utf8ToW(g_pet.emote_text);
            g.DrawString(wem.c_str(), -1, &emote_font,
                         Gdiplus::PointF(bx + bw - 6.0f, by - 22.0f - rise), &eb);
        }

        // 顶部毛玻璃台词气泡
        if (now < g_pet.bubble_until && !g_pet.bubble_text.empty()) {
            const float fade = static_cast<float>((std::min)(1.0, (g_pet.bubble_until - now) / 0.45));
            const std::wstring wb = Utf8ToW(g_pet.bubble_text);
            Gdiplus::Font bfont(L"Microsoft YaHei UI", 9.5f, Gdiplus::FontStyleRegular, Gdiplus::UnitPoint);
            Gdiplus::RectF layout(0.0f, 0.0f, static_cast<float>(w - 28), 112.0f);
            Gdiplus::RectF measured;
            g.MeasureString(wb.c_str(), -1, &bfont, layout, &measured);

            const float pad_x = 12.0f;
            const float pad_y = 7.0f;
            const float pill_w = (std::min)(static_cast<float>(w - 12), (std::max)(72.0f, measured.Width + pad_x * 2.0f));
            const float pill_h = (std::min)(108.0f, (std::max)(28.0f, measured.Height + pad_y * 2.0f));
            const float px = (static_cast<float>(w) - pill_w) * 0.5f;
            const float py = (std::max)(4.0f, static_cast<float>(body_local.top) - pill_h - 14.0f);

            Gdiplus::GraphicsPath pill;
            AddRoundedRectPath(pill, px, py, pill_w, pill_h, 12.0f);
            Gdiplus::SolidBrush bg(Gdiplus::Color(static_cast<BYTE>(fade * 238.0f), 252, 253, 252));
            Gdiplus::Pen border(Gdiplus::Color(static_cast<BYTE>(fade * 210.0f), 206, 218, 210), 1.2f);
            g.FillPath(&bg, &pill);
            g.DrawPath(&border, &pill);

            Gdiplus::SolidBrush fg(Gdiplus::Color(static_cast<BYTE>(fade * 245.0f), 32, 38, 35));
            Gdiplus::StringFormat fmt;
            fmt.SetAlignment(Gdiplus::StringAlignmentCenter);
            fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
            Gdiplus::RectF text_rc(px + pad_x * 0.5f, py + pad_y * 0.5f, pill_w - pad_x, pill_h - pad_y);
            g.DrawString(wb.c_str(), -1, &bfont, text_rc, &fmt, &fg);
        }

        // 悬停快捷按钮：中/英 · 统计 · 聊天
        if (g_pet.show_quick && !g_pet.dragging) {
            const wchar_t* labels[3] = {
                g_pet.cfg.mode == "en" ? L"\x82F1" : L"\x4E2D",
                L"\xD83D\xDCCA",
                L"\xD83D\xDCAC",
            };
            for (int i = 0; i < 3; ++i) {
                const RECT qr = QuickButtonRect(i);
                const bool hot = (g_pet.quick_pressed == i);
                Gdiplus::SolidBrush qbg(Gdiplus::Color(240, hot ? 226 : 252, hot ? 240 : 253, hot ? 232 : 252));
                Gdiplus::Pen qpen(Gdiplus::Color(230, 190, 210, 198), 1.2f);
                const float qx = static_cast<float>(qr.left);
                const float qy = static_cast<float>(qr.top);
                const float qs = static_cast<float>(qr.right - qr.left);
                g.FillEllipse(&qbg, qx, qy, qs, qs);
                g.DrawEllipse(&qpen, qx, qy, qs, qs);
                Gdiplus::Font qf(L"Segoe UI Emoji", i == 0 ? 10.5f : 11.5f, Gdiplus::FontStyleRegular, Gdiplus::UnitPoint);
                Gdiplus::SolidBrush qfg(Gdiplus::Color(245, 45, 72, 58));
                Gdiplus::StringFormat qfmt;
                qfmt.SetAlignment(Gdiplus::StringAlignmentCenter);
                qfmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
                Gdiplus::RectF qrc(qx, qy - 1.0f, qs, qs);
                g.DrawString(labels[i], -1, &qf, qrc, &qfmt, &qfg);
            }
        }
    }

    POINT dst_pt{g_pet.win_x, g_pet.win_y};
    SIZE sz{w, h};
    POINT src_pt{0, 0};
    BLENDFUNCTION bf{};
    bf.BlendOp = AC_SRC_OVER;
    bf.BlendFlags = 0;
    bf.SourceConstantAlpha = 255;
    bf.AlphaFormat = AC_SRC_ALPHA;
    UpdateLayeredWindow(g_pet.hwnd, screen_dc, &dst_pt, &sz, mem_dc, &src_pt, 0, &bf, ULW_ALPHA);

    SelectObject(mem_dc, old_bmp);
    DeleteObject(dib);
    DeleteDC(mem_dc);
    ReleaseDC(nullptr, screen_dc);
}

// ---- 托盘图标 ----

HICON CreatePineTrayIcon() {
    const int s = 16;
    HDC screen_dc = GetDC(nullptr);
    HDC mem_dc = CreateCompatibleDC(screen_dc);
    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = s;
    bmi.bmiHeader.biHeight = -s;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;
    void* bits = nullptr;
    HBITMAP color_bmp = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
    HBITMAP mask_bmp = CreateBitmap(s, s, 1, 1, nullptr);
    HGDIOBJ old = SelectObject(mem_dc, color_bmp);
    {
        Gdiplus::Graphics g(mem_dc);
        g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
        g.Clear(Gdiplus::Color(0, 0, 0, 0));
        Gdiplus::SolidBrush body(Gdiplus::Color(255, 95, 184, 120));
        Gdiplus::SolidBrush eye(Gdiplus::Color(255, 30, 41, 35));
        g.FillEllipse(&body, 1.5f, 2.5f, 13.0f, 12.0f);
        g.FillEllipse(&eye, 4.5f, 6.5f, 2.2f, 2.2f);
        g.FillEllipse(&eye, 9.3f, 6.5f, 2.2f, 2.2f);
    }
    SelectObject(mem_dc, old);
    DeleteDC(mem_dc);
    ReleaseDC(nullptr, screen_dc);

    ICONINFO ii{};
    ii.fIcon = TRUE;
    ii.hbmColor = color_bmp;
    ii.hbmMask = mask_bmp;
    HICON icon = CreateIconIndirect(&ii);
    DeleteObject(color_bmp);
    DeleteObject(mask_bmp);
    return icon;
}

void InstallTrayIcon(HWND hwnd) {
    g_pet.tray_icon = CreatePineTrayIcon();
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = kWmTrayIcon;
    nid.hIcon = g_pet.tray_icon ? g_pet.tray_icon : LoadIconW(nullptr, IDI_APPLICATION);
    wcscpy_s(nid.szTip, L"\x677E\x841D\x684C\x5BA0 \x00B7 Liana Pet");
    Shell_NotifyIconW(NIM_ADD, &nid);
}

void RemoveTrayIcon(HWND hwnd) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    Shell_NotifyIconW(NIM_DELETE, &nid);
    if (g_pet.tray_icon) {
        DestroyIcon(g_pet.tray_icon);
        g_pet.tray_icon = nullptr;
    }
}

void LaunchSettingsApp() {
    const std::string dir = GetModuleDirUtf8(g_pet.hinst);
    const std::string exe = dir + "\\liana-settings.exe";
    ShellExecuteW(nullptr, L"open", Utf8ToW(exe).c_str(), nullptr,
                  Utf8ToW(dir).c_str(), SW_SHOWNORMAL);
}

// ---- 桌宠自然语言聊天窗 ----

void AppendChatLine(const std::wstring& who, const std::wstring& text) {
    if (!g_pet.chat_transcript.empty()) g_pet.chat_transcript += L"\r\n\r\n";
    g_pet.chat_transcript += who + L"\xFF1A" + text;
    if (g_pet.chat_hwnd) {
        HWND hist = GetDlgItem(g_pet.chat_hwnd, kChatHistory);
        if (hist) {
            SetWindowTextW(hist, g_pet.chat_transcript.c_str());
            const int len = GetWindowTextLengthW(hist);
            SendMessageW(hist, EM_SETSEL, len, len);
            SendMessageW(hist, EM_SCROLLCARET, 0, 0);
        }
    }
}

void SendChatMessageFromUi() {
    if (!g_pet.chat_hwnd) return;
    HWND input = GetDlgItem(g_pet.chat_hwnd, kChatInput);
    if (!input) return;
    const int len = GetWindowTextLengthW(input);
    std::wstring wmsg(static_cast<size_t>(len) + 1, L'\0');
    GetWindowTextW(input, &wmsg[0], len + 1);
    wmsg.resize(static_cast<size_t>(len));
    const std::string msg = WToUtf8(wmsg);
    SetWindowTextW(input, L"");
    if (msg.empty()) return;

    AppendChatLine(L"\x4F60", wmsg);

    const int64_t unix_now = CurrentUnixSecs();
    const PetChatReply reply = PetChatBrain::Reply(
        msg, g_pet.cfg, g_pet.stats, g_pet.emotion,
        FormatDayKeyUtc(unix_now), FormatTimestampUtc(unix_now));

    g_pet.last_activity_secs = NowSecs();
    g_pet.emotion.OnTouched(g_pet.last_activity_secs);
    if (reply.config_changed) {
        SaveConfigAndBroadcast();
        ReloadPetConfigFromDisk();
    }
    if (reply.wish_recorded) {
        AppendWishlistLine(reply.wish_line);
    }

    const PetStyleSpec& st = FindPetStyle(g_pet.cfg.pet_style);
    AppendChatLine(Utf8ToW(st.name), Utf8ToW(reply.text));
    ShowBubble(reply.text, reply.emote, reply.trigger, 4.5);
    RenderPetFrame();
}

LRESULT CALLBACK ChatWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    switch (msg) {
        case WM_CREATE: {
            HWND hist = CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL,
                Px(12), Px(12), Px(356), Px(200), hwnd,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChatHistory)), g_pet.hinst, nullptr);
            HWND input = CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL,
                Px(12), Px(222), Px(276), Px(28), hwnd,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChatInput)), g_pet.hinst, nullptr);
            HWND send = CreateWindowExW(
                0, L"BUTTON", L"\x53D1\x9001",
                WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON,
                Px(296), Px(222), Px(72), Px(28), hwnd,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChatSend)), g_pet.hinst, nullptr);
            if (g_pet.ui_font) {
                SendMessageW(hist, WM_SETFONT, reinterpret_cast<WPARAM>(g_pet.ui_font), TRUE);
                SendMessageW(input, WM_SETFONT, reinterpret_cast<WPARAM>(g_pet.ui_font), TRUE);
                SendMessageW(send, WM_SETFONT, reinterpret_cast<WPARAM>(g_pet.ui_font), TRUE);
            }
            if (g_pet.chat_transcript.empty()) {
                const PetStyleSpec& st = FindPetStyle(g_pet.cfg.pet_style);
                AppendChatLine(Utf8ToW(st.name),
                               Utf8ToW("你好呀！直接跟我说「今天打了多少字」「换樱花」「大一点」「半身」「关掉场景」「走过来」「关掉联想词」或「记一下愿望：…」就能当场生效～"));
            } else {
                SetWindowTextW(hist, g_pet.chat_transcript.c_str());
            }
            SetFocus(input);
            return 0;
        }
        case WM_COMMAND: {
            if (LOWORD(wParam) == kChatSend) {
                SendChatMessageFromUi();
                return 0;
            }
            break;
        }
        case WM_CLOSE:
            DestroyWindow(hwnd);
            g_pet.chat_hwnd = nullptr;
            g_pet.chat_transcript.clear();  // 关窗即忘，不落盘聊天记录
            return 0;
        default:
            break;
    }
    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

void OpenChatWindow() {
    if (g_pet.chat_hwnd && IsWindow(g_pet.chat_hwnd)) {
        ShowWindow(g_pet.chat_hwnd, SW_SHOWNORMAL);
        SetForegroundWindow(g_pet.chat_hwnd);
        return;
    }
    RECT body = PetBodyLocalRect();
    POINT anchor{g_pet.win_x + body.left, g_pet.win_y + body.top};
    RECT work = GetWorkAreaForPoint(anchor);
    RECT chat_rc{0, 0, Px(380), Px(262)};
    const DWORD chat_style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE;
    AdjustWindowRect(&chat_rc, chat_style, FALSE);
    const int cw = chat_rc.right - chat_rc.left;
    const int ch = chat_rc.bottom - chat_rc.top;
    int cx = g_pet.win_x - cw + 20;
    if (cx < work.left + 12) cx = g_pet.win_x + g_pet.win_w - 20;
    cx = (std::max)(static_cast<int>(work.left + 8), (std::min)(static_cast<int>(work.right - cw - 8), cx));
    int cy = g_pet.win_y + g_pet.win_h - ch;
    cy = (std::max)(static_cast<int>(work.top + 8), (std::min)(static_cast<int>(work.bottom - ch - 8), cy));

    g_pet.chat_hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
        kChatWindowClass,
        Utf8ToW("和松萝桌宠聊天 · 自然语言改设置").c_str(),
        chat_style,
        cx, cy, cw, ch, nullptr, nullptr, g_pet.hinst, nullptr);
    if (g_pet.chat_hwnd) {
        SetForegroundWindow(g_pet.chat_hwnd);
    }
}

// ---- 右键 / 托盘菜单 ----

void ShowPetContextMenu(HWND hwnd) {
    HMENU menu = CreatePopupMenu();
    if (!menu) return;

    const std::string today = FormatDayKeyUtc(CurrentUnixSecs());
    const PetDayStats d = g_pet.stats.Today(today);
    char header_line[192]{};
    if (g_pet.interaction.HasFavorite()) {
        std::snprintf(header_line, sizeof(header_line), "松萝 · Lv.%d %s %.0f%% · 最喜欢被%s",
                      g_pet.emotion.Level(), g_pet.emotion.LevelLabel().c_str(),
                      g_pet.emotion.Affection(),
                      TapRegionTitle(g_pet.interaction.FavoriteRegion()));
    } else {
        std::snprintf(header_line, sizeof(header_line), "松萝 · Lv.%d %s %.0f%% · %s",
                      g_pet.emotion.Level(), g_pet.emotion.LevelLabel().c_str(),
                      g_pet.emotion.Affection(), g_pet.emotion.HeartsUtf8().c_str());
    }
    AppendMenuW(menu, MF_STRING | MF_DISABLED, kMenuStats, Utf8ToW(header_line).c_str());
    char stats_line[160]{};
    std::snprintf(stats_line, sizeof(stats_line), "今日 %d 字 · 节省 %d 键", d.chars, d.saved);
    AppendMenuW(menu, MF_STRING | MF_DISABLED, kMenuStats + 100, Utf8ToW(stats_line).c_str());
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kMenuChat, Utf8ToW("💬 和桌宠聊天（改设置 / 查统计 / 愿望单）").c_str());
    AppendMenuW(menu, MF_STRING, kMenuToggleLang,
                Utf8ToW(g_pet.cfg.mode == "en" ? "⌨️ 切回中文输入" : "⌨️ 切换为英文输入").c_str());
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.full_width_punctuation ? MF_CHECKED : MF_UNCHECKED),
                kMenuTogglePunct, Utf8ToW("中文全角标点").c_str());

    HMENU style_menu = CreatePopupMenu();
    const auto& styles = AllPetStyles();
    for (size_t i = 0; i < styles.size(); ++i) {
        const bool active = g_pet.cfg.pet_pack.empty() && g_pet.cfg.pet_style == styles[i].id;
        AppendMenuW(style_menu, MF_STRING | (active ? MF_CHECKED : MF_UNCHECKED),
                    kMenuStyleBase + static_cast<UINT>(i),
                    Utf8ToW(styles[i].name + " — " + styles[i].tagline).c_str());
    }
    if (!g_pet.packs.empty()) {
        AppendMenuW(style_menu, MF_SEPARATOR, 0, nullptr);
        const UINT count = (std::min)(static_cast<UINT>(g_pet.packs.size()), kPackMenuMax);
        for (UINT i = 0; i < count; ++i) {
            const auto& pack = g_pet.packs[i];
            AppendMenuW(style_menu,
                        MF_STRING | (g_pet.cfg.pet_pack == pack.id ? MF_CHECKED : MF_UNCHECKED),
                        kMenuPackBase + i, Utf8ToW("🖼️ " + pack.name).c_str());
        }
    }
    AppendMenuW(style_menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(style_menu,
                MF_STRING | (g_pet.cfg.pet_pack.empty() ? MF_CHECKED : MF_UNCHECKED),
                kMenuPackNone, Utf8ToW("内置松萝形象").c_str());
    AppendMenuW(style_menu, MF_STRING, kMenuOpenPluginsDir, Utf8ToW("📂 打开形象包目录…").c_str());
    AppendMenuW(style_menu, MF_STRING, kMenuReloadPacks, Utf8ToW("🔄 重新扫描形象包").c_str());
    AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(style_menu), Utf8ToW("🎨 切换形象").c_str());

    HMENU frame_menu = CreatePopupMenu();
    AppendMenuW(frame_menu, MF_STRING | (g_pet.cfg.pet_framing == "full" ? MF_CHECKED : MF_UNCHECKED),
                kMenuFramingFull, Utf8ToW("全身画幅").c_str());
    AppendMenuW(frame_menu, MF_STRING | (g_pet.cfg.pet_framing == "bust" ? MF_CHECKED : MF_UNCHECKED),
                kMenuFramingBust, Utf8ToW("半身画幅（放大上半身）").c_str());
    AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(frame_menu), Utf8ToW("🖼️ 画幅").c_str());

    HMENU zoom_menu = CreatePopupMenu();
    static const int kZoomPresets[] = {50, 75, 100, 125, 150};
    for (int i = 0; i < 5; ++i) {
        const double z = kZoomPresets[i] / 100.0;
        const bool active = std::fabs(g_pet.cfg.pet_zoom - z) < 0.03;
        char label[32]{};
        std::snprintf(label, sizeof(label), "%d%%", kZoomPresets[i]);
        AppendMenuW(zoom_menu, MF_STRING | (active ? MF_CHECKED : MF_UNCHECKED),
                    kMenuZoomBase + static_cast<UINT>(i), Utf8ToW(label).c_str());
    }
    AppendMenuW(zoom_menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(zoom_menu, MF_STRING, kMenuZoomIn, Utf8ToW("放大 10%（滚轮 Ctrl + 滚轮也可缩放）").c_str());
    AppendMenuW(zoom_menu, MF_STRING, kMenuZoomOut, Utf8ToW("缩小 10%").c_str());
    AppendMenuW(zoom_menu, MF_STRING, kMenuZoomReset, Utf8ToW("恢复 100%").c_str());
    AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(zoom_menu), Utf8ToW("🔍 大小缩放").c_str());

    HMENU scene_menu = CreatePopupMenu();
    AppendMenuW(scene_menu, MF_STRING | (g_pet.cfg.pet_scenes ? MF_CHECKED : MF_UNCHECKED),
                kMenuScenes, Utf8ToW("场景跟随前台应用").c_str());
    AppendMenuW(scene_menu, MF_STRING | (g_pet.cfg.pet_scene_props ? MF_CHECKED : MF_UNCHECKED),
                kMenuSceneProps, Utf8ToW("显示场景道具").c_str());
    AppendMenuW(scene_menu, MF_STRING | (g_pet.cfg.pet_entrance ? MF_CHECKED : MF_UNCHECKED),
                kMenuEntrance, Utf8ToW("入场 / 离场动画").c_str());
    AppendMenuW(scene_menu, MF_STRING | (g_pet.cfg.pet_follow_walk ? MF_CHECKED : MF_UNCHECKED),
                kMenuFollowWalk, Utf8ToW("鼠标停在远处时走过来").c_str());
    AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(scene_menu), Utf8ToW("🎬 场景与动作").c_str());

    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_quiet ? MF_CHECKED : MF_UNCHECKED),
                kMenuQuiet, Utf8ToW("安静模式（不主动冒泡说话）").c_str());
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_follow_mouse ? MF_CHECKED : MF_UNCHECKED),
                kMenuFollowMouse, Utf8ToW("目光跟随鼠标").c_str());
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_roam ? MF_CHECKED : MF_UNCHECKED),
                kMenuRoam, Utf8ToW("空闲时偶尔溜达").c_str());
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_break_reminder ? MF_CHECKED : MF_UNCHECKED),
                kMenuBreakReminder, Utf8ToW("连续打字 50 分钟休息提醒").c_str());

    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kMenuStatsToday, Utf8ToW("📊 今日统计卡").c_str());
    AppendMenuW(menu, MF_STRING, kMenuStatsYesterday, Utf8ToW("📅 昨日统计").c_str());
    AppendMenuW(menu, MF_STRING, kMenuForgetInteraction, Utf8ToW("🙈 忘了互动记忆（重新认识）").c_str());

    HMENU media_menu = CreatePopupMenu();
    AppendMenuW(media_menu, MF_STRING, kMenuMediaPlay, Utf8ToW("播放 / 暂停").c_str());
    AppendMenuW(media_menu, MF_STRING, kMenuMediaPrev, Utf8ToW("上一首").c_str());
    AppendMenuW(media_menu, MF_STRING, kMenuMediaNext, Utf8ToW("下一首").c_str());
    AppendMenuW(media_menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(media_menu, MF_STRING, kMenuMediaVolUp, Utf8ToW("音量 +").c_str());
    AppendMenuW(media_menu, MF_STRING, kMenuMediaVolDown, Utf8ToW("音量 -").c_str());
    AppendMenuW(media_menu, MF_STRING, kMenuMediaMute, Utf8ToW("静音").c_str());
    AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(media_menu), Utf8ToW("🎵 媒体控制").c_str());

    HMENU tools_menu = CreatePopupMenu();
    AppendMenuW(tools_menu, MF_STRING, kMenuSettings, Utf8ToW("⚙️ 打开松萝设置中心").c_str());
    AppendMenuW(tools_menu, MF_STRING, kMenuOpenTools, Utf8ToW("🧰 松萝工具箱").c_str());
    AppendMenuW(tools_menu, MF_STRING, kMenuOpenLink, Utf8ToW("🔗 跨端同步 / 收件箱").c_str());
    AppendMenuW(tools_menu, MF_STRING, kMenuOpenInbox, Utf8ToW("📥 打开松萝收件箱目录").c_str());
    AppendMenuW(tools_menu, MF_STRING, kMenuOpenPluginsDir, Utf8ToW("📂 打开形象包目录").c_str());
    AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(tools_menu), Utf8ToW("🧰 更多工具").c_str());

    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kMenuShowHide,
                Utf8ToW(g_pet.visible ? "暂时藏起桌宠" : "唤出桌宠").c_str());
    AppendMenuW(menu, MF_STRING, kMenuResetPos, Utf8ToW("回到右下角默认位置").c_str());
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kMenuQuit, Utf8ToW("退出桌宠").c_str());

    POINT pt{};
    GetCursorPos(&pt);
    SetForegroundWindow(hwnd);
    const UINT cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y, 0, hwnd, nullptr);
    DestroyMenu(menu);

    if (cmd == 0) return;
    if (cmd == kMenuChat) {
        OpenChatWindow();
    } else if (cmd >= kMenuStyleBase && cmd < kMenuStyleBase + static_cast<UINT>(styles.size())) {
        g_pet.cfg.pet_pack.clear();
        g_pet.cfg.pet_style = styles[cmd - kMenuStyleBase].id;
        EnsurePackLoaded();
        SaveConfigAndBroadcast();
        ShowBubble("换新装啦！", "✨", "love", 2.8);
        RenderPetFrame();
    } else if (cmd >= kMenuPackBase && cmd < kMenuPackBase + kPackMenuMax) {
        const UINT idx = cmd - kMenuPackBase;
        if (idx < g_pet.packs.size()) SelectPetPack(g_pet.packs[idx].id);
    } else if (cmd == kMenuPackNone) {
        SelectPetPack("");
    } else if (cmd == kMenuOpenPluginsDir) {
        OpenPathWithShell(GetPetPluginsDirUtf8());
    } else if (cmd == kMenuReloadPacks) {
        ScanPetPacks();
        EnsurePackLoaded();
        char buf[96]{};
        std::snprintf(buf, sizeof(buf), "找到 %d 个图片形象包", static_cast<int>(g_pet.packs.size()));
        ShowBubble(buf, "🖼️", "chat", 3.0);
        RenderPetFrame();
    } else if (cmd == kMenuFramingFull) {
        g_pet.cfg.pet_framing = "full";
        SaveConfigAndBroadcast();
        RenderPetFrame();
    } else if (cmd == kMenuFramingBust) {
        g_pet.cfg.pet_framing = "bust";
        SaveConfigAndBroadcast();
        RenderPetFrame();
    } else if (cmd >= kMenuZoomBase && cmd < kMenuZoomBase + 5) {
        static const double kZoomVals[] = {0.5, 0.75, 1.0, 1.25, 1.5};
        ApplyZoom(kZoomVals[cmd - kMenuZoomBase]);
    } else if (cmd == kMenuZoomIn) {
        ApplyZoom(g_pet.cfg.pet_zoom + 0.1);
    } else if (cmd == kMenuZoomOut) {
        ApplyZoom(g_pet.cfg.pet_zoom - 0.1);
    } else if (cmd == kMenuZoomReset) {
        ApplyZoom(1.0);
    } else if (cmd == kMenuToggleLang) {
        ToggleLanguageQuick();
    } else if (cmd == kMenuTogglePunct) {
        TogglePunctuationQuick();
    } else if (cmd == kMenuScenes) {
        g_pet.cfg.pet_scenes = !g_pet.cfg.pet_scenes;
        if (!g_pet.cfg.pet_scenes) g_pet.scene = PetSceneKind::kNone;
        SaveConfigAndBroadcast();
        RenderPetFrame();
    } else if (cmd == kMenuSceneProps) {
        g_pet.cfg.pet_scene_props = !g_pet.cfg.pet_scene_props;
        SaveConfigAndBroadcast();
        RenderPetFrame();
    } else if (cmd == kMenuEntrance) {
        g_pet.cfg.pet_entrance = !g_pet.cfg.pet_entrance;
        SaveConfigAndBroadcast();
        if (g_pet.cfg.pet_entrance) PlayEntrance();
        RenderPetFrame();
    } else if (cmd == kMenuFollowWalk) {
        g_pet.cfg.pet_follow_walk = !g_pet.cfg.pet_follow_walk;
        SaveConfigAndBroadcast();
    } else if (cmd == kMenuQuiet) {
        g_pet.cfg.pet_quiet = !g_pet.cfg.pet_quiet;
        SaveConfigAndBroadcast();
    } else if (cmd == kMenuFollowMouse) {
        g_pet.cfg.pet_follow_mouse = !g_pet.cfg.pet_follow_mouse;
        SaveConfigAndBroadcast();
    } else if (cmd == kMenuRoam) {
        g_pet.cfg.pet_roam = !g_pet.cfg.pet_roam;
        SaveConfigAndBroadcast();
    } else if (cmd == kMenuBreakReminder) {
        g_pet.cfg.pet_break_reminder = !g_pet.cfg.pet_break_reminder;
        SaveConfigAndBroadcast();
    } else if (cmd == kMenuStatsToday) {
        ShowStatsCard(false);
        RenderPetFrame();
    } else if (cmd == kMenuStatsYesterday) {
        ShowStatsCard(true);
        RenderPetFrame();
    } else if (cmd == kMenuForgetInteraction) {
        g_pet.interaction.Forget();
        PersistPetState(true);
        ShowBubble("好，我重新认识你～", "🌱", "chat", 3.0);
        RenderPetFrame();
    } else if (cmd == kMenuMediaPlay) {
        SendMediaKey(VK_MEDIA_PLAY_PAUSE);
    } else if (cmd == kMenuMediaPrev) {
        SendMediaKey(VK_MEDIA_PREV_TRACK);
    } else if (cmd == kMenuMediaNext) {
        SendMediaKey(VK_MEDIA_NEXT_TRACK);
    } else if (cmd == kMenuMediaVolUp) {
        SendMediaKey(VK_VOLUME_UP);
    } else if (cmd == kMenuMediaVolDown) {
        SendMediaKey(VK_VOLUME_DOWN);
    } else if (cmd == kMenuMediaMute) {
        SendMediaKey(VK_VOLUME_MUTE);
    } else if (cmd == kMenuShowHide) {
        g_pet.visible = !g_pet.visible;
        ShowWindow(hwnd, g_pet.visible ? SW_SHOWNOACTIVATE : SW_HIDE);
        if (g_pet.visible) {
            if (g_pet.cfg.pet_entrance) PlayEntrance();
            RenderPetFrame();
        }
    } else if (cmd == kMenuResetPos) {
        ResetPetToDefaultCorner();
        g_pet.cfg.pet_x = g_pet.win_x;
        g_pet.cfg.pet_y = g_pet.win_y;
        SaveConfigAndBroadcast();
        RenderPetFrame();
    } else if (cmd == kMenuOpenTools) {
        LaunchSiblingExe("liana-tools.exe");
    } else if (cmd == kMenuOpenLink) {
        LaunchSiblingExe("liana-link.exe");
    } else if (cmd == kMenuOpenInbox) {
        OpenPathWithShell(GetPetLinkInboxDirUtf8());
    } else if (cmd == kMenuSettings) {
        LaunchSettingsApp();
    } else if (cmd == kMenuQuit) {
        PersistPetState(true);
        DestroyWindow(hwnd);
    }
}

// ---- IPC 处理 ----

void HandlePetIpc(WPARAM wParam, LPARAM lParam) {
    const PetIpcPayload p = UnpackPetIpc(static_cast<uintptr_t>(wParam), static_cast<intptr_t>(lParam));
    const double now = NowSecs();
    const std::string today = FormatDayKeyUtc(CurrentUnixSecs());

    // 久别重逢检测
    const double idle = g_pet.observer.IdleSeconds(now);
    if ((p.type == PetIpcEventType::kKey || p.type == PetIpcEventType::kCommit) && idle >= 600.0) {
        ApplyReaction(g_pet.emotion.OnResumed(idle, now));
    }

    switch (p.type) {
        case PetIpcEventType::kKey: {
            g_pet.last_typing_secs = now;
            g_pet.last_activity_secs = now;
            g_pet.sleeping = false;
            g_pet.roaming = false;
            g_pet.stats.RecordKey(today, now);
            g_pet.state_dirty = true;
            ApplyReaction(g_pet.observer.OnKey(p.arg1, now));
            if (g_pet.cfg.pet_break_reminder) {
                ApplyReaction(g_pet.emotion.OnBreakReminder(g_pet.observer.ContinuousTypingSeconds(now), now));
            }
            break;
        }
        case PetIpcEventType::kCommit: {
            g_pet.last_typing_secs = now;
            g_pet.last_activity_secs = now;
            g_pet.sleeping = false;
            g_pet.last_commit_bounce = now;
            g_pet.roaming = false;
            g_pet.observer.NoteCommit(now);
            g_pet.stats.RecordCommit(today, static_cast<int>(p.arg1), static_cast<int>(p.arg2), now);
            g_pet.state_dirty = true;
            {
                const int prev_level = g_pet.emotion.Level();
                g_pet.emotion.OnCommitted(today);
                if (g_pet.emotion.Level() > prev_level) {
                    g_pet.last_level = g_pet.emotion.Level();
                    char lv_buf[160]{};
                    std::snprintf(lv_buf, sizeof(lv_buf), "我们更亲近啦：Lv.%d %s",
                                  g_pet.emotion.Level(), g_pet.emotion.LevelLabel().c_str());
                    PetReaction lr;
                    lr.valid = true;
                    lr.trigger = "levelup";
                    lr.emote = "❤️";
                    lr.line = lv_buf;
                    lr.proactive = true;
                    ApplyReaction(lr);
                }
                const int total = g_pet.stats.TotalChars();
                if (total >= 1000 && total >= g_pet.next_milestone && g_pet.next_milestone <= 20000) {
                    char ms_buf[160]{};
                    std::snprintf(ms_buf, sizeof(ms_buf), "已经陪你打了 %d 字啦！谢谢你一直在～",
                                  g_pet.next_milestone);
                    PetReaction mr;
                    mr.valid = true;
                    mr.trigger = "milestone";
                    mr.emote = "🎉";
                    mr.line = ms_buf;
                    mr.proactive = true;
                    ApplyReaction(mr);
                    static const int kMilestones[] = {1000, 3000, 5000, 10000, 20000};
                    int next = 20001;
                    for (int threshold : kMilestones) {
                        if (threshold > total) { next = threshold; break; }
                    }
                    g_pet.next_milestone = next;
                }
            }
            break;
        }
        case PetIpcEventType::kDelete: {
            g_pet.last_typing_secs = now;
            g_pet.last_activity_secs = now;
            g_pet.stats.RecordDelete(today, now);
            g_pet.state_dirty = true;
            const auto kr = g_pet.observer.OnDelete(now);
            if (kr.valid) ApplyReaction(kr);
            ApplyReaction(g_pet.emotion.OnDeleted(now));
            break;
        }
        case PetIpcEventType::kEnter: {
            g_pet.stats.RecordEnter(today, now);
            g_pet.state_dirty = true;
            ApplyReaction(g_pet.observer.OnEnter(now));
            break;
        }
        case PetIpcEventType::kTab:
            ApplyReaction(g_pet.observer.OnTab(now));
            break;
        case PetIpcEventType::kEsc:
            ApplyReaction(g_pet.observer.OnEsc(now));
            break;
        case PetIpcEventType::kArrow:
            ApplyReaction(g_pet.observer.OnArrow(p.arg1, now));
            break;
        case PetIpcEventType::kShortcut:
            ApplyReaction(g_pet.observer.OnShortcut(static_cast<char>(p.arg1), now));
            break;
        case PetIpcEventType::kSelectFail:
            ApplyReaction(g_pet.observer.OnSelectFailed(now));
            break;
        case PetIpcEventType::kModeChange:
            ShowBubble(p.arg1 == 0 ? "切回中文输入啦" : (p.arg1 == 1 ? "English mode" : "已切换输入方案"),
                       "", "chat", 1.8);
            break;
        case PetIpcEventType::kShowWindow:
            g_pet.visible = true;
            ShowWindow(g_pet.hwnd, SW_SHOWNOACTIVATE);
            SetWindowPos(g_pet.hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            if (g_pet.cfg.pet_entrance) PlayEntrance();
            ApplyReaction(PetReaction{true, "welcome", "✨", "我在这儿呢～", true});
            break;
        case PetIpcEventType::kOpenChat:
            g_pet.visible = true;
            ShowWindow(g_pet.hwnd, SW_SHOWNOACTIVATE);
            OpenChatWindow();
            break;
        case PetIpcEventType::kReloadConfig:
            ReloadPetConfigFromDisk();
            return;
        case PetIpcEventType::kQuit:
            PersistPetState(true);
            DestroyWindow(g_pet.hwnd);
            return;
        default:
            break;
    }

    if (g_pet.current_timer_ms != 33) {
        g_pet.current_timer_ms = 33;
        SetTimer(g_pet.hwnd, kTimerAnim, 33, nullptr);
    }
    RenderPetFrame();
}

// ---- 动画帧更新 ----

void OnAnimTick() {
    if (!g_pet.visible) return;
    const double now = NowSecs();

    // 自然眨眼
    if (now >= g_pet.next_blink_at) {
        g_pet.blink_until = now + 0.14;
        g_pet.next_blink_at = now + 3.0 + static_cast<double>((static_cast<uint64_t>(now * 1000.0) % 3500)) / 1000.0;
    }

    // 计算光标相对桌宠中心的向量
    POINT cur{};
    GetCursorPos(&cur);
    const RECT body = PetBodyLocalRect();
    const double pet_cx = static_cast<double>(g_pet.win_x + (body.left + body.right) / 2);
    const double pet_cy = static_cast<double>(g_pet.win_y + (body.top + body.bottom) / 2);
    const double dx = static_cast<double>(cur.x) - pet_cx;
    const double dy = static_cast<double>(cur.y) - pet_cy;

    // 悬停久盯（4s 害羞）与猛晃（晕了）
    const double body_w = static_cast<double>(body.right - body.left);
    const double body_h = static_cast<double>(body.bottom - body.top);
    const bool over_body = std::fabs(dx) <= body_w * 0.45 &&
                           std::fabs(dy) <= body_h * 0.45;

    // 悬停快捷按钮显示范围（角色本体 + 右侧按钮区）
    const POINT local_cur{cur.x - g_pet.win_x, cur.y - g_pet.win_y};
    const RECT q0 = QuickButtonRect(0);
    const RECT q2 = QuickButtonRect(2);
    const int hover_left = (std::min)(static_cast<int>(body.left), static_cast<int>(q0.left));
    const int hover_right = (std::max)(static_cast<int>(body.right), static_cast<int>(q2.right));
    g_pet.show_quick = !g_pet.dragging &&
                       local_cur.x >= hover_left - 4 &&
                       local_cur.x <= hover_right + 4 &&
                       local_cur.y >= q0.top - 6 &&
                       local_cur.y <= body.bottom + 6;
    if (over_body && !g_pet.dragging) {
        if (g_pet.hover_start_secs < 0.0) {
            g_pet.hover_start_secs = now;
            g_pet.last_hover_x = cur.x;
            g_pet.shake_flips = 0;
            g_pet.shake_dir = 0;
            g_pet.shake_window_start = now;
        } else {
            const int delta_x = cur.x - g_pet.last_hover_x;
            if (std::abs(delta_x) >= 10) {
                const int dir = (delta_x > 0) ? 1 : -1;
                if (g_pet.shake_dir != 0 && dir != g_pet.shake_dir) {
                    if ((now - g_pet.shake_window_start) > 1.2) {
                        g_pet.shake_flips = 1;
                        g_pet.shake_window_start = now;
                    } else {
                        g_pet.shake_flips += 1;
                    }
                    if (g_pet.shake_flips >= 5) {
                        g_pet.shake_flips = 0;
                        ApplyReaction(g_pet.emotion.OnShaken(now));
                    }
                }
                g_pet.shake_dir = dir;
                g_pet.last_hover_x = cur.x;
                g_pet.hover_start_secs = now;
            } else if ((now - g_pet.hover_start_secs) >= 4.0) {
                g_pet.hover_start_secs = now;
                ApplyReaction(g_pet.emotion.OnStared(now));
            }
        }
    } else {
        g_pet.hover_start_secs = -1.0;
        g_pet.shake_flips = 0;
    }

    // 鼠标停在远处时走过来（对齐 macOS follow-walk，默认关闭）
    bool follow_walking = false;
    if (g_pet.cfg.pet_follow_walk && !g_pet.dragging && !over_body &&
        g_pet.chat_hwnd == nullptr && (now - g_pet.last_typing_secs) > 2.5) {
        const double dist = std::sqrt(dx * dx + dy * dy);
        if (dist > (std::max)(body_w * 1.25, 140.0)) {
            const int step = (dx > 0.0) ? 2 : -2;
            g_pet.win_x += step;
            if (std::fabs(dy) > body_h * 1.1) g_pet.win_y += (dy > 0.0 ? 1 : -1);
            ClampPetPositionToWorkArea();
            follow_walking = true;
            g_pet.roaming = false;
        }
    }

    // 空闲漫步（用户不在打字/拖拽/对话时偶尔小幅度散步）
    if (!follow_walking && g_pet.cfg.pet_roam && !g_pet.cfg.pet_follow_walk && !g_pet.dragging && !over_body &&
        (now - g_pet.last_typing_secs) > 12.0 && g_pet.chat_hwnd == nullptr) {
        if (!g_pet.roaming && now >= g_pet.next_roam_at) {
            POINT anchor{g_pet.win_x + g_pet.win_w / 2, g_pet.win_y + g_pet.win_h / 2};
            RECT work = GetWorkAreaForPoint(anchor);
            const int step = ((static_cast<int>(now) % 2) == 0 ? 1 : -1) * 90;
            const int min_x = work.left - kCanvasPadX + 24;
            const int max_x = work.right - g_pet.win_w + kCanvasPadX - 24;
            g_pet.roam_target_x = (std::max)(min_x, (std::min)(max_x, g_pet.win_x + step));
            g_pet.roaming = (std::abs(g_pet.roam_target_x - g_pet.win_x) > 12);
            g_pet.next_roam_at = now + 22.0;
        }
        if (g_pet.roaming) {
            const int diff = g_pet.roam_target_x - g_pet.win_x;
            if (std::abs(diff) <= 2) {
                g_pet.win_x = g_pet.roam_target_x;
                g_pet.roaming = false;
            } else {
                g_pet.win_x += (diff > 0 ? 2 : -2);
            }
        }
    } else if (!follow_walking) {
        g_pet.roaming = false;
    }

    // 每秒节律：场景识别、睡觉、深夜/冷落提醒、主动邀请、击掌超时、电量提醒
    LifeTick(now);

    const bool entrance_active = g_pet.cfg.pet_entrance && (now - g_pet.entrance_start) < 0.95;
    const bool has_anim = g_pet.roaming || follow_walking || entrance_active || g_pet.show_quick ||
                          (now - g_pet.last_typing_secs) < 0.6 ||
                          (now - g_pet.last_commit_bounce) < 0.4 ||
                          now < g_pet.trigger_until ||
                          now < g_pet.bubble_until ||
                          now < g_pet.emote_until ||
                          now < g_pet.blink_until;

    g_pet.gaze = g_pet.gaze_gate.Update(dx, dy, g_pet.cfg.pet_follow_mouse, has_anim, now);
    const int desired_ms = (g_pet.gaze.recommended_fps <= 4) ? 250 : 33;
    if (desired_ms != g_pet.current_timer_ms) {
        g_pet.current_timer_ms = desired_ms;
        SetTimer(g_pet.hwnd, kTimerAnim, static_cast<UINT>(desired_ms), nullptr);
    }

    RenderPetFrame();
}

// ---- 主窗口过程 ----

LRESULT CALLBACK PetWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    if (g_pet.wm_config_reload != 0 && msg == g_pet.wm_config_reload) {
        HandlePetIpc(PackPetIpcWParam(PetIpcEventType::kReloadConfig), 0);
        return 0;
    }

    switch (msg) {
        case WM_CREATE:
            InstallTrayIcon(hwnd);
            SetTimer(hwnd, kTimerAnim, 33, nullptr);
            SetTimer(hwnd, kTimerPersist, 30000, nullptr);
            return 0;

        case WM_TIMER:
            if (wParam == kTimerAnim) {
                OnAnimTick();
            } else if (wParam == kTimerPersist) {
                PersistPetState(false);
            }
            return 0;

        case kWmPetEvent:
            HandlePetIpc(wParam, lParam);
            return 0;

        case kWmTrayIcon:
            if (lParam == WM_RBUTTONUP || lParam == WM_CONTEXTMENU) {
                ShowPetContextMenu(hwnd);
            } else if (lParam == WM_LBUTTONUP) {
                g_pet.visible = !g_pet.visible;
                ShowWindow(hwnd, g_pet.visible ? SW_SHOWNOACTIVATE : SW_HIDE);
                if (g_pet.visible) {
                    if (g_pet.cfg.pet_entrance) PlayEntrance();
                    RenderPetFrame();
                }
            } else if (lParam == WM_LBUTTONDBLCLK) {
                OpenChatWindow();
            }
            return 0;

        case WM_NCHITTEST: {
            POINT pt{static_cast<short>(LOWORD(lParam)), static_cast<short>(HIWORD(lParam))};
            ScreenToClient(hwnd, &pt);
            const RECT body = PetBodyLocalRect();
            if (PtInRect(&body, pt)) return HTCLIENT;
            if (g_pet.show_quick && HitTestQuickButton(pt) >= 0) return HTCLIENT;
            return HTTRANSPARENT;
        }

        case WM_LBUTTONDOWN: {
            POINT pt{static_cast<short>(LOWORD(lParam)), static_cast<short>(HIWORD(lParam))};
            const int quick = g_pet.show_quick ? HitTestQuickButton(pt) : -1;
            g_pet.last_activity_secs = NowSecs();
            g_pet.emotion.OnTouched(NowSecs());
            if (quick >= 0) {
                g_pet.quick_pressed = quick;
                SetCapture(hwnd);
                RenderPetFrame();
                return 0;
            }
            SetCapture(hwnd);
            g_pet.dragging = true;
            g_pet.drag_moved = false;
            g_pet.roaming = false;
            GetCursorPos(&g_pet.drag_start_screen);
            g_pet.drag_start_win_x = g_pet.win_x;
            g_pet.drag_start_win_y = g_pet.win_y;
            return 0;
        }

        case WM_MOUSEWHEEL: {
            if (GET_KEYSTATE_WPARAM(wParam) & MK_CONTROL) {
                const int delta = GET_WHEEL_DELTA_WPARAM(wParam);
                ApplyZoom(g_pet.cfg.pet_zoom + (delta > 0 ? 0.05 : -0.05));
                return 0;
            }
            break;
        }

        case WM_MOUSEMOVE: {
            if (g_pet.dragging) {
                POINT cur{};
                GetCursorPos(&cur);
                const int dx = cur.x - g_pet.drag_start_screen.x;
                const int dy = cur.y - g_pet.drag_start_screen.y;
                if (std::abs(dx) > 4 || std::abs(dy) > 4) {
                    g_pet.drag_moved = true;
                    g_pet.last_activity_secs = NowSecs();
                }
                g_pet.win_x = g_pet.drag_start_win_x + dx;
                g_pet.win_y = g_pet.drag_start_win_y + dy;
                ClampPetPositionToWorkArea();
                RenderPetFrame();
            }
            return 0;
        }

        case WM_LBUTTONUP: {
            if (g_pet.quick_pressed >= 0) {
                const int quick = g_pet.quick_pressed;
                g_pet.quick_pressed = -1;
                ReleaseCapture();
                g_pet.show_quick = false;
                if (quick == 0) ToggleLanguageQuick();
                else if (quick == 1) { ShowStatsCard(false); RenderPetFrame(); }
                else if (quick == 2) OpenChatWindow();
                return 0;
            }
            if (g_pet.dragging) {
                ReleaseCapture();
                g_pet.dragging = false;
                if (g_pet.drag_moved) {
                    g_pet.cfg.pet_x = g_pet.win_x;
                    g_pet.cfg.pet_y = g_pet.win_y;
                    SaveConfigToPath(GetConfigFilePathUtf8(), g_pet.cfg);
                } else {
                    // 未拖动：按部位互动（头 / 脸 / 身体 / 手 / 脚 / 空白）
                    POINT pt{static_cast<short>(LOWORD(lParam)), static_cast<short>(HIWORD(lParam))};
                    const double now = NowSecs();
                    g_pet.emotion.OnTouched(now);
                    g_pet.last_activity_secs = now;
                    const PetTapRegion region = ResolveTapRegion(pt);
                    const PetTapReaction tr = g_pet.interaction.Tapped(region, g_pet.emotion.Level(), now);
                    ApplyTapReaction(tr);
                    g_pet.state_dirty = true;
                    RenderPetFrame();
                }
            }
            return 0;
        }

        case WM_LBUTTONDBLCLK:
            OpenChatWindow();
            return 0;

        case WM_RBUTTONUP:
            g_pet.show_quick = false;
            ShowPetContextMenu(hwnd);
            return 0;

        case WM_ENDSESSION:
            PersistPetState(true);
            return 0;

        case WM_DESTROY:
            KillTimer(hwnd, kTimerAnim);
            KillTimer(hwnd, kTimerPersist);
            PersistPetState(true);
            RemoveTrayIcon(hwnd);
            if (g_pet.chat_hwnd && IsWindow(g_pet.chat_hwnd)) {
                DestroyWindow(g_pet.chat_hwnd);
            }
            PostQuitMessage(0);
            return 0;

        default:
            break;
    }
    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

}  // namespace

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, PWSTR lpCmdLine, int) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    g_ui_dpi = QueryUiDpi();

    const std::string cmd = lpCmdLine ? WToUtf8(lpCmdLine) : std::string();
    const bool open_chat_arg = cmd.find("--chat") != std::string::npos;

    HANDLE mutex = CreateMutexW(nullptr, FALSE, kSingleInstanceMutex);
    if (mutex && GetLastError() == ERROR_ALREADY_EXISTS) {
        HWND existing = FindWindowW(kPetWindowClass, nullptr);
        if (existing) {
            PostMessageW(existing, kWmPetEvent,
                         PackPetIpcWParam(open_chat_arg ? PetIpcEventType::kOpenChat : PetIpcEventType::kShowWindow),
                         0);
        }
        CloseHandle(mutex);
        return 0;
    }

    Gdiplus::GdiplusStartupInput gdi_in;
    ULONG_PTR gdi_token = 0;
    Gdiplus::GdiplusStartup(&gdi_token, &gdi_in, nullptr);

    g_pet.hinst = hInstance;
    g_pet.start_secs = NowSecs();
    g_pet.wm_config_reload = RegisterWindowMessageW(L"LianaConfigReload");
    g_pet.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());

    // 载入持久化统计与好感度
    std::string stats_raw;
    if (ReadTextFileUtf8(GetPetStatsPathUtf8(), &stats_raw)) {
        g_pet.stats.LoadIni(stats_raw);
    }
    std::string state_raw;
    if (ReadTextFileUtf8(GetPetStatePathUtf8(), &state_raw)) {
        g_pet.emotion.LoadIni(state_raw);
    }
    std::string social_raw;
    if (ReadTextFileUtf8(GetPetStatePathUtf8() + ".social", &social_raw)) {
        g_pet.interaction.LoadIni(social_raw);
    }
    g_pet.emotion.ApplyDailyDecay(FormatDayKeyUtc(CurrentUnixSecs()));
    g_pet.last_level = g_pet.emotion.Level();
    {
        static const int kMilestones[] = {1000, 3000, 5000, 10000, 20000};
        const int total = g_pet.stats.TotalChars();
        g_pet.next_milestone = 20001;
        for (int threshold : kMilestones) {
            if (threshold > total) { g_pet.next_milestone = threshold; break; }
        }
    }
    g_pet.last_activity_secs = g_pet.start_secs;
    g_pet.next_scene_line_at = g_pet.start_secs + 15.0;
    ScanPetPacks();
    EnsurePackLoaded();

    g_pet.ui_font = CreateFontW(-Px(15), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                                DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.style = CS_DBLCLKS;
    wc.lpfnWndProc = PetWndProc;
    wc.hInstance = hInstance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.lpszClassName = kPetWindowClass;
    RegisterClassExW(&wc);

    WNDCLASSEXW cwc{};
    cwc.cbSize = sizeof(cwc);
    cwc.lpfnWndProc = ChatWndProc;
    cwc.hInstance = hInstance;
    cwc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    cwc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    cwc.lpszClassName = kChatWindowClass;
    RegisterClassExW(&cwc);

    RecomputeWindowSize();
    if (g_pet.cfg.pet_x >= 0 && g_pet.cfg.pet_y >= 0) {
        g_pet.win_x = g_pet.cfg.pet_x;
        g_pet.win_y = g_pet.cfg.pet_y;
        ClampPetPositionToWorkArea();
    } else {
        ResetPetToDefaultCorner();
    }

    g_pet.hwnd = CreateWindowExW(
        WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
        kPetWindowClass,
        L"Liana Pet",
        WS_POPUP,
        g_pet.win_x, g_pet.win_y, g_pet.win_w, g_pet.win_h,
        nullptr, nullptr, hInstance, nullptr);

    if (g_pet.hwnd) {
        ShowWindow(g_pet.hwnd, SW_SHOWNOACTIVATE);
        if (g_pet.cfg.pet_entrance) PlayEntrance();
        MaybeGreetByTime();
        RenderPetFrame();
        if (open_chat_arg) {
            OpenChatWindow();
        }
    }

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        if (g_pet.chat_hwnd && IsWindow(g_pet.chat_hwnd) && msg.hwnd == GetDlgItem(g_pet.chat_hwnd, kChatInput) &&
            msg.message == WM_KEYDOWN && msg.wParam == VK_RETURN) {
            SendChatMessageFromUi();
            continue;
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    ClearPackImages();
    if (g_pet.ui_font) DeleteObject(g_pet.ui_font);
    Gdiplus::GdiplusShutdown(gdi_token);
    if (mutex) CloseHandle(mutex);
    return 0;
}
