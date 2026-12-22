import CoreGraphics
import Foundation

/// iOS 键盘顶栏单态状态机（纯逻辑，不依赖 UIKit，可在 `scripts/test-logic.sh` 直接验证）。
///
/// 设计原则：
/// 顶栏永远只处于单一互斥模式，绝不把「空闲工具栏」「候选词条」「验证码芯片」叠在同一坐标上
/// 靠零散的 `isHidden` 拼接，从根源上杜绝候选词被其他顶栏视图遮挡。
enum KeyboardHeaderMode: Equatable {
    /// 纯数字键盘等不需要顶栏的场景（高度为 0）。
    case hidden
    /// 空闲态：展示松萝抽屉键 + 工具图标坞 + 收起键盘键。
    case idle
    /// 待用验证码态：仅在空闲且有有效验证码时取代空闲栏；一旦开始打字立刻让位给 `candidates`。
    case otp
    /// 输入候选态：左侧仅在关闭输入框内联拼音时显示拼音胶囊，中间全宽展示候选词，右侧按需折叠动作键。
    case candidates
    /// 链式联想态：左留松萝抽屉键，其余空间展示联想词 + 清除键。
    case predictions
}

struct KeyboardHeaderState: Equatable {
    let mode: KeyboardHeaderMode
    let showIdleBar: Bool
    let showCandidateBar: Bool
    let showOTPBanner: Bool
    let showBrandInCandidateBar: Bool
    let showComposingPill: Bool
    let showTranslationChip: Bool
    let showExpandButton: Bool
    let showClearButton: Bool

    /// 单态互斥不变量：任意时刻顶栏可见槽位数量必为 0（仅 `.hidden`）或 1。
    var activeSlotCount: Int {
        (showIdleBar ? 1 : 0) + (showCandidateBar ? 1 : 0) + (showOTPBanner ? 1 : 0)
    }

    static func resolve(
        barHeight: CGFloat,
        hasRawInput: Bool,
        hasPredictions: Bool,
        hasPendingOTP: Bool,
        isLandscapeCompact: Bool,
        inlineMarkedText: Bool,
        candidateCount: Int,
        hasTranslation: Bool,
        clearSuppressed: Bool = false
    ) -> KeyboardHeaderState {
        guard barHeight > 0 else {
            return KeyboardHeaderState(
                mode: .hidden,
                showIdleBar: false,
                showCandidateBar: false,
                showOTPBanner: false,
                showBrandInCandidateBar: false,
                showComposingPill: false,
                showTranslationChip: false,
                showExpandButton: false,
                showClearButton: false
            )
        }

        if hasRawInput {
            return KeyboardHeaderState(
                mode: .candidates,
                showIdleBar: false,
                showCandidateBar: true,
                showOTPBanner: false,
                showBrandInCandidateBar: false,
                // 有输入但候选为空时必须显示拼音/编码胶囊，避免候选栏整片空白。
                showComposingPill: !inlineMarkedText || candidateCount == 0,
                showTranslationChip: hasTranslation,
                showExpandButton: candidateCount > 4 && !isLandscapeCompact,
                showClearButton: !clearSuppressed
            )
        }

        if hasPredictions && !isLandscapeCompact {
            return KeyboardHeaderState(
                mode: .predictions,
                showIdleBar: false,
                showCandidateBar: true,
                showOTPBanner: false,
                showBrandInCandidateBar: true,
                showComposingPill: false,
                showTranslationChip: false,
                showExpandButton: false,
                showClearButton: !clearSuppressed
            )
        }

        if hasPendingOTP {
            return KeyboardHeaderState(
                mode: .otp,
                showIdleBar: false,
                showCandidateBar: false,
                showOTPBanner: true,
                showBrandInCandidateBar: false,
                showComposingPill: false,
                showTranslationChip: false,
                showExpandButton: false,
                showClearButton: false
            )
        }

        return KeyboardHeaderState(
            mode: .idle,
            showIdleBar: true,
            showCandidateBar: false,
            showOTPBanner: false,
            showBrandInCandidateBar: false,
            showComposingPill: false,
            showTranslationChip: false,
            showExpandButton: false,
            showClearButton: false
        )
    }
}

