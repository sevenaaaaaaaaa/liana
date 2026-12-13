import UIKit

/// 覆盖在键区之上的独占面板种类。
/// 所有面板统一托管给 `KeyboardPanelHost`，同一时刻只允许存在一个覆盖面板，
/// 彻底消除多面板重叠、手势透传和零散 `bringSubviewToFront` 遗漏问题。
enum KeyboardOverlayKind: Equatable {
    case expandedCandidates
    case drawer
    case customizer
    case adjustments
    case devices
    case tools
    case clipboard
    case coach
    case commands
    case voiceFallback
    case symbolPresets
}

/// 键盘体（Layer 2）中的独占面板容器：
/// - 自身永远位于 `keyboardArea` 正上方、`toastHost` 正下方；
/// - 无活跃面板时 `hitTest` 返回 `nil`，完全透传按键触摸；
/// - 有活跃面板时覆盖整个键区并自动隔离底层按键触控，支持统一的顶部下滑关闭手势。
final class KeyboardPanelHost: UIView {
    private(set) var activePanel: UIView?
    private(set) var activeKind: KeyboardOverlayKind?
    var onSwipeDismiss: (() -> Void)?

    var hasActivePanel: Bool { activePanel != nil }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard activePanel != nil else { return nil }
        return super.hitTest(point, with: event)
    }

    /// 展示新面板：先同步撤下旧面板，避免多面板叠加闪烁或事件泄漏。
    func present(_ panel: UIView, kind: KeyboardOverlayKind, animated: Bool = true) {
        dismiss(animated: false)
        activePanel = panel
        activeKind = kind
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.topAnchor.constraint(equalTo: topAnchor),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        let swipe = PanelSwipeDown(target: self, action: #selector(handleSwipeDown(_:)))
        panel.addGestureRecognizer(swipe)
        if animated && window != nil {
            LianaMotion.reveal(panel)
        }
    }

    /// 撤下当前面板。
    func dismiss(animated: Bool = true) {
        guard let panel = activePanel else { return }
        activePanel = nil
        activeKind = nil
        if animated && window != nil {
            LianaMotion.dismiss(panel)
        } else {
            panel.removeFromSuperview()
        }
    }

    @objc private func handleSwipeDown(_ gesture: UISwipeGestureRecognizer) {
        onSwipeDismiss?()
    }
}

/// 专职顶栏候选词与链式联想词的轻量按钮：
/// 与 `LianaPressButton`（键帽样式引擎）解耦，避免高亮或深浅色切换时被键帽底色/阴影覆写。
final class CandidateChipButton: UIButton {
    enum Style: Equatable {
        /// 首选候选词：轻盈品牌色淡胶囊。
        case primaryCandidate
        /// 其余候选词：通透无遮罩文字。
        case candidate
        /// 链式联想首位词：柔和灰胶囊 + 极细主题描边。
        case predictionLead
        /// 链式联想其余词：柔和灰胶囊。
        case prediction
    }

    var chipStyle: Style = .candidate {
        didSet {
            if oldValue != chipStyle { applyChipStyle() }
        }
    }

    override var isHighlighted: Bool {
        didSet {
            if oldValue != isHighlighted { applyChipStyle() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        adjustsImageWhenHighlighted = false
        adjustsImageWhenDisabled = false
        applyChipStyle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyChipStyle()
    }

    func applyChipStyle() {
        switch chipStyle {
        case .primaryCandidate:
            layer.cornerRadius = 10
            backgroundColor = isHighlighted
                ? LianaPalette.primary.withAlphaComponent(0.24)
                : LianaPalette.primary.withAlphaComponent(0.14)
            setTitleColor(LianaPalette.primary, for: .normal)
            layer.borderWidth = 0
            layer.borderColor = nil

        case .candidate:
            layer.cornerRadius = 8
            backgroundColor = isHighlighted ? LianaPalette.pressed : .clear
            setTitleColor(LianaPalette.ink, for: .normal)
            layer.borderWidth = 0
            layer.borderColor = nil

        case .predictionLead:
            layer.cornerRadius = 13
            backgroundColor = isHighlighted
                ? LianaPalette.pressed
                : LianaPalette.soft.withAlphaComponent(0.9)
            setTitleColor(LianaPalette.ink, for: .normal)
            layer.borderWidth = 0.75
            layer.borderColor = LianaPalette.primary
                .withAlphaComponent(0.35)
                .resolvedColor(with: traitCollection)
                .cgColor

        case .prediction:
            layer.cornerRadius = 13
            backgroundColor = isHighlighted
                ? LianaPalette.pressed
                : LianaPalette.soft.withAlphaComponent(0.9)
            setTitleColor(LianaPalette.ink, for: .normal)
            layer.borderWidth = 0
            layer.borderColor = nil
        }
    }
}
