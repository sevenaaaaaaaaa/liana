// 候选窗定位纯逻辑跨平台单元测试（零 Win32 依赖）
#include <iostream>

#include "candidate_layout.h"

namespace {

int g_passed = 0;
int g_failed = 0;

#define EXPECT(cond)                                                                         \
    do {                                                                                     \
        if (cond) {                                                                          \
            ++g_passed;                                                                      \
        } else {                                                                             \
            ++g_failed;                                                                      \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " -> " << #cond << "\n"; \
        }                                                                                    \
    } while (0)

using liana::LayRect;
using liana::PlaceNearCaret;

void TestLeadingEdgeFollowsCaret() {
    const LayRect work{0, 0, 1920, 1080};
    // 宽度变化时最前端（左边缘）始终贴在光标处
    const auto a = PlaceNearCaret(LayRect{300, 200, 301, 220}, 180, 40, work, 6, true);
    const auto b = PlaceNearCaret(LayRect{300, 200, 301, 220}, 320, 40, work, 6, true);
    const auto c = PlaceNearCaret(LayRect{1000, 200, 1001, 220}, 200, 40, work, 6, true);
    EXPECT(a.x == 300);
    EXPECT(b.x == 300);
    EXPECT(c.x == 1000);
    EXPECT(a.y == 226);
    EXPECT(b.y == 226);
    EXPECT(c.y == 226);
}

void TestLongCandidateShiftsLeftMinimally() {
    const LayRect work{0, 0, 1920, 1080};
    // 从右边 100px 处开始，宽度 300 -> 右边缘放不下，整体左移刚好贴右边界
    const auto r = PlaceNearCaret(LayRect{1820, 200, 1821, 220}, 300, 40, work, 6, true);
    EXPECT(r.x == 1920 - 6 - 300);
    EXPECT(r.x + 300 == 1920 - 6);

    // 贴屏幕右边、宽度 200，左边缘需要被压到 left_min
    const auto r2 = PlaceNearCaret(LayRect{5, 200, 6, 220}, 200, 40, work, 6, true);
    EXPECT(r2.x == 6);

    // 宽度超过整屏时贴左边缘，不产生负坐标
    const auto r3 = PlaceNearCaret(LayRect{400, 200, 401, 220}, 2500, 40, work, 6, true);
    EXPECT(r3.x == 6);
}

void TestVerticalPlacement() {
    const LayRect work{0, 0, 1920, 1080};
    // 下方放不下且上方放得下 -> 翻到光标上方
    const auto up = PlaceNearCaret(LayRect{400, 1040, 401, 1060}, 200, 60, work, 6, true);
    EXPECT(up.y == 1040 - 60 - 6);
    // 下方放不下且上方也放不下 -> 钳制在工作区底部
    const auto clamp = PlaceNearCaret(LayRect{400, 300, 401, 320}, 200, 2000, work, 6, true);
    EXPECT(clamp.y == 6);
    // 不请求上方回退时保持在下方并钳制
    const auto below = PlaceNearCaret(LayRect{400, 1060, 401, 1070}, 200, 60, work, 6, false);
    EXPECT(below.y == 1080 - 6 - 60);
}

}  // namespace

int main() {
    TestLeadingEdgeFollowsCaret();
    TestLongCandidateShiftsLeftMinimally();
    TestVerticalPlacement();
    std::cout << "Windows Candidate Layout tests: passed=" << g_passed << " failed=" << g_failed << "\n";
    return g_failed == 0 ? 0 : 1;
}