/// 键盘四层外壳的纯几何指标（竖屏标准 / 横屏紧凑 / 纯数字盘）：
/// - Layer 1 顶栏与 Layer 2 键区严格分离，互不重叠；
/// - 竖屏单层 44pt 顶栏 + 4 行键区总高控制在 264pt（≤ 265pt），底栏保证 ≥ 8pt 安全留白；
/// - 顶栏水平内边距留出 ≥ 10pt，避让 iOS 26 大圆角 Liquid Glass 容器左上/右上圆角裁切。
struct KeyboardChromeMetrics: Equatable {
    let headerHeight: CGFloat
    let headerBodySpacing: CGFloat
    let rowSpacing: CGFloat
    let keyHeight: CGFloat
    let bodyHeight: CGFloat
    let bottomInset: CGFloat
    let headerHorizontalInset: CGFloat
    let totalHeight: CGFloat

    static func resolve(
        isPureNumericPad: Bool,
        isLandscapeCompact: Bool,
        preferredKeyHeight: CGFloat,
        bottomPadding: CGFloat,
        safeAreaBottom: CGFloat
    ) -> KeyboardChromeMetrics {
        let headerH: CGFloat = isPureNumericPad ? 0 : (isLandscapeCompact ? 34 : 44)
        let gap: CGFloat = isPureNumericPad ? 0 : (isLandscapeCompact ? 2 : 4)
        let rowGap: CGFloat = isLandscapeCompact ? 4 : (isPureNumericPad ? 6 : 8)
        let keyH: CGFloat
        if isLandscapeCompact {
            keyH = isPureNumericPad ? 36 : 33
        } else if isPureNumericPad {
            keyH = 50
        } else {
            keyH = preferredKeyHeight
        }
        let bodyH = 4 * keyH + 3 * rowGap
        let baseBottom: CGFloat = isLandscapeCompact ? 2 : 8
        let extraPad: CGFloat = isLandscapeCompact ? 0 : max(0, bottomPadding)
        let bottom = baseBottom + extraPad
        let hInset: CGFloat = isLandscapeCompact ? 8 : 10
        let total = headerH + gap + bodyH + safeAreaBottom + bottom
        return KeyboardChromeMetrics(
            headerHeight: headerH,
            headerBodySpacing: gap,
            rowSpacing: rowGap,
            keyHeight: keyH,
            bodyHeight: bodyH,
            bottomInset: bottom,
            headerHorizontalInset: hInset,
            totalHeight: total
        )
    }
}

/// 按键放大气泡的纯几何布局计算：
/// 气泡宿主被严格限定在键区 `bodyStage` 内的 `transientLayer`（位于顶栏候选条下方），
/// 数学上保证气泡坐标 `minY >= 2` 且绝不向上越界遮挡候选词。
enum KeyboardCalloutGeometry {
    static func frame(
        forKeyRect rect: CGRect,
        inBodySize bodySize: CGSize
    ) -> CGRect {
        let horizontalMargin: CGFloat = 4
        let normalHeight: CGFloat = 52
        let gap: CGFloat = 5
        let normalWidth = max(48, rect.width + 16)

        // 若上方剩余空间足够（第二/三行字母键），常规置于按键正上方。
        if rect.minY >= normalHeight + gap + 2 {
            let x = min(
                max(horizontalMargin, rect.midX - normalWidth / 2),
                max(horizontalMargin, bodySize.width - normalWidth - horizontalMargin)
            )
            let y = rect.minY - normalHeight - gap
            return CGRect(x: x, y: y, width: normalWidth, height: normalHeight)
        }

        // 顶行键（q..p）紧邻候选栏：保持气泡完全落在 bodyStage 内，绝不向上溢出遮住候选词。
        let compactWidth = max(44, rect.width + 10)
        let compactHeight = min(44, max(36, rect.height - 2))
        let x = min(
            max(horizontalMargin, rect.midX - compactWidth / 2),
            max(horizontalMargin, bodySize.width - compactWidth - horizontalMargin)
        )
        let y: CGFloat = 2
        return CGRect(x: x, y: y, width: compactWidth, height: compactHeight)
    }
}

/// 键盘扩展跳转宿主 App URL 的前置安全策略（纯逻辑）。
enum HostURLOpenPolicy {
    enum Decision: Equatable {
        case allow(URL)
        case denyNoFullAccess
        case denyUnsupportedURL
    }

    static func evaluate(urlString: String, hasFullAccess: Bool) -> Decision {
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "liana",
              let host = url.host, !host.isEmpty else {
            return .denyUnsupportedURL
        }
        guard hasFullAccess else {
            return .denyNoFullAccess
        }
        return .allow(url)
    }
}
