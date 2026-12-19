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

/// 键盘体（Layer 2B）中的独占面板容器：
/// - 自身永远位于 `KeyboardSurfaceView`（2A）正上方、`KeyboardTransientLayer`（2C）正下方；
/// - 无活跃面板时 `hitTest` 返回 `nil`，完全透传按键触摸；
/// - 有活跃面板时覆盖整个键区并自动隔离底层按键触控，支持统一的顶部下滑关闭手势；
/// - 切换新面板前先同步清除全部残留子视图（含正在退场动画中的旧面板），彻底杜绝叠加闪烁。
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

    /// 展示新面板：先同步撤下旧面板及任何退场中的残留视图，避免多面板叠加或事件泄漏。
    func present(_ panel: UIView, kind: KeyboardOverlayKind, animated: Bool = true) {
        activePanel = nil
        activeKind = nil
        for stale in subviews {
            stale.layer.removeAllAnimations()
            stale.removeFromSuperview()
        }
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
        guard let panel = activePanel else {
            for stale in subviews {
                stale.layer.removeAllAnimations()
                stale.removeFromSuperview()
            }
            return
        }
        activePanel = nil
        activeKind = nil
        if animated && window != nil {
            LianaMotion.dismiss(panel)
        } else {
            panel.layer.removeAllAnimations()
            panel.removeFromSuperview()
        }
    }

    @objc private func handleSwipeDown(_ gesture: UISwipeGestureRecognizer) {
        onSwipeDismiss?()
    }
}

/// 键盘体（Layer 2C）中的非侵入式轻量浮层宿主：
/// - 严格裁切在 `bodyStage` 内部（`clipsToBounds = true`），数学与物理双重保证绝不越界进入 Layer 1 顶栏；
/// - 统一托管三类瞬态浮层：按键放大气泡（`calloutView`）、底部手势选择条（`gestureStrip`）、底部轻提示（`toastLabel`）；
/// - 空白区域 `hitTest` 返回 `nil`，仅在交互式 `gestureStrip` 区域接收触摸。
final class KeyboardTransientLayer: UIView {
    private(set) var gestureStrip: UIView?
    private(set) var toastLabel: UILabel?
    private var toastHideWork: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true
        accessibilityIdentifier = "keyboard.transient"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let strip = gestureStrip, !strip.isHidden, strip.superview === self else {
            return nil
        }
        let local = convert(point, to: strip)
        guard strip.bounds.contains(local) else { return nil }
        return strip.hitTest(local, with: event)
    }

    func containsInteractiveOverlay(at pointInSelf: CGPoint) -> Bool {
        guard let strip = gestureStrip, !strip.isHidden, strip.superview === self else { return false }
        let local = convert(pointInSelf, to: strip)
        return strip.bounds.contains(local)
    }

    /// 在键区底部展示非侵入操作条（数字选字 / 常用短语 / 译文设置 / 候选解释）。
    func showGestureStrip(id: String, buttons: [UIButton], height: CGFloat = 56, animated: Bool = true) {
        dismissGestureStrip(animated: false)
        let panel = UIView()
        panel.backgroundColor = LianaPalette.card
        panel.layer.cornerRadius = 12
        panel.layer.cornerCurve = .continuous
        panel.layer.borderWidth = 0.5
        panel.layer.borderColor = LianaPalette.stroke.resolvedColor(with: traitCollection).cgColor
        panel.accessibilityIdentifier = id
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)

        let scroll = LianaScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(scroll)

        let stack = UIStackView(arrangedSubviews: buttons)
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            panel.heightAnchor.constraint(equalToConstant: height),
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: panel.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        for key in buttons {
            let minW = key.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
            minW.priority = .init(999)
            minW.isActive = true
        }
        bringSubviewToFront(panel)
        gestureStrip = panel
        if animated && window != nil {
            LianaMotion.reveal(panel)
        }
        UIAccessibility.post(notification: .screenChanged, argument: buttons.first)
    }

    func dismissGestureStrip(animated: Bool = true) {
        guard let panel = gestureStrip else { return }
        gestureStrip = nil
        if animated && window != nil {
            LianaMotion.dismiss(panel)
        } else {
            panel.layer.removeAllAnimations()
            panel.removeFromSuperview()
        }
    }

    /// 在键区底部展示轻量自动消失提示条（永不触碰 Layer 1 候选栏）。
    func showToast(_ text: String, duration: TimeInterval = 1.6) {
        dismissToast()
        let label = LianaUI.label(text, size: 13, weight: .medium)
        label.textColor = LianaPalette.key
        label.backgroundColor = LianaPalette.ink
        label.textAlignment = .center
        label.layer.cornerRadius = 14
        label.layer.cornerCurve = .continuous
        label.clipsToBounds = true
        label.isUserInteractionEnabled = false
        label.accessibilityIdentifier = "gesture.hint"
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            label.heightAnchor.constraint(equalToConstant: 28),
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])
        bringSubviewToFront(label)
        toastLabel = label
        UIAccessibility.post(notification: .announcement, argument: text)
        let work = DispatchWorkItem { [weak self] in self?.dismissToast() }
        toastHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func dismissToast() {
        toastHideWork?.cancel()
        toastHideWork = nil
        toastLabel?.removeFromSuperview()
        toastLabel = nil
    }

    func dismissAll(animated: Bool = false) {
        dismissGestureStrip(animated: animated)
        dismissToast()
    }
}

