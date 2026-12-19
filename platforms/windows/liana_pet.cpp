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
constexpr int kCanvasTopBubble = 96;
constexpr int kCanvasBottomPad = 14;

enum MenuId : UINT {
    kMenuChat = 2001,
    kMenuStats = 2002,
    kMenuStyleBase = 2010,  // 4 built-in styles
    kMenuQuiet = 2020,
    kMenuFollowMouse = 2021,
    kMenuRoam = 2022,
    kMenuBreakReminder = 2023,
    kMenuSettings = 2030,
    kMenuResetPos = 2031,
    kMenuShowHide = 2032,
    kMenuQuit = 2099,
};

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

void RecomputeWindowSize() {
    const int body = g_pet.cfg.pet_size;
    g_pet.win_w = body + kCanvasPadX * 2;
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
    const int body = g_pet.cfg.pet_size;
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
        const float body_size = static_cast<float>(g_pet.cfg.pet_size);

        // 呼吸、上屏弹跳、情绪抖动
        float bounce_y = static_cast<float>(std::sin(t * 2.6)) * 2.8f;
        float scale_x = 1.0f + static_cast<float>(std::sin(t * 2.6)) * 0.02f;
        float scale_y = 1.0f - static_cast<float>(std::sin(t * 2.6)) * 0.02f;
        float shake_x = 0.0f;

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

        const float cx = static_cast<float>(w) * 0.5f + shake_x;
        const float bottom_y = static_cast<float>(kCanvasTopBubble + g_pet.cfg.pet_size - 6);
        const float bw = body_size * 0.78f * scale_x;
        const float bh = body_size * 0.72f * scale_y;
        const float bx = cx - bw * 0.5f;
        const float by = bottom_y - bh + bounce_y;

        // 地面柔和投影
        {
            Gdiplus::SolidBrush shadow(Gdiplus::Color(48, 18, 24, 20));
            const float sw = bw * 0.76f;
            g.FillEllipse(&shadow, cx - sw * 0.5f, bottom_y - 6.0f, sw, 11.0f);
        }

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

        if (blinking || trig == "love" || trig == "chat_happy") {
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
            Gdiplus::RectF layout(0.0f, 0.0f, static_cast<float>(w - 28), 64.0f);
            Gdiplus::RectF measured;
            g.MeasureString(wb.c_str(), -1, &bfont, layout, &measured);

            const float pad_x = 12.0f;
            const float pad_y = 7.0f;
            const float pill_w = (std::min)(static_cast<float>(w - 12), (std::max)(72.0f, measured.Width + pad_x * 2.0f));
            const float pill_h = (std::min)(68.0f, (std::max)(28.0f, measured.Height + pad_y * 2.0f));
            const float px = (static_cast<float>(w) - pill_w) * 0.5f;
            const float py = (std::max)(6.0f, by - pill_h - 16.0f);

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

    if (reply.config_changed) {
        SaveConfigAndBroadcast();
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
                12, 12, 356, 200, hwnd,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChatHistory)), g_pet.hinst, nullptr);
            HWND input = CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL,
                12, 222, 276, 28, hwnd,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChatInput)), g_pet.hinst, nullptr);
            HWND send = CreateWindowExW(
                0, L"BUTTON", L"\x53D1\x9001",
                WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON,
                296, 222, 72, 28, hwnd,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChatSend)), g_pet.hinst, nullptr);
            if (g_pet.ui_font) {
                SendMessageW(hist, WM_SETFONT, reinterpret_cast<WPARAM>(g_pet.ui_font), TRUE);
                SendMessageW(input, WM_SETFONT, reinterpret_cast<WPARAM>(g_pet.ui_font), TRUE);
                SendMessageW(send, WM_SETFONT, reinterpret_cast<WPARAM>(g_pet.ui_font), TRUE);
            }
            if (g_pet.chat_transcript.empty()) {
                const PetStyleSpec& st = FindPetStyle(g_pet.cfg.pet_style);
                AppendChatLine(Utf8ToW(st.name),
                               Utf8ToW("你好呀！直接跟我说「今天打了多少字」「换樱花」「竖排」「别乱跑」「关掉联想词」或「记一下愿望：…」就能当场生效～"));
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
    const int cw = 396;
    const int ch = 300;
    int cx = g_pet.win_x - cw + 20;
    if (cx < work.left + 12) cx = g_pet.win_x + g_pet.win_w - 20;
    cx = (std::max)(static_cast<int>(work.left + 8), (std::min)(static_cast<int>(work.right - cw - 8), cx));
    int cy = g_pet.win_y + g_pet.win_h - ch;
    cy = (std::max)(static_cast<int>(work.top + 8), (std::min)(static_cast<int>(work.bottom - ch - 8), cy));

    g_pet.chat_hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
        kChatWindowClass,
        Utf8ToW("和松萝桌宠聊天 · 自然语言改设置").c_str(),
        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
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
    char stats_line[160]{};
    std::snprintf(stats_line, sizeof(stats_line),
                  "今日 %d 字 · %s", d.chars, g_pet.emotion.HeartsUtf8().c_str());

    AppendMenuW(menu, MF_STRING | MF_DISABLED, kMenuStats, Utf8ToW(stats_line).c_str());
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kMenuChat, Utf8ToW("💬 和桌宠聊天（改设置 / 查统计 / 愿望单）").c_str());

    HMENU style_menu = CreatePopupMenu();
    const auto& styles = AllPetStyles();
    for (size_t i = 0; i < styles.size(); ++i) {
        UINT flags = MF_STRING | (g_pet.cfg.pet_style == styles[i].id ? MF_CHECKED : MF_UNCHECKED);
        AppendMenuW(style_menu, flags, kMenuStyleBase + static_cast<UINT>(i),
                    Utf8ToW(styles[i].name + " — " + styles[i].tagline).c_str());
    }
    AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(style_menu), Utf8ToW("🎨 切换形象").c_str());

    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_quiet ? MF_CHECKED : MF_UNCHECKED),
                kMenuQuiet, Utf8ToW("安静模式（不主动冒泡说话）").c_str());
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_follow_mouse ? MF_CHECKED : MF_UNCHECKED),
                kMenuFollowMouse, Utf8ToW("目光跟随鼠标").c_str());
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_roam ? MF_CHECKED : MF_UNCHECKED),
                kMenuRoam, Utf8ToW("空闲时偶尔溜达").c_str());
    AppendMenuW(menu, MF_STRING | (g_pet.cfg.pet_break_reminder ? MF_CHECKED : MF_UNCHECKED),
                kMenuBreakReminder, Utf8ToW("连续打字 45 分钟休息提醒").c_str());

    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kMenuShowHide,
                Utf8ToW(g_pet.visible ? "暂时藏起桌宠" : "唤出桌宠").c_str());
    AppendMenuW(menu, MF_STRING, kMenuResetPos, Utf8ToW("回到右下角默认位置").c_str());
    AppendMenuW(menu, MF_STRING, kMenuSettings, Utf8ToW("⚙️ 打开松萝设置中心").c_str());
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
        g_pet.cfg.pet_style = styles[cmd - kMenuStyleBase].id;
        SaveConfigAndBroadcast();
        ShowBubble("换新装啦！", "✨", "love", 2.8);
        RenderPetFrame();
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
    } else if (cmd == kMenuShowHide) {
        g_pet.visible = !g_pet.visible;
        ShowWindow(hwnd, g_pet.visible ? SW_SHOWNOACTIVATE : SW_HIDE);
        if (g_pet.visible) RenderPetFrame();
    } else if (cmd == kMenuResetPos) {
        ResetPetToDefaultCorner();
        g_pet.cfg.pet_x = g_pet.win_x;
        g_pet.cfg.pet_y = g_pet.win_y;
        SaveConfigAndBroadcast();
        RenderPetFrame();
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
            g_pet.last_commit_bounce = now;
            g_pet.roaming = false;
            g_pet.observer.NoteCommit(now);
            g_pet.stats.RecordCommit(today, static_cast<int>(p.arg1), static_cast<int>(p.arg2), now);
            g_pet.state_dirty = true;
            break;
        }
        case PetIpcEventType::kDelete: {
            g_pet.last_typing_secs = now;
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
            ShowBubble("我在这儿呢～", "✨", "welcome", 2.4);
            break;
        case PetIpcEventType::kOpenChat:
            g_pet.visible = true;
            ShowWindow(g_pet.hwnd, SW_SHOWNOACTIVATE);
            OpenChatWindow();
            break;
        case PetIpcEventType::kReloadConfig: {
            g_pet.cfg = LoadConfigFromPath(GetConfigFilePathUtf8());
            RecomputeWindowSize();
            if (!g_pet.cfg.pet_enabled) {
                PersistPetState(true);
                DestroyWindow(g_pet.hwnd);
                return;
            }
            ClampPetPositionToWorkArea();
            break;
        }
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
    const bool over_body = std::fabs(dx) <= (g_pet.cfg.pet_size * 0.45) &&
                           std::fabs(dy) <= (g_pet.cfg.pet_size * 0.45);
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

    // 空闲漫步（用户不在打字/拖拽/对话时偶尔小幅度散步）
    if (g_pet.cfg.pet_roam && !g_pet.dragging && !over_body &&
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
    } else {
        g_pet.roaming = false;
    }

    const bool has_anim = g_pet.roaming ||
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
                if (g_pet.visible) RenderPetFrame();
            } else if (lParam == WM_LBUTTONDBLCLK) {
                OpenChatWindow();
            }
            return 0;

        case WM_NCHITTEST: {
            POINT pt{static_cast<short>(LOWORD(lParam)), static_cast<short>(HIWORD(lParam))};
            ScreenToClient(hwnd, &pt);
            const RECT body = PetBodyLocalRect();
            if (PtInRect(&body, pt)) return HTCLIENT;
            return HTTRANSPARENT;
        }

        case WM_LBUTTONDOWN: {
            SetCapture(hwnd);
            g_pet.dragging = true;
            g_pet.drag_moved = false;
            g_pet.roaming = false;
            GetCursorPos(&g_pet.drag_start_screen);
            g_pet.drag_start_win_x = g_pet.win_x;
            g_pet.drag_start_win_y = g_pet.win_y;
            g_pet.emotion.OnTouched(NowSecs());
            return 0;
        }

        case WM_MOUSEMOVE: {
            if (g_pet.dragging) {
                POINT cur{};
                GetCursorPos(&cur);
                const int dx = cur.x - g_pet.drag_start_screen.x;
                const int dy = cur.y - g_pet.drag_start_screen.y;
                if (std::abs(dx) > 4 || std::abs(dy) > 4) {
                    g_pet.drag_moved = true;
                }
                g_pet.win_x = g_pet.drag_start_win_x + dx;
                g_pet.win_y = g_pet.drag_start_win_y + dy;
                ClampPetPositionToWorkArea();
                RenderPetFrame();
            }
            return 0;
        }

        case WM_LBUTTONUP: {
            if (g_pet.dragging) {
                ReleaseCapture();
                g_pet.dragging = false;
                if (g_pet.drag_moved) {
                    g_pet.cfg.pet_x = g_pet.win_x;
                    g_pet.cfg.pet_y = g_pet.win_y;
                    SaveConfigToPath(GetConfigFilePathUtf8(), g_pet.cfg);
                } else {
                    // 未拖动：上半部分摸头，下半部分戳一戳
                    POINT pt{static_cast<short>(LOWORD(lParam)), static_cast<short>(HIWORD(lParam))};
                    const RECT body = PetBodyLocalRect();
                    const int mid_y = (body.top + body.bottom) / 2;
                    const double now = NowSecs();
                    if (pt.y <= mid_y) {
                        ApplyReaction(g_pet.emotion.OnPetted(now));
                    } else {
                        ApplyReaction(g_pet.emotion.OnPoked(now));
                    }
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
    g_pet.emotion.ApplyDailyDecay(FormatDayKeyUtc(CurrentUnixSecs()));

    NONCLIENTMETRICSW ncm{};
    ncm.cbSize = sizeof(ncm);
    if (SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(ncm), &ncm, 0)) {
        g_pet.ui_font = CreateFontIndirectW(&ncm.lfMessageFont);
    }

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
        if (!g_pet.cfg.pet_quiet) {
            ShowBubble("松萝桌宠来陪你打字啦～双击我可以聊天改设置", "🌿", "welcome", 4.5);
        }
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

    if (g_pet.ui_font) DeleteObject(g_pet.ui_font);
    Gdiplus::GdiplusShutdown(gdi_token);
    if (mutex) CloseHandle(mutex);
    return 0;
}
