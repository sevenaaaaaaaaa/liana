import UIKit

/// iOS 黑白体验：docs/design/IOS-EXPERIENCE.md。
enum LianaTheme {
    // 必须用 var：主题切换后这里要跟着变。static let 会在首次访问时把颜色固化，
    // 换主题后键盘还是旧色。
    static var bg: UIColor { LianaPalette.keyboard }
    static var key: UIColor { LianaPalette.key }
    static var keyPressed: UIColor { LianaPalette.pressed }
    static var text: UIColor { LianaPalette.ink }
    static var secondary: UIColor { LianaPalette.muted }
    static var accent: UIColor { LianaPalette.ink }
    static let fontCandidate: CGFloat = 18
    static let fontKey: CGFloat = 20
    static let padSplitMinWidth: CGFloat = 600
}

/// 松萝 iOS 键盘扩展。
///
/// Rust 拼音与移动端本地形码、手写、滑行解码由串行后台队列驱动。
/// 键盘扩展使用紧凑词库；内存预算随设备和系统而变。
///
/// 触控创新（统一设计语言 §3）：
/// - 全键触觉反馈（§3.1）
/// - 候选上滑直上屏（§3.2）
/// - 退格长按连删（§3.3）
/// - 折叠屏几何守恒 + 中缝工作台（FOLDABLE-ADAPTATION.md §4 §5）
class KeyboardViewController: UIInputViewController {

    // MARK: - 输入状态（与视图生命周期解耦：视图重建不得丢失）

    private let engine = MobileEngine()
    private var method = MobileInputMethod.saved
    private var english = false
    private var traditional = false
    private var latestRequest = 0
    private var candidateRaw = ""
    private var visibleForInput = true
    private var candidateButtons: [UIButton] = []
    private var renderedCandidates: [String] = []
    private var renderedCandidateFont: Double = 0
    private var handwritingPanel: HandwritingPanel?
    private var featurePanel: KeyboardToolsPanel?
    /// 跨设备同步（词库增量 + 配置快照）的发送通道；与剪贴板通道分开，互不抢占。
    private var syncSender: PetLinkSender?
    /// 验证码浮出芯片（快捷指令自动化写入，120 秒内有效，用过即焚）。
    private var otpChip: UIView?
    private var otpChipTimer: Timer?
    /// 命令台：入口收敛的第一步，和旧面板并存（长按「输入工具」进入）。
    private var commandSheet: KeyboardCommandSheet?
    private var clipboardSender: PetLinkSender?
    private var glidePoints: [CGPoint] = []
    private var candidates: [String] = []
    private var rawInput = ""
    private var composingText = ""
    private enum Page { case letters, numbers, symbols }
    private var page: Page = .letters
    private var shifted = false
    private var capsLocked = false
    private var lastShiftTap: TimeInterval = 0
    private var saveWork: DispatchWorkItem?
    private var documentID: UUID?
    private var heightConstraint: NSLayoutConstraint?
    private var composingLabel: UILabel!
    private var clearButton: UIButton!
    private var returnButtons: [UIButton] = []
    private var preferences = KeyboardPreferences.load()
    private var entryDock: UIStackView!
    private var toolEntry: UIButton?
    private var layoutEntry: UIButton?
    private var deviceEntry: UIButton?
    private var entryLeading: NSLayoutConstraint!
    private var compositionLeading: NSLayoutConstraint!
    private var compositionWidth: NSLayoutConstraint!
    private var areaHeight: NSLayoutConstraint!
    private var rootBottom: NSLayoutConstraint!
    private var adjustmentPanel: UIView?
    /// 输入教练面板（周报 + 学习词）。单独存一份，避免和工具面板/手感面板抢同一块。
    private var coachPanel: UIView?
    /// 「剪贴」入口自己的落地面板：剪贴板内容 + 跨设备收发动作。
    private var clipboardPanel: ClipboardPanel?
    /// 当前面板由哪个 dock 入口打开（高亮跟随点击的入口，而不是全部挂在「更多」上）。
    private var activePanelEntryID: String?
    private var clipboardEntry: UIButton?
    private var filesEntry: UIButton?
    private var facesEntry: UIButton?
    private var devicePanel: BluetoothDevicePanel?
    /// 长按滑动后弹出的临时条（数字/字母选择、常用短语）。
    private var gesturePanel: UIView?
    private var gestureHint: UILabel?
    private var gestureHintWork: DispatchWorkItem?
    private var dragStart = KeyboardPreferences()
    private var geometrySave: DispatchWorkItem?
    private var isAdjusting = false
    private var clearSuppressed = false
    private var rows: [String] {
        switch page {
        case .letters: return ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        case .numbers: return ["1234567890", "-/:;()$&@\"", ".,?!'"]
        case .symbols: return preferences.symbolRows.filter { !$0.isEmpty }
        }
    }
    private var shiftTitle: String { page == .letters ? (capsLocked ? "⇪" : "⇧") : (page == .numbers ? "#+=" : "123") }

    // MARK: - 视图

    private var candidateStrip: UIStackView!
    private var chromeRoot: UIStackView!
    private var chromeHeader: UIView!
    private var stripHeight: NSLayoutConstraint!
    private var candidateScroll: UIScrollView!
    private var translationChip: LianaPressButton!
    private var translationChipWidth: NSLayoutConstraint!
    private var translationText = ""
    private var translationWork: DispatchWorkItem?
    private var translator: MixedLanguageLine?
    private let cloud = CloudTranslator()
    private var translationConfig = TranslationConfigStore.load()
    private var translationKey = TranslationConfigStore.apiKey()
    private var hapticsEnabled = UserDefaults.standard.object(forKey: "keyboard.haptics") as? Bool ?? true
    private var modeButton: UIButton!
    private var tradButton: UIButton!
    private var backspaceButtons: [UIButton] = []
    private var keyboardArea: UIView!

    /// 中缝工作台（仅分体形态存在）
    private var wbComposing: UILabel?
    private var wbGrid: UIStackView?
    private var wbCursor: UIStackView?
    private var wbButtons: [UIButton] = []
    private var wbHint: UILabel?

    private var repeatTimer: Timer?
    private let hapticLight = UIImpactFeedbackGenerator(style: .light)
    private let hapticStrong = UIImpactFeedbackGenerator(style: .medium)
    /// 内核语言清单缓存：会话里注册表不会变，而菜单在每次键盘重建都要重建，
    /// 不缓存的话连按个 Shift 都会跨界调 FFI 再解析一遍 JSON。
    private var cachedMenuOrder: [String]?
    private var cachedMenuLabels: [String: String]?

    private static let rowSpacing: CGFloat = 7
    /// 顶栏快捷入口：6 个同尺寸图标，与语音设备入口同一排。
    private static let dockEntryWidth: CGFloat = 44
    private static let dockCount: CGFloat = 6
    private static var dockWidth: CGFloat { dockCount * dockEntryWidth }
    /// 候选栏 50pt：字号 18 + 上下 6pt 内边距后仍留出呼吸空间，
    /// 触控热区也比 46pt 时多出一线（候选是键盘上点得最多的目标）。
    private static let stripHeight: CGFloat = 50
    private static let headerHeight: CGFloat = 52
    private static let dockHeight: CGFloat = 48
    private static let cursorRowHeight: CGFloat = 44
    private static let wbCandidateRowHeight: CGFloat = 44
    private var keyboardAreaHeight: CGFloat { 4 * CGFloat(preferences.keyHeight) + 3 * Self.rowSpacing }

    /// 当前几何签名；空串表示尚未构建。
    private var layoutSignature = ""
    private var isAssembling = false

    // MARK: - 生命周期

    override func loadView() {
        let root = KeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
        root.allowsSelfSizing = true
        view = root
        inputView = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyAppearance()
        engine.onUpdate = { [weak self] in self?.receive($0) }
        primaryLanguage = "zh-Hans"
        buildUI()
        latestRequest = engine.start(bundle: Bundle(for: KeyboardViewController.self), mode: method.rawValue)
        hapticLight.prepare()
        hapticStrong.prepare()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        visibleForInput = true
        syncToolbarState()
        checkPendingOTP()
    }

    override func viewWillDisappear(_ animated: Bool) {
        saveWork?.cancel()
        InputCoach.shared.flush()
        visibleForInput = false
        featurePanel?.removeFromSuperview(); featurePanel = nil
        clipboardPanel?.removeFromSuperview(); clipboardPanel = nil
        adjustmentPanel?.removeFromSuperview(); adjustmentPanel = nil
        closeGesturePanel(); hideGestureHint()
        rawInput = ""; candidateRaw = ""; candidates = []; composingText = ""
        handwritingPanel?.clear(); renderCandidates()
        clipboardSender?.disconnect(); clipboardSender = nil
        syncSender?.disconnect(); syncSender = nil
        _ = engine.submit(.save, document: nil)
        preferences.save()
        devicePanel?.stop()
        devicePanel?.removeFromSuperview()
        devicePanel = nil
        stopRepeat()
        _ = engine.submit(.clear, document: nil)
        super.viewWillDisappear(animated)
    }

    deinit {
        repeatTimer?.invalidate()
        saveWork?.cancel()
        geometrySave?.cancel()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        let id = textDocumentProxy.documentIdentifier
        if let previous = documentID, previous != id {
            devicePanel?.stop()
            send(.clear)
        }
        documentID = id
    }

    private func send(_ action: MobileEngine.Action) {
        let id = textDocumentProxy.documentIdentifier
        if let documentID, documentID != id { _ = engine.submit(.clear, document: id) }
        documentID = id
        latestRequest = engine.submit(action, document: id)
        // 输入教练账本：只数按键，上屏与删除在 receive 里按引擎回报记
        if case .feed = action { InputCoach.shared.noteKey() }
    }
    func whenInputIdle(_ completion: @escaping () -> Void) { engine.whenIdle(completion) }
    private func receive(_ update: MobileEngine.Update) {
        guard visibleForInput, update.document == nil || update.document == textDocumentProxy.documentIdentifier else { return }
        if !update.committed.isEmpty {
            textDocumentProxy.insertText(update.committed)
            InputCoach.shared.noteChars(update.committed.count)
            if update.sequence >= latestRequest { handwritingPanel?.clear() }
            scheduleSave()
        }
        if update.deletes > 0 { InputCoach.shared.noteDelete() }
        for _ in 0..<update.deletes { textDocumentProxy.deleteBackward() }
        guard update.sequence >= latestRequest else { return }
        candidates = update.snapshot.candidates
        rawInput = update.snapshot.raw
        candidateRaw = rawInput
        if let message = update.snapshot.message { announce(message) }
        composingText = update.snapshot.message ?? update.snapshot.preedit
        renderCandidates()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in _ = self?.engine.submit(.save, document: nil) }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    // MARK: - UI 骨架（只建一次：候选栏 + 可重建的键盘区）