/// 专职顶栏候选词与链式联想词的轻量按钮：
/// - 保持完整 44pt 触控高度，同时用内置垂直内缩的 `pillView` 渲染轻盈胶囊底色，
///   在 iOS 26 大圆角 Liquid Glass 容器中不贴顶边、不被圆角裁切；
/// - 与 `LianaPressButton`（键帽样式引擎）彻底解耦，绝不被键帽底色或阴影覆写；
/// - 绝不设置 `layer.mask`，保持通透无遮罩。
final class CandidateChipButton: UIButton {
    enum Style: Equatable {
        /// 首选候选词：轻盈品牌色淡胶囊。
        case primaryCandidate
        /// 其余候选词：通透无底色文字。
        case candidate
        /// 链式联想首位词：柔和灰胶囊 + 极细主题描边。
        case predictionLead
        /// 链式联想其余词：柔和灰胶囊。
        case prediction
    }

    private let pillView = UIView()
    private let learnedDot = UIView()

    var chipStyle: Style = .candidate {
        didSet {
            if oldValue != chipStyle { applyChipStyle() }
        }
    }

    var isLearned: Bool = false {
        didSet {
            learnedDot.isHidden = !isLearned
        }
    }

    override var isHighlighted: Bool {
        didSet {
            if oldValue != isHighlighted { applyChipStyle() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        adjustsImageWhenHighlighted = false
        adjustsImageWhenDisabled = false

        pillView.isUserInteractionEnabled = false
        pillView.layer.cornerCurve = .continuous
        pillView.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(pillView, at: 0)

        learnedDot.tag = 0x1EAD
        learnedDot.isUserInteractionEnabled = false
        learnedDot.isHidden = true
        learnedDot.layer.cornerRadius = 2.5
        learnedDot.translatesAutoresizingMaskIntoConstraints = false
        pillView.addSubview(learnedDot)

        let vInsetTop = pillView.topAnchor.constraint(equalTo: topAnchor, constant: 5)
        let vInsetBottom = pillView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5)
        vInsetTop.priority = .init(999)
        vInsetBottom.priority = .init(999)
        NSLayoutConstraint.activate([
            pillView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillView.trailingAnchor.constraint(equalTo: trailingAnchor),
            vInsetTop,
            vInsetBottom,
            learnedDot.widthAnchor.constraint(equalToConstant: 5),
            learnedDot.heightAnchor.constraint(equalToConstant: 5),
            learnedDot.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -5),
            learnedDot.topAnchor.constraint(equalTo: pillView.topAnchor, constant: 4),
        ])
        applyChipStyle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 确保背景胶囊始终位于标题标签下方，绝不会盖住候选文字。
        sendSubviewToBack(pillView)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyChipStyle()
    }

