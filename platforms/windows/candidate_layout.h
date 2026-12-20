// 候选窗/提示条定位纯逻辑（零 Win32 依赖，可跨平台单测）
//
// 规则：候选窗最前端（左边缘）跟随光标位置；只有候选过长、
// 向右放不下时才整体左移（调整视觉中心），避免每次宽度变化都让候选窗左右乱跳。
#ifndef LIANA_WINDOWS_CANDIDATE_LAYOUT_H
#define LIANA_WINDOWS_CANDIDATE_LAYOUT_H

#include <algorithm>

namespace liana {

struct LayRect {
    int left = 0;
    int top = 0;
    int right = 0;
    int bottom = 0;
};

struct LayPoint {
    int x = 0;
    int y = 0;
};

inline LayPoint PlaceNearCaret(const LayRect& anchor,
                               int w,
                               int h,
                               const LayRect& work,
                               int gap,
                               bool above_fallback) {
    const int left_min = work.left + gap;
    const int right_max = work.right - gap;
    const int top_min = work.top + gap;
    const int bottom_max = work.bottom - gap;

    int x = anchor.left;
    if (x < left_min) x = left_min;

    // 最前端（左边缘）跟随光标。只有向右放不下（候选过长）时才整体左移，
    // 让右边缘留在工作区内；窗口仍宽过整屏时贴左边缘。
    if (right_max - x < w) {
        if (w <= right_max - left_min) {
            x = right_max - w;
        } else {
            x = left_min;
        }
    }
    if (x < left_min) x = left_min;

    int y = anchor.bottom + gap;
    if (above_fallback && y + h > bottom_max) {
        const int above = anchor.top - h - gap;
        if (above >= top_min) {
            y = above;
        } else if (y + h > bottom_max) {
            y = bottom_max - h;
        }
    }
    if (y < top_min) y = top_min;
    if (y + h > bottom_max) y = bottom_max - h;
    if (y < top_min) y = top_min;
    return {x, y};
}

}  // namespace liana

#endif  // LIANA_WINDOWS_CANDIDATE_LAYOUT_H