    private func buildUI() {
        view.backgroundColor = LianaTheme.bg
        // 单指输入：避免双指/掌压同时命中两个键各上一次屏
        view.isMultipleTouchEnabled = false
        view.tintColor = LianaPalette.ink

        let root = UIStackView()
        chromeRoot = root
        root.axis = .vertical
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            root.topAnchor.constraint(equalTo: view.topAnchor),
        ])
        rootBottom = root.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8 - CGFloat(preferences.bottomPadding))
        rootBottom.isActive = true

        let header = UIView()
        chromeHeader = header
        header.heightAnchor.constraint(equalToConstant: Self.headerHeight).isActive = true
        composingLabel = UILabel()
        composingLabel.font = .systemFont(ofSize: 13, weight: .medium)
        composingLabel.textColor = LianaTheme.secondary
        composingLabel.lineBreakMode = .byTruncatingMiddle
        composingLabel.accessibilityIdentifier = "composition"
        composingLabel.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(composingLabel)
        compositionLeading = composingLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 8)
        compositionWidth = composingLabel.widthAnchor.constraint(equalToConstant: 120)
        NSLayoutConstraint.activate([compositionLeading, compositionWidth, composingLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor)])
        entryDock = UIStackView()
        entryDock.axis = .horizontal
        entryDock.distribution = .fillEqually
        entryDock.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(entryDock)
        entryLeading = entryDock.leadingAnchor.constraint(equalTo: header.leadingAnchor)
        NSLayoutConstraint.activate([entryLeading, entryDock.widthAnchor.constraint(equalToConstant: Self.dockWidth), entryDock.heightAnchor.constraint(equalToConstant: Self.dockHeight), entryDock.centerYAnchor.constraint(equalTo: header.centerYAnchor)])
        entryDock.accessibilityIdentifier = "layout.drag"
        entryDock.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragLayout(_:))))
        let devices = railEntry("waveform", title: "语音", label: "语音输入", id: "devices.open")
        deviceEntry = devices
        devices.accessibilityHint = "点按打开语音与外接设备；本地语音在主 App 录音，回键盘接收"
        // 点按：去宿主 App 录音（键盘扩展拿不到麦克风，只能接力）；
        // 长按：把上次录好的文字直接粘上来。
        devices.addAction(UIAction { [weak self] _ in self?.openHostVoice() }, for: .touchUpInside)
        devices.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(onVoiceHold(_:))))
        entryDock.addArrangedSubview(devices)
        let clipboard = railEntry("doc.on.clipboard", title: "剪贴", label: "剪贴板", id: "clip.open")
        clipboardEntry = clipboard
        clipboard.addAction(UIAction { [weak self] _ in self?.toggleClipboard() }, for: .touchUpInside)
        entryDock.addArrangedSubview(clipboard)
        let files = railEntry("tray.and.arrow.down", title: "文件", label: "发送文件", id: "file.open")
        filesEntry = files
        files.addAction(UIAction { [weak self] _ in
            self?.activePanelEntryID = "file.open"
            self?.receiveFromDock()
        }, for: .touchUpInside)
        entryDock.addArrangedSubview(files)
        let faces = railEntry("face.smiling", title: "表情", label: "表情", id: "faces.open")
        facesEntry = faces
        faces.addAction(UIAction { [weak self] _ in
            self?.activePanelEntryID = "faces.open"
            self?.openTools(section: 1)
        }, for: .touchUpInside)
        entryDock.addArrangedSubview(faces)
        let tools = railEntry("square.grid.2x2", title: "更多", label: "更多功能：输入工具与命令台", id: "tools.open")
        toolEntry = tools
        tools.accessibilityHint = "点按打开命令台；长按直达工具面板；拖动可调整键盘高度与入口位置"
        tools.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "增高键盘", target: self, selector: #selector(increaseHeight)),
            UIAccessibilityCustomAction(name: "降低键盘", target: self, selector: #selector(decreaseHeight)),
        ]
        // 短按进命令台（一个键 + 当前对象 + 算子）；长按直达旧的四格工具面板。
        // 命令台是主路径，旧面板降级成它里面的「更多工具」。
        tools.addAction(UIAction { [weak self] _ in self?.toggleCommands() }, for: .touchUpInside)
        // cancelsTouchesInView 默认为真，所以长按松手不会再触发上面那个短按回调。
        let legacyPress = UILongPressGestureRecognizer(target: self, action: #selector(openLegacyToolsLongPress(_:)))
        legacyPress.minimumPressDuration = 0.4
        tools.addGestureRecognizer(legacyPress)
        entryDock.addArrangedSubview(tools)
        let settings = railEntry("slider.horizontal.3", title: "布局", label: "布局与手感", id: "layout.settings")
        layoutEntry = settings
        settings.addAction(UIAction { [weak self] _ in self?.toggleAdjustments() }, for: .touchUpInside)
        entryDock.addArrangedSubview(settings)
        clearButton = toolbarButton("xmark", label: "取消当前输入", id: "composition.clear")
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(clearButton)
        NSLayoutConstraint.activate([clearButton.leadingAnchor.constraint(equalTo: composingLabel.trailingAnchor), clearButton.centerYAnchor.constraint(equalTo: header.centerYAnchor), clearButton.widthAnchor.constraint(equalToConstant: 44), clearButton.heightAnchor.constraint(equalToConstant: 44)])
        clearButton.addAction(UIAction { [weak self] _ in
            self?.handwritingPanel?.clear(); self?.send(.clear)
        }, for: .touchUpInside)
        tradButton = UIButton(type: .system)
        tradButton.setTitle("简", for: .normal)
        tradButton.accessibilityLabel = "切换简繁体"
        tradButton.addAction(UIAction { [weak self] _ in self?.onTraditionalToggle() }, for: .touchUpInside)
        root.addArrangedSubview(header)
        heightConstraint = view.heightAnchor.constraint(equalToConstant: Self.headerHeight + Self.stripHeight + keyboardAreaHeight + 12 + CGFloat(preferences.bottomPadding))
        heightConstraint?.priority = .init(999)
        heightConstraint?.isActive = true

        // 候选栏（横向滚动）
        let scroll = UIScrollView()
        candidateScroll = scroll
        scroll.isHidden = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stripHeight = scroll.heightAnchor.constraint(equalToConstant: Self.stripHeight); stripHeight.isActive = true
        candidateStrip = UIStackView()
        candidateStrip.translatesAutoresizingMaskIntoConstraints = false
        candidateStrip.axis = .horizontal
        candidateStrip.spacing = 10
        candidateStrip.layoutMargins = UIEdgeInsets(top: 1, left: 8, bottom: 1, right: 8)
        candidateStrip.isLayoutMarginsRelativeArrangement = true
        candidateStrip.insetsLayoutMarginsFromSafeArea = false
        scroll.addSubview(candidateStrip)
        NSLayoutConstraint.activate([
            candidateStrip.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            candidateStrip.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            candidateStrip.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            candidateStrip.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            candidateStrip.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        let stripRow = UIView()
        stripRow.translatesAutoresizingMaskIntoConstraints = false
        stripRow.heightAnchor.constraint(equalToConstant: Self.stripHeight).isActive = true
        stripRow.addSubview(scroll)
        translationChip = LianaPressButton(frame: .zero)
        translationChip.surface = .utility
        translationChip.rounded = 8
        translationChip.titleLabel?.font = LianaPalette.font(12, weight: .medium, maximum: 15)
        translationChip.titleLabel?.lineBreakMode = .byTruncatingTail
        translationChip.contentEdgeInsets = UIEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)
        translationChip.accessibilityIdentifier = "translation.chip"
        translationChip.accessibilityLabel = "译文，点按插入，长按切换语言与云端设置"
        translationChip.isHidden = true
        translationChip.addAction(UIAction { [weak self] _ in self?.insertTranslation() }, for: .touchUpInside)
        let chipPress = UILongPressGestureRecognizer(target: self, action: #selector(onTranslationChipLongPress(_:)))
        chipPress.minimumPressDuration = 0.4
        translationChip.addGestureRecognizer(chipPress)
        stripRow.addSubview(translationChip)
        translationChip.translatesAutoresizingMaskIntoConstraints = false
        translationChipWidth = translationChip.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: stripRow.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: stripRow.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: stripRow.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: translationChip.leadingAnchor, constant: -6),
            translationChip.trailingAnchor.constraint(equalTo: stripRow.trailingAnchor, constant: -8),
            translationChip.centerYAnchor.constraint(equalTo: stripRow.centerYAnchor),
            translationChip.heightAnchor.constraint(equalToConstant: 32),
            translationChipWidth,
        ])
        root.addArrangedSubview(stripRow)
        root.setCustomSpacing(4, after: stripRow)

        // 键盘区：几何随宽度变化整体重建（字母行 + 功能行 + 中缝工作台）
        let area = UIView()
        area.translatesAutoresizingMaskIntoConstraints = false
        areaHeight = area.heightAnchor.constraint(equalToConstant: keyboardAreaHeight)
        areaHeight.isActive = true
        area.accessibilityIdentifier = "keyboard.keys"
        area.clipsToBounds = true
        keyboardArea = area
        let glide = GlidePan(target: self, action: #selector(onGlide(_:)))
        glide.allow = { [weak self] point in
            guard let self, self.page == .letters, (self.english || self.method == .pinyin), self.featurePanel == nil, self.adjustmentPanel == nil, self.devicePanel == nil,
                  let key = self.keyboardArea.hitTest(point, with: nil) as? UIButton, let title = key.title(for: .normal) else { return false }
            return title.count == 1 && title.first!.isASCII && title.first!.isLetter
        }
        area.addGestureRecognizer(glide)
        root.addArrangedSubview(area)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateGeometry()
        rebuildKeyboardIfNeeded(animated: !layoutSignature.isEmpty)
        checkPendingOTP()
    }

    /// 检查快捷指令写入的待用验证码：有效则浮出芯片，一键插入（用过即焚）。
    func checkPendingOTP() {
        guard let pending = VerificationCodeStore.pending() else { return }
        guard otpChip == nil else { return }
        let chip = UIView()
        chip.backgroundColor = LianaPalette.card
        chip.layer.cornerRadius = 10
        chip.layer.cornerCurve = .continuous
        chip.translatesAutoresizingMaskIntoConstraints = false

        let codeLabel = LianaUI.label(pending.code, size: 17, weight: .semibold)
        codeLabel.textColor = LianaPalette.ink
        codeLabel.accessibilityIdentifier = "otp.code"
        let sourceLabel = LianaUI.label(pending.source, size: 11, muted: true)
        let insertButton = LianaPressButton(frame: .zero)
        insertButton.surface = .primary
        insertButton.rounded = 8
        insertButton.setTitle("插入", for: .normal)
        insertButton.titleLabel?.font = LianaPalette.font(13, weight: .medium)
        insertButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        insertButton.widthAnchor.constraint(equalToConstant: 52).isActive = true
        insertButton.addAction(UIAction { [weak self] _ in
            guard let self, let pending = VerificationCodeStore.pending() else { return }
            self.insertText(pending.code)
            VerificationCodeStore.consume()
            self.dismissOTPChip()
            self.announce("已插入验证码 \(pending.code)")
        }, for: .touchUpInside)
        let dismissButton = LianaPressButton(frame: .zero)
        dismissButton.surface = .plain
        dismissButton.rounded = 8
        dismissButton.setTitle("✕", for: .normal)
        dismissButton.titleLabel?.font = LianaPalette.font(12)
        dismissButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        dismissButton.widthAnchor.constraint(equalToConstant: 28).isActive = true
        dismissButton.addAction(UIAction { [weak self] _ in
            VerificationCodeStore.clear()
            self?.dismissOTPChip()
        }, for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [codeLabel, UIView(), insertButton, dismissButton])
        row.alignment = .center
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: chip.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -6),
        ])
        chip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(chip)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            chip.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            chip.topAnchor.constraint(equalTo: view.topAnchor, constant: 2),
            chip.heightAnchor.constraint(equalToConstant: 44),
        ])
        otpChip = chip
        let remaining = max(1, Int(pending.expiresAt - Date().timeIntervalSince1970))
        otpChipTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(remaining), repeats: false) { [weak self] _ in
            self?.hideOTPChip()
        }
    }

    private func dismissOTPChip() {
        otpChip?.removeFromSuperview()
        otpChip = nil
        otpChipTimer?.invalidate()
        otpChipTimer = nil
    }

    private func hideOTPChip() {
        VerificationCodeStore.clear()
        dismissOTPChip()
    }

    /// L1 连续性：只有几何签名变化才重建，且重建只换视图、不动输入状态。
    private func rebuildKeyboardIfNeeded(animated: Bool) {
        guard !isAssembling else { return }
        let width = view.bounds.width
        guard width > 0 else { return }

        let effectiveWidth = width >= 600 ? width : preferences.contentWidth(in: width)
        let layout = FoldLayout.derive(
            width: effectiveWidth,
            regularWidth: traitCollection.horizontalSizeClass == .regular,
            rememberedSoloPitch: FoldLayoutMemory.rememberedSoloPitch,
            keyHeight: CGFloat(preferences.keyHeight)
        )
        let signature = layout.signature + "-\(width)-\(preferences.alignment)-\(page)-\(shifted)-\(capsLocked)-\(currentMode())-\(preferences.nineKeyLayout.rawValue)"
        guard signature != layoutSignature else { return }

        layoutSignature = signature
        if layout.mode == .solo {
            FoldLayoutMemory.rememberSolo(pitch: layout.pitch, width: width)
        }

        isAssembling = true
        let apply: () -> Void = { [weak self] in
            guard let self else { return }
            if self.method == .handwriting && !self.english && self.page == .letters {
                self.assembleHandwriting()
            } else if self.method == .t9 && !self.english && self.page == .letters {
                self.assembleNineKey(layout)
            } else { switch layout.mode {
            case .solo: self.assembleSolo(layout)
            case .split: self.assembleSplit(layout)
            } }
            self.keyboardArea.layoutIfNeeded()
        }
        apply()
        isAssembling = false

        // 重建后：中/简/EN 标题、候选都必须原地恢复（L2）
        syncModeLabels()
        renderCandidates()
        if let adjustmentPanel { keyboardArea.bringSubviewToFront(adjustmentPanel) }
        if let devicePanel { keyboardArea.bringSubviewToFront(devicePanel) }
        if let featurePanel { keyboardArea.bringSubviewToFront(featurePanel) }
        if let clipboardPanel { keyboardArea.bringSubviewToFront(clipboardPanel) }
    }

    // MARK: - 布局 A：单块（外屏 / 手机）

    private func assembleSolo(_ layout: FoldLayout) {
        resetKeyboardArea()

        let avail = layout.clusterWidth
        let p = layout.pitch
        let rows = self.rows

        let column = UIStackView()
        column.axis = .vertical
        column.spacing = Self.rowSpacing
        column.alignment = .center
        column.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(column)
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: keyboardArea.leadingAnchor, constant: (view.bounds.width - avail - 2 * layout.margin) * CGFloat(preferences.alignment) + layout.margin + avail / 2),
            column.topAnchor.constraint(equalTo: keyboardArea.topAnchor),
            column.bottomAnchor.constraint(equalTo: keyboardArea.bottomAnchor),
        ])

        for (i, keys) in rows.enumerated() {
            var items: [(String, CGFloat, () -> Void)] = []
            let geometry = layout.thirdRowGeometry(keyCount: keys.count)
            let sideWidth = geometry.sideWidth
            if i == 2 { items.append((shiftTitle, sideWidth, { [weak self] in self?.onShift() })) }
            for ch in keys {
                let title = page == .letters && shifted ? String(ch).uppercased() : String(ch)
                items.append((title, i == 2 ? geometry.keyWidth : p, { [weak self] in self?.onCharacter(ch) }))
            }
            if i == 2 { items.append(("⌫", sideWidth, { [weak self] in self?.onBackspace() })) }
            let row = letterRow(items, height: layout.keyHeight, gap: layout.gap)
            column.addArrangedSubview(row)
        }

        // 功能行（外屏通栏，拇指公共区）
        column.addArrangedSubview(soloFunctionRow(layout, avail: avail))
    }

    private func soloFunctionRow(_ layout: FoldLayout, avail: CGFloat) -> UIStackView {
        let fnWidth = min(50, (avail - 72 - 5 * layout.gap) / 5)
        let spaceWidth = avail - 5 * fnWidth - 5 * layout.gap
        let items: [(String, CGFloat, () -> Void)] = [
            (page == .letters ? "123" : "ABC", fnWidth, { [weak self] in self?.togglePage() }),
            ("🌐", fnWidth, {}),
            ("中", fnWidth, { [weak self] in self?.onModeToggle() }),
            ("空格", spaceWidth, { [weak self] in self?.onSpace() }),
            (!english && method == .mspy ? ";" : (!english ? "，" : ","), fnWidth, { [weak self] in self?.onPunctuation() }),
            ("⏎", fnWidth, { [weak self] in self?.onEnter() }),
        ]
        let row = letterRow(items, height: layout.keyHeight, gap: layout.gap)
        modeButton = row.arrangedSubviews[2] as? UIButton
        configureModeMenu()
        return row
    }

    // MARK: - 布局 B：左右分体 + 中缝工作台（内屏 / Pad）

    private func assembleSplit(_ layout: FoldLayout) {
        resetKeyboardArea()

        let gap = layout.gap
        let cw = layout.clusterWidth
        let rows = self.rows
        // 与既有实现一致的双手分配：10→5/5、9→5/4、7→4/3
        let mids = [5, 5, 4]

        var leftRows: [UIStackView] = []
        var rightRows: [UIStackView] = []

        for (i, keys) in rows.enumerated() {
            let mid = mids[i]
            let leftKeys = keys.prefix(mid).map(String.init)
            let rightKeys = keys.dropFirst(mid).map(String.init)

            leftRows.append(clusterLetterRow(leftKeys, layout: layout, backspace: false, shift: i == 2))
            rightRows.append(clusterLetterRow(rightKeys, layout: layout, backspace: i == 2))
        }

        // 功能行：中/简/，/空格 贴内侧，. / ⏎ 靠外侧；空格两侧各一颗（拇指互不越界）
        let fnWidth = min(44, (cw - 64 - 3 * gap) / 3)
        let leftSpace = max(64, cw - 3 * fnWidth - 3 * gap)
        let leftFnItems: [(String, CGFloat, () -> Void)] = [
            (page == .letters ? "123" : "ABC", fnWidth, { [weak self] in self?.togglePage() }),
            ("🌐", fnWidth, {}),
            ("中", fnWidth, { [weak self] in self?.onModeToggle() }),
            ("空格", leftSpace, { [weak self] in self?.onSpace() }),
        ]
        let rightSpace = max(64, cw - 2 * fnWidth - 2 * gap)
        let rightFnItems: [(String, CGFloat, () -> Void)] = [
            ("空格", rightSpace, { [weak self] in self?.onSpace() }),
            (!english && method == .mspy ? ";" : ".", fnWidth, { [weak self] in
                if self?.method == .mspy && self?.english == false { self?.send(.feed(";")) } else { self?.insertText(".") }
            }),
            ("⏎", fnWidth, { [weak self] in self?.onEnter() }),
        ]

        let leftFn = letterRow(leftFnItems, height: layout.keyHeight, gap: layout.gap)
        let rightFn = letterRow(rightFnItems, height: layout.keyHeight, gap: layout.gap)
        modeButton = leftFn.arrangedSubviews[2] as? UIButton

        // 左侧键组贴左边缘、右侧贴右边缘：中缝吸收全部富余宽度
        let leftCluster = clusterStack(leftRows + [leftFn], alignment: .leading, width: cw)
        let rightCluster = clusterStack(rightRows + [rightFn], alignment: .trailing, width: cw)
        let gutter = makeWorkbench()

        let halves = UIStackView(arrangedSubviews: [leftCluster, gutter, rightCluster])
        halves.axis = .horizontal
        halves.alignment = .fill
        halves.spacing = 0
        halves.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(halves)
        NSLayoutConstraint.activate([
            halves.leadingAnchor.constraint(equalTo: keyboardArea.leadingAnchor, constant: layout.margin),
            halves.trailingAnchor.constraint(equalTo: keyboardArea.trailingAnchor, constant: -layout.margin),
            halves.topAnchor.constraint(equalTo: keyboardArea.topAnchor),
            halves.bottomAnchor.constraint(equalTo: keyboardArea.bottomAnchor),
        ])

        renderWorkbench()
    }

    private func clusterStack(_ rows: [UIStackView], alignment: UIStackView.Alignment, width: CGFloat) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: rows)
        stack.axis = .vertical
        stack.spacing = Self.rowSpacing
        stack.alignment = alignment
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        return stack
    }

    /// 一侧字母行：字母键距恒为 pitch；底行的退格吸收本组剩余宽度。
    private func clusterLetterRow(_ titles: [String], layout: FoldLayout, backspace: Bool, shift: Bool = false) -> UIStackView {
        var items: [(String, CGFloat, () -> Void)] = []
        if shift { items.append((shiftTitle, layout.pitch, { [weak self] in self?.onShift() })) }
        for t in titles {
            guard let ch = t.first else { continue }
            let title = page == .letters && shifted ? t.uppercased() : t
            items.append((title, layout.pitch, { [weak self] in self?.onCharacter(ch) }))
        }
        if backspace {
            let used = CGFloat(titles.count) * layout.pitch + CGFloat(titles.count) * layout.gap
            items.append(("⌫", max(layout.pitch, layout.clusterWidth - used), { [weak self] in self?.onBackspace() }))
        }
        let row = letterRow(items, height: layout.keyHeight, gap: layout.gap)
        return row
    }

    // MARK: - 中缝工作台（候选网格 + 光标移动 + 组合串）

    private func makeWorkbench() -> UIView {
        let gutter = UIView()
        gutter.translatesAutoresizingMaskIntoConstraints = false

        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 6
        box.translatesAutoresizingMaskIntoConstraints = false
        box.layoutMargins = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        box.isLayoutMarginsRelativeArrangement = true

        let composing = UILabel()
        composing.font = .systemFont(ofSize: 12)
        composing.textColor = LianaTheme.secondary
        composing.textAlignment = .center
        composing.lineBreakMode = .byTruncatingTail
        composing.heightAnchor.constraint(equalToConstant: 16).isActive = true
        wbComposing = composing
        box.addArrangedSubview(composing)

        // 候选网格：可竖向滚动，保证每个候选 ≥ 44pt 热区（不可达区不放高频键）
        let gridScroll = UIScrollView()
        gridScroll.contentInsetAdjustmentBehavior = .never
        gridScroll.showsVerticalScrollIndicator = false
        gridScroll.translatesAutoresizingMaskIntoConstraints = false
        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 4
        grid.translatesAutoresizingMaskIntoConstraints = false
        gridScroll.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: gridScroll.contentLayoutGuide.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: gridScroll.contentLayoutGuide.trailingAnchor),
            grid.topAnchor.constraint(equalTo: gridScroll.contentLayoutGuide.topAnchor),
            grid.bottomAnchor.constraint(equalTo: gridScroll.contentLayoutGuide.bottomAnchor),
            grid.widthAnchor.constraint(equalTo: gridScroll.frameLayoutGuide.widthAnchor),
        ])
        wbGrid = grid
        let hint = LianaUI.label("输入后，在这里选词", size: 12, muted: true); hint.textAlignment = .center
        hint.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true; wbHint = hint; grid.addArrangedSubview(hint)
        wbButtons = []
        for rowIndex in 0..<5 {
            let row = UIStackView(); row.axis = .horizontal; row.spacing = 4; row.distribution = .fillEqually
            for column in 0..<2 {
                let index = rowIndex*2+column
                if index < 9 { let button = workbenchCandidate("", index: index); wbButtons.append(button); row.addArrangedSubview(button) }
                else { row.addArrangedSubview(UIView()) }
            }
            row.heightAnchor.constraint(equalToConstant: Self.wbCandidateRowHeight).isActive = true; grid.addArrangedSubview(row)
        }
        box.addArrangedSubview(gridScroll)

        let cursor = UIStackView()
        cursor.axis = .horizontal
        cursor.spacing = 4
        cursor.distribution = .fillEqually
        cursor.heightAnchor.constraint(equalToConstant: Self.cursorRowHeight).isActive = true
        cursor.addArrangedSubview(keyButton("←") { [weak self] in self?.moveCursor(-1) })
        cursor.addArrangedSubview(keyButton("→") { [weak self] in self?.moveCursor(1) })
        wbCursor = cursor
        box.addArrangedSubview(cursor)

        gutter.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: gutter.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: gutter.trailingAnchor),
            box.topAnchor.constraint(equalTo: gutter.topAnchor),
            box.bottomAnchor.constraint(equalTo: gutter.bottomAnchor),
        ])
        return gutter
    }

    private func renderWorkbench() {
        guard let grid = wbGrid, let composing = wbComposing else { return }
        composing.text = composingText.isEmpty ? "候选 · 光标" : composingText
        wbHint?.isHidden = !candidates.isEmpty
        for (offset, row) in grid.arrangedSubviews.dropFirst().enumerated() { row.isHidden = offset*2 >= candidates.count }
        let firstFont = UIFont.systemFont(ofSize: CGFloat(preferences.candidateFont), weight: .semibold)
        let restFont = UIFont.systemFont(ofSize: CGFloat(preferences.candidateFont), weight: .regular)
        for (index, button) in wbButtons.enumerated() {
            button.isHidden = index >= candidates.count
            if index < candidates.count {
                let word = candidates[index]
                let font = index == 0 ? firstFont : restFont
                if button.title(for: .normal) != word || button.titleLabel?.font != font {
                    UIView.performWithoutAnimation { button.setTitle(word, for: .normal) }
                    button.titleLabel?.font = font
                }
            }
        }
    }

    private func workbenchCandidate(_ text: String, index: Int) -> UIButton {
        let b = LianaPressButton(frame: .zero)
        b.surface = index == 0 ? .primary : .utility; b.rounded = 9
        b.setTitle(text, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: CGFloat(preferences.candidateFont), weight: index == 0 ? .semibold : .regular)
        b.titleLabel?.lineBreakMode = .byTruncatingTail
        b.layer.cornerRadius = 6
        b.addAction(UIAction { [weak self] _ in
            if self?.hapticsEnabled == true { self?.hapticStrong.impactOccurred(intensity: 0.6) }
            self?.selectCandidate(index)
        }, for: .touchUpInside)
        return b
    }

    private func moveCursor(_ delta: Int) {
        let document = textDocumentProxy.documentIdentifier
        commitPending()
        engine.whenIdle { [weak self] in
            guard let self, self.visibleForInput, self.textDocumentProxy.documentIdentifier == document else { return }
            self.textDocumentProxy.adjustTextPosition(byCharacterOffset: delta)
        }
    }

    private func resetKeyboardArea() {
        gesturePanel?.removeFromSuperview(); gesturePanel = nil
        gestureHint?.removeFromSuperview(); gestureHint = nil
        keyboardArea.subviews.filter { $0 !== adjustmentPanel && $0 !== devicePanel && $0 !== featurePanel && $0 !== coachPanel && $0 !== clipboardPanel }.forEach { $0.removeFromSuperview() }
        handwritingPanel = nil
        backspaceButtons.removeAll()
        returnButtons.removeAll()
        wbComposing = nil
        wbGrid = nil
        wbCursor = nil
        wbButtons = []; wbHint = nil
    }

    // MARK: - 视图工厂

    private func syncToolbarState() {
        // 高亮跟随点击的入口：面板被谁打开就亮谁，不再全挂在「更多」上。
        // 没有记录 opener 的旧路径（命令台内部跳转等）仍归「更多」。
        let featureOpen = featurePanel != nil
        var states: [(button: UIButton?, active: Bool)] = [
            (deviceEntry, devicePanel != nil),
            (clipboardEntry, clipboardPanel != nil),
            (filesEntry, featureOpen && activePanelEntryID == "file.open"),
            (facesEntry, featureOpen && activePanelEntryID == "faces.open"),
            (toolEntry, (featureOpen && (activePanelEntryID == nil || activePanelEntryID == "tools.open")) || commandSheet != nil || coachPanel != nil),
            (layoutEntry, adjustmentPanel != nil),
        ]
        for (button, active) in states {
            guard let button, button.isSelected != active else { continue }
            button.isSelected = active; button.accessibilityValue = active ? "已打开" : nil
            if active { button.accessibilityTraits.insert(.selected) } else { button.accessibilityTraits.remove(.selected) }
            if button === toolEntry { button.setImage(UIImage(systemName: active ? "keyboard" : "square.grid.2x2"), for: .normal) }
        }
        if featurePanel == nil && commandSheet == nil && adjustmentPanel == nil && devicePanel == nil && coachPanel == nil && clipboardPanel == nil {
            activePanelEntryID = nil
        }
    }

    /// 顶栏入口：图标 + 两字标签，六个入口宽度一致。
    private func railEntry(_ symbol: String, title: String, label: String, id: String) -> ToolbarEntryButton {
        let button = ToolbarEntryButton(symbol: symbol, title: title, id: id)
        button.accessibilityLabel = label
        return button
    }

    private func toolbarButton(_ symbol: String, label: String, id: String) -> UIButton {
        let button = LianaPressButton(frame: .zero)
        button.rounded = 10
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 18, weight: .regular), forImageIn: .normal)
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        return button
    }

    private func applyAppearance(animated: Bool = false) {
        let apply = { [self] in
        switch UserDefaults.standard.integer(forKey: "keyboard.appearance") {
        case 1: overrideUserInterfaceStyle = .light
        case 2: overrideUserInterfaceStyle = .dark
        default: overrideUserInterfaceStyle = .unspecified
        }
            }
        if animated && isViewLoaded && LianaMotion.enabled { UIView.transition(with: view, duration: 0.16, options: [.transitionCrossDissolve, .allowUserInteraction], animations: apply) } else { apply() }
    }

    /// 候选条（含译文入口）固定占一行；不再有「并进顶栏」的横屏变体，
    /// 避免切换方向时高度和命中区域同时变化。
    private func updateGeometry() {
        // 键盘高度恒定：候选条的 46pt 永远预留。若跟着「有没有候选」伸缩，
        // 每输入一个词键盘都会上下跳一次，快速连点必然错行。
        let requested = Self.headerHeight + Self.stripHeight + keyboardAreaHeight + view.safeAreaInsets.bottom + 12 + CGFloat(preferences.bottomPadding)
        // 这里在每次击键的候选渲染路径上：给常量赋同一个值也会把布局标记为脏，
        // 全部先比对再赋值，值没变就不做任何事。
        if heightConstraint?.constant != requested { heightConstraint?.constant = requested }
        if let keyboardView = inputView as? KeyboardInputView, keyboardView.requestedHeight != requested { keyboardView.requestedHeight = requested }
        let preferred = CGSize(width: view.bounds.width, height: requested)
        if preferredContentSize != preferred { preferredContentSize = preferred }
        if areaHeight?.constant != keyboardAreaHeight { areaHeight?.constant = keyboardAreaHeight }
        let bottom = -8 - CGFloat(preferences.bottomPadding)
        if rootBottom?.constant != bottom { rootBottom?.constant = bottom }
        guard entryDock != nil else { return }
        let travel = max(0, view.bounds.width - Self.dockWidth - 16)
        let x = 8 + travel * CGFloat(preferences.entryPosition)
        if entryLeading.constant != x { entryLeading.constant = x }
        let leftSpace = x - 12
        let rightSpace = view.bounds.width - x - Self.dockWidth - 12
        let leading = leftSpace >= rightSpace ? 8 : x + Self.dockWidth + 8
        if compositionLeading.constant != leading { compositionLeading.constant = leading }
        let available = max(0, max(leftSpace, rightSpace))
        // 顶栏被 6 个入口占掉后，窄屏要优先保证组合串可见：空间不足时先收起清空按钮。
        clearSuppressed = !rawInput.isEmpty && available < 64
        if rawInput.isEmpty || clearSuppressed { clearButton?.isHidden = true }
        let clearWidth: CGFloat = rawInput.isEmpty || clearSuppressed ? 0 : 44
        let widthConstant = max(0, available - clearWidth)
        if compositionWidth.constant != widthConstant { compositionWidth.constant = widthConstant }
        if let adjustmentPanel { keyboardArea.bringSubviewToFront(adjustmentPanel) }
        if let devicePanel { keyboardArea.bringSubviewToFront(devicePanel) }
        if let featurePanel { keyboardArea.bringSubviewToFront(featurePanel) }
        if let clipboardPanel { keyboardArea.bringSubviewToFront(clipboardPanel) }
    }

    private func applyPreferences(persist: Bool = true) {
        preferences.normalize()
        isAdjusting = true
        updateGeometry()
        rebuildKeyboardIfNeeded(animated: false)
        renderCandidates()
        view.setNeedsLayout()
        isAdjusting = false
        if persist {
            geometrySave?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.preferences.save() }
            geometrySave = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    @objc private func increaseHeight() -> Bool { preferences.keyHeight += 2; applyPreferences(); return true }
    @objc private func decreaseHeight() -> Bool { preferences.keyHeight -= 2; applyPreferences(); return true }

    @objc private func dragLayout(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { dragStart = preferences }
        let delta = gesture.translation(in: nil)
        if gesture.state == .changed || gesture.state == .ended {
            preferences.keyHeight = dragStart.keyHeight - Double(delta.y) / 4
            let travel = max(1, view.bounds.width - Self.dockWidth - 16)
            preferences.entryPosition = dragStart.entryPosition + Double(delta.x / travel)
            applyPreferences(persist: gesture.state == .ended)
        } else if gesture.state == .cancelled || gesture.state == .failed {
            preferences = dragStart
            applyPreferences()
        }
    }

    private func installPanel(_ panel: UIView) {
        panel.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: keyboardArea.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: keyboardArea.trailingAnchor),
            panel.topAnchor.constraint(equalTo: keyboardArea.topAnchor),
            panel.bottomAnchor.constraint(equalTo: keyboardArea.bottomAnchor),
        ])
        // 下滑关闭：面板不再只有角落里一个 44pt 的 ✕ 逃生口
        panel.addGestureRecognizer(PanelSwipeDown(target: self, action: #selector(onPanelSwipeDown(_:))))
        syncToolbarState()
        LianaMotion.reveal(panel)
    }

    /// 统一的面板关闭路径：下滑手势与各返回键都走这里，不管开着的是哪个面板。
    private func closeActivePanel() {
        if let panel = adjustmentPanel { adjustmentPanel = nil; syncToolbarState(); LianaMotion.dismiss(panel); return }
        if let panel = featurePanel { featurePanel = nil; syncToolbarState(); LianaMotion.dismiss(panel); return }
        if let panel = clipboardPanel { clipboardPanel = nil; syncToolbarState(); LianaMotion.dismiss(panel); return }
        if let panel = devicePanel { panel.stop(); devicePanel = nil; syncToolbarState(); LianaMotion.dismiss(panel); return }
        if let sheet = commandSheet { commandSheet = nil; syncToolbarState(); LianaMotion.dismiss(sheet); return }
        if let panel = coachPanel { coachPanel = nil; LianaMotion.dismiss(panel); return }
        closeGesturePanel()
        hideGestureHint()
    }

    @objc private func onPanelSwipeDown(_ gesture: UISwipeGestureRecognizer) {
        closeActivePanel()
    }

    /// 操作反馈的唯一出口：面板开着就写进面板状态行，没开就用悬浮提示，
    /// 不再出现「点了没反应，提示不知道去哪了」。
    private func announce(_ text: String) {
        if let panel = featurePanel { panel.status(text) } else { showGestureHint(text) }
    }

    /// 把用户送回宿主 App 录音。没有「完全访问」时 openURL 会被系统拒绝。
    private func openHostVoice() {
        guard let url = URL(string: "liana://voice") else { return }
        extensionContext?.open(url) { [weak self] opened in
            guard let self, !opened else { return }
            let alert = UIAlertController(
                title: "需要完全访问",
                message: "iOS 不允许键盘自己录音。开启「允许完全访问」后，这个键能直接跳到松萝录音；也可以现在打开松萝 App 录音，回来长按这个键把文字粘上来。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
            self.present(alert, animated: true)
        }
    }

    @objc private func onVoiceHold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            let alert = UIAlertController(title: "剪贴板是空的", message: "先在松萝 App 里录一句，回这里长按就能粘上来。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
            present(alert, animated: true)
            return
        }
        insertText(text)
    }

    /// 输入教练：本周做了什么、学会了什么、哪个学错了。
    private func showCoachPanel() {
        featurePanel?.removeFromSuperview(); featurePanel = nil
        adjustmentPanel?.removeFromSuperview(); adjustmentPanel = nil
        coachPanel?.removeFromSuperview(); coachPanel = nil
        let panel = UIView(); panel.backgroundColor = LianaPalette.background; coachPanel = panel; installPanel(panel)
        let title = LianaUI.label("输入教练", size: 15, weight: .semibold)
        let done = toolbarButton("xmark", label: "返回键盘", id: "coach.done")
        done.widthAnchor.constraint(equalToConstant: 44).isActive = true
        done.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.coachPanel?.removeFromSuperview(); self.coachPanel = nil; // 面板关掉，键盘回来
        }, for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [title, UIView(), done]); head.alignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false; panel.addSubview(head)
        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),
            head.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),
            head.topAnchor.constraint(equalTo: panel.topAnchor),
            head.heightAnchor.constraint(equalToConstant: 44),
        ])

        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        panel.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: head.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        ])
        let stack = LianaUI.vertical(spacing: 10); stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -24),
        ])

        renderCoach(into: stack)
    }

    private func renderCoach(into stack: UIStackView) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let report = InputCoach.shared.report(days: 7)

        let headline = report.activeDays == 0
            ? "还没有记录。打几句话，这里就开始记账了。"
            : "最近 7 天有 \(report.activeDays) 天在输入"
        stack.addArrangedSubview(LianaUI.label(headline, size: 20, weight: .semibold))

        let metrics = UIStackView(); metrics.spacing = 8; metrics.distribution = .fillEqually
        metrics.addArrangedSubview(metricCard("上屏字数", "\(report.chars)"))
        metrics.addArrangedSubview(metricCard("省下按键", "\(report.savedKeys)"))
        metrics.addArrangedSubview(metricCard("首选命中", String(format: "%.0f%%", report.top1Rate)))
        stack.addArrangedSubview(metrics)

        let detail = LianaUI.label(
            "按键 \(report.keys) · 删除 \(report.deletes) · 选词 \(report.selections) 次 · 每字 \(String(format: "%.1f", report.keysPerChar)) 键",
            size: 12, muted: true)
        stack.addArrangedSubview(detail)

        let learned = engine.learnedWords(preview: true)
        stack.addArrangedSubview(LianaUI.label("学会的词", size: 15, weight: .semibold))
        if learned.isEmpty {
            stack.addArrangedSubview(LianaUI.label("还没有学新词。多打几次同一个词，它会自己浮上来。", size: 12, muted: true))
        } else {
            for item in learned {
                stack.addArrangedSubview(learnedRow(word: item.word, count: item.count, stack: stack))
            }
        }

        let reset = LianaUI.button("清空全部学习记录", icon: "trash", role: .plain, id: "coach.reset") { [weak self] in
            guard let self else { return }
            let alert = UIAlertController(title: "清空学习记录", message: "删掉全部学过的词，候选排序回到词库默认。这一步不能撤销。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "清空", style: .destructive) { _ in
                self.engine.resetLearning(); self.renderCoach(into: stack)
            })
            self.present(alert, animated: true)
        }
        stack.addArrangedSubview(reset)
        stack.addArrangedSubview(LianaUI.label("这些数字只在这台设备上，只存在键盘自己的沙盒里，不上传。", size: 11, muted: true))
    }

    private func metricCard(_ title: String, _ value: String) -> UIView {
        let valueLabel = LianaUI.label(value, size: 22, weight: .semibold)
        let titleLabel = LianaUI.label(title, size: 11, muted: true)
        let card = LianaUI.card([valueLabel, titleLabel], spacing: 4)
        return card
    }

    private func learnedRow(word: String, count: Int, stack: UIStackView) -> UIView {
        let name = LianaUI.label(word, size: 15, weight: .medium)
        let times = LianaUI.label("学过 \(count) 次", size: 11, muted: true)
        let remove = LianaUI.button("删掉", role: .plain, id: "coach.forget.\(word)") { [weak self] in
            guard let self else { return }
            self.engine.forget(word)
            self.renderCoach(into: stack)
            self.renderCandidates()
        }
        remove.widthAnchor.constraint(equalToConstant: 56).isActive = true
        let row = UIStackView(arrangedSubviews: [name, UIView(), times, remove])
        row.alignment = .center; row.spacing = 8
        return row
    }

    /// 编辑符号页的三行。每行最多 10 个字符，留空的行不显示。
    private func editSymbolRows() {
        let alert = UIAlertController(title: "符号页", message: "每行一条，最多 10 个字符；留空则不显示该行。", preferredStyle: .alert)
        for index in 0..<KeyboardSymbols.rowCount {
            let current = preferences.symbolRows.indices.contains(index) ? preferences.symbolRows[index] : ""
            alert.addTextField { field in
                field.text = current
                field.placeholder = "第 \(index + 1) 行"
                field.clearButtonMode = .whileEditing
                field.autocorrectionType = .no
                field.smartQuotesType = .no
            }
        }
        alert.addAction(UIAlertAction(title: "恢复默认", style: .destructive) { [weak self] _ in
            guard let self else { return }
            self.preferences.symbolRows = KeyboardSymbols.defaultRows
            self.preferences.save(); self.rebuildKeyboardIfNeeded(animated: true)
            self.toggleAdjustments(); self.toggleAdjustments()
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let typed = (alert?.textFields ?? []).map { $0.text ?? "" }
            self.preferences.symbolRows = KeyboardSymbols.sanitize(typed)
            self.preferences.save(); self.rebuildKeyboardIfNeeded(animated: true)
            self.toggleAdjustments(); self.toggleAdjustments()
        })
        present(alert, animated: true)
    }

    private func toggleAdjustments() {
        closeGesturePanel()
        if let panel = adjustmentPanel { adjustmentPanel = nil; syncToolbarState(); LianaMotion.dismiss(panel); return }
        featurePanel?.removeFromSuperview(); featurePanel = nil
        devicePanel?.stop(); devicePanel?.removeFromSuperview(); devicePanel = nil
        let panel = UIView(); panel.backgroundColor = LianaTheme.bg; adjustmentPanel = panel; installPanel(panel)
        let title = LianaUI.label("布局与手感", size: 15, weight: .semibold)
        let reset = LianaUI.button("重置", role: .plain, id: "layout.reset") { [weak self] in
            guard let self else { return }
            self.preferences = KeyboardPreferences(); self.hapticsEnabled = true
            UserDefaults.standard.set(true, forKey: "keyboard.haptics")
            UserDefaults.standard.set(0, forKey: "keyboard.appearance")
            self.applyAppearance(animated: true); self.applyPreferences()
            self.adjustmentPanel?.removeFromSuperview(); self.adjustmentPanel = nil; self.toggleAdjustments()
        }
        reset.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let done = toolbarButton("xmark", label: "返回键盘", id: "layout.done")
        done.widthAnchor.constraint(equalToConstant: 44).isActive = true
        done.addAction(UIAction { [weak self] _ in self?.toggleAdjustments() }, for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [title, reset, done]); head.alignment = .center; head.translatesAutoresizingMaskIntoConstraints = false; panel.addSubview(head)
        NSLayoutConstraint.activate([head.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),head.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),head.topAnchor.constraint(equalTo: panel.topAnchor),head.heightAnchor.constraint(equalToConstant: 48)])
        let scroll = UIScrollView(); scroll.contentInsetAdjustmentBehavior = .never; scroll.translatesAutoresizingMaskIntoConstraints = false; panel.addSubview(scroll)
        NSLayoutConstraint.activate([scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),scroll.topAnchor.constraint(equalTo: head.bottomAnchor),scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor)])
        let stack = LianaUI.vertical(spacing: 12); stack.translatesAutoresizingMaskIntoConstraints = false; scroll.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -24)])
        let theme = LianaUI.segment(["跟随系统", "雾白", "石墨黑"])
        theme.selectedSegmentIndex = min(2, max(0, UserDefaults.standard.integer(forKey: "keyboard.appearance")))
        theme.accessibilityLabel = "键盘主题"; theme.accessibilityIdentifier = "layout.appearance"
        theme.addAction(UIAction { [weak self, weak theme] _ in
            guard let self, let theme else { return }
            UserDefaults.standard.set(theme.selectedSegmentIndex, forKey: "keyboard.appearance"); self.applyAppearance(animated: true)
        }, for: .valueChanged); stack.addArrangedSubview(theme)

        // 配色网格：当场预览，点一下立即生效（键盘、候选条、面板一起换）。
        stack.addArrangedSubview(LianaUI.label("配色", size: 14, weight: .semibold))
        stack.addArrangedSubview(ColorwayGrid { [weak self] in
            self?.applyAppearance(animated: true)
            self?.rebuildKeyboardIfNeeded(animated: true)
        })
        // 点击特效网格：九种，按下任意键当场试出效果。
        stack.addArrangedSubview(LianaUI.label("点击特效", size: 14, weight: .semibold))
        stack.addArrangedSubview(EffectGrid())
        // 双语模式：候选条下方常显首选候选的目标语言译文。
        let bilingualState = BilingualSettings.isOn ? "开" : "关"
        stack.addArrangedSubview(LianaUI.button("双语模式 · " + bilingualState, icon: "character.bubble", role: .utility, id: "layout.bilingual") { [weak self] in
            guard let self else { return }
            BilingualSettings.isOn.toggle()
            self.refreshTranslation()
            self.toggleAdjustments(); self.toggleAdjustments()
        })
        // 符号页三行自己配；留空的行不显示。
        stack.addArrangedSubview(LianaUI.button("符号页 · 自定义", icon: "textformat.abc", role: .utility, id: "layout.symbols") { [weak self] in
            self?.editSymbolRows()
        })

        let presets = UIStackView(); presets.spacing = 8; presets.distribution = .fillEqually
        for (index, name) in ["标准", "单手", "宽松"].enumerated() {
            let preset = LianaUI.button(name, role: .utility, id: "layout.preset.\(index)") { [weak self] in
                guard let self else { return }
                self.preferences.width = index == 1 ? 0.86 : 1
                self.preferences.alignment = index == 1 ? 1 : 0.5
                self.preferences.keyHeight = index == 2 ? 54 : 46
                self.preferences.candidateFont = index == 2 ? 18 : 17
                self.applyPreferences()
            }; presets.addArrangedSubview(preset)
        }
        stack.addArrangedSubview(presets)
        let nineKey = LianaUI.segment(NineKeyLayout.allCases.map(\.title))
        nineKey.selectedSegmentIndex = max(0, NineKeyLayout.allCases.firstIndex(of: preferences.nineKeyLayout) ?? 0)
        nineKey.accessibilityLabel = "九键布局"; nineKey.accessibilityIdentifier = "layout.ninekey"
        nineKey.addAction(UIAction { [weak self, weak nineKey] _ in
            guard let self, let nineKey else { return }
            let layouts = NineKeyLayout.allCases
            let index = min(layouts.count - 1, max(0, nineKey.selectedSegmentIndex))
            guard layouts[index] != self.preferences.nineKeyLayout else { return }
            self.preferences.nineKeyLayout = layouts[index]
            self.preferences.save()
            self.applyPreferences(persist: false)
        }, for: .valueChanged)
        stack.addArrangedSubview(nineKey)
        let feedback = UISwitch(); feedback.isOn = hapticsEnabled; feedback.onTintColor = LianaPalette.primary
        feedback.accessibilityIdentifier = "layout.haptics"; feedback.accessibilityLabel = "按键触感反馈"
        feedback.addAction(UIAction { [weak self, weak feedback] _ in
            guard let self, let feedback else { return }
            self.hapticsEnabled = feedback.isOn; UserDefaults.standard.set(feedback.isOn, forKey: "keyboard.haptics")
        }, for: .valueChanged)
        let feedbackRow = UIStackView(arrangedSubviews: [LianaUI.label("按键触感", size: 14),feedback]); feedbackRow.alignment = .center; feedbackRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true; stack.addArrangedSubview(feedbackRow)
        let advanced = LianaUI.vertical(spacing: 12); advanced.isHidden = true
        let advancedButton = LianaUI.button("精细调节", icon: "slider.horizontal.3", role: .plain, id: "layout.advanced") { [weak advanced] in
            advanced?.isHidden.toggle()
        }; stack.addArrangedSubview(advancedButton); stack.addArrangedSubview(advanced)
        let script = LianaUI.segment(["简体", "繁体"]); script.selectedSegmentIndex = traditional ? 1 : 0; script.accessibilityLabel = "输出字形"
        script.addAction(UIAction { [weak self, weak script] _ in
            guard let self, let script else { return }; if (script.selectedSegmentIndex == 1) != self.traditional { self.onTraditionalToggle() }
        }, for: .valueChanged); advanced.addArrangedSubview(script)
        advanced.addArrangedSubview(LianaUI.label("拖动顶部工具组，也可调整高度与位置。", size: 12, muted: true))
        let fields: [(String, String, WritableKeyPath<KeyboardPreferences, Double>, ClosedRange<Float>, Float)] = [
            ("按键高度", "height", \.keyHeight, 44...64, 2),
            ("键盘宽度", "width", \.width, 0.78...1, 0.02),
            ("左右位置", "alignment", \.alignment, 0...1, 0.1),
            ("候选字号", "font", \.candidateFont, 14...24, 1),
            ("底部留白", "padding", \.bottomPadding, 0...24, 2),
            ("工具位置", "entry", \.entryPosition, 0...1, 0.1),
        ]
        for (name, id, path, range, step) in fields {
            let value = LianaUI.label("", size: 13, weight: .medium)
            let slider = UISlider(); slider.tintColor = LianaPalette.ink
            slider.minimumValue = range.lowerBound; slider.maximumValue = range.upperBound; slider.value = Float(preferences[keyPath: path])
            slider.accessibilityLabel = name; slider.accessibilityIdentifier = "layout." + id
            let update: () -> Void = { [weak self, weak slider, weak value] in
                guard let self, let slider else { return }
                self.preferences[keyPath: path] = Double(slider.value); self.applyPreferences()
                value?.text = name + "  " + String(Int((slider.value * (range.upperBound <= 1 ? 100 : 1)).rounded())) + (range.upperBound <= 1 ? "%" : " pt")
            }
            value.text = name + "  " + String(Int((slider.value * (range.upperBound <= 1 ? 100 : 1)).rounded())) + (range.upperBound <= 1 ? "%" : " pt")
            slider.addAction(UIAction { _ in update() }, for: .valueChanged); advanced.addArrangedSubview(value)
            let row = UIStackView(); row.spacing = 8; row.alignment = .center
            for direction in [-1, 1] {
                let button = toolbarButton(direction < 0 ? "minus" : "plus", label: (direction < 0 ? "减少" : "增加") + name, id: "layout." + id + (direction < 0 ? ".minus" : ".plus"))
                button.widthAnchor.constraint(equalToConstant: 44).isActive = true; button.heightAnchor.constraint(equalToConstant: 44).isActive = true
                button.addAction(UIAction { [weak slider] _ in guard let slider else { return }; slider.value += Float(direction) * step; update() }, for: .touchUpInside)
                row.addArrangedSubview(button); if direction < 0 { row.addArrangedSubview(slider) }
            }; advanced.addArrangedSubview(row)
        }
        // 长按滑动手势的前置时长（删除键清空固定 3 秒，不在此调节）。
        let holdValue = LianaUI.label("", size: 13, weight: .medium)
        let holdSlider = UISlider(); holdSlider.tintColor = LianaPalette.ink
        holdSlider.minimumValue = 0.5; holdSlider.maximumValue = 2; holdSlider.value = Float(preferences.gestureHold)
        holdSlider.accessibilityLabel = "手势长按时长"; holdSlider.accessibilityIdentifier = "layout.hold"
        let holdText: () -> String = { "手势长按  " + String(format: "%.1f", Double(holdSlider.value)) + " s" }
        holdValue.text = holdText()
        let holdUpdate: () -> Void = { [weak self, weak holdValue] in
            guard let self else { return }
            self.preferences.gestureHold = Double(holdSlider.value)
            holdValue?.text = holdText()
            self.applyPreferences()
        }
        holdSlider.addAction(UIAction { _ in holdUpdate() }, for: .valueChanged)
        advanced.addArrangedSubview(holdValue)
        let holdRow = UIStackView(); holdRow.spacing = 8; holdRow.alignment = .center
        for direction in [-1, 1] {
            let button = toolbarButton(direction < 0 ? "minus" : "plus", label: (direction < 0 ? "减少" : "增加") + "手势长按", id: "layout.hold" + (direction < 0 ? ".minus" : ".plus"))
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true; button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            button.addAction(UIAction { [weak holdSlider] _ in guard let holdSlider else { return }; holdSlider.value += Float(direction) * 0.1; holdUpdate() }, for: .touchUpInside)
            holdRow.addArrangedSubview(button); if direction < 0 { holdRow.addArrangedSubview(holdSlider) }
        }
        advanced.addArrangedSubview(holdRow)
        advanced.addArrangedSubview(LianaUI.label("按住后滑动：数字键上滑选字、下滑短语、左右移光标；回车下滑换行；删除键 3 秒上滑清空。", size: 12, muted: true))
    }

    /// 「剪贴」的落地面板：剪贴板内容 + 跨设备收发。以前这个入口只是把工具
    /// 面板跳到「同步」tab——用户点剪贴想看的是剪贴板本身。
    private func toggleClipboard() {
        closeGesturePanel()
        if let panel = clipboardPanel { clipboardPanel = nil; syncToolbarState(); LianaMotion.dismiss(panel); return }
        featurePanel?.removeFromSuperview(); featurePanel = nil
        adjustmentPanel?.removeFromSuperview(); adjustmentPanel = nil
        devicePanel?.stop(); devicePanel?.removeFromSuperview(); devicePanel = nil
        activePanelEntryID = "clip.open"
        let panel = ClipboardPanel()
        clipboardPanel = panel
        installPanel(panel)
        panel.onInsert = { [weak self, weak panel] text in
            guard let self else { return }
            if let panel { self.clipboardPanel = nil; LianaMotion.dismiss(panel) }
            self.syncToolbarState()
            self.insertText(text)
            self.announce("已插入剪贴板内容。")
        }
        panel.onSendToMac = { [weak self] in self?.clipboardToMac(pull: false) }
        panel.onReceiveFromMac = { [weak self] in self?.clipboardToMac(pull: true) }
        panel.onTranslate = { [weak self, weak panel] source, done in
            guard let self else { return done(nil) }
            let local = self.localTranslator()?.translate(source)
            done(local)  // 本地词表立即出结果
            // 云端润色（开启时）异步增强面板上的译文
            let config = self.translationConfig
            let key = self.translationKey
            guard config.enabled, config.unusableReason(hasKey: !key.isEmpty) == nil else { return }
            self.cloud.translate(text: source, config: config, apiKey: key, draft: local) { result in
                guard case .success(let text) = result else { return }
                panel?.setTranslationResult(text)
            }
        }
        panel.onClose = { [weak self] in self?.toggleClipboard() }
    }

    private func toggleDevices() {
        closeGesturePanel()
        if let devicePanel { devicePanel.stop(); devicePanel.removeFromSuperview(); self.devicePanel = nil; syncToolbarState(); return }
        featurePanel?.removeFromSuperview(); featurePanel = nil
        adjustmentPanel?.removeFromSuperview()
        adjustmentPanel = nil
        let panel = BluetoothDevicePanel(hasFullAccess: { [weak self] in self?.hasFullAccess ?? false }, insert: { [weak self] text in
            self?.commitPending()
            self?.insertText(text)
        }, receive: { [weak self] in
            guard let self else { return "键盘已关闭。" }
            guard self.hasFullAccess else { return "需要在「设置 → 通用 → 键盘 → 松萝键盘」允许完全访问，才能读取主 App 的文字。" }
            do {
                guard let payload = try KeyboardPayload.read(), payload.kind == "text",
                      let text = payload.text, !text.isEmpty else {
                    return "还没有待接收的语音文字。先在松萝 App 的语音页录音，识别完成后回到键盘点这里。"
                }
                self.commitPending(); self.insertText(text)
                return "已插入 \(text.count) 个字符。"
            } catch { return error.localizedDescription }
        })
        devicePanel = panel
        installPanel(panel)
    }

    private func letterRow(_ items: [(String, CGFloat, () -> Void)], height: CGFloat, gap: CGFloat = FoldLayout.gapConst) -> UIStackView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = gap
        row.alignment = .fill
        for (title, width, action) in items {
            let b = keyButton(title, action: action)
            b.widthAnchor.constraint(equalToConstant: width).isActive = true
            row.addArrangedSubview(b)
        }
        row.heightAnchor.constraint(equalToConstant: height).isActive = true
        return row
    }

    private func keyButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        let b = LianaPressButton(frame: .zero)
        b.isExclusiveTouch = true
        b.surface = .key; b.rounded = 8
        b.setTitle(title, for: .normal)
        b.setTitleColor(LianaTheme.text, for: .normal)
        let letter = title.count == 1 && title.first?.isASCII == true && title.first?.isLetter == true
        b.titleLabel?.font = LianaPalette.font(letter ? 20 : 15, weight: letter ? .regular : .medium, maximum: letter ? 25 : 20)
        if ["123", "ABC", "#+=", "中", "⌫", "⇧", "⇪", "🌐", "←", "→"].contains(title) { b.surface = .utility }
        if title == "⏎" { b.surface = .primary }
        if title == "空格" { b.titleLabel?.font = LianaPalette.font(15, maximum: 21) }
        b.layer.cornerRadius = 8
        b.accessibilityIdentifier = "key." + title
        b.accessibilityTraits.insert(.keyboardKey)
        if title == "🌐" {
            b.setTitle(nil, for: .normal)
            b.setImage(UIImage(systemName: "globe"), for: .normal)
            b.tintColor = LianaTheme.text
            b.accessibilityLabel = "切换键盘，长按选择输入法"
            b.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        } else {
            b.addAction(UIAction { [weak self] _ in
                if self?.hapticsEnabled == true { self?.hapticLight.impactOccurred(intensity: 0.35) }
                action()
            }, for: .touchUpInside)
        }
        if title == "⏎" {
            b.setTitle(nil, for: .normal)
            b.setImage(UIImage(systemName: "return"), for: .normal)
            b.tintColor = LianaPalette.onPrimary
            b.accessibilityLabel = "换行"
            returnButtons.append(b)
        }
        if title == "←" || title == "→" {
            b.setTitle(nil, for: .normal); b.setImage(UIImage(systemName: title == "←" ? "arrow.left" : "arrow.right"), for: .normal)
            b.accessibilityLabel = title == "←" ? "向左移动光标" : "向右移动光标"
        }
        if title == "⌫" || (page == .letters && ["⇧", "⇪"].contains(title)) {
            let symbol = title == "⌫" ? "delete.left" : (title == "⇪" ? "capslock.fill" : "shift")
            b.setTitle(nil, for: .normal); b.setImage(UIImage(systemName: symbol), for: .normal)
            if title == "⌫" { b.accessibilityLabel = "删除，长按连续删除" }
        }
        if title == shiftTitle { b.accessibilityLabel = page == .letters ? "切换大写，连点锁定" : "切换符号" }
        if title == "⌫" { attachBackspaceGestures(to: b) }
        if title == "⏎" { attachEnterGesture(to: b) }
        return b
    }

    // MARK: - 退格长按连删（§3.3）

    private func attachBackspaceGestures(to button: UIButton) {
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(onBackspaceLongPress(_:)))
        longPress.minimumPressDuration = 0.3
        button.addGestureRecognizer(longPress)
        let clear = HoldSwipeGestureRecognizer(policy: HoldSwipePolicy(holdDuration: KeyboardGestureDefaults.clearHold))
        clear.onArmed = { [weak self] in
            guard let self else { return }
            self.stopRepeat()
            if self.hapticsEnabled { self.hapticStrong.impactOccurred(intensity: 0.8) }
            self.showGestureHint("继续上滑清空")
        }
        clear.onFire = { [weak self] direction in
            guard direction == .up else { return }
            self?.clearAllInput()
        }
        button.addGestureRecognizer(clear)
        button.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "清空当前输入", target: self, selector: #selector(clearAllAccessibility))]
        backspaceButtons.append(button)
    }

    /// 回车：长按默认 1 秒后下滑换行（点按行为不变）。
    private func attachEnterGesture(to button: UIButton) {
        let gesture = HoldSwipeGestureRecognizer(policy: HoldSwipePolicy(holdDuration: preferences.gestureHold))
        gesture.onArmed = { [weak self] in self?.showGestureHint("继续下滑换行") }
        gesture.onFire = { [weak self] direction in
            guard direction == .down else { return }
            self?.hideGestureHint()
            // 有组合串时先提交再换行，不额外提交一次。
            self?.send(.literal("\n"))
        }
        button.addGestureRecognizer(gesture)
    }

    /// 九键数字键（1–9）：长按后上滑选字、下滑短语、左右移光标。
    /// 数字 1 同时是页面键，仍保留这组手势（上滑给数字与常用标点）。
    private func attachDigitGestures(to button: UIButton, title: String, options: [String]? = nil) {
        let gesture = HoldSwipeGestureRecognizer(policy: HoldSwipePolicy(holdDuration: preferences.gestureHold))
        gesture.onArmed = { [weak self] in
            self?.showGestureHint("上滑选字 · 下滑短语 · 左右移光标")
        }
        gesture.onFire = { [weak self] direction in
            guard let self else { return }
            self.hideGestureHint()
            switch direction {
            case .up: self.showDigitOptions(for: title, options: options)
            case .down: self.showPhraseStrip()
            case .left: self.moveCursor(-1)
            case .right: self.moveCursor(1)
            }
        }
        button.addGestureRecognizer(gesture)
    }

    @objc private func onBackspaceLongPress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            if hapticsEnabled { hapticStrong.impactOccurred(intensity: 0.6) }
            onBackspace()
            startRepeat()
        case .ended, .cancelled:
            stopRepeat()
        default: break
        }
    }

    private func startRepeat() {
        guard repeatTimer == nil else { return }
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.065, repeats: true) { [weak self] _ in
            self?.onBackspace()
        }
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    // MARK: - 长按滑动（清空 / 换行 / 数字键选字）

    private func showGestureHint(_ text: String) {
        hideGestureHint()
        let label = LianaUI.label(text, size: 13, weight: .medium)
        label.textColor = LianaPalette.key
        label.backgroundColor = LianaPalette.ink
        label.textAlignment = .center
        label.layer.cornerRadius = 14
        label.layer.cornerCurve = .continuous
        label.clipsToBounds = true
        label.accessibilityIdentifier = "gesture.hint"
        label.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: keyboardArea.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: keyboardArea.bottomAnchor, constant: -12),
            label.heightAnchor.constraint(equalToConstant: 28),
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
        ])
        gestureHint = label
        UIAccessibility.post(notification: .announcement, argument: text)
        let work = DispatchWorkItem { [weak self] in self?.hideGestureHint() }
        gestureHintWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func hideGestureHint() {
        gestureHintWork?.cancel(); gestureHintWork = nil
        gestureHint?.removeFromSuperview(); gestureHint = nil
    }

    /// 清除动作：清空组合串、手写画布，并清掉当前输入框里已经上屏的文字。
    private func clearAllInput() {
        stopRepeat()
        closeGesturePanel()
        hideGestureHint()
        handwritingPanel?.clear()
        send(.clear)
        rawInput = ""; candidateRaw = ""; candidates = []; composingText = ""
        renderCandidates()
        if let context = textDocumentProxy.documentContextBeforeInput, !context.isEmpty {
            for _ in context { textDocumentProxy.deleteBackward() }
        }
        if hapticsEnabled { hapticStrong.impactOccurred(intensity: 0.8) }
    }

    @objc private func clearAllAccessibility() -> Bool {
        clearAllInput()
        return true
    }

    /// 上滑数字键：该键数字 + 字母小写/大写，点选插入。
    private func showDigitOptions(for title: String, options explicit: [String]? = nil) {
        let digit = String(title.prefix(1))
        let letters = title.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        var options: [String] = explicit ?? []
        if options.isEmpty {
            options = [digit]
            options += letters.map { String($0).lowercased() }
            options += letters.map { String($0).uppercased() }
        }
        var seen = Set<String>()
        options = options.filter { !$0.isEmpty && seen.insert($0).inserted }
        var buttons = options.map { option in
            LianaUI.button(option, role: .key, id: "digit.option." + option) { [weak self] in
                self?.insertText(option)
                self?.closeGesturePanel()
            }
        }
        buttons.append(LianaUI.button("✕", role: .plain, id: "gesture.close") { [weak self] in self?.closeGesturePanel() })
        showGestureStrip(id: "gesture.digits", buttons: buttons)
    }

    /// 下滑数字键：常用短语条。
    private func showPhraseStrip() {
        let phrases = MobilePhrases.load()
        guard !phrases.isEmpty else {
            showGestureHint("还没有常用短语，请在主 App 配置后接收")
            return
        }
        var buttons: [UIButton] = phrases.enumerated().map { index, phrase in
            LianaUI.button(phrase, role: .utility, id: "phrase.\(index)") { [weak self] in
                self?.insertText(phrase)
                self?.closeGesturePanel()
            }
        }
        buttons.append(LianaUI.button("✕", role: .plain, id: "gesture.close") { [weak self] in self?.closeGesturePanel() })
        showGestureStrip(id: "gesture.phrases", buttons: buttons)
    }

    private func showGestureStrip(id: String, buttons: [UIButton], height: CGFloat = 56) {
        closeGesturePanel()
        let panel = UIView()
        panel.backgroundColor = LianaPalette.card
        panel.layer.cornerRadius = 12
        panel.layer.cornerCurve = .continuous
        panel.accessibilityIdentifier = id
        panel.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(panel)
        let scroll = UIScrollView()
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
            panel.leadingAnchor.constraint(equalTo: keyboardArea.leadingAnchor, constant: 6),
            panel.trailingAnchor.constraint(equalTo: keyboardArea.trailingAnchor, constant: -6),
            panel.bottomAnchor.constraint(equalTo: keyboardArea.bottomAnchor, constant: -6),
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
        for key in buttons { key.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true }
        gesturePanel = panel
        // 未挂到窗口（单元测试）时不做过渡，避免半透明中间态。
        if view.window != nil { LianaMotion.reveal(panel) }
        UIAccessibility.post(notification: .screenChanged, argument: buttons.first)
    }

    private func closeGesturePanel() {
        guard let panel = gesturePanel else { return }
        gesturePanel = nil
        LianaMotion.dismiss(panel)
    }

    // MARK: - 按键行为（与 macOS/Android 端约定一致）

    private func onCharacter(_ ch: Character) {
        if page != .letters { commitPending(); insertText(String(ch)); return }
        onLetter(ch)
    }

    private func onShift() {
        if page != .letters { page = page == .numbers ? .symbols : .numbers }
        else {
            let now = Date.timeIntervalSinceReferenceDate
            if now - lastShiftTap < 0.3 { capsLocked = true; shifted = true }
            else { shifted.toggle(); capsLocked = false }
            lastShiftTap = now
        }
        rebuildKeyboardIfNeeded(animated: false)
    }

    private func togglePage() {
        commitPending()
        page = page == .letters ? .numbers : .letters
        rebuildKeyboardIfNeeded(animated: false)
    }

    private func onPunctuation() {
        if method == .mspy, !english, page == .letters { send(.feed(";")); return }
        send(.literal(english ? "," : "，"))
    }

    private func commitPending() {
        send(.literal(""))
    }

    private func onLetter(_ ch: Character) {
        if english || shifted {
            send(.literal(shifted ? String(ch).uppercased() : String(ch)))
            if shifted && !capsLocked { shifted = false; rebuildKeyboardIfNeeded(animated: false) }
            return
        }
        rawInput += String(ch)
        composingLabel?.text = rawInput
        send(.feed(String(ch)))
    }

    private func onBackspace() {
        if method == .handwriting, !english, !rawInput.isEmpty { handwritingPanel?.undo(); return }
        if !rawInput.isEmpty {
            rawInput.removeLast()
            // 九宫格的 raw 是数字串，不能回填到顶栏；等引擎的拼音 preedit。
            if method != .t9 { composingLabel?.text = rawInput }
        }
        send(.backspace)
    }

    private func onSpace() {
        send(.space)
    }

    private func onEnter() {
        send(.enter)
    }

    private func onModeToggle() {
        english.toggle()
        applyMode()
    }

    private func onTraditionalToggle() {
        traditional.toggle()
        tradButton?.setTitle(traditional ? "繁" : "简", for: .normal)
        send(.traditional(traditional))
    }

    private func applyMode() {
        send(.mode(currentMode()))
        modeButton?.setTitle(english ? "EN" : method.badge, for: .normal)
        primaryLanguage = english ? "en-US" : method.textLanguage
        layoutSignature = ""
        rebuildKeyboardIfNeeded(animated: false)
    }

    private func currentMode() -> String { english ? "en" : method.rawValue }

    /// 视图重建后把状态重新贴回按钮（按钮是新建的，默认显示"中/简"）。
    private func syncModeLabels() {
        modeButton?.setTitle(english ? "EN" : method.badge, for: .normal)
        tradButton?.setTitle(traditional ? "繁" : "简", for: .normal)
        configureModeMenu()
    }

    private func selectCandidate(_ index: Int) {
        guard candidates.indices.contains(index) else { return }
        InputCoach.shared.noteSelection(index: index)
        send(.select(index, raw: candidateRaw, text: candidates[index]))
        // 上屏加强触觉：形成"上屏了"的身体确认（§3.1）
        if hapticsEnabled { hapticStrong.impactOccurred(intensity: 0.6) }
        // 引擎可能仍留剩余缓冲，候选要立刻跟着变（L2 而不是等下一次按键）
    }

    private func commitRaw() {
        commitPending()
    }

    private func insertText(_ text: String) {
        send(.literal(text))
    }

    // MARK: - 候选刷新（状态 → 渲染，两处入口共用）

    private func renderCandidates() {
        renderWorkbench()
        syncToolbarState()
        guard candidateStrip != nil else { return }
        composingLabel?.text = composingText.isEmpty ? (english ? "松萝  /  EN" : "松萝  /  " + method.title) : composingText
        composingLabel?.textColor = rawInput.isEmpty ? LianaPalette.muted : LianaPalette.ink
        updateGeometry()
        clearButton?.isHidden = rawInput.isEmpty || clearSuppressed
        for button in returnButtons { button.accessibilityLabel = rawInput.isEmpty ? "换行" : "确认候选" }
        guard renderedCandidates != candidates || renderedCandidateFont != preferences.candidateFont else { return }
        renderedCandidates = candidates; renderedCandidateFont = preferences.candidateFont
        // 译文只跟首位候选走：候选没变就不重挂，云端那路也不再重新起定时器。
        refreshTranslation()
        while candidateButtons.count < candidates.count {
            let button = candidateButton("", index: candidateButtons.count)
            candidateButtons.append(button); candidateStrip.addArrangedSubview(button)
        }
        let learned = engine.learnedSet()
        let firstFont = UIFont.systemFont(ofSize: CGFloat(preferences.candidateFont), weight: .semibold)
        let restFont = UIFont.systemFont(ofSize: CGFloat(preferences.candidateFont), weight: .regular)
        for (i, button) in candidateButtons.enumerated() {
            button.isHidden = i >= candidates.count
            if i < candidates.count {
                let word = candidates[i]
                let font = i == 0 ? firstFont : restFont
                if button.title(for: .normal) != word || button.titleLabel?.font != font {
                    UIView.performWithoutAnimation { button.setTitle(word, for: .normal) }
                    button.titleLabel?.font = font
                }
                // 学过的小圆点：不用长按也能看出「这个是我教出来的」
                markLearned(button, isLearned: learned.contains(word))
            } else {
                markLearned(button, isLearned: false)
            }
        }
    }

    /// 候选右上角的小圆点：这个词有学习记录。圆点常驻按钮上，只切可见性——
    /// 每次击键都拆装一层约束是白花的功夫。
    private func markLearned(_ button: UIButton, isLearned: Bool) {
        let tag = 0x1EAD
        if let dot = button.viewWithTag(tag) {
            dot.isHidden = !isLearned
            return
        }
        guard isLearned else { return }
        let dot = UIView()
        dot.tag = tag
        dot.backgroundColor = LianaPalette.ink.withAlphaComponent(0.5)
        dot.layer.cornerRadius = 2.5
        dot.isUserInteractionEnabled = false
        dot.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(dot)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),
            dot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -5),
            dot.topAnchor.constraint(equalTo: button.topAnchor, constant: 5),
        ])
    }

    // MARK: - 候选译文（本地词表 → 可选云端）

    /// 候选变化时刷新译文：先用本地词表立即出结果，云端只做「润色草稿」的增强（默认关）。
    private func refreshTranslation() {
        translationWork?.cancel()
        cloud.cancel()
        // 双语模式关掉时整条隐藏：不多占一行，也不做无用的翻译
        guard BilingualSettings.isOn else { setTranslation(""); return }
        guard let top = candidates.first, !top.isEmpty else { setTranslation(""); return }
        let draft = localTranslator()?.translate(top)
        setTranslation(draft ?? "")
        let config = translationConfig
        let key = translationKey
        guard config.enabled, config.unusableReason(hasKey: !key.isEmpty) == nil else { return }
        // 缓存命中由 CloudTranslator 自己短路；0.35s 去抖只挡连续击键
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cloud.translate(text: top, config: config, apiKey: key, draft: draft) { [weak self] result in
                guard let self, case .success(let text) = result else { return }
                self.setTranslation(text)
            }
        }
        translationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func setTranslation(_ text: String) {
        translationText = text
        translationChipWidth?.constant = text.isEmpty ? 0 : 132
        translationChip?.isHidden = text.isEmpty
        let title = text.isEmpty ? "" : TranslationConfig.title(for: translationConfig.target) + " " + text
        translationChip?.setTitle(title, for: .normal)
    }

    private func localTranslator() -> MixedLanguageLine? {
        guard let language = TranslateLanguage(rawValue: translationConfig.target) else { return nil }
        if let translator { translator.language = language; return translator }
        let line = MixedLanguageLine(lexicon: MobileLexicon(bundle: .main))
        line.language = language
        translator = line
        return line
    }

    private func insertTranslation() {
        guard !translationText.isEmpty else { return }
        let text = translationText
        commitPending()
        insertText(text)
        setTranslation("")
        showGestureHint("已插入译文")
    }

    @objc private func onTranslationChipLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        openTranslationMenu()
    }

    /// 长按译文芯片：目标语言、云端开关、导入配置、刷新、隐藏。
    private func openTranslationMenu() {
        var buttons: [UIButton] = []
        // 云端错误可查：失败不再静默吞掉
        if let error = cloud.lastErrorText {
            let errorButton = keyButton("⚠️ \(error)") {}
            errorButton.isEnabled = false
            buttons.append(errorButton)
        }
        for target in TranslationConfig.targets {
            let key = keyButton(target.title) { [weak self] in
                guard let self else { return }
                self.translationConfig.target = target.code
                TranslationConfigStore.save(self.translationConfig)
                self.closeGesturePanel()
                self.refreshTranslation()
                self.showGestureHint("译文目标语言：\(target.name)")
            }
            if target.code == translationConfig.target { key.isSelected = true }
            buttons.append(key)
        }
        buttons.append(keyButton(translationConfig.enabled ? "云端 开" : "云端 关") { [weak self] in
            self?.toggleCloudTranslation()
        })
        buttons.append(keyButton("导入配置") { [weak self] in self?.importTranslationConfig() })
        buttons.append(keyButton("刷新") { [weak self] in
            self?.closeGesturePanel(); self?.refreshTranslation()
        })
        buttons.append(keyButton("隐藏") { [weak self] in
            self?.closeGesturePanel(); self?.setTranslation("")
        })
        showGestureStrip(id: "translation.menu", buttons: buttons, height: 56)
    }

    private func toggleCloudTranslation() {
        translationConfig.enabled.toggle()
        TranslationConfigStore.save(translationConfig)
        closeGesturePanel()
        if translationConfig.enabled {
            showGestureHint(translationKey.isEmpty ? "云端已开，还需导入 API 配置" : "云端翻译已开启")
        } else {
            showGestureHint("云端已关闭，仅用本地词表")
        }
        refreshTranslation()
    }

    /// 从剪贴板导入 {"base_url","model","api_key","target"}；Key 只进 Keychain。
    private func importTranslationConfig() {
        guard hasFullAccess else {
            showGestureHint("需要在键盘设置里允许完全访问才能读剪贴板配置"); return
        }
        guard let text = UIPasteboard.general.string, let data = text.data(using: .utf8),
              let parsed = TranslationConfigStore.importJSON(data) else {
            showGestureHint("剪贴板里没有可用的 JSON 配置"); return
        }
        translationConfig = parsed.config
        translationKey = parsed.key
        TranslationConfigStore.save(translationConfig)
        TranslationConfigStore.saveAPIKey(parsed.key)
        closeGesturePanel()
        showGestureHint(parsed.key.isEmpty ? "已导入配置，但没有 API Key" : "已导入配置，云端翻译已开启")
        refreshTranslation()
    }

    /// 候选条目：点击选中；上滑 ≥ 24pt 直接着该候选上屏（§3.2）。
    private func candidateButton(_ text: String, index: Int) -> UIButton {
        let b = LianaPressButton(frame: .zero)
        b.surface = index == 0 ? .primary : .plain
        b.setTitle(text, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: CGFloat(preferences.candidateFont), weight: index == 0 ? .semibold : .regular)
        b.rounded = 8
        // 内边距上下 6pt：在 50pt 候选栏里吃满整行热区，相邻候选间距只隔 10pt
        b.contentEdgeInsets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        b.tag = index
        b.accessibilityIdentifier = "candidate.\(index)"
        if index == 0 { b.accessibilityValue = "首选词" }
        b.addAction(UIAction { [weak self] _ in self?.selectCandidate(index) }, for: .touchUpInside)
        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(onCandidateSwipeUp(_:)))
        swipeUp.direction = .up
        swipeUp.delaysTouchesEnded = false
        b.addGestureRecognizer(swipeUp)
        // 长按看「为什么它排在这里」：学了几次、当前第几位、能不能删掉这条学习
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(onCandidateHold(_:)))
        hold.minimumPressDuration = 0.45
        b.addGestureRecognizer(hold)
        return b
    }

    /// 候选解释：让「它为什么排第一」可查，也让学错的词当场删掉。
    @objc private func onCandidateHold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let view = gesture.view else { return }
        let index = view.tag
        guard candidates.indices.contains(index) else { return }
        let word = candidates[index]
        let learned = engine.learnedCount(for: word)
        var lines: [String] = []
        lines.append("当前第 \(index + 1) 位")
        if learned > 0 {
            lines.append("学过 \(learned) 次——选过它，下次会往前排")
        } else {
            lines.append("还没有学习记录，排序来自词库词频与上下文")
        }
        if index == 0 { lines.append("这是首选：空格会直接上屏它") }
        let sheet = UIAlertController(title: "「\(word)」", message: lines.joined(separator: "\n"), preferredStyle: .actionSheet)
        if learned > 0 {
            sheet.addAction(UIAlertAction(title: "删掉这条学习记录", style: .destructive) { [weak self] _ in
                guard let self else { return }
                self.engine.forget(word)
                self.renderCandidates()
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view; pop.sourceRect = view.bounds
        }
        present(sheet, animated: true)
    }

    @objc private func onCandidateSwipeUp(_ g: UISwipeGestureRecognizer) {
        guard let b = g.view as? UIButton, candidates.indices.contains(b.tag) else { return }
        if hapticsEnabled { hapticStrong.impactOccurred(intensity: 0.6) }
        selectCandidate(b.tag)
    }
}