    func applyChipStyle() {
        backgroundColor = .clear
        learnedDot.backgroundColor = LianaPalette.ink.withAlphaComponent(0.5)
        switch chipStyle {
        case .primaryCandidate:
            pillView.layer.cornerRadius = 10
            pillView.backgroundColor = isHighlighted
                ? LianaPalette.primary.withAlphaComponent(0.24)
                : LianaPalette.primary.withAlphaComponent(0.14)
            setTitleColor(LianaPalette.primary, for: .normal)
            pillView.layer.borderWidth = 0
            pillView.layer.borderColor = nil

        case .candidate:
            pillView.layer.cornerRadius = 9
            pillView.backgroundColor = isHighlighted ? LianaPalette.pressed : .clear
            setTitleColor(LianaPalette.ink, for: .normal)
            pillView.layer.borderWidth = 0
            pillView.layer.borderColor = nil

        case .predictionLead:
            pillView.layer.cornerRadius = 12
            pillView.backgroundColor = isHighlighted
                ? LianaPalette.pressed
                : LianaPalette.soft.withAlphaComponent(0.9)
            setTitleColor(LianaPalette.ink, for: .normal)
            pillView.layer.borderWidth = 0.75
            pillView.layer.borderColor = LianaPalette.primary
                .withAlphaComponent(0.35)
                .resolvedColor(with: traitCollection)
                .cgColor

        case .prediction:
            pillView.layer.cornerRadius = 12
            pillView.backgroundColor = isHighlighted
                ? LianaPalette.pressed
                : LianaPalette.soft.withAlphaComponent(0.9)
            setTitleColor(LianaPalette.ink, for: .normal)
            pillView.layer.borderWidth = 0
            pillView.layer.borderColor = nil
        }
    }
}

/// 键盘扩展专用 `UIScrollView`：彻底关闭 iOS 26+ Liquid Glass 自动附着的四边柔边模糊口袋
///（`UIScrollEdgeEffect`，默认 `isHidden = false`），避免滚动内容在靠近边缘时被系统糊成毛玻璃。
final class LianaScrollView: UIScrollView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        contentInsetAdjustmentBehavior = .never
        disableSystemScrollEdgeEffects()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        contentInsetAdjustmentBehavior = .never
        disableSystemScrollEdgeEffects()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        disableSystemScrollEdgeEffects()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        disableSystemScrollEdgeEffects()
    }

    func disableSystemScrollEdgeEffects() {
        if #available(iOS 26.0, *) {
            if !topEdgeEffect.isHidden { topEdgeEffect.isHidden = true }
            if !leftEdgeEffect.isHidden { leftEdgeEffect.isHidden = true }
            if !bottomEdgeEffect.isHidden { bottomEdgeEffect.isHidden = true }
            if !rightEdgeEffect.isHidden { rightEdgeEffect.isHidden = true }
        }
    }
}

/// Layer 1 候选栏专用纯 `UIView` 横向滚动视口（不继承 `UIScrollView`）：
///
/// 根治 iOS 26 真机上系统键盘 Liquid Glass 宿主对顶部 `UIScrollView` 自动叠加柔边高斯模糊遮罩
///（`UIScrollEdgeEffect` / `_UIScrollPocket`）的顽疾：
/// - 自身是纯 `UIView`，从类型与视图树层面完全不触发 UIKit 任何 `UIScrollView` 边缘模糊启发式；
/// - 保留完整横向跟手拖拽、120Hz 惯性滑行、越界阻尼回弹与点击选词；
/// - 仅在水平拖动占主导时接管手势，完全不干扰候选词上滑直上屏与长按手势。
final class CandidateStripViewport: UIView, UIGestureRecognizerDelegate {
    let strip = UIStackView()

    private var leadingConstraint: NSLayoutConstraint!
    private var offsetX: CGFloat = 0
    private var panStartOffsetX: CGFloat = 0
    private var velocityX: CGFloat = 0
    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0

