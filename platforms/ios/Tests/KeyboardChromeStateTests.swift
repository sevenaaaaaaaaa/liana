import CoreGraphics
import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct KeyboardChromeStateTests {
    static func main() {
        // 1. 纯数字盘（barHeight == 0）：顶栏完全隐藏，绝不显示任何互斥槽位
        let hidden = KeyboardHeaderState.resolve(
            barHeight: 0,
            hasRawInput: true,
            hasPredictions: true,
            hasPendingOTP: true,
            isLandscapeCompact: false,
            inlineMarkedText: true,
            candidateCount: 20,
            hasTranslation: true,
            clearSuppressed: false
        )
        check(hidden.mode == .hidden, "barHeight == 0 必须进入 hidden")
        check(!hidden.showIdleBar && !hidden.showCandidateBar && !hidden.showOTPBanner, "hidden 时所有顶栏槽位都必须隐藏")

        // 2. 输入态优先级最高：即使有待用验证码和联想词，也绝不能让验证码遮挡候选词！
        let candidatesWithOTP = KeyboardHeaderState.resolve(
            barHeight: 44,
            hasRawInput: true,
            hasPredictions: true,
            hasPendingOTP: true,
            isLandscapeCompact: false,
            inlineMarkedText: true,
            candidateCount: 12,
            hasTranslation: false,
            clearSuppressed: false
        )
        check(candidatesWithOTP.mode == .candidates, "打字时必须优先显示候选词")
        check(candidatesWithOTP.showCandidateBar, "候选态必须显示候选条")
        check(!candidatesWithOTP.showIdleBar, "候选态必须隐藏空闲栏")
        check(!candidatesWithOTP.showOTPBanner, "候选态必须隐藏验证码横幅，绝不遮挡候选词")
        check(!candidatesWithOTP.showBrandInCandidateBar, "候选态隐藏左侧松萝键给候选词留满全宽")
        check(!candidatesWithOTP.showComposingPill, "开启内联拼音时隐藏拼音胶囊")
        check(candidatesWithOTP.showExpandButton, "超过 4 条候选词应显示展开按钮")
        check(!candidatesWithOTP.showTranslationChip, "无译文时隐藏译文芯片")
        check(candidatesWithOTP.showClearButton, "候选态显示清除键")

        // 3. 关闭内联拼音降级态：左端展示拼音胶囊
        let fallbackComposing = KeyboardHeaderState.resolve(
            barHeight: 44,
            hasRawInput: true,
            hasPredictions: false,
            hasPendingOTP: false,
            isLandscapeCompact: false,
            inlineMarkedText: false,
            candidateCount: 3,
            hasTranslation: true,
            clearSuppressed: false
        )
        check(fallbackComposing.showComposingPill, "关闭内联拼音时显示拼音胶囊")
        check(!fallbackComposing.showExpandButton, "候选 <= 4 时隐藏展开按钮并零宽折叠")
        check(fallbackComposing.showTranslationChip, "有译文时显示译文芯片")

        // 4. 链式联想态：保留左侧松萝抽屉键，隐藏空闲栏和验证码条
        let predictions = KeyboardHeaderState.resolve(
            barHeight: 44,
            hasRawInput: false,
            hasPredictions: true,
            hasPendingOTP: true,
            isLandscapeCompact: false,
            inlineMarkedText: true,
            candidateCount: 0,
            hasTranslation: false,
            clearSuppressed: false
        )
        check(predictions.mode == .predictions, "空闲且有联想词时进入 predictions")
        check(predictions.showCandidateBar && predictions.showBrandInCandidateBar, "联想态保留左侧松萝键")
        check(!predictions.showIdleBar && !predictions.showOTPBanner, "联想态单态互斥，不叠加空闲栏或验证码条")

        // 5. 空闲 + 待用验证码：仅在无候选/无联想时取代空闲栏
        let otp = KeyboardHeaderState.resolve(
            barHeight: 44,
            hasRawInput: false,
            hasPredictions: false,
            hasPendingOTP: true,
            isLandscapeCompact: false,
            inlineMarkedText: true,
            candidateCount: 0,
            hasTranslation: false,
            clearSuppressed: false
        )
        check(otp.mode == .otp && otp.showOTPBanner && !otp.showIdleBar && !otp.showCandidateBar, "待用验证码态严格互斥")

        // 6. 普通空闲态
        let idle = KeyboardHeaderState.resolve(
            barHeight: 44,
            hasRawInput: false,
            hasPredictions: false,
            hasPendingOTP: false,
            isLandscapeCompact: false,
            inlineMarkedText: true,
            candidateCount: 0,
            hasTranslation: false,
            clearSuppressed: false
        )
        check(idle.mode == .idle && idle.showIdleBar && !idle.showCandidateBar && !idle.showOTPBanner, "空闲态仅显示空闲工具栏")

        // 7. 按键放大气泡几何约束：无论顶行还是底行，绝不能向上越出 bodyHost 覆盖顶栏候选词
        let bodySize = CGSize(width: 390, height: 214)
        let topRowQ = CGRect(x: 4, y: 0, width: 34, height: 46)
        let topBubble = KeyboardCalloutGeometry.frame(forKeyRect: topRowQ, inBodySize: bodySize)
        check(topBubble.minY >= 0, "顶行字母气泡 minY 必须 >= 0，绝不能越界遮挡上方候选栏")
        check(topBubble.minX >= 4 && topBubble.maxX <= bodySize.width - 4, "气泡水平不越界")

        let secondRowA = CGRect(x: 20, y: 58, width: 34, height: 46)
        let midBubble = KeyboardCalloutGeometry.frame(forKeyRect: secondRowA, inBodySize: bodySize)
        check(midBubble.minY >= 0 && midBubble.maxY <= secondRowA.minY, "第二行字母气泡应位于按键正上方且在键区内")

        // 8. 宿主 URL 跳转前置安全策略
        check(HostURLOpenPolicy.evaluate(urlString: "liana://voice", hasFullAccess: false) == .denyNoFullAccess,
              "未开启完全访问必须拒绝跳转并走键盘内降级面板")
        check(HostURLOpenPolicy.evaluate(urlString: "liana://voice", hasFullAccess: true) == .allow(URL(string: "liana://voice")!),
              "开启完全访问且为白名单 liana://voice 应放行")
        check(HostURLOpenPolicy.evaluate(urlString: "liana://settings", hasFullAccess: true) == .allow(URL(string: "liana://settings")!),
              "开启完全访问且为白名单 liana://settings 应放行")
        check(HostURLOpenPolicy.evaluate(urlString: "https://example.com", hasFullAccess: true) == .denyUnsupportedURL,
              "非 liana scheme 必须拒绝")
        check(HostURLOpenPolicy.evaluate(urlString: "liana://", hasFullAccess: true) == .denyUnsupportedURL,
              "缺少 host 的 URL 必须拒绝")

        // 9. 穷举单态互斥不变量：任意状态组合下，顶栏最多只有一个槽位可见（杜绝遮挡）
        for barH: CGFloat in [0, 34, 44] {
            for raw in [false, true] {
                for pred in [false, true] {
                    for otp in [false, true] {
                        for landscape in [false, true] {
                            for inline in [false, true] {
                                for trans in [false, true] {
                                    let st = KeyboardHeaderState.resolve(
                                        barHeight: barH,
                                        hasRawInput: raw,
                                        hasPredictions: pred,
                                        hasPendingOTP: otp,
                                        isLandscapeCompact: landscape,
                                        inlineMarkedText: inline,
                                        candidateCount: raw ? 10 : 0,
                                        hasTranslation: trans
                                    )
                                    if barH == 0 {
                                        check(st.activeSlotCount == 0, "barHeight==0 时 activeSlotCount 必须为 0")
                                    } else {
                                        check(st.activeSlotCount == 1, "任意非零顶栏高度下必须恰好激活 1 个互斥槽位")
                                    }
                                    if barH > 0 && raw {
                                        check(st.mode == .candidates && st.showCandidateBar && !st.showIdleBar && !st.showOTPBanner,
                                              "有编码输入时候选栏必须绝对优先且无其他槽位叠加")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // 9b. 有输入但候选为空：必须显示拼音/编码胶囊，不能出现整片空白候选栏
        let zeroCandidates = KeyboardHeaderState.resolve(
            barHeight: 44,
            hasRawInput: true,
            hasPredictions: false,
            hasPendingOTP: false,
            isLandscapeCompact: false,
            inlineMarkedText: true,
            candidateCount: 0,
            hasTranslation: false,
            clearSuppressed: false
        )
        check(zeroCandidates.mode == .candidates && zeroCandidates.showCandidateBar, "有输入时候选栏仍显示")
        check(zeroCandidates.showComposingPill, "候选为空时即使开启内联拼音也要显示输入串胶囊")
        check(!zeroCandidates.showExpandButton, "候选为空不显示展开按钮")

        // 10. 四层外壳几何契约（竖屏 ≤ 265pt、横屏 ≤ 182.5pt、数字盘紧凑、圆角水平避让 ≥ 10pt）
        let portrait = KeyboardChromeMetrics.resolve(
            isPureNumericPad: false,
            isLandscapeCompact: false,
            preferredKeyHeight: 46,
            bottomPadding: 0,
            safeAreaBottom: 0
        )
        check(portrait.headerHeight == 44, "竖屏顶栏应为 44pt")
        check(portrait.totalHeight <= 265, "竖屏总高应 ≤ 265pt，实际 \(portrait.totalHeight)")
        check(portrait.bottomInset >= 8, "竖屏底留白应 ≥ 8pt")
        check(portrait.headerHorizontalInset >= 10, "竖屏顶栏水平留白应 ≥ 10pt 以避让 iOS 26 大圆角")

        let landscape = KeyboardChromeMetrics.resolve(
            isPureNumericPad: false,
            isLandscapeCompact: true,
            preferredKeyHeight: 46,
            bottomPadding: 12,
            safeAreaBottom: 0
        )
        check(landscape.totalHeight <= 182.5, "横屏总高应 ≤ 182.5pt，实际 \(landscape.totalHeight)")

        let numpad = KeyboardChromeMetrics.resolve(
            isPureNumericPad: true,
            isLandscapeCompact: false,
            preferredKeyHeight: 46,
            bottomPadding: 0,
            safeAreaBottom: 0
        )
        check(numpad.headerHeight == 0 && numpad.totalHeight <= 235, "竖屏纯数字盘无顶栏且总高 ≤ 235pt")

        let numpadLandscape = KeyboardChromeMetrics.resolve(
            isPureNumericPad: true,
            isLandscapeCompact: true,
            preferredKeyHeight: 46,
            bottomPadding: 0,
            safeAreaBottom: 0
        )
        check(numpadLandscape.headerHeight == 0 && numpadLandscape.totalHeight <= 162, "横屏纯数字盘总高 ≤ 162pt")

        print("KeyboardChromeStateTests: 10/10 assertions passed")
    }
}