extension KeyboardViewController {
    /// 菜单的语言部分来自内核注册表（`liana_languages()`），平台只补内核没有的方案。
    /// 内核将来多一门语言，这里不用改一行代码——这正是这次对齐要的效果。
    private func configureModeMenu() {
        if cachedMenuOrder == nil {
            let kernel = LanguageCatalog.load(fetch: kernelLanguagesJSON)
            cachedMenuLabels = Dictionary(kernel.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
            cachedMenuOrder = LanguageCatalog.menuOrder(
                kernel: kernel,
                platformIDs: MobileInputMethod.platformOnly.map(\.rawValue)
            )
        }
        let labels = cachedMenuLabels ?? [:]
        let order = cachedMenuOrder ?? []
        var children: [UIAction] = []
        for id in order {
            let title = labels[id] ?? MobileInputMethod(rawValue: id)?.title ?? id
            if id == "en" {
                children.append(UIAction(title: title, state: english ? .on : .off) { [weak self] _ in
                    self?.chooseEnglish()
                })
            } else if let item = MobileInputMethod(rawValue: id) {
                children.append(UIAction(title: title, state: method == item && !english ? .on : .off) { [weak self] _ in
                    self?.chooseMethod(item)
                })
            }
            // 其余 id（如 emoji）本键盘没有对应界面，不放进菜单，也不假装能切。
        }
        children.append(UIAction(title: "输入工具 · 词库／语音／表情／同步") { [weak self] _ in self?.toggleTools() })
        modeButton?.menu = UIMenu(title: "语言与方案 · 内核注册表", children: children)
    }

    /// 内核语言清单的原始 JSON；拿不到就返回 nil，由 LanguageCatalog 回退内置 9 项。
    private func kernelLanguagesJSON() -> String? {
        guard let raw = liana_languages() else { return nil }
        defer { liana_free_string(raw) }
        return String(cString: raw)
    }

    private func chooseEnglish() {
        english = true
        applyMode()
    }
    private func chooseMethod(_ item: MobileInputMethod) {
        method = item; english = false; page = .letters
        UserDefaults.standard.set(item.rawValue, forKey: "keyboard.method")
        featurePanel?.removeFromSuperview(); featurePanel = nil
        applyMode()
    }
    private func pinKeyboard(_ content: UIView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: keyboardArea.leadingAnchor, constant: 5),content.trailingAnchor.constraint(equalTo: keyboardArea.trailingAnchor, constant: -5),content.topAnchor.constraint(equalTo: keyboardArea.topAnchor),content.bottomAnchor.constraint(equalTo: keyboardArea.bottomAnchor)])
    }
    private func basicFunctions(showsNumbers: Bool = true) -> UIStackView {
        let row = UIStackView(); row.spacing = Self.rowSpacing; row.distribution = .fillEqually
        var items: [(String, () -> Void)] = []
        // 九键的数字 1 已经是页面键，不再需要独立的 123。
        if showsNumbers { items.append(("123", { [weak self] in self?.togglePage() })) }
        items += [("🌐", {}), ("中", { [weak self] in self?.onModeToggle() }), ("空格", { [weak self] in self?.onSpace() }), ("⏎", { [weak self] in self?.onEnter() })]
        for (text, action) in items {
            let key = keyButton(text, action: action); row.addArrangedSubview(key); if text == "中" { modeButton = key }
        }
        configureModeMenu(); return row
    }
    private func assembleNineKey(_ layout: FoldLayout) {
        guard preferences.nineKeyLayout == .classic else {
            assembleNineKeySidebar()
            return
        }
        resetKeyboardArea()
        let column = UIStackView(); column.axis = .vertical; column.spacing = Self.rowSpacing; column.distribution = .fillEqually
        let values = [["1 · 符号", "2 ABC", "3 DEF"],["4 GHI", "5 JKL", "6 MNO"],["7 PQRS", "8 TUV", "9 WXYZ"]]
        for titles in values {
            let row = UIStackView(); row.spacing = Self.rowSpacing; row.distribution = .fillEqually
            for title in titles {
                let key = keyButton(title) { [weak self] in
                    guard let self else { return }
                    if title.hasPrefix("1") { self.togglePage() } else { self.send(.feed(String(title.prefix(1)))) }
                }
                if title.hasPrefix("1") {
                    (key as? LianaPressButton)?.surface = .utility
                    key.accessibilityLabel = "数字与符号"
                    key.accessibilityHint = "长按上滑可选数字与标点，点按切到数字和符号页"
                    attachDigitGestures(to: key, title: title, options: ["1", "，", "。", "？", "！"])
                } else {
                    attachDigitGestures(to: key, title: title)
                }
                row.addArrangedSubview(key)
            }
            let side: UIButton
            if titles[0].hasPrefix("1") {
                side = keyButton("⌫") { [weak self] in self?.onBackspace() }
            } else if titles[0].hasPrefix("4") {
                side = keyButton("清空") { [weak self] in self?.send(.clear) }
            } else {
                side = keyButton("，") { [weak self] in self?.insertText("，") }
            }
            row.addArrangedSubview(side); column.addArrangedSubview(row)
        }
        column.addArrangedSubview(basicFunctions(showsNumbers: false)); pinKeyboard(column)
    }
    /// 九键 · 侧栏（默认）：中间标准 3x3，左右两列更窄。
    /// 左列放符号（，。？！），右列放功能（⌫、⏎、清空），底行放切换（中／123／地球）、
    /// 空格与工具。两列窄于主键，整组不超出键盘区，所有键高≥44pt。
    private func assembleNineKeySidebar() {
        resetKeyboardArea()
        let gap = Self.rowSpacing
        let inner = max(0, view.bounds.width - 10)   // pinKeyboard 左右各 5pt
        let sideWidth = min(52, max(44, (inner * 0.13).rounded()))
        let column = UIStackView()
        column.axis = .vertical; column.spacing = gap; column.distribution = .fillEqually; column.alignment = .fill
        let values = [["1 · 符号", "2 ABC", "3 DEF"], ["4 GHI", "5 JKL", "6 MNO"], ["7 PQRS", "8 TUV", "9 WXYZ"]]
        for (index, titles) in values.enumerated() {
            let row = UIStackView(); row.spacing = gap; row.alignment = .fill
            let left = index == 0 ? symbolKey("，") : (index == 1 ? symbolKey("。") : moreSymbolsKey())
            left.widthAnchor.constraint(equalToConstant: sideWidth).isActive = true
            row.addArrangedSubview(left)
            var mains: [UIButton] = []
            for title in titles {
                let key = keyButton(title) { [weak self] in
                    guard let self else { return }
                    if title.hasPrefix("1") { self.togglePage() } else { self.send(.feed(String(title.prefix(1)))) }
                }
                if title.hasPrefix("1") {
                    (key as? LianaPressButton)?.surface = .utility
                    key.accessibilityLabel = "数字与符号"
                    key.accessibilityHint = "长按上滑可选数字与标点，点按切到数字和符号页"
                    attachDigitGestures(to: key, title: title, options: ["1", "，", "。", "？", "！"])
                } else {
                    attachDigitGestures(to: key, title: title)
                }
                mains.append(key); row.addArrangedSubview(key)
            }
            for key in mains.dropFirst() { key.widthAnchor.constraint(equalTo: mains[0].widthAnchor).isActive = true }
            let right: UIButton
            switch index {
            case 0:
                right = keyButton("⌫") { [weak self] in self?.onBackspace() }
            case 1:
                right = keyButton("⏎") { [weak self] in self?.onEnter() }
            default:
                right = clearAllKey()
            }
            right.widthAnchor.constraint(equalToConstant: sideWidth).isActive = true
            row.addArrangedSubview(right)
            column.addArrangedSubview(row)
        }
        // 底行与上面五列网格对齐：[中] 占左列、空格占中间三列、[🌐] 占右列。
        // 左右两列等宽，整块键盘的基本对称由此成立。
        let functions = UIStackView(); functions.spacing = gap; functions.alignment = .fill
        let mode = keyButton("中") { [weak self] in self?.onModeToggle() }
        modeButton = mode
        configureModeMenu()
        let globe = keyButton("🌐") {}
        let space = keyButton("空格") { [weak self] in self?.onSpace() }
        for key in [mode, space, globe] { functions.addArrangedSubview(key) }
        mode.widthAnchor.constraint(equalToConstant: sideWidth).isActive = true
        globe.widthAnchor.constraint(equalToConstant: sideWidth).isActive = true
        column.addArrangedSubview(functions)
        pinKeyboard(column)
    }

    /// 「清空」不能一点就抹掉整段输入：点按先弹确认，选「清空」才执行。
    /// 想一步清空仍然可以按住删除键 3 秒上滑。
    private func clearAllKey() -> UIButton {
        let key = keyButton("清空") {}
        key.accessibilityHint = "点按后确认才能清空全部输入"
        key.menu = UIMenu(title: "清空全部输入？", children: [
            UIAction(title: "清空", attributes: .destructive) { [weak self] _ in self?.send(.clear) },
        ])
        key.showsMenuAsPrimaryAction = true
        return key
    }

    private func symbolKey(_ symbol: String) -> UIButton {
        keyButton(symbol) { [weak self] in self?.insertText(symbol) }
    }

    /// 「？！」键：点按输入问号，长按选择常用符号（！、@、# 等）。
    private func moreSymbolsKey() -> UIButton {
        let key = keyButton("？！") { [weak self] in self?.insertText("？") }
        key.accessibilityLabel = "问号，长按选择更多符号"
        key.menu = UIMenu(children: ["？", "！", "、", "@", "#"].map { symbol in
            UIAction(title: symbol) { [weak self] _ in self?.insertText(symbol) }
        })
        key.showsMenuAsPrimaryAction = false
        return key
    }

    private func assembleHandwriting() {
        resetKeyboardArea()
        let column = UIStackView(); column.axis = .vertical; column.spacing = 5
        let canvas = HandwritingPanel(); handwritingPanel = canvas
        canvas.accessibilityLabel = "手写区域"; canvas.onStrokes = { [weak self] in self?.send(.handwriting($0)) }
        column.addArrangedSubview(canvas)
        let row = UIStackView(); row.spacing = Self.rowSpacing; row.distribution = .fillEqually
        row.addArrangedSubview(keyButton("撤销一笔") { [weak canvas] in canvas?.undo() })
        row.addArrangedSubview(keyButton("清空") { [weak self, weak canvas] in canvas?.clear(); self?.send(.clear) })
        row.addArrangedSubview(keyButton("⌫") { [weak self] in self?.onBackspace() })
        row.heightAnchor.constraint(equalToConstant: 40).isActive = true; column.addArrangedSubview(row)
        let functions = basicFunctions(); functions.heightAnchor.constraint(equalToConstant: CGFloat(preferences.keyHeight)).isActive = true; column.addArrangedSubview(functions); pinKeyboard(column)
    }
    @objc private func onGlide(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: keyboardArea)
        switch gesture.state {
        case .began: glidePoints = [gesture.location(in: keyboardArea) - gesture.translation(in: keyboardArea),point]
        case .changed: glidePoints.append(point)
        case .ended:
            glidePoints.append(point)
            // 点按时手指本来就会抖一两像素：位移和跨键数都不够时按普通点按处理，
            // 不能把一次按键误判成滑行输入。
            var traveled: CGFloat = 0
            for (a, b) in zip(glidePoints, glidePoints.dropFirst()) {
                traveled += hypot(b.x - a.x, b.y - a.y)
            }
            var visited = Set<String>()
            for p in glidePoints {
                if let key = keyboardArea.hitTest(p, with: nil) as? UIButton,
                   let title = key.title(for: .normal)?.lowercased(),
                   title.count == 1, let first = title.first, first.isASCII, first.isLetter {
                    visited.insert(title)
                }
            }
            guard traveled >= 72, visited.count >= 3 else { glidePoints = []; return }
            var centers: [String: CGPoint] = [:]
            func collect(_ view: UIView) {
                if let key = view as? UIButton, let title = key.title(for: .normal)?.lowercased(), title.count == 1, title.first!.isASCII, title.first!.isLetter { centers[title] = key.convert(CGPoint(x:key.bounds.midX,y:key.bounds.midY),to:keyboardArea) }
                view.subviews.forEach(collect)
            }
            collect(keyboardArea); send(.glide(glidePoints, centers, english))
        default: glidePoints = []
        }
    }
    private func toggleTools(section: Int? = nil) {
        closeGesturePanel()
        // 命令台和旧面板是同一块区域的两种视图，不能同时挂着。
        if commandSheet != nil { dismissCommands() }
        if let panel = featurePanel {
            if let section, section != panel.section { panel.select(section: section); return }
            featurePanel = nil; syncToolbarState(); LianaMotion.dismiss(panel); return
        }
        adjustmentPanel?.removeFromSuperview(); adjustmentPanel = nil
        devicePanel?.stop(); devicePanel?.removeFromSuperview(); devicePanel = nil
        let panel = KeyboardToolsPanel(method: method, section: section ?? 0); featurePanel = panel; installPanel(panel)
        panel.onClose = { [weak self] in self?.toggleTools() }
        panel.onDevices = { [weak self] in self?.toggleDevices() }
        panel.onLayout = { [weak self] in self?.toggleAdjustments() }
        panel.onMethod = { [weak self] in self?.chooseMethod($0) }
        panel.onInsert = { [weak self] in self?.insertText($0) }
        panel.onReceive = { [weak self] in self?.receiveHostContent() }
        panel.onSystemLexicon = { [weak self] in self?.importSystemLexicon() }
        panel.onPhrases = { [weak self] in self?.showPhraseStrip() }
        panel.onCursor = { [weak self] delta in self?.moveCursor(delta) }
        panel.onClipboardSend = { [weak self] in self?.clipboardToMac(pull: false) }
        panel.onClipboardReceive = { [weak self] in self?.clipboardToMac(pull: true) }
        panel.onSyncLexicon = { [weak self] in self?.syncLexiconToMac() }
    }
    @objc private func openLegacyToolsLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        toggleTools()
    }
    /// 命令台：先摆「当前对象」，再列对它可用的算子。短按「输入工具」进这里；
    /// 旧的四格面板从本面板的「更多工具」进，或长按「输入工具」直达。
    private func toggleCommands() {
        closeGesturePanel()
        if let sheet = commandSheet {
            commandSheet = nil; syncToolbarState(); LianaMotion.dismiss(sheet); return
        }
        featurePanel?.removeFromSuperview(); featurePanel = nil
        adjustmentPanel?.removeFromSuperview(); adjustmentPanel = nil
        devicePanel?.stop(); devicePanel?.removeFromSuperview(); devicePanel = nil
        let sheet = KeyboardCommandSheet(); commandSheet = sheet; installPanel(sheet)
        sheet.currentText = { [weak self] in self?.textDocumentProxy.documentContextBeforeInput }
        sheet.onClose = { [weak self] in self?.toggleCommands() }
        sheet.onAction = { [weak self] id, text in self?.runCommand(id, text: text) }
        sheet.refresh()
    }
    private func dismissCommands() {
        guard let sheet = commandSheet else { return }
        commandSheet = nil; sheet.removeFromSuperview(); syncToolbarState()
    }
    /// 算子分发。每条都必须真的落到既有能力上——命令台只是换了个入口，
    /// 不新增功能，所以这里不应该出现「占位」。
    private func runCommand(_ id: String, text: String) {
        switch id {
        case "copy":
            guard !text.isEmpty else { commandSheet?.status("这里没有可复制的文字。"); return }
            UIPasteboard.general.string = text
            commandSheet?.status("已复制 \(text.count) 个字。")
        case "traditional":
            onTraditionalToggle()
            commandSheet?.status(traditional ? "输出字形：繁体" : "输出字形：简体")
        case "cursor.left": moveCursor(-1)
        case "cursor.right": moveCursor(1)
        case "phrase": dismissCommands(); showPhraseStrip()
        case "receive":
            commandSheet?.status("正在接收…")
            receiveHostContent()
        case "feel": dismissCommands(); toggleAdjustments()
        case "bilingual":
            dismissCommands()
            BilingualSettings.isOn.toggle()
            refreshTranslation()
            showGestureHint(BilingualSettings.isOn ? "双语模式已开：译文显示在候选下方" : "双语模式已关")
        case "coach": dismissCommands(); showCoachPanel()
        case "toolbox": dismissCommands(); toggleTools()
        default: break
        }
    }
    /// 顶栏快捷入口：打开输入工具面板并选中分类；面板已打开时只切分类。
    private func openTools(section: Int) {
        if let panel = featurePanel { panel.select(section: section); return }
        toggleTools(section: section)
    }
    /// 顶栏「发送文件」：直接走既有接收流程；没有面板时先打开，保证状态提示可见。
    private func receiveFromDock() {
        if featurePanel == nil { toggleTools() }
        receiveHostContent()
    }
    private func receiveHostContent() {
        guard hasFullAccess else { announce("请先在系统键盘设置中允许完全访问，才能接收剪贴板内容。"); return }
        do {
            guard let payload = try KeyboardPayload.read() else { announce("请先打开主 App，复制文字／词库／GIF 或 Mac 配对内容，再回到这里接收。"); return }
            switch payload.kind {
            case "words": send(.importWords(payload.words ?? [])); announce("正在导入本地词库…")
            case "text": insertText(payload.text ?? ""); announce("已插入文字。")
            case "gif": try KeyboardToolsPanel.saveGIF(payload.gif ?? Data()); toggleTools(); toggleTools(); announce("GIF 已导入，点缩略图复制后粘贴。")
            case "phrases":
                importPhrases(payload.text ?? "")
            case "pairing":
                let profile = try PetLink.Profile.parse(payload.text ?? "")
                try PetLink.store(profile, account: "keyboard.mac")
                announce("Mac 配对已保存在键盘钥匙串，可发送／接收剪贴板。")
            default: throw MobileImportError.message("不支持的内容类型。")
            }
        } catch { announce(error.localizedDescription) }
    }
    /// 主 App 的常用短语：每行一条，去空行/去重/最多 20 条/每条 ≤50 字。
    @discardableResult
    func importPhrases(_ text: String) -> Int {
        let saved = MobilePhrases.save(text: text)
        guard !saved.isEmpty else {
            announce("没有可保存的常用短语；每行一条，最多 20 条。")
            return 0
        }
        featurePanel?.refresh()
        announce("已保存 \(saved.count) 条常用短语")
        return saved.count
    }
    private func clipboardToMac(pull: Bool) {
        guard hasFullAccess else { announce("同步剪贴板需要允许键盘完全访问。"); return }
        guard let profile = PetLink.load(account: "keyboard.mac") else { announce("先在主 App「移动输入工具」复制 Mac 配对，再在这里接收 App 内容。"); return }
        let text: String?
        if pull { text = nil } else {
            guard let value = UIPasteboard.general.string else { announce("当前剪贴板没有文字。"); return }; text = value
        }
        clipboardSender?.disconnect()
        let defaults = UserDefaults.standard
        let id = defaults.string(forKey: "PetLink.keyboardID").flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(id.uuidString, forKey: "PetLink.keyboardID")
        let sender = PetLinkSender(deviceID: id, deviceName: "松萝 iOS 键盘")
        clipboardSender = sender
        sender.onStatus = { [weak self] in self?.announce($0) }
        sender.onReady = { [weak sender] in sender?.clipboard(text: text) }
        sender.onClipboard = { [weak self, weak sender] value in
            if let value { UIPasteboard.general.string = value; self?.announce("Mac 文字已复制到 iPhone 剪贴板，请粘贴。") }
            sender?.disconnect(silent: true); self?.clipboardSender = nil
        }
        sender.onFailure = { [weak self, weak sender] in sender?.disconnect(silent: true); self?.clipboardSender = nil }
        sender.connect(profile: profile)
    }
    /// 跨设备同步：把学习词频增量与配置快照推给 Mac，Mac 回传它的 Store，
    /// 一次交换双向收敛（CRDT 幂等，重复同步无副作用）。
    private func syncLexiconToMac() {
        guard hasFullAccess else { announce("同步词库与配置需要在键盘设置里允许完全访问。"); return }
        guard let profile = PetLink.load(account: "keyboard.mac") else {
            announce("先在主 App「移动输入工具」复制 Mac 配对，在这里接收配对后再同步。")
            return
        }
        _ = engine.submit(.save, document: nil)  // 把学习记录落进 user_dict_tsv
        engine.whenIdle { [weak self] in
            guard let self else { return }
            let tsv = UserDefaults.standard.string(forKey: "user_dict_tsv") ?? ""
            self.syncSender?.disconnect()
            let defaults = UserDefaults.standard
            let id = defaults.string(forKey: "PetLink.keyboardID").flatMap(UUID.init(uuidString:)) ?? UUID()
            defaults.set(id.uuidString, forKey: "PetLink.keyboardID")
            let sender = PetLinkSender(deviceID: id, deviceName: "松萝 iOS 键盘")
            self.syncSender = sender
            sender.onStatus = { [weak self] in self?.announce($0) }
            sender.onFailure = { [weak self, weak sender] in sender?.disconnect(silent: true); self?.syncSender = nil }
            sender.onDisconnected = { [weak self] in self?.syncSender = nil }
            sender.onSyncReceived = { [weak self, weak sender] merged, settings in
                guard let self else { return }
                let existing = UserDefaults.standard.string(forKey: "user_dict_tsv") ?? ""
                let combined = Self.mergeUserTsv(existing: existing, incoming: merged)
                UserDefaults.standard.set(combined, forKey: "user_dict_tsv")
                let settingsCount = SyncStoreHost.applySettings(settings)
                if settingsCount > 0 {
                    self.preferences = KeyboardPreferences.load()
                    self.hapticsEnabled = UserDefaults.standard.object(forKey: "keyboard.haptics") as? Bool ?? true
                    self.applyAppearance(animated: true)
                    self.applyPreferences(persist: false)
                }
                self.send(.mode(self.currentMode()))  // 重建会话，合并后的学习词立即生效
                sender?.disconnect(silent: true)
                self.syncSender = nil
                self.announce("同步完成：合并后的词库与配置已生效。")
            }
            sender.onReady = { [weak sender] in sender?.sendSync(userTsv: tsv, device: id.uuidString) }
            sender.connect(profile: profile)
        }
    }

    /// 合并同步词频 TSV 与本地 user_dict_tsv：保留 @pair/@phrase/@pin/@ban 等高级行，词频取较大值。
    private static func mergeUserTsv(existing: String, incoming: String) -> String {
        var counts: [String: Int] = [:]
        var extraLines: [String] = []
        var seenExtra = Set<String>()
        for line in existing.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            if trimmed.hasPrefix("@") {
                if seenExtra.insert(trimmed).inserted { extraLines.append(trimmed) }
                continue
            }
            let parts = trimmed.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 2, let c = Int(parts[1]) {
                counts[String(parts[0])] = max(counts[String(parts[0])] ?? 0, c)
            }
        }
        for line in incoming.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = trimmed.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 2, !parts[0].hasPrefix("@"), let c = Int(parts[1]), c > 0 {
                counts[String(parts[0])] = max(counts[String(parts[0])] ?? 0, c)
            }
        }
        var out = counts.keys.sorted().map { "\($0)\t\(counts[$0]!)" }
        out.append(contentsOf: extraLines)
        return out.isEmpty ? "" : out.joined(separator: "\n") + "\n"
    }

    private func importSystemLexicon() {
        announce("正在读取系统公开的补充词库…")
        requestSupplementaryLexicon { [weak self] lexicon in
            DispatchQueue.global(qos: .userInitiated).async {
                let words = lexicon.entries.prefix(20000).compactMap { entry -> MobileWord? in
                    let code = entry.userInput.allSatisfy({ $0.isASCII && $0.isLetter }) && !entry.userInput.isEmpty ? entry.userInput : MobileDictionaryImport.reading(entry.documentText)
                    return code.isEmpty ? nil : MobileWord(word:entry.documentText,code:code,kind:"pinyin",reading:MobileDictionaryImport.reading(entry.documentText))
                }
                DispatchQueue.main.async { self?.send(.importWords(words)); self?.announce("已提交 \(words.count) 条补充词条（联系人、文本替换等）；iOS 不开放完整系统词库。") }
            }
        }
    }
}