    var currentOffsetX: CGFloat { offsetX }
    var maxScrollOffset: CGFloat {
        max(0, strip.bounds.width - bounds.width)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true
        accessibilityIdentifier = "candidates.scroll"

        strip.axis = .horizontal
        strip.alignment = .fill
        strip.spacing = 6
        strip.layoutMargins = UIEdgeInsets(top: 0, left: 2, bottom: 0, right: 6)
        strip.isLayoutMarginsRelativeArrangement = true
        strip.insetsLayoutMarginsFromSafeArea = false
        strip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(strip)

        leadingConstraint = strip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0)
        NSLayoutConstraint.activate([
            leadingConstraint,
            strip.topAnchor.constraint(equalTo: topAnchor),
            strip.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = self
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopMomentum()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 视口尺寸或候选内容变化时，把偏移夹紧到有效区间内
        if displayLink == nil {
            let clamped = min(max(0, offsetX), maxScrollOffset)
            if abs(clamped - offsetX) > 0.5 {
                applyOffset(clamped)
            }
        }
    }

    func resetScrollOffset() {
        stopMomentum()
        layer.removeAllAnimations()
        applyOffset(0)
    }

    func scroll(to x: CGFloat, animated: Bool = false) {
        stopMomentum()
        let clamped = min(max(0, x), maxScrollOffset)
        if animated && window != nil {
            UIView.animate(
                withDuration: 0.22,
                delay: 0,
                usingSpringWithDamping: 0.9,
                initialSpringVelocity: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.applyOffset(clamped)
                self.layoutIfNeeded()
            }
        } else {
            applyOffset(clamped)
        }
    }

    private func applyOffset(_ x: CGFloat) {
        offsetX = x
        leadingConstraint.constant = -x
    }

    // MARK: - UIGestureRecognizerDelegate

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let v = pan.velocity(in: self)
        // 仅水平滑动占主导时接管，纵向滑动留给候选词上滑直上屏
        return abs(v.x) > abs(v.y) && maxScrollOffset > 0.5
    }

    // MARK: - 拖拽与 120Hz 惯性滑行

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            stopMomentum()
            panStartOffsetX = offsetX

        case .changed:
            let dx = pan.translation(in: self).x
            let raw = panStartOffsetX - dx
            let maxX = maxScrollOffset
            let damped: CGFloat
            if raw < 0 {
                damped = raw * 0.35
            } else if raw > maxX {
                damped = maxX + (raw - maxX) * 0.35
            } else {
                damped = raw
            }
            applyOffset(damped)

        case .ended, .cancelled, .failed:
            let maxX = maxScrollOffset
            if offsetX < 0 || offsetX > maxX {
                snapBackToBounds()
                return
            }
            let vx = -pan.velocity(in: self).x
            if abs(vx) > 90 && maxX > 0 {
                startMomentum(initialVelocityX: vx)
            }

        default:
            break
        }
    }

    private func startMomentum(initialVelocityX: CGFloat) {
        stopMomentum()
        velocityX = initialVelocityX
        lastFrameTimestamp = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopMomentum() {
        displayLink?.invalidate()
        displayLink = nil
        velocityX = 0
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = min(max(now - lastFrameTimestamp, 1.0 / 240.0), 1.0 / 20.0)
        lastFrameTimestamp = now

        let nextX = offsetX + velocityX * CGFloat(dt)
        let maxX = maxScrollOffset

        // 每秒指数衰减（近似 UIScrollView normal decelerationRate）
        let decay = pow(0.06, dt)
        velocityX *= CGFloat(decay)

        if nextX <= 0 {
            applyOffset(0)
            stopMomentum()
            return
        }
        if nextX >= maxX {
            applyOffset(maxX)
            stopMomentum()
            return
        }
        applyOffset(nextX)

        if abs(velocityX) < 18 {
            stopMomentum()
        }
    }

    private func snapBackToBounds() {
        stopMomentum()
        let target = min(max(0, offsetX), maxScrollOffset)
        UIView.animate(
            withDuration: 0.26,
            delay: 0,
            usingSpringWithDamping: 0.86,
            initialSpringVelocity: 0,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.applyOffset(target)
            self.layoutIfNeeded()
        }
    }
}
