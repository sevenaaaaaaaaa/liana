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

    static func resolve(
        barHeight: CGFloat,
        hasRawInput: Bool,
        hasPredictions: Bool,
        hasPendingOTP: Bool,
        isLandscapeCompact: Bool,
        inlineMarkedText: Bool,
        candidateCount: Int,
        hasTranslation: Bool,
        clearSuppressed: Bool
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
                showComposingPill: !inlineMarkedText,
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

/// 按键放大气泡的纯几何布局计算：
/// 气泡宿主被严格限定在键区 `bodyHost` 内（位于顶栏候选条下方），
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

        // 顶行键（q..p）紧邻候选栏：保持气泡完全落在 bodyHost 内，绝不向上溢出遮住候选词。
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