/// 面板下滑关闭手势：滚动视图里的下滑仍是滚动，不当作关闭。
private final class PanelSwipeDown: UISwipeGestureRecognizer, UIGestureRecognizerDelegate {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        direction = .down
        cancelsTouchesInView = false
        delegate = self
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let v = view {
            if v is UIScrollView { return false }
            view = v.superview
        }
        return true
    }
}

private final class GlidePan: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    var allow: ((CGPoint) -> Bool)?
    /// 起手 24pt 内不升级成滑行：快速点按时手指的轻微位移不应吞掉这次按键。
    private let beginDistance: CGFloat = 24
    private var origin: CGPoint?
    override init(target: Any?, action: Selector?) { super.init(target: target, action: action); delegate = self; maximumNumberOfTouches = 1 }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { allow?(touch.location(in: view)) ?? false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        origin = touches.first?.location(in: view)
        super.touchesBegan(touches, with: event)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible, let origin, let point = touches.first?.location(in: view),
           hypot(point.x - origin.x, point.y - origin.y) < beginDistance { return }
        super.touchesMoved(touches, with: event)
    }
    override func reset() { origin = nil; super.reset() }
}
private func - (left: CGPoint, right: CGPoint) -> CGPoint { CGPoint(x:left.x-right.x,y:left.y-right.y) }
