// Liana Windows DPI 感知候选窗、右键菜单与轻提示条（Win32 + GDI+ + Win11 DWM 圆角）
#ifndef LIANA_WINDOWS_CANDIDATE_WINDOW_H
#define LIANA_WINDOWS_CANDIDATE_WINDOW_H

#include <windows.h>
#include <functional>
#include <string>
#include <vector>

#include "config.h"
#include "ime_core.h"

namespace liana {

struct CandidateUiCallbacks {
    std::function<void(int slot)> on_select;
    std::function<void(int slot)> on_pin;
    std::function<void(int slot)> on_ban;
    std::function<void(int delta)> on_page_delta;
    std::function<void()> on_open_settings;
    std::function<void()> on_external_config_reload;
    std::function<void()> on_external_dict_reload;
    std::function<void()> on_pause_timer;
};

class CandidateWindow {
public:
    CandidateWindow();
    ~CandidateWindow();

    CandidateWindow(const CandidateWindow&) = delete;
    CandidateWindow& operator=(const CandidateWindow&) = delete;

    bool Create(HINSTANCE hinst, CandidateUiCallbacks callbacks);
    void Destroy();

    void Update(const CandidateViewModel& vm, const LianaConfig& cfg, const RECT& caret_rect);
    void Hide();

    void ShowToast(const std::string& utf8_text, const LianaConfig& cfg, const RECT& anchor_rect);
    void HideToast();

    // 停顿重排计时器（打字停顿 320ms 后触发一次停顿重排检查）
    void ArmPauseTimer();
    void CancelPauseTimer();

    static bool IsSystemDarkMode();

private:
    struct ItemHitBox {
        int slot = 0;
        RECT rect{};
    };

    static LRESULT CALLBACK CandWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);
    static LRESULT CALLBACK ToastWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);

    LRESULT HandleCandMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);
    LRESULT HandleToastMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);

    void PaintCandidates(HDC hdc);
    void PaintToast(HDC hdc);
    void MeasureAndLayout(int* out_w, int* out_h, int max_w);
    void PositionNearRect(HWND hwnd, int w, int h, const RECT& anchor, bool above_fallback);
    int HitTestSlot(int x, int y) const;
    int GetWindowDpi(HWND hwnd) const;

    HINSTANCE hinst_ = nullptr;
    HWND hwnd_cand_ = nullptr;
    HWND hwnd_toast_ = nullptr;
    ULONG_PTR gdiplus_token_ = 0;
    bool gdiplus_started_ = false;

    UINT msg_config_reload_ = 0;
    UINT msg_dict_reload_ = 0;

    CandidateUiCallbacks cb_;
    CandidateViewModel vm_;
    LianaConfig cfg_;
    std::vector<ItemHitBox> hit_boxes_;
    int hover_slot_ = -1;

    std::wstring toast_text_;
    int cand_w_ = 0;
    int cand_h_ = 0;
    int toast_w_ = 0;
    int toast_h_ = 0;
};

}  // namespace liana

#endif  // LIANA_WINDOWS_CANDIDATE_WINDOW_H
