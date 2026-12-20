// Liana Windows 候选窗与轻提示条实现
#include "candidate_window.h"

#include <dwmapi.h>
#include <objidl.h>
#include <gdiplus.h>
#include <algorithm>
#include <cmath>

#include "candidate_layout.h"
#include "edit_session.h"
#include "theme_palette.h"

namespace liana {

namespace {

constexpr wchar_t kCandClassName[] = L"LianaCandidateWindowClass";
constexpr wchar_t kToastClassName[] = L"LianaToastWindowClass";
constexpr UINT_PTR kTimerToastHide = 101;
constexpr UINT_PTR kTimerPauseRerank = 102;
constexpr UINT kCmdPin = 40001;
constexpr UINT kCmdBan = 40002;
constexpr UINT kCmdOpenSettings = 40003;

Gdiplus::Color ToGdip(const ColorARGB& c) {
    return Gdiplus::Color(c.a, c.r, c.g, c.b);
}

void AddRoundedRectPath(Gdiplus::GraphicsPath& path,
                        Gdiplus::REAL x, Gdiplus::REAL y,
                        Gdiplus::REAL w, Gdiplus::REAL h,
                        Gdiplus::REAL r) {
    if (r <= 0.5f) {
        path.AddRectangle(Gdiplus::RectF(x, y, w, h));
        return;
    }
    const Gdiplus::REAL d = (std::min)(r * 2.0f, (std::min)(w, h));
    path.AddArc(x, y, d, d, 180.0f, 90.0f);
    path.AddArc(x + w - d, y, d, d, 270.0f, 90.0f);
    path.AddArc(x + w - d, y + h - d, d, d, 0.0f, 90.0f);
    path.AddArc(x, y + h - d, d, d, 90.0f, 90.0f);
    path.CloseFigure();
}

void ApplyWin11RoundedCorners(HWND hwnd) {
    // DWMWA_WINDOW_CORNER_PREFERENCE = 33, DWMWCP_ROUND = 2
    const DWORD pref = 2;
    DwmSetWindowAttribute(hwnd, 33, &pref, sizeof(pref));
}

bool ShouldShowComment(const CandidateItem& item) {
    if (item.comment.empty()) return false;
    if (item.reading == "exact") return false;
    return true;
}

std::wstring ChooseUiFontFamily() {
    return L"Microsoft YaHei UI";
}

}  // namespace

CandidateWindow::CandidateWindow() = default;

CandidateWindow::~CandidateWindow() {
    Destroy();
}

bool CandidateWindow::IsSystemDarkMode() {
    HKEY hkey = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER,
                      L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                      0, KEY_READ, &hkey) != ERROR_SUCCESS) {
        return false;
    }
    DWORD val = 1;
    DWORD cb = sizeof(val);
    const LONG rc = RegQueryValueExW(hkey, L"AppsUseLightTheme", nullptr, nullptr,
                                     reinterpret_cast<LPBYTE>(&val), &cb);
    RegCloseKey(hkey);
    return rc == ERROR_SUCCESS && val == 0;
}

