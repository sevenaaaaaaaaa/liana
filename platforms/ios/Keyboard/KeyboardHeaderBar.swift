import UIKit

/// Layer 1 独立顶栏组件：严格实现「单态互斥槽位 + 零 Auto Layout 冲突 + 零遮罩保证」。
///
/// 顶栏永远只包含三个严格互斥的子容器，由 `apply(state: KeyboardHeaderState)` 唯一驱动：
/// - `idleSlot`（空闲态）：左侧松萝抽屉键 + 居中快捷入口坞 + 右侧收起键盘键；
/// - `candidateSlot`（候选 / 链式联想态）：横向 `UIStackView`，全部可隐藏槽位均采用 999 优先级宽约束，
///   彻底消除与 `UIStackView` 隐藏机制（`UISV-hiding` 1000）之间的约束冲突；
/// - `otpSlot`（待用验证码态）：仅空闲且有有效验证码时可见，打字瞬间自动隐藏让位给候选栏。
final class KeyboardHeaderBar: UIView {

    // MARK: - 回调

    var onToggleDrawer: (() -> Void)?
    var onDismissKeyboard: (() -> Void)?
    var onTapEntry: ((ToolbarEntryID) -> Void)?
    var onVoiceLongPress: ((UILongPressGestureRecognizer) -> Void)?
    var onLegacyToolsLongPress: ((UILongPressGestureRecognizer) -> Void)?
    var onSelectCandidate: ((Int) -> Void)?
    var onCandidateSwipeUp: ((Int) -> Void)?
    var onCandidateHold: ((Int) -> Void)?
    var onToggleExpandedCandidates: (() -> Void)?
    var onClearInput: (() -> Void)?
    var onInsertTranslation: (() -> Void)?
    var onTranslationLongPress: ((UILongPressGestureRecognizer) -> Void)?
    var onInsertOTP: (() -> Void)?
    var onDismissOTP: (() -> Void)?

    // MARK: - 只读视图暴露（供测试与状态同步）

    private(set) var currentState: KeyboardHeaderState = KeyboardHeaderState.resolve(
        barHeight: 44, hasRawInput: false, hasPredictions: false, hasPendingOTP: false,
        isLandscapeCompact: false, inlineMarkedText: true, candidateCount: 0, hasTranslation: false
    )
    private(set) var toolbarButtonsByEntry: [ToolbarEntryID: ToolbarEntryButton] = [:]
    private(set) var candidateButtons: [CandidateChipButton] = []

    var deviceEntry: UIButton? { toolbarButtonsByEntry[.voice] }
    var clipboardEntry: UIButton? { toolbarButtonsByEntry[.clipboard] }
    var filesEntry: UIButton? { toolbarButtonsByEntry[.fileTransfer] }
    var facesEntry: UIButton? { toolbarButtonsByEntry[.emoji] }
    var toolEntry: UIButton? { toolbarButtonsByEntry[.commands] }
    var layoutEntry: UIButton? { toolbarButtonsByEntry[.settings] }

    var hasOTPBanner: Bool { otpBannerView != nil }

    // MARK: - 三个互斥槽位

    private let idleSlot = UIView()
    private let candidateSlot = UIStackView()
    private let otpSlot = UIView()

    // Idle slot 子视图
    private var brandDrawerButton: LianaPressButton!
    private let entryDock = UIStackView()
    private var dismissKeyboardButton: ToolbarEntryButton!
    private var idleLeadingConstraint: NSLayoutConstraint!
    private var idleTrailingConstraint: NSLayoutConstraint!
    private var dockWidthConstraint: NSLayoutConstraint!

    // Candidate slot 子视图
    private var candidateBrandButton: LianaPressButton!
    let composingLabel = UILabel()
    let candidateScroll = UIScrollView()
    private let candidateStrip = UIStackView()
    let translationChip = LianaPressButton(frame: .zero)
    private var expandCandidateButton: LianaPressButton!
    private var clearButton: LianaPressButton!
    private var candidateLeadingConstraint: NSLayoutConstraint!
    private var candidateTrailingConstraint: NSLayoutConstraint!
    private var compositionWidthConstraint: NSLayoutConstraint!
    private var translationWidthConstraint: NSLayoutConstraint!