int CandidateWindow::GetWindowDpi(HWND hwnd) const {
    using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
    static GetDpiForWindowFn fn = reinterpret_cast<GetDpiForWindowFn>(
        GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow"));
    if (fn && hwnd) {
        const UINT dpi = fn(hwnd);
        if (dpi >= 96) return static_cast<int>(dpi);
    }
    HDC hdc = GetDC(hwnd);
    const int dpi = hdc ? GetDeviceCaps(hdc, LOGPIXELSX) : 96;
    if (hdc) ReleaseDC(hwnd, hdc);
    return dpi >= 96 ? dpi : 96;
}

bool CandidateWindow::Create(HINSTANCE hinst, CandidateUiCallbacks callbacks) {
    hinst_ = hinst;
    cb_ = std::move(callbacks);

    if (!gdiplus_started_) {
        Gdiplus::GdiplusStartupInput input;
        if (Gdiplus::GdiplusStartup(&gdiplus_token_, &input, nullptr) == Gdiplus::Ok) {
            gdiplus_started_ = true;
        }
    }

    msg_config_reload_ = RegisterWindowMessageW(L"LianaConfigReload");
    msg_dict_reload_ = RegisterWindowMessageW(L"LianaDictReload");

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW | CS_DROPSHADOW;
    wc.lpfnWndProc = CandWndProc;
    wc.hInstance = hinst_;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.lpszClassName = kCandClassName;
    RegisterClassExW(&wc);

    WNDCLASSEXW tc{};
    tc.cbSize = sizeof(tc);
    tc.style = CS_HREDRAW | CS_VREDRAW | CS_DROPSHADOW;
    tc.lpfnWndProc = ToastWndProc;
    tc.hInstance = hinst_;
    tc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    tc.lpszClassName = kToastClassName;
    RegisterClassExW(&tc);

    const DWORD ex_style = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
    hwnd_cand_ = CreateWindowExW(ex_style, kCandClassName, L"", WS_POPUP,
                                 0, 0, 1, 1, nullptr, nullptr, hinst_, this);
    hwnd_toast_ = CreateWindowExW(ex_style, kToastClassName, L"", WS_POPUP,
                                  0, 0, 1, 1, nullptr, nullptr, hinst_, this);
    if (hwnd_cand_) ApplyWin11RoundedCorners(hwnd_cand_);
    if (hwnd_toast_) ApplyWin11RoundedCorners(hwnd_toast_);
    return hwnd_cand_ != nullptr;
}

void CandidateWindow::Destroy() {
    CancelPauseTimer();
    if (hwnd_toast_) {
        KillTimer(hwnd_toast_, kTimerToastHide);
        DestroyWindow(hwnd_toast_);
        hwnd_toast_ = nullptr;
    }
    if (hwnd_cand_) {
        DestroyWindow(hwnd_cand_);
        hwnd_cand_ = nullptr;
    }
    if (gdiplus_started_) {
        Gdiplus::GdiplusShutdown(gdiplus_token_);
        gdiplus_started_ = false;
    }
}

void CandidateWindow::ArmPauseTimer() {
    if (hwnd_cand_) {
        SetTimer(hwnd_cand_, kTimerPauseRerank, 320, nullptr);
    }
}

void CandidateWindow::CancelPauseTimer() {
    if (hwnd_cand_) {
        KillTimer(hwnd_cand_, kTimerPauseRerank);
    }
}

void CandidateWindow::Hide() {
    CancelPauseTimer();
    vm_.visible = false;
    hit_boxes_.clear();
    hover_slot_ = -1;
    if (hwnd_cand_) {
        ShowWindow(hwnd_cand_, SW_HIDE);
    }
}

void CandidateWindow::HideToast() {
    if (hwnd_toast_) {
        KillTimer(hwnd_toast_, kTimerToastHide);
        ShowWindow(hwnd_toast_, SW_HIDE);
    }
}

void CandidateWindow::PositionNearRect(HWND hwnd, int w, int h, const RECT& anchor, bool above_fallback) {
    if (!hwnd) return;
    POINT pt{anchor.left, anchor.bottom};
    HMONITOR mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    RECT work{0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)};
    if (mon && GetMonitorInfoW(mon, &mi)) {
        work = mi.rcWork;
    }

    const int gap = MulDiv(6, GetWindowDpi(hwnd), 96);
    const LayRect lay_anchor{anchor.left, anchor.top, anchor.right, anchor.bottom};
    const LayRect lay_work{work.left, work.top, work.right, work.bottom};
    const LayPoint pos = PlaceNearCaret(lay_anchor, w, h, lay_work, gap, above_fallback);
    SetWindowPos(hwnd, HWND_TOPMOST, pos.x, pos.y, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

void CandidateWindow::Update(const CandidateViewModel& vm, const LianaConfig& cfg, const RECT& caret_rect) {
    vm_ = vm;
    cfg_ = cfg;
    hover_slot_ = -1;
    if (!hwnd_cand_ || !vm_.visible || (vm_.page_items.empty() && vm_.preedit.empty())) {
        Hide();
        return;
    }

    // 候选窗最大宽度不超过当前屏幕工作区，避免超长候选把整窗撑出屏幕。
    POINT anchor_pt{caret_rect.left, caret_rect.bottom};
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    const HMONITOR mon = MonitorFromPoint(anchor_pt, MONITOR_DEFAULTTONEAREST);
    int max_w = 0;
    if (mon && GetMonitorInfoW(mon, &mi)) {
        const int gap = MulDiv(6, GetWindowDpi(hwnd_cand_), 96);
        max_w = (std::max)(MulDiv(120, GetWindowDpi(hwnd_cand_), 96),
                           static_cast<int>(mi.rcWork.right - mi.rcWork.left - gap * 2));
    }
    int w = 0, h = 0;
    MeasureAndLayout(&w, &h, max_w);
    cand_w_ = w;
    cand_h_ = h;
    PositionNearRect(hwnd_cand_, w, h, caret_rect, true);
    InvalidateRect(hwnd_cand_, nullptr, FALSE);
    UpdateWindow(hwnd_cand_);
}

void CandidateWindow::ShowToast(const std::string& utf8_text, const LianaConfig& cfg, const RECT& anchor_rect) {
    if (!hwnd_toast_ || utf8_text.empty()) return;
    cfg_ = cfg;
    toast_text_ = Utf8ToUtf16(utf8_text);

    const int dpi = GetWindowDpi(hwnd_toast_);
    const float scale = static_cast<float>(dpi) / 96.0f;

    HDC hdc = GetDC(hwnd_toast_);
    Gdiplus::Graphics g(hdc);
    Gdiplus::Font font(ChooseUiFontFamily().c_str(), 13.0f * scale, Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
    Gdiplus::RectF bounds;
    g.MeasureString(toast_text_.c_str(), -1, &font, Gdiplus::PointF(0, 0), &bounds);
    ReleaseDC(hwnd_toast_, hdc);

    const int pad_x = static_cast<int>(std::ceil(14.0f * scale));
    const int pad_y = static_cast<int>(std::ceil(7.0f * scale));
    toast_w_ = (std::max)(static_cast<int>(std::ceil(bounds.Width)) + pad_x * 2,
                        static_cast<int>(std::ceil(44.0f * scale)));
    toast_h_ = static_cast<int>(std::ceil(bounds.Height)) + pad_y * 2;

    PositionNearRect(hwnd_toast_, toast_w_, toast_h_, anchor_rect, true);
    InvalidateRect(hwnd_toast_, nullptr, FALSE);
    UpdateWindow(hwnd_toast_);
    SetTimer(hwnd_toast_, kTimerToastHide, 1400, nullptr);
}

void CandidateWindow::MeasureAndLayout(int* out_w, int* out_h, int max_w) {
    hit_boxes_.clear();
    const int dpi = GetWindowDpi(hwnd_cand_);
    const float scale = static_cast<float>(dpi) / 96.0f;

    HDC hdc = GetDC(hwnd_cand_);
    Gdiplus::Graphics g(hdc);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintClearTypeGridFit);

    const std::wstring fam = ChooseUiFontFamily();
    const float cand_px = static_cast<float>(cfg_.font_size) * scale;
    const float small_px = (std::max)(11.0f, static_cast<float>(cfg_.font_size) * 0.78f) * scale;

    Gdiplus::Font cand_font(fam.c_str(), cand_px, Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
    Gdiplus::Font preedit_font(fam.c_str(), small_px * 1.05f, Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
    Gdiplus::Font small_font(fam.c_str(), small_px, Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
    Gdiplus::StringFormat fmt(Gdiplus::StringFormat::GenericTypographic());

    auto measure = [&](const std::wstring& s, const Gdiplus::Font& f) -> Gdiplus::SizeF {
        if (s.empty()) return {0.0f, f.GetHeight(&g)};
        Gdiplus::RectF r;
        g.MeasureString(s.c_str(), static_cast<INT>(s.size()), &f, Gdiplus::PointF(0, 0), &fmt, &r);
        return {std::ceil(r.Width), std::ceil(r.Height)};
    };

    const float pad_x = 12.0f * scale;
    const float pad_y = 9.0f * scale;
    const float item_pad_x = 8.0f * scale;
    const float item_pad_y = 4.0f * scale;
    const float item_gap = 6.0f * scale;

    // 1. 顶行（模式徽章 + 预编辑串 + EN 标记 + 页码）
    const std::wstring badge_w = Utf8ToUtf16(vm_.mode_badge);
    const std::wstring preedit_w = Utf8ToUtf16(vm_.preedit);
    std::wstring page_w;
    if (!vm_.is_prediction && vm_.total_pages > 1) {
        page_w = std::to_wstring(vm_.page_index + 1) + L"/" + std::to_wstring(vm_.total_pages);
    }

    const auto badge_sz = measure(badge_w, small_font);
    const auto preedit_sz = measure(preedit_w, preedit_font);
    const auto page_sz = measure(page_w, small_font);
    const float header_h = (std::max)(badge_sz.Height + 6.0f * scale, preedit_sz.Height + 2.0f * scale);
    float header_w = badge_sz.Width + 14.0f * scale + 8.0f * scale + preedit_sz.Width;
    if (vm_.target_en_active && !vm_.is_prediction) {
        header_w += 34.0f * scale;
    }
    if (!page_w.empty()) {
        header_w += 14.0f * scale + page_sz.Width;
    }

    // 2. 候选区
    const float cand_row_h = std::ceil(cand_font.GetHeight(&g)) + item_pad_y * 2.0f;
    const float list_top = pad_y + header_h + 7.0f * scale;

    float content_w = header_w;
    float content_bottom = list_top;

    if (cfg_.horizontal_candidates) {
        float x = pad_x;
        for (size_t i = 0; i < vm_.page_items.size(); ++i) {
            const auto& item = vm_.page_items[i];
            const std::wstring num_w = std::to_wstring(i + 1) + L".";
            const std::wstring txt_w = Utf8ToUtf16(item.text);
            const std::wstring cmt_w = ShouldShowComment(item) ? Utf8ToUtf16(item.comment) : L"";

            const auto num_sz = measure(num_w, small_font);
            const auto txt_sz = measure(txt_w, cand_font);
            float iw = item_pad_x * 2.0f + num_sz.Width + 4.0f * scale + txt_sz.Width;
            if (!cmt_w.empty()) {
                iw += 5.0f * scale + measure(cmt_w, small_font).Width;
            }
            RECT rc{
                static_cast<LONG>(std::floor(x)),
                static_cast<LONG>(std::floor(list_top)),
                static_cast<LONG>(std::ceil(x + iw)),
                static_cast<LONG>(std::ceil(list_top + cand_row_h))
            };
            hit_boxes_.push_back({static_cast<int>(i), rc});
            x += iw + item_gap;
        }
        const float row_total = vm_.page_items.empty() ? 0.0f : (x - item_gap - pad_x);
        content_w = (std::max)(content_w, row_total);
        content_bottom = vm_.page_items.empty() ? list_top : (list_top + cand_row_h);
    } else {
        float max_item_w = content_w;
        std::vector<float> widths;
        widths.reserve(vm_.page_items.size());
        for (size_t i = 0; i < vm_.page_items.size(); ++i) {
            const auto& item = vm_.page_items[i];
            const std::wstring num_w = std::to_wstring(i + 1) + L".";
            const std::wstring txt_w = Utf8ToUtf16(item.text);
            const std::wstring cmt_w = ShouldShowComment(item) ? Utf8ToUtf16(item.comment) : L"";
            float iw = item_pad_x * 2.0f + measure(num_w, small_font).Width + 6.0f * scale +
                       measure(txt_w, cand_font).Width;
            if (!cmt_w.empty()) {
                iw += 8.0f * scale + measure(cmt_w, small_font).Width;
            }
            widths.push_back(iw);
            max_item_w = (std::max)(max_item_w, iw);
        }
        content_w = max_item_w;
        float y = list_top;
        for (size_t i = 0; i < vm_.page_items.size(); ++i) {
            RECT rc{
                static_cast<LONG>(std::floor(pad_x)),
                static_cast<LONG>(std::floor(y)),
                static_cast<LONG>(std::ceil(pad_x + content_w)),
                static_cast<LONG>(std::ceil(y + cand_row_h))
            };
            hit_boxes_.push_back({static_cast<int>(i), rc});
            y += cand_row_h + 2.0f * scale;
        }
        content_bottom = vm_.page_items.empty() ? list_top : (y - 2.0f * scale);
    }

    // 3. 可选离线译文行
    if (!vm_.translation.empty()) {
        const std::wstring tr_w = L"\x21B3 " + Utf8ToUtf16(vm_.translation);
        const auto tr_sz = measure(tr_w, small_font);
        content_w = (std::max)(content_w, tr_sz.Width);
        content_bottom += 6.0f * scale + tr_sz.Height;
    }

    ReleaseDC(hwnd_cand_, hdc);

    *out_w = (std::max)(static_cast<int>(std::ceil(content_w + pad_x * 2.0f)),
                      static_cast<int>(std::ceil(120.0f * scale)));
    if (max_w > 0 && *out_w > max_w) *out_w = max_w;
    *out_h = static_cast<int>(std::ceil(content_bottom + pad_y));
}

void CandidateWindow::PaintCandidates(HDC hdc) {
    if (cand_w_ <= 0 || cand_h_ <= 0) return;

    // 双缓冲防闪烁
    HDC mem = CreateCompatibleDC(hdc);
    HBITMAP bmp = CreateCompatibleBitmap(hdc, cand_w_, cand_h_);
    HGDIOBJ old_bmp = SelectObject(mem, bmp);

    const bool dark = (cfg_.theme == "dark") ||
                      (cfg_.theme == "system" && IsSystemDarkMode());
    const CandidatePalette& pal = ResolvePalette(cfg_.colorway, dark);

    const int dpi = GetWindowDpi(hwnd_cand_);
    const float scale = static_cast<float>(dpi) / 96.0f;

    Gdiplus::Graphics g(mem);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintClearTypeGridFit);

    // 卡片背景与边框
    Gdiplus::SolidBrush bg_brush(ToGdip(pal.surface));
    g.FillRectangle(&bg_brush, 0, 0, cand_w_, cand_h_);
    Gdiplus::Pen border_pen(ToGdip(pal.border), 1.0f);
    g.DrawRectangle(&border_pen, 0.5f, 0.5f, static_cast<float>(cand_w_) - 1.5f,
                    static_cast<float>(cand_h_) - 1.5f);

    const std::wstring fam = ChooseUiFontFamily();
    const float cand_px = static_cast<float>(cfg_.font_size) * scale;
    const float small_px = (std::max)(11.0f, static_cast<float>(cfg_.font_size) * 0.78f) * scale;

    Gdiplus::Font cand_font(fam.c_str(), cand_px, Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
    Gdiplus::Font cand_bold(fam.c_str(), cand_px, Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
    Gdiplus::Font preedit_font(fam.c_str(), small_px * 1.05f, Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
    Gdiplus::Font small_font(fam.c_str(), small_px, Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
    Gdiplus::StringFormat fmt(Gdiplus::StringFormat::GenericTypographic());

    auto measure = [&](const std::wstring& s, const Gdiplus::Font& f) -> Gdiplus::SizeF {
        if (s.empty()) return {0.0f, f.GetHeight(&g)};
        Gdiplus::RectF r;
        g.MeasureString(s.c_str(), static_cast<INT>(s.size()), &f, Gdiplus::PointF(0, 0), &fmt, &r);
        return {std::ceil(r.Width), std::ceil(r.Height)};
    };

    const float pad_x = 12.0f * scale;
    const float pad_y = 9.0f * scale;
    const float item_pad_x = 8.0f * scale;

    // 1. 绘制顶行徽章 + 预编辑 + 页码
    const std::wstring badge_w = Utf8ToUtf16(vm_.mode_badge);
    const std::wstring preedit_w = Utf8ToUtf16(vm_.preedit);
    const auto badge_sz = measure(badge_w, small_font);
    const auto preedit_sz = measure(preedit_w, preedit_font);
    const float header_h = (std::max)(badge_sz.Height + 6.0f * scale, preedit_sz.Height + 2.0f * scale);

    float hx = pad_x;
    {
        const float bw = badge_sz.Width + 12.0f * scale;
        const float bh = badge_sz.Height + 4.0f * scale;
        const float by = pad_y + (header_h - bh) * 0.5f;
        Gdiplus::GraphicsPath bp;
        AddRoundedRectPath(bp, hx, by, bw, bh, 5.0f * scale);
        Gdiplus::SolidBrush bfill(ToGdip(pal.badge_surface));
        g.FillPath(&bfill, &bp);
        Gdiplus::SolidBrush btxt(ToGdip(pal.badge_text));
        g.DrawString(badge_w.c_str(), static_cast<INT>(badge_w.size()), &small_font,
                     Gdiplus::PointF(hx + 6.0f * scale, by + 2.0f * scale), &fmt, &btxt);
        hx += bw + 8.0f * scale;
    }

    if (!preedit_w.empty()) {
        Gdiplus::SolidBrush pbrush(ToGdip(pal.preedit_text));
        g.DrawString(preedit_w.c_str(), static_cast<INT>(preedit_w.size()), &preedit_font,
                     Gdiplus::PointF(hx, pad_y + (header_h - preedit_sz.Height) * 0.5f), &fmt, &pbrush);
        hx += preedit_sz.Width + 8.0f * scale;
    }

    if (vm_.target_en_active && !vm_.is_prediction) {
        const std::wstring en_w = L"EN";
        const auto en_sz = measure(en_w, small_font);
        const float bw = en_sz.Width + 10.0f * scale;
        const float bh = en_sz.Height + 4.0f * scale;
        const float by = pad_y + (header_h - bh) * 0.5f;
        Gdiplus::GraphicsPath ep;
        AddRoundedRectPath(ep, hx, by, bw, bh, 4.0f * scale);
        Gdiplus::SolidBrush efill(ToGdip(pal.accent_surface));
        g.FillPath(&efill, &ep);
        Gdiplus::SolidBrush etxt(ToGdip(pal.accent_text));
        g.DrawString(en_w.c_str(), static_cast<INT>(en_w.size()), &small_font,
                     Gdiplus::PointF(hx + 5.0f * scale, by + 2.0f * scale), &fmt, &etxt);
    }

    if (!vm_.is_prediction && vm_.total_pages > 1) {
        const std::wstring page_w = std::to_wstring(vm_.page_index + 1) + L"/" + std::to_wstring(vm_.total_pages);
        const auto page_sz = measure(page_w, small_font);
        Gdiplus::SolidBrush sbrush(ToGdip(pal.secondary_text));
        g.DrawString(page_w.c_str(), static_cast<INT>(page_w.size()), &small_font,
                     Gdiplus::PointF(static_cast<float>(cand_w_) - pad_x - page_sz.Width,
                                     pad_y + (header_h - page_sz.Height) * 0.5f),
                     &fmt, &sbrush);
    }

    // 细分隔线
    const float div_y = pad_y + header_h + 3.5f * scale;
    Gdiplus::Pen div_pen(ToGdip(pal.divider), 1.0f);
    g.DrawLine(&div_pen, pad_x, div_y, static_cast<float>(cand_w_) - pad_x, div_y);

    // 2. 绘制候选条目
    Gdiplus::SolidBrush text_brush(ToGdip(pal.text));
    Gdiplus::SolidBrush sec_brush(ToGdip(pal.secondary_text));
    Gdiplus::SolidBrush accent_fill(ToGdip(pal.accent_surface));
    Gdiplus::SolidBrush accent_txt(ToGdip(pal.accent_text));
    Gdiplus::SolidBrush hover_fill(Gdiplus::Color(28, pal.accent.r, pal.accent.g, pal.accent.b));

    for (size_t i = 0; i < hit_boxes_.size() && i < vm_.page_items.size(); ++i) {
        const RECT& rc = hit_boxes_[i].rect;
        const auto& item = vm_.page_items[i];
        const bool selected = (static_cast<int>(i) == vm_.highlight_in_page);
        const bool hovered = (static_cast<int>(i) == hover_slot_);

        if (selected || hovered) {
            Gdiplus::GraphicsPath cp;
            AddRoundedRectPath(cp, static_cast<float>(rc.left), static_cast<float>(rc.top),
                               static_cast<float>(rc.right - rc.left),
                               static_cast<float>(rc.bottom - rc.top), 7.0f * scale);
            g.FillPath(selected ? &accent_fill : &hover_fill, &cp);
        }

        const std::wstring num_w = std::to_wstring(i + 1) + L".";
        const std::wstring txt_w = Utf8ToUtf16(item.text);
        const std::wstring cmt_w = ShouldShowComment(item) ? Utf8ToUtf16(item.comment) : L"";

        const auto num_sz = measure(num_w, small_font);
        const auto txt_sz = measure(txt_w, selected ? cand_bold : cand_font);
        const float row_h = static_cast<float>(rc.bottom - rc.top);

        float cx = static_cast<float>(rc.left) + item_pad_x;
        g.DrawString(num_w.c_str(), static_cast<INT>(num_w.size()), &small_font,
                     Gdiplus::PointF(cx, static_cast<float>(rc.top) + (row_h - num_sz.Height) * 0.5f),
                     &fmt, selected ? &accent_txt : &sec_brush);
        cx += num_sz.Width + 4.0f * scale;

        g.DrawString(txt_w.c_str(), static_cast<INT>(txt_w.size()),
                     selected ? &cand_bold : &cand_font,
                     Gdiplus::PointF(cx, static_cast<float>(rc.top) + (row_h - txt_sz.Height) * 0.5f),
                     &fmt, selected ? &accent_txt : &text_brush);
        cx += txt_sz.Width;

        if (!cmt_w.empty()) {
            const auto cmt_sz = measure(cmt_w, small_font);
            cx += 5.0f * scale;
            g.DrawString(cmt_w.c_str(), static_cast<INT>(cmt_w.size()), &small_font,
                         Gdiplus::PointF(cx, static_cast<float>(rc.top) + (row_h - cmt_sz.Height) * 0.5f),
                         &fmt, &sec_brush);
        }
    }

    // 3. 可选离线译文行
    if (!vm_.translation.empty()) {
        const std::wstring tr_w = L"\x21B3 " + Utf8ToUtf16(vm_.translation);
        const auto tr_sz = measure(tr_w, small_font);
        g.DrawString(tr_w.c_str(), static_cast<INT>(tr_w.size()), &small_font,
                     Gdiplus::PointF(pad_x, static_cast<float>(cand_h_) - pad_y - tr_sz.Height),
                     &fmt, &sec_brush);
    }

    BitBlt(hdc, 0, 0, cand_w_, cand_h_, mem, 0, 0, SRCCOPY);
    SelectObject(mem, old_bmp);
    DeleteObject(bmp);
    DeleteDC(mem);
}

void CandidateWindow::PaintToast(HDC hdc) {
    if (toast_w_ <= 0 || toast_h_ <= 0) return;

    HDC mem = CreateCompatibleDC(hdc);
    HBITMAP bmp = CreateCompatibleBitmap(hdc, toast_w_, toast_h_);
    HGDIOBJ old_bmp = SelectObject(mem, bmp);

    const bool dark = (cfg_.theme == "dark") ||
                      (cfg_.theme == "system" && IsSystemDarkMode());
    const CandidatePalette& pal = ResolvePalette(cfg_.colorway, dark);
    const int dpi = GetWindowDpi(hwnd_toast_);
    const float scale = static_cast<float>(dpi) / 96.0f;

    Gdiplus::Graphics g(mem);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintClearTypeGridFit);

    Gdiplus::SolidBrush bg_brush(ToGdip(pal.surface));
    g.FillRectangle(&bg_brush, 0, 0, toast_w_, toast_h_);
    Gdiplus::Pen border_pen(ToGdip(pal.accent), 1.2f);
    g.DrawRectangle(&border_pen, 0.5f, 0.5f, static_cast<float>(toast_w_) - 1.5f,
                    static_cast<float>(toast_h_) - 1.5f);

    Gdiplus::Font font(ChooseUiFontFamily().c_str(), 13.0f * scale, Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
    Gdiplus::StringFormat fmt;
    fmt.SetAlignment(Gdiplus::StringAlignmentCenter);
    fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
    Gdiplus::SolidBrush txt_brush(ToGdip(pal.accent_text));
    g.DrawString(toast_text_.c_str(), static_cast<INT>(toast_text_.size()), &font,
                 Gdiplus::RectF(0, 0, static_cast<float>(toast_w_), static_cast<float>(toast_h_)),
                 &fmt, &txt_brush);

    BitBlt(hdc, 0, 0, toast_w_, toast_h_, mem, 0, 0, SRCCOPY);
    SelectObject(mem, old_bmp);
    DeleteObject(bmp);
    DeleteDC(mem);
}

int CandidateWindow::HitTestSlot(int x, int y) const {
    const POINT pt{x, y};
    for (const auto& hb : hit_boxes_) {
        if (PtInRect(&hb.rect, pt)) return hb.slot;
    }
    return -1;
}

LRESULT CALLBACK CandidateWindow::CandWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    CandidateWindow* self = nullptr;
    if (msg == WM_NCCREATE) {
        auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
        self = reinterpret_cast<CandidateWindow*>(cs->lpCreateParams);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    } else {
        self = reinterpret_cast<CandidateWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    }
    return self ? self->HandleCandMessage(hwnd, msg, wp, lp) : DefWindowProcW(hwnd, msg, wp, lp);
}

LRESULT CALLBACK CandidateWindow::ToastWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    CandidateWindow* self = nullptr;
    if (msg == WM_NCCREATE) {
        auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
        self = reinterpret_cast<CandidateWindow*>(cs->lpCreateParams);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    } else {
        self = reinterpret_cast<CandidateWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    }
    return self ? self->HandleToastMessage(hwnd, msg, wp, lp) : DefWindowProcW(hwnd, msg, wp, lp);
}

LRESULT CandidateWindow::HandleCandMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg_config_reload_ != 0 && msg == msg_config_reload_) {
        if (cb_.on_external_config_reload) cb_.on_external_config_reload();
        return 0;
    }
    if (msg_dict_reload_ != 0 && msg == msg_dict_reload_) {
        if (cb_.on_external_dict_reload) cb_.on_external_dict_reload();
        return 0;
    }

    switch (msg) {
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;

        case WM_ERASEBKGND:
            return 1;

        case WM_PAINT: {
            PAINTSTRUCT ps{};
            HDC hdc = BeginPaint(hwnd, &ps);
            PaintCandidates(hdc);
            EndPaint(hwnd, &ps);
            return 0;
        }

        case WM_MOUSEMOVE: {
            const int x = static_cast<short>(LOWORD(lp));
            const int y = static_cast<short>(HIWORD(lp));
            const int slot = HitTestSlot(x, y);
            if (slot != hover_slot_) {
                hover_slot_ = slot;
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        }

        case WM_LBUTTONUP: {
            const int x = static_cast<short>(LOWORD(lp));
            const int y = static_cast<short>(HIWORD(lp));
            const int slot = HitTestSlot(x, y);
            if (slot >= 0 && cb_.on_select) {
                cb_.on_select(slot);
            }
            return 0;
        }

        case WM_RBUTTONUP: {
            const int x = static_cast<short>(LOWORD(lp));
            const int y = static_cast<short>(HIWORD(lp));
            const int slot = HitTestSlot(x, y);
            POINT pt{x, y};
            ClientToScreen(hwnd, &pt);
            HMENU menu = CreatePopupMenu();
            if (menu) {
                if (slot >= 0 && !vm_.is_prediction) {
                    AppendMenuW(menu, MF_STRING, kCmdPin, L"\x56FA\x5B9A\x5230\x9996\x4F4D (\x9489\x9009)");  // 固定到首位 (钉选)
                }
                if (slot >= 0) {
                    AppendMenuW(menu, MF_STRING, kCmdBan, L"\x4E0D\x518D\x663E\x793A\x6B64\x8BCD (\x5C4F\x853D)");  // 不再显示此词 (屏蔽)
                    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
                }
                AppendMenuW(menu, MF_STRING, kCmdOpenSettings, L"\x6253\x5F00\x677E\x841D\x8BBE\x7F6E...");  // 打开松萝设置...
                const UINT cmd = static_cast<UINT>(
                    TrackPopupMenuEx(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y, hwnd, nullptr));
                DestroyMenu(menu);
                if (cmd == kCmdPin && slot >= 0 && cb_.on_pin) cb_.on_pin(slot);
                else if (cmd == kCmdBan && slot >= 0 && cb_.on_ban) cb_.on_ban(slot);
                else if (cmd == kCmdOpenSettings && cb_.on_open_settings) cb_.on_open_settings();
            }
            return 0;
        }

        case WM_MOUSEWHEEL: {
            const int delta = GET_WHEEL_DELTA_WPARAM(wp);
            if (cb_.on_page_delta) {
                cb_.on_page_delta(delta > 0 ? -1 : 1);
            }
            return 0;
        }

        case WM_TIMER: {
            if (wp == kTimerPauseRerank) {
                KillTimer(hwnd, kTimerPauseRerank);
                if (cb_.on_pause_timer) cb_.on_pause_timer();
            }
            return 0;
        }

        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

LRESULT CandidateWindow::HandleToastMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT ps{};
            HDC hdc = BeginPaint(hwnd, &ps);
            PaintToast(hdc);
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_TIMER:
            if (wp == kTimerToastHide) {
                HideToast();
            }
            return 0;
        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

}  // namespace liana