    // OTP slot 子视图
    private var otpBannerView: UIView?
    private var otpCodeLabel: UILabel?

    // 候选渲染去重缓存
    private var renderedItems: [String] = []
    private var renderedShowingPredictions = false
    private var renderedLearned: Set<String> = []
    private var renderedFontSize: CGFloat = 0

    private static let dockEntryWidth: CGFloat = 44

    // MARK: - 初始化

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true
        accessibilityIdentifier = "keyboard.header"
        buildIdleSlot()
        buildCandidateSlot()
        buildOTPSlot()
        apply(state: currentState, availableWidth: 375, safeLeading: 10, safeTrailing: 10, isLandscapeCompact: false, hasToolbarEntries: true)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - 视图构建

    private func makeBrandButton(id: String) -> LianaPressButton {
        let brand = LianaPressButton(frame: .zero)
        brand.surface = .plain
        brand.rounded = 16
        brand.accessibilityIdentifier = id
        brand.accessibilityLabel = "松萝功能抽屉"
        brand.accessibilityHint = "点按展开键盘功能抽屉与设置"

        let brandPill = UIView()
        brandPill.tag = 0xB8A1
        brandPill.isUserInteractionEnabled = false
        brandPill.backgroundColor = LianaPalette.primary.withAlphaComponent(0.14)
        brandPill.layer.cornerCurve = .continuous
        brandPill.layer.cornerRadius = 15
        brandPill.translatesAutoresizingMaskIntoConstraints = false
        brand.addSubview(brandPill)

        let brandIcon = UIImageView(
            image: UIImage(
                systemName: "leaf.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            )?.withRenderingMode(.alwaysTemplate)
        )
        brandIcon.tag = 0xB8A2
        brandIcon.tintColor = LianaPalette.primary
        brandIcon.contentMode = .scaleAspectFit
        brandIcon.isUserInteractionEnabled = false
        brandIcon.translatesAutoresizingMaskIntoConstraints = false
        brandPill.addSubview(brandIcon)

        let prefH = brandPill.heightAnchor.constraint(equalToConstant: 30)
        prefH.priority = .init(900)
        NSLayoutConstraint.activate([
            brandPill.centerXAnchor.constraint(equalTo: brand.centerXAnchor),
            brandPill.centerYAnchor.constraint(equalTo: brand.centerYAnchor),
            prefH,
            brandPill.heightAnchor.constraint(lessThanOrEqualTo: brand.heightAnchor, constant: -8),
            brandPill.widthAnchor.constraint(equalToConstant: 34),
            brandIcon.centerXAnchor.constraint(equalTo: brandPill.centerXAnchor),
            brandIcon.centerYAnchor.constraint(equalTo: brandPill.centerYAnchor),
            brandIcon.widthAnchor.constraint(equalToConstant: 17),
            brandIcon.heightAnchor.constraint(equalToConstant: 17),
        ])
        brand.addAction(UIAction { [weak self] _ in self?.onToggleDrawer?() }, for: .touchUpInside)
        brand.translatesAutoresizingMaskIntoConstraints = false
        return brand
    }

    private func makeActionButton(symbol: String, label: String, id: String) -> LianaPressButton {
        let button = LianaPressButton(frame: .zero)
        button.surface = .plain
        button.rounded = 10
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 17, weight: .regular), forImageIn: .normal)
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    private func buildIdleSlot() {
        idleSlot.backgroundColor = .clear
        idleSlot.accessibilityIdentifier = "keyboard.header.idle"
        idleSlot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(idleSlot)
        idleLeadingConstraint = idleSlot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        idleTrailingConstraint = idleSlot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        NSLayoutConstraint.activate([
            idleLeadingConstraint,
            idleTrailingConstraint,
            idleSlot.topAnchor.constraint(equalTo: topAnchor),
            idleSlot.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        brandDrawerButton = makeBrandButton(id: "drawer.open")
        idleSlot.addSubview(brandDrawerButton)

        entryDock.axis = .horizontal
        entryDock.distribution = .fillEqually
        entryDock.accessibilityIdentifier = "layout.drag"
        entryDock.translatesAutoresizingMaskIntoConstraints = false
        idleSlot.addSubview(entryDock)

        dismissKeyboardButton = ToolbarEntryButton(symbol: "keyboard.chevron.compact.down", title: "收起键盘", id: "keyboard.dismiss.bar")
        dismissKeyboardButton.translatesAutoresizingMaskIntoConstraints = false
        dismissKeyboardButton.addAction(UIAction { [weak self] _ in self?.onDismissKeyboard?() }, for: .touchUpInside)
        idleSlot.addSubview(dismissKeyboardButton)

        dockWidthConstraint = entryDock.widthAnchor.constraint(equalToConstant: 0)
        dockWidthConstraint.priority = .init(999)
        let dockCenterX = entryDock.centerXAnchor.constraint(equalTo: idleSlot.centerXAnchor)
        dockCenterX.priority = .init(900)

        NSLayoutConstraint.activate([
            brandDrawerButton.leadingAnchor.constraint(equalTo: idleSlot.leadingAnchor),
            brandDrawerButton.widthAnchor.constraint(equalToConstant: 42),
            brandDrawerButton.topAnchor.constraint(equalTo: idleSlot.topAnchor),
            brandDrawerButton.bottomAnchor.constraint(equalTo: idleSlot.bottomAnchor),

            dismissKeyboardButton.trailingAnchor.constraint(equalTo: idleSlot.trailingAnchor),
            dismissKeyboardButton.widthAnchor.constraint(equalToConstant: 40),
            dismissKeyboardButton.topAnchor.constraint(equalTo: idleSlot.topAnchor),
            dismissKeyboardButton.bottomAnchor.constraint(equalTo: idleSlot.bottomAnchor),

            dockCenterX,
            dockWidthConstraint,
            entryDock.leadingAnchor.constraint(greaterThanOrEqualTo: brandDrawerButton.trailingAnchor, constant: 2),
            entryDock.trailingAnchor.constraint(lessThanOrEqualTo: dismissKeyboardButton.leadingAnchor, constant: -2),
            entryDock.topAnchor.constraint(equalTo: idleSlot.topAnchor),
            entryDock.bottomAnchor.constraint(equalTo: idleSlot.bottomAnchor),
        ])
    }

    private func buildCandidateSlot() {
        candidateSlot.axis = .horizontal
        candidateSlot.alignment = .fill
        candidateSlot.spacing = 4
        candidateSlot.backgroundColor = .clear
        candidateSlot.isHidden = true
        candidateSlot.accessibilityIdentifier = "keyboard.header.candidates"
        candidateSlot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(candidateSlot)
        candidateLeadingConstraint = candidateSlot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        candidateTrailingConstraint = candidateSlot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            candidateLeadingConstraint,
            candidateTrailingConstraint,
            candidateSlot.topAnchor.constraint(equalTo: topAnchor),
            candidateSlot.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // 1) 联想态品牌抽屉键（999 优先级宽约束，隐藏时与 UISV-hiding 零冲突）
        candidateBrandButton = makeBrandButton(id: "drawer.open.predictions")
        candidateBrandButton.isHidden = true
        let brandW = candidateBrandButton.widthAnchor.constraint(equalToConstant: 42)
        brandW.priority = .init(999)
        brandW.isActive = true
        candidateSlot.addArrangedSubview(candidateBrandButton)

        // 2) 降级拼音胶囊（仅关闭内联拼音时显示）
        composingLabel.font = .systemFont(ofSize: 12, weight: .medium)
        composingLabel.textColor = LianaPalette.muted
        composingLabel.lineBreakMode = .byTruncatingMiddle
        composingLabel.clipsToBounds = true
        composingLabel.isHidden = true
        composingLabel.accessibilityIdentifier = "composition"
        composingLabel.translatesAutoresizingMaskIntoConstraints = false
        compositionWidthConstraint = composingLabel.widthAnchor.constraint(equalToConstant: 0)
        compositionWidthConstraint.priority = .init(999)
        compositionWidthConstraint.isActive = true
        candidateSlot.addArrangedSubview(composingLabel)

        // 3) 候选 / 联想横向滚动条（拿满全部剩余净宽，绝不设置 layer.mask）
        candidateScroll.backgroundColor = .clear
        candidateScroll.clipsToBounds = true
        candidateScroll.contentInsetAdjustmentBehavior = .never
        candidateScroll.showsHorizontalScrollIndicator = false
        candidateScroll.accessibilityIdentifier = "candidates.scroll"
        candidateScroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        candidateScroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        candidateScroll.translatesAutoresizingMaskIntoConstraints = false

        candidateStrip.axis = .horizontal
        candidateStrip.alignment = .fill
        candidateStrip.spacing = 6
        candidateStrip.layoutMargins = UIEdgeInsets(top: 0, left: 2, bottom: 0, right: 6)
        candidateStrip.isLayoutMarginsRelativeArrangement = true
        candidateStrip.insetsLayoutMarginsFromSafeArea = false
        candidateStrip.translatesAutoresizingMaskIntoConstraints = false
        candidateScroll.addSubview(candidateStrip)
        NSLayoutConstraint.activate([
            candidateStrip.leadingAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.leadingAnchor),
            candidateStrip.trailingAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.trailingAnchor),
            candidateStrip.topAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.topAnchor),
            candidateStrip.bottomAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.bottomAnchor),
            candidateStrip.heightAnchor.constraint(equalTo: candidateScroll.frameLayoutGuide.heightAnchor),
        ])
        candidateSlot.addArrangedSubview(candidateScroll)

        // 4) 双语译文芯片
        translationChip.surface = .utility
        translationChip.rounded = 8
        translationChip.titleLabel?.font = LianaPalette.font(12, weight: .medium, maximum: 15)
        translationChip.titleLabel?.lineBreakMode = .byTruncatingTail
        translationChip.contentEdgeInsets = UIEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)
        translationChip.accessibilityIdentifier = "translation.chip"
        translationChip.accessibilityLabel = "译文，点按插入，长按切换语言与云端设置"
        translationChip.isHidden = true
        translationChip.addAction(UIAction { [weak self] _ in self?.onInsertTranslation?() }, for: .touchUpInside)
        let chipPress = UILongPressGestureRecognizer(target: self, action: #selector(handleTranslationLongPress(_:)))
        chipPress.minimumPressDuration = 0.4
        translationChip.addGestureRecognizer(chipPress)
        translationChip.translatesAutoresizingMaskIntoConstraints = false
        translationWidthConstraint = translationChip.widthAnchor.constraint(equalToConstant: 0)
        translationWidthConstraint.priority = .init(999)
        translationWidthConstraint.isActive = true
        candidateSlot.addArrangedSubview(translationChip)

        // 5) 展开更多候选按钮
        expandCandidateButton = makeActionButton(symbol: "chevron.down", label: "展开更多候选词", id: "candidates.expand")
        expandCandidateButton.isHidden = true
        let expandW = expandCandidateButton.widthAnchor.constraint(equalToConstant: 34)
        expandW.priority = .init(999)
        expandW.isActive = true
        expandCandidateButton.addAction(UIAction { [weak self] _ in self?.onToggleExpandedCandidates?() }, for: .touchUpInside)
        candidateSlot.addArrangedSubview(expandCandidateButton)

        // 6) 取消/清除按钮
        clearButton = makeActionButton(symbol: "xmark", label: "取消当前输入", id: "composition.clear")
        let clearW = clearButton.widthAnchor.constraint(equalToConstant: 34)
        clearW.priority = .init(999)
        clearW.isActive = true
        clearButton.addAction(UIAction { [weak self] _ in self?.onClearInput?() }, for: .touchUpInside)
        candidateSlot.addArrangedSubview(clearButton)
    }

    private func buildOTPSlot() {
        otpSlot.backgroundColor = .clear
        otpSlot.isHidden = true
        otpSlot.alpha = 0
        otpSlot.isUserInteractionEnabled = false
        otpSlot.accessibilityIdentifier = "keyboard.header.otp"
        otpSlot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(otpSlot)
        NSLayoutConstraint.activate([
            otpSlot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            otpSlot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            otpSlot.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            otpSlot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    // MARK: - 顶栏快捷入口

    func rebuildToolbarEntries(_ entries: [ToolbarEntryID], secureField: Bool) {
        for view in entryDock.arrangedSubviews {
            entryDock.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        toolbarButtonsByEntry.removeAll()

        let sanitized = ToolbarEntryID.sanitize(entries)
        for item in sanitized {
            let button = ToolbarEntryButton(symbol: item.symbol, title: item.title, id: item.accessibilityID)
            button.accessibilityLabel = item.title
            button.addAction(UIAction { [weak self] _ in self?.onTapEntry?(item) }, for: .touchUpInside)
            switch item {
            case .voice:
                button.accessibilityHint = "点按去主 App 录音；长按粘贴上次录音文字"
                button.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(handleVoiceHold(_:))))
            case .clipboard:
                button.isEnabled = !secureField
            case .commands:
                let legacyPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLegacyToolsLongPress(_:)))
                legacyPress.minimumPressDuration = 0.4
                button.addGestureRecognizer(legacyPress)
            default:
                break
            }
            toolbarButtonsByEntry[item] = button
            entryDock.addArrangedSubview(button)
        }
        dockWidthConstraint.constant = CGFloat(sanitized.count) * Self.dockEntryWidth
    }

    func setClipboardEnabled(_ enabled: Bool) {
        clipboardEntry?.isEnabled = enabled
    }

    func updateDrawerButton(open: Bool) {
        let symbol = open ? "chevron.up" : "leaf.fill"
        let img = UIImage(
            systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        )?.withRenderingMode(.alwaysTemplate)
        for brand in [brandDrawerButton, candidateBrandButton].compactMap({ $0 }) {
            if let icon = brand.viewWithTag(0xB8A2) as? UIImageView {
                icon.image = img
                brand.accessibilityValue = open ? "已展开" : nil
            }
        }
    }

    func updateExpandedCandidatesChevron(expanded: Bool) {
        let symbol = expanded ? "chevron.up" : "chevron.down"
        expandCandidateButton.setImage(UIImage(systemName: symbol), for: .normal)
    }

    // MARK: - 单态状态应用（唯一显隐入口）

    func apply(
        state: KeyboardHeaderState,
        availableWidth: CGFloat,
        safeLeading: CGFloat,
        safeTrailing: CGFloat,
        isLandscapeCompact: Bool,
        hasToolbarEntries: Bool
    ) {
        currentState = state

        // 严格单态互斥：非活跃槽位同时关闭 isHidden + alpha + isUserInteractionEnabled，
        // 物理与视觉双重杜绝任何槽位残留遮挡候选词。
        setSlot(idleSlot, visible: state.showIdleBar)
        setSlot(candidateSlot, visible: state.showCandidateBar)
        setSlot(otpSlot, visible: state.showOTPBanner)

        // 安全水平内边距（自动避开刘海/灵动岛与 iOS 26 顶部大圆角）
        if idleLeadingConstraint.constant != safeLeading { idleLeadingConstraint.constant = safeLeading }
        if idleTrailingConstraint.constant != -safeTrailing { idleTrailingConstraint.constant = -safeTrailing }
        if candidateLeadingConstraint.constant != safeLeading { candidateLeadingConstraint.constant = safeLeading }
        let candTrail = -max(6, safeTrailing - 2)
        if candidateTrailingConstraint.constant != candTrail { candidateTrailingConstraint.constant = candTrail }

        // Idle 子项可见性
        let hideDock = !hasToolbarEntries || isLandscapeCompact
        if entryDock.isHidden != hideDock { entryDock.isHidden = hideDock }
        if dismissKeyboardButton.isHidden != isLandscapeCompact {
            dismissKeyboardButton.isHidden = isLandscapeCompact
        }

        // Candidate 子项可见性与零冲突折叠
        if candidateBrandButton.isHidden != !state.showBrandInCandidateBar {
            candidateBrandButton.isHidden = !state.showBrandInCandidateBar
        }
        if composingLabel.isHidden != !state.showComposingPill {
            composingLabel.isHidden = !state.showComposingPill
        }
        let pillWidth: CGFloat = state.showComposingPill ? min(104, max(56, availableWidth * 0.26)) : 0
        if compositionWidthConstraint.constant != pillWidth {
            compositionWidthConstraint.constant = pillWidth
        }
        if translationChip.isHidden != !state.showTranslationChip {
            translationChip.isHidden = !state.showTranslationChip
        }
        if expandCandidateButton.isHidden != !state.showExpandButton {
            expandCandidateButton.isHidden = !state.showExpandButton
        }
        if clearButton.isHidden != !state.showClearButton {
            clearButton.isHidden = !state.showClearButton
        }
    }

    private func setSlot(_ slot: UIView, visible: Bool) {
        if slot.isHidden != !visible { slot.isHidden = !visible }
        let targetAlpha: CGFloat = visible ? 1 : 0
        if slot.alpha != targetAlpha { slot.alpha = targetAlpha }
        if slot.isUserInteractionEnabled != visible { slot.isUserInteractionEnabled = visible }
    }

    // MARK: - 候选词与联想词渲染

    func setComposingText(_ text: String, isActive: Bool) {
        if composingLabel.text != text { composingLabel.text = text }
        composingLabel.textColor = isActive ? LianaPalette.ink : LianaPalette.muted
    }

    func setTranslation(title: String, availableWidth: CGFloat) {
        let cap = max(84, min(116, availableWidth * 0.28))
        translationWidthConstraint.constant = title.isEmpty ? 0 : cap
        translationChip.setTitle(title, for: .normal)
    }

    func renderCandidates(
        items: [String],
        showingPredictions: Bool,
        learned: Set<String>,
        fontSize: CGFloat
    ) {
        let needRender = renderedItems != items
            || renderedShowingPredictions != showingPredictions
            || renderedLearned != learned
            || renderedFontSize != fontSize
        guard needRender else { return }

        renderedItems = items
        renderedShowingPredictions = showingPredictions
        renderedLearned = learned
        renderedFontSize = fontSize

        candidateScroll.setContentOffset(.zero, animated: false)

        while candidateButtons.count < items.count {
            let btn = makeCandidateButton(index: candidateButtons.count)
            candidateButtons.append(btn)
            candidateStrip.addArrangedSubview(btn)
        }

        let firstFont = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let restFont = UIFont.systemFont(
            ofSize: showingPredictions ? max(15, fontSize - 1) : fontSize,
            weight: .regular
        )

        for (i, chip) in candidateButtons.enumerated() {
            let visible = i < items.count
            if chip.isHidden != !visible { chip.isHidden = !visible }
            if visible {
                let word = items[i]
                let font = (!showingPredictions && i == 0) ? firstFont : restFont
                if chip.title(for: .normal) != word || chip.titleLabel?.font != font {
                    UIView.performWithoutAnimation { chip.setTitle(word, for: .normal) }
                    chip.titleLabel?.font = font
                }
                if showingPredictions {
                    chip.chipStyle = i == 0 ? .predictionLead : .prediction
                } else if i == 0 {
                    chip.chipStyle = .primaryCandidate
                } else {
                    chip.chipStyle = .candidate
                }
                chip.isLearned = !showingPredictions && learned.contains(word)
            } else {
                chip.isLearned = false
            }
        }
    }

    private func makeCandidateButton(index: Int) -> CandidateChipButton {
        let b = CandidateChipButton(frame: .zero)
        b.chipStyle = index == 0 ? .primaryCandidate : .candidate
        b.titleLabel?.font = .systemFont(ofSize: LianaTheme.fontCandidate, weight: index == 0 ? .semibold : .regular)
        b.contentEdgeInsets = UIEdgeInsets(top: 5, left: 11, bottom: 5, right: 11)
        // 999 优先级：当按钮被隐藏时，UIStackView 的 UISV-hiding (width == 0 @ 1000) 不会产生任何约束冲突。
        let minW = b.widthAnchor.constraint(greaterThanOrEqualToConstant: 42)
        minW.priority = .init(999)
        minW.isActive = true
        b.tag = index
        b.accessibilityIdentifier = "candidate.\(index)"
        if index == 0 { b.accessibilityValue = "首选词" }
        b.addAction(UIAction { [weak self] _ in self?.onSelectCandidate?(index) }, for: .touchUpInside)

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleCandidateSwipeUp(_:)))
        swipeUp.direction = .up
        swipeUp.delaysTouchesEnded = false
        b.addGestureRecognizer(swipeUp)

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleCandidateHold(_:)))
        hold.minimumPressDuration = 0.45
        b.addGestureRecognizer(hold)
        return b
    }

    // MARK: - 验证码横幅（互斥槽位）

    func showOTPBanner(code: String) {
        if let label = otpCodeLabel, otpBannerView != nil {
            label.text = code
            return
        }
        dismissOTPBanner()
        let chip = UIView()
        chip.backgroundColor = LianaPalette.card
        chip.layer.cornerRadius = 10
        chip.layer.cornerCurve = .continuous
        chip.translatesAutoresizingMaskIntoConstraints = false

        let codeLabel = LianaUI.label(code, size: 17, weight: .semibold)
        codeLabel.textColor = LianaPalette.ink
        codeLabel.accessibilityIdentifier = "otp.code"
        otpCodeLabel = codeLabel

        let insertButton = LianaPressButton(frame: .zero)
        insertButton.surface = .primary
        insertButton.rounded = 8
        insertButton.setTitle("插入", for: .normal)
        insertButton.titleLabel?.font = LianaPalette.font(13, weight: .medium)
        insertButton.heightAnchor.constraint(equalToConstant: 30).isActive = true
        insertButton.widthAnchor.constraint(equalToConstant: 52).isActive = true
        insertButton.addAction(UIAction { [weak self] _ in self?.onInsertOTP?() }, for: .touchUpInside)

        let dismissButton = LianaPressButton(frame: .zero)
        dismissButton.surface = .plain
        dismissButton.rounded = 8
        dismissButton.setTitle("✕", for: .normal)
        dismissButton.titleLabel?.font = LianaPalette.font(12)
        dismissButton.heightAnchor.constraint(equalToConstant: 30).isActive = true
        dismissButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        dismissButton.addAction(UIAction { [weak self] _ in self?.onDismissOTP?() }, for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [codeLabel, UIView(), insertButton, dismissButton])
        row.alignment = .center
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: chip.topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -2),
        ])

        otpSlot.addSubview(chip)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: otpSlot.leadingAnchor),
            chip.trailingAnchor.constraint(equalTo: otpSlot.trailingAnchor),
            chip.topAnchor.constraint(equalTo: otpSlot.topAnchor),
            chip.bottomAnchor.constraint(equalTo: otpSlot.bottomAnchor),
        ])
        otpBannerView = chip
    }

    func dismissOTPBanner() {
        otpBannerView?.removeFromSuperview()
        otpBannerView = nil
        otpCodeLabel = nil
    }

    // MARK: - 主题原地刷新

    func refreshTheme() {
        for brand in [brandDrawerButton, candidateBrandButton].compactMap({ $0 }) {
            brand.refreshAppearance()
            if let pill = brand.viewWithTag(0xB8A1) {
                pill.backgroundColor = LianaPalette.primary.withAlphaComponent(0.14)
            }
            if let icon = brand.viewWithTag(0xB8A2) as? UIImageView {
                icon.tintColor = LianaPalette.primary
            }
        }
        dismissKeyboardButton?.refreshAppearance()
        for (_, btn) in toolbarButtonsByEntry {
            btn.refreshAppearance()
        }
        for chip in candidateButtons {
            chip.applyChipStyle()
        }
        translationChip.refreshAppearance()
        expandCandidateButton?.refreshAppearance()
        clearButton?.refreshAppearance()
        otpBannerView?.backgroundColor = LianaPalette.card
        otpCodeLabel?.textColor = LianaPalette.ink
    }

    // MARK: - 手势转发

    @objc private func handleVoiceHold(_ g: UILongPressGestureRecognizer) {
        onVoiceLongPress?(g)
    }

    @objc private func handleLegacyToolsLongPress(_ g: UILongPressGestureRecognizer) {
        onLegacyToolsLongPress?(g)
    }

    @objc private func handleTranslationLongPress(_ g: UILongPressGestureRecognizer) {
        onTranslationLongPress?(g)
    }

    @objc private func handleCandidateSwipeUp(_ g: UISwipeGestureRecognizer) {
        guard let b = g.view as? UIButton else { return }
        onCandidateSwipeUp?(b.tag)
    }

    @objc private func handleCandidateHold(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let v = g.view else { return }
        onCandidateHold?(v.tag)
    }
}
