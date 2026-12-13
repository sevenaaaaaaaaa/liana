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
    private var renderedLearned: Set<String> = []
    private var renderedCandidateFont: Double = 0
    private var learnedCandidates: Set<String> = []
    private var handwritingPanel: HandwritingPanel?
    private var featurePanel: KeyboardToolsPanel?
    /// 跨设备同步（词库增量 + 配置快照）的发送通道；与剪贴板通道分开，互不抢占。
    private var syncSender: PetLinkSender?
    /// 验证码横幅（Layer 1 顶栏互斥槽位，仅空闲态显示，打字时自动让位给候选词）。
    private var otpChip: UIView?
    private var otpChipTimer: Timer?
    private var hasPendingOTP: Bool { otpChip != nil }
    /// 命令台：入口收敛的第一步，和旧面板并存（长按「输入工具」进入）。
    private var commandSheet: KeyboardCommandSheet?
    private var clipboardSender: PetLinkSender?
    private var glidePoints: [CGPoint] = []
    private var candidates: [String] = []
    private var predictions: [String] = []
    private var renderedPredictions: [String] = []
    private var expandedCandidatePanel: UIView?
    private var voiceFallbackPanel: UIView?
    private var symbolPresetsPanel: UIView?
    private var coachResetArmed = false
    private var coachResetWork: DispatchWorkItem?
    private var letterKeyButtons: [(button: UIButton, lower: Character)] = []
    private var shiftKeyButtons: [UIButton] = []
    private var lastDictRevision = UserDefaults.standard.integer(forKey: "keyboard.dictRevision")
    private var t9Syllables: [String] = []
    private var selectedT9Syllable: String? = nil
    private var renderedT9Syllables: [String] = []
    private var renderedSelectedT9Syllable: String? = nil
    private var rawInput = ""
    private var composingText = ""
    private var hasMarkedText = false
    private var lastMarkedText = ""
    private enum Page { case letters, numbers, symbols }
    private enum FieldInputMode: String, Equatable {
        case standard, numberPad, decimalPad, phonePad, url, email, secure
    }
    private var page: Page = .letters
    private var activeFieldMode: FieldInputMode = .standard
    private var fieldOverrideStandard = false
    private var phonePadSymbols = false
    private var shifted = false
    private var capsLocked = false
    private var lastShiftTap: TimeInterval = 0
    private var saveWork: DispatchWorkItem?
    private var documentID: UUID?
    private var heightConstraint: NSLayoutConstraint?
    private var composingLabel: UILabel!
    private var clearButton: UIButton!
    private var expandCandidateButton: UIButton!
    private var dismissKeyboardButton: UIButton!
    private var dismissTrailingConstraint: NSLayoutConstraint!
    private var returnButtons: [UIButton] = []
    private var preferences = KeyboardPreferences.load()
    private var entryDock: UIStackView!
    private var idleBar: UIView!
    private var brandDrawerButton: LianaPressButton!
    private var candidateBrandButton: LianaPressButton!
    private var brandLeadingConstraint: NSLayoutConstraint!
    private var brandHeightConstraint: NSLayoutConstraint!
    private var dockWidthConstraint: NSLayoutConstraint!
    private var toolbarButtonsByEntry: [ToolbarEntryID: ToolbarEntryButton] = [:]
    private var toolEntry: UIButton?
    private var layoutEntry: UIButton?
    private var deviceEntry: UIButton?
    private var entryLeading: NSLayoutConstraint!
    private var headerHeightConstraint: NSLayoutConstraint!
    private var dockHeightConstraint: NSLayoutConstraint!
    private var compositionWidth: NSLayoutConstraint!
    private var candidateRowLeading: NSLayoutConstraint!
    private var candidateRowTrailing: NSLayoutConstraint!
    private var areaHeight: NSLayoutConstraint!
    private var rootBottom: NSLayoutConstraint!
    private var adjustmentPanel: UIView?
    /// L2 键盘功能抽屉（4×2 分页瓷砖）。
    private var drawerPanel: KeyboardDrawerPanel?
    /// 前端「定制工具栏」面板（增删与拖拽改序）。
    private var customizerPanel: ToolbarCustomizerPanel?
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
    private var candidateRow: UIStackView!
    private var candidateScroll: UIScrollView!
    private var translationChip: LianaPressButton!
    private var translationChipWidth: NSLayoutConstraint!
    private var bodyHost: UIView!
    private var panelHost: KeyboardPanelHost!
    private var t9PunctuationRail: UIView?
    private var t9SyllableScroll: UIScrollView?
    private var t9SyllableStack: UIStackView?
    private var t9ResetButton: UIButton?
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
    private var keyboardArea: KeyboardSurfaceView!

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

    private static let rowSpacing: CGFloat = 9.5
    private static let t9ColGap: CGFloat = 5.5
    /// 顶栏快捷入口：4–6 个线性图标，空闲态居中舒展展示，输入态自动切换为候选栏，上屏后切换为链式联想栏。
    private static let dockEntryWidth: CGFloat = 44
    private static let dockCount: CGFloat = 6
    private static var dockWidth: CGFloat { dockCount * dockEntryWidth }
    /// 单层智能顶栏（44pt）：空闲态显示快捷图标，输入态原地切为候选词条，上屏后展示联想词。
    private static let barHeight: CGFloat = 44
    private static let compactBarHeight: CGFloat = 34
    private static let barSpacing: CGFloat = 6
    private static let bottomInset: CGFloat = 6
    private static let dockHeight: CGFloat = 44
    private static let cursorRowHeight: CGFloat = 44
    private static let wbCandidateRowHeight: CGFloat = 44
    /// 横屏游戏/窄纵高模式最大内容宽封顶，防止按键被拉伸成超宽扁条。
    private static let landscapeT9MaxWidth: CGFloat = 460
    private static let landscapeQwertyMaxWidth: CGFloat = 560
    private static let numPadMaxWidth: CGFloat = 420

    private var isPureNumericPad: Bool {
        switch activeFieldMode {
        case .numberPad, .decimalPad, .phonePad: return true
        default: return false
        }
    }

    private var effectiveEnglish: Bool {
        english || activeFieldMode == .url || activeFieldMode == .email || activeFieldMode == .secure
    }

    private var isLandscapeCompact: Bool {
        if traitCollection.verticalSizeClass == .compact { return true }
        let b = view.bounds
        return b.width >= 568 && b.width > b.height && traitCollection.userInterfaceIdiom == .phone
    }

    private var effectiveRowSpacing: CGFloat {
        if isLandscapeCompact { return 4 }
        return isPureNumericPad ? 6 : Self.rowSpacing
    }

    private var effectiveKeyHeight: CGFloat {
        if isLandscapeCompact { return isPureNumericPad ? 36 : 33 }
        if isPureNumericPad { return 50 }
        return CGFloat(preferences.keyHeight)
    }

    private var effectiveBarHeight: CGFloat {
        if isPureNumericPad { return 0 }
        return isLandscapeCompact ? Self.compactBarHeight : Self.barHeight
    }

    private var effectiveBarSpacing: CGFloat {
        if isPureNumericPad { return 0 }
        return isLandscapeCompact ? 2 : Self.barSpacing
    }

    private var effectiveBottomInset: CGFloat {
        isLandscapeCompact ? 2 : Self.bottomInset
    }

    private var keyboardAreaHeight: CGFloat {
        4 * effectiveKeyHeight + 3 * effectiveRowSpacing
    }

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
        activeFieldMode = resolveFieldMode()
        applyAppearance()
        let keyboardBundle = Bundle(for: KeyboardViewController.self)
        _ = MobileDictManager.syncOfficialPacks(preferences.enabledDictPacks, bundle: keyboardBundle)
        engine.configureLayersDirectory(MobileDictManager.dictsDirectory())
        engine.onUpdate = { [weak self] in self?.receive($0) }
        primaryLanguage = effectiveEnglish ? "en-US" : method.textLanguage
        buildUI()
        latestRequest = engine.start(bundle: keyboardBundle, mode: method.rawValue)
        _ = engine.submit(.predictionsEnabled(preferences.predictionsEnabled), document: nil)
        hapticLight.prepare()
        hapticStrong.prepare()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        visibleForInput = true
        applySyncedConfigIfAvailable()
        syncFieldTraits()
        applyAppearance()
        syncToolbarState()
        updateReturnKeyAppearance()
        checkPendingOTP()
    }

    /// 静默吸收来自宿主 App 的双通道配置快照（App Group 优先，个人重签自动走专属 UTI 剪贴板通道）。
    @discardableResult
    func applySyncedConfigIfAvailable(allowPasteboard: Bool? = nil) -> KeyboardConfigSync.Channel? {
        guard let result = KeyboardConfigSync.consumePending(allowPasteboard: allowPasteboard ?? hasFullAccess) else {
            return nil
        }
        let s = result.snapshot
        var layoutDirty = false
        var dockDirty = false
        var appearanceDirty = false
        var translationDirty = false

        if let appearance = s.appearance {
            UserDefaults.standard.set(min(2, max(0, appearance)), forKey: "keyboard.appearance")
            appearanceDirty = true
        }
        if let rawColorway = s.colorway, let colorway = LianaColorway(rawValue: rawColorway) {
            LianaPalette.colorway = colorway
            appearanceDirty = true
            layoutDirty = true
        }
        if let rawEffect = s.keyEffect, let effect = KeyEffect(rawValue: rawEffect) {
            KeyEffectSettings.current = effect
        }
        if let h = s.keyHeight { preferences.keyHeight = h; layoutDirty = true }
        if let w = s.width { preferences.width = w; layoutDirty = true }
        if let a = s.alignment { preferences.alignment = a; layoutDirty = true }
        if let f = s.candidateFont { preferences.candidateFont = f; layoutDirty = true }
        if let b = s.bottomPadding { preferences.bottomPadding = b; layoutDirty = true }
        if let e = s.entryPosition { preferences.entryPosition = e; layoutDirty = true }
        if let rawNine = s.nineKeyLayout, let nine = NineKeyLayout(rawValue: rawNine) {
            preferences.nineKeyLayout = nine
            layoutDirty = true
        }
        if let hold = s.gestureHold { preferences.gestureHold = hold; layoutDirty = true }
        if let inline = s.inlineMarkedText {
            preferences.inlineMarkedText = inline
            if !inline { clearMarkedTextIfNeeded() }
            layoutDirty = true
        }
        if let haptics = s.haptics {
            hapticsEnabled = haptics
            UserDefaults.standard.set(haptics, forKey: "keyboard.haptics")
        }
        if let rows = s.symbolRows {
            preferences.symbolRows = KeyboardSymbols.sanitize(rows)
            layoutDirty = true
        }
        if let rawEntries = s.toolbarEntries {
            preferences.toolbarEntries = ToolbarEntryID.sanitize(rawEntries.compactMap(ToolbarEntryID.init(rawValue:)))
            dockDirty = true
        }
        var dictDirty = false
        if let pred = s.predictionsEnabled {
            preferences.predictionsEnabled = pred
            _ = engine.submit(.predictionsEnabled(pred), document: nil)
            if !pred { predictions = [] }
        }
        if let packs = s.enabledDictPacks {
            preferences.enabledDictPacks = packs
            if MobileDictManager.syncOfficialPacks(packs, bundle: Bundle(for: KeyboardViewController.self)) {
                dictDirty = true
            }
        }
        if let rev = s.dictRevision, rev > lastDictRevision {
            lastDictRevision = rev
            UserDefaults.standard.set(rev, forKey: "keyboard.dictRevision")
            if !MobileDictManager.hasSharedContainer, hasFullAccess,
               UIPasteboard.general.contains(pasteboardTypes: [MobileDictManager.customDictPasteboardType]),
               let dictData = UIPasteboard.general.data(forPasteboardType: MobileDictManager.customDictPasteboardType) {
                _ = MobileDictManager.installTransferredCustomDicts(from: dictData)
            }
            dictDirty = true
        }
        if let bilingual = s.bilingualOn {
            BilingualSettings.isOn = bilingual
            translationDirty = true
        }
        if let target = s.translationTarget, !target.isEmpty {
            translationConfig.target = target
            TranslationConfigStore.save(translationConfig)
            translationDirty = true
        }
        if let enabled = s.cloudEnabled {
            translationConfig.enabled = enabled
            TranslationConfigStore.save(translationConfig)
            translationDirty = true
        }
        if let baseURL = s.cloudBaseURL, !baseURL.isEmpty {
            translationConfig.baseURL = baseURL
            TranslationConfigStore.save(translationConfig)
            translationDirty = true
        }
        if let model = s.cloudModel, !model.isEmpty {
            translationConfig.model = model
            TranslationConfigStore.save(translationConfig)
            translationDirty = true
        }
        if let key = s.cloudAPIKey, !key.isEmpty {
            translationKey = key
            TranslationConfigStore.saveAPIKey(key)
            translationDirty = true
        }

        preferences.normalize()
        preferences.save()
        if appearanceDirty { applyAppearance(animated: false) }
        if dockDirty { rebuildEntryDock() }
        if layoutDirty {
            layoutSignature = ""
            applyPreferences(persist: false)
        }
        if translationDirty { refreshTranslation() }
        if dictDirty {
            _ = engine.submit(.reloadDictionaries(MobileDictManager.dictsDirectory()), document: nil)
        }
        return result.channel
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        engine.trimMemory()
        translator = nil
        cloud.cancel()
        translationWork?.cancel()
    }

    private func clearPanelReferences() {
        devicePanel?.stop()
        coachResetWork?.cancel()
        coachResetWork = nil
        coachResetArmed = false
        expandedCandidatePanel = nil
        drawerPanel = nil
        customizerPanel = nil
        featurePanel = nil
        clipboardPanel = nil
        adjustmentPanel = nil
        coachPanel = nil
        commandSheet = nil
        devicePanel = nil
        voiceFallbackPanel = nil
        symbolPresetsPanel = nil
    }

    private func dismissOverlayPanels(animated: Bool = false) {
        clearPanelReferences()
        panelHost?.dismiss(animated: animated)
        expandCandidateButton?.setImage(UIImage(systemName: "chevron.down"), for: .normal)
    }

    override func viewWillDisappear(_ animated: Bool) {
        saveWork?.cancel()
        geometrySave?.cancel()
        translationWork?.cancel()
        gestureHintWork?.cancel()
        cloud.cancel()
        InputCoach.shared.flush()
        visibleForInput = false
        dismissOTPChip()
        dismissOverlayPanels()
        closeGesturePanel(); hideGestureHint()
        keyboardArea?.resetTouchTracking()
        clearMarkedTextIfNeeded()
        rawInput = ""; candidateRaw = ""; candidates = []; predictions = []; learnedCandidates = []; composingText = ""
        t9Syllables = []; selectedT9Syllable = nil
        handwritingPanel?.clear(); renderCandidates()
        clipboardSender?.disconnect(); clipboardSender = nil
        syncSender?.disconnect(); syncSender = nil
        _ = engine.submit(.save, document: nil)
        preferences.save()
        stopRepeat()
        _ = engine.submit(.clear, document: nil)
        super.viewWillDisappear(animated)
    }

    deinit {
        repeatTimer?.invalidate()
        otpChipTimer?.invalidate()
        saveWork?.cancel()
        geometrySave?.cancel()
        translationWork?.cancel()
        gestureHintWork?.cancel()
        coachResetWork?.cancel()
        cloud.cancel()
        clipboardSender?.disconnect()
        syncSender?.disconnect()
        devicePanel?.stop()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        let id = textDocumentProxy.documentIdentifier
        if let previous = documentID, previous != id {
            hasMarkedText = false
            lastMarkedText = ""
            fieldOverrideStandard = false
            phonePadSymbols = false
            devicePanel?.stop()
            send(.clear)
        }
        documentID = id
        syncFieldTraits()
        applyAppearance()
        updateReturnKeyAppearance()
    }

    private func resolveFieldMode() -> FieldInputMode {
        if fieldOverrideStandard { return .standard }
        let proxy = textDocumentProxy
        if proxy.isSecureTextEntry == true { return .secure }
        switch proxy.keyboardType {
        case .numberPad, .asciiCapableNumberPad: return .numberPad
        case .decimalPad: return .decimalPad
        case .phonePad, .namePhonePad: return .phonePad
        case .URL, .webSearch: return .url
        case .emailAddress: return .email
        default: return .standard
        }
    }

    private func syncFieldTraits() {
        let next = resolveFieldMode()
        if next != activeFieldMode {
            activeFieldMode = next
            phonePadSymbols = false
            if isPureNumericPad || activeFieldMode == .secure {
                clearMarkedTextIfNeeded()
                if !rawInput.isEmpty { send(.clear) }
                setTranslation("")
            }
            clipboardEntry?.isEnabled = activeFieldMode != .secure
            primaryLanguage = effectiveEnglish ? "en-US" : method.textLanguage
            if isViewLoaded {
                updateGeometry()
                rebuildKeyboardIfNeeded(animated: false)
            }
        } else {
            clipboardEntry?.isEnabled = activeFieldMode != .secure
        }
    }

    private func send(_ action: MobileEngine.Action) {
        let id = textDocumentProxy.documentIdentifier
        if let documentID, documentID != id {
            hasMarkedText = false
            lastMarkedText = ""
            _ = engine.submit(.clear, document: id)
        }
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
            // insertText 在 iOS 上会自动替换并清除当前 markedText
            hasMarkedText = false
            lastMarkedText = ""
            InputCoach.shared.noteChars(update.committed.count)
            if update.sequence >= latestRequest { handwritingPanel?.clear() }
            scheduleSave()
        }
        if update.deletes > 0 {
            clearMarkedTextIfNeeded()
            InputCoach.shared.noteDelete()
        }
        for _ in 0..<update.deletes { textDocumentProxy.deleteBackward() }
        if let undone = update.undoneCommit {
            showGestureHint("已撤回「\(undone)」")
        }
        guard update.sequence >= latestRequest else { return }
        candidates = update.snapshot.candidates
        predictions = update.snapshot.predictions
        learnedCandidates = update.snapshot.learnedWords
        t9Syllables = update.snapshot.t9Syllables
        selectedT9Syllable = update.snapshot.selectedT9Syllable
        rawInput = update.snapshot.raw
        candidateRaw = rawInput
        if rawInput.isEmpty { closeExpandedCandidates(animated: false) }
        if let message = update.snapshot.message { announce(message) }
        composingText = update.snapshot.message ?? update.snapshot.preedit
        let markedPreview: String
        if rawInput.isEmpty || method == .handwriting {
            markedPreview = ""
        } else if method == .t9 {
            markedPreview = composingText.components(separatedBy: " · ").first ?? composingText
        } else {
            markedPreview = composingText
        }
        syncMarkedText(markedPreview)
        renderCandidates()
        if expandedCandidatePanel != nil { refreshExpandedCandidates() }
    }

    private func syncMarkedText(_ text: String) {
        guard preferences.inlineMarkedText, activeFieldMode != .secure, !isPureNumericPad else {
            clearMarkedTextIfNeeded()
            return
        }
        if text.isEmpty {
            clearMarkedTextIfNeeded()
            return
        }
        guard text != lastMarkedText || !hasMarkedText else { return }
        textDocumentProxy.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0))
        hasMarkedText = true
        lastMarkedText = text
    }

    private func clearMarkedTextIfNeeded() {
        guard hasMarkedText else { return }
        textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        textDocumentProxy.unmarkText()
        hasMarkedText = false
        lastMarkedText = ""
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in _ = self?.engine.submit(.save, document: nil) }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    // MARK: - UI 骨架（四层清晰架构：Layer 1 单态互斥顶栏 + Layer 2 键区 / 独占面板宿主 / 非侵入浮层）

    private func makeBrandDrawerButton(id: String) -> LianaPressButton {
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
        let brandIcon = UIImageView(image: UIImage(systemName: "leaf.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))?.withRenderingMode(.alwaysTemplate))
        brandIcon.tag = 0xB8A2
        brandIcon.tintColor = LianaPalette.primary
        brandIcon.contentMode = .scaleAspectFit
        brandIcon.isUserInteractionEnabled = false
        brandIcon.translatesAutoresizingMaskIntoConstraints = false
        brandPill.addSubview(brandIcon)
        let brandPref = brandPill.heightAnchor.constraint(equalToConstant: 30)
        brandPref.priority = .init(900)
        NSLayoutConstraint.activate([
            brandPill.centerXAnchor.constraint(equalTo: brand.centerXAnchor),
            brandPill.centerYAnchor.constraint(equalTo: brand.centerYAnchor),
            brandPref,
            brandPill.heightAnchor.constraint(lessThanOrEqualTo: brand.heightAnchor, constant: -8),
            brandPill.widthAnchor.constraint(equalToConstant: 34),
            brandIcon.centerXAnchor.constraint(equalTo: brandPill.centerXAnchor),
            brandIcon.centerYAnchor.constraint(equalTo: brandPill.centerYAnchor),
            brandIcon.widthAnchor.constraint(equalToConstant: 17),
            brandIcon.heightAnchor.constraint(equalToConstant: 17),
        ])
        brand.addAction(UIAction { [weak self] _ in self?.toggleDrawer() }, for: .touchUpInside)
        brand.translatesAutoresizingMaskIntoConstraints = false
        return brand
    }

    private func buildUI() {
        // 透明底色：直接承接 iOS 原生圆角键盘容器材质，消除顶部黑色圆角帽割裂感。
        view.backgroundColor = .clear
        // 开启多点触控：由 KeyboardSurfaceView 统一管理双指 Rollover 滚键，消除双手交替打字吞键。
        view.isMultipleTouchEnabled = true
        view.tintColor = LianaPalette.ink

        let root = UIStackView()
        chromeRoot = root
        root.axis = .vertical
        root.backgroundColor = .clear
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            root.topAnchor.constraint(equalTo: view.topAnchor),
        ])
        rootBottom = root.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.bottomInset - CGFloat(preferences.bottomPadding))
        rootBottom.priority = .init(998)
        rootBottom.isActive = true

        // ── Layer 1：单态互斥顶栏（竖屏 44pt / 横屏游戏紧凑 34pt / 纯数字盘 0pt）──
        // 内部只挂载互斥的子层：idleBar / candidateRow / otpChip，严格由 KeyboardHeaderState 切换，
        // 绝不把多组视图硬叠在同一坐标上，避免彼此遮挡或截获触摸。
        let header = UIView()
        chromeHeader = header
        header.backgroundColor = .clear
        header.clipsToBounds = true
        headerHeightConstraint = header.heightAnchor.constraint(equalToConstant: effectiveBarHeight)
        headerHeightConstraint.priority = .init(999)
        headerHeightConstraint.isActive = true

        // 1A) 空闲工具栏容器（仅 .idle 显示）
        let idle = UIView()
        idleBar = idle
        idle.backgroundColor = .clear
        idle.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(idle)
        NSLayoutConstraint.activate([
            idle.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            idle.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            idle.topAnchor.constraint(equalTo: header.topAnchor),
            idle.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])

        let brand = makeBrandDrawerButton(id: "drawer.open")
        idle.addSubview(brand)
        brandDrawerButton = brand
        brandLeadingConstraint = brand.leadingAnchor.constraint(equalTo: idle.leadingAnchor, constant: 6)
        brandHeightConstraint = brand.heightAnchor.constraint(equalTo: idle.heightAnchor)
        NSLayoutConstraint.activate([
            brandLeadingConstraint,
            brand.widthAnchor.constraint(equalToConstant: 42),
            brandHeightConstraint,
            brand.centerYAnchor.constraint(equalTo: idle.centerYAnchor),
        ])

        entryDock = UIStackView()
        entryDock.axis = .horizontal
        entryDock.distribution = .fillEqually
        entryDock.translatesAutoresizingMaskIntoConstraints = false
        idle.addSubview(entryDock)
        entryLeading = entryDock.leadingAnchor.constraint(equalTo: idle.leadingAnchor)
        dockWidthConstraint = entryDock.widthAnchor.constraint(equalToConstant: CGFloat(preferences.toolbarEntries.count) * Self.dockEntryWidth)
        dockHeightConstraint = entryDock.heightAnchor.constraint(equalTo: idle.heightAnchor)
        NSLayoutConstraint.activate([
            entryLeading,
            dockWidthConstraint,
            dockHeightConstraint,
            entryDock.centerYAnchor.constraint(equalTo: idle.centerYAnchor),
        ])
        rebuildEntryDock()

        dismissKeyboardButton = ToolbarEntryButton(symbol: "keyboard.chevron.compact.down", title: "收起键盘", id: "keyboard.dismiss.bar")
        dismissKeyboardButton.translatesAutoresizingMaskIntoConstraints = false
        dismissKeyboardButton.addAction(UIAction { [weak self] _ in self?.dismissKeyboard() }, for: .touchUpInside)
        idle.addSubview(dismissKeyboardButton)
        dismissTrailingConstraint = dismissKeyboardButton.trailingAnchor.constraint(equalTo: idle.trailingAnchor, constant: -6)
        NSLayoutConstraint.activate([
            dismissTrailingConstraint,
            dismissKeyboardButton.widthAnchor.constraint(equalToConstant: 40),
            dismissKeyboardButton.heightAnchor.constraint(equalTo: idle.heightAnchor),
            dismissKeyboardButton.centerYAnchor.constraint(equalTo: idle.centerYAnchor),
        ])

        // 1B) 输入候选 / 链式联想栏（仅 .candidates / .predictions 显示）
        // 使用横向 UIStackView 管理全部槽位：隐藏元素自动 0 宽折叠，候选滚动条始终获得 100% 剩余净宽。
        let stripRow = UIStackView()
        candidateRow = stripRow
        stripRow.axis = .horizontal
        stripRow.alignment = .fill
        stripRow.spacing = 4
        stripRow.backgroundColor = .clear
        stripRow.isHidden = true
        stripRow.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(stripRow)
        candidateRowLeading = stripRow.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 6)
        candidateRowTrailing = stripRow.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -4)
        NSLayoutConstraint.activate([
            candidateRowLeading,
            candidateRowTrailing,
            stripRow.topAnchor.constraint(equalTo: header.topAnchor),
            stripRow.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])

        let predictionBrand = makeBrandDrawerButton(id: "drawer.open.predictions")
        predictionBrand.isHidden = true
        predictionBrand.widthAnchor.constraint(equalToConstant: 42).isActive = true
        candidateBrandButton = predictionBrand
        stripRow.addArrangedSubview(predictionBrand)

        composingLabel = UILabel()
        composingLabel.font = .systemFont(ofSize: 12, weight: .medium)
        composingLabel.textColor = LianaTheme.secondary
        composingLabel.lineBreakMode = .byTruncatingMiddle
        composingLabel.clipsToBounds = true
        composingLabel.isHidden = true
        composingLabel.accessibilityIdentifier = "composition"
        composingLabel.translatesAutoresizingMaskIntoConstraints = false
        compositionWidth = composingLabel.widthAnchor.constraint(equalToConstant: 0)
        compositionWidth.isActive = true
        stripRow.addArrangedSubview(composingLabel)

        let scroll = UIScrollView()
        candidateScroll = scroll
        scroll.backgroundColor = .clear
        scroll.clipsToBounds = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        candidateStrip = UIStackView()
        candidateStrip.translatesAutoresizingMaskIntoConstraints = false
        candidateStrip.axis = .horizontal
        candidateStrip.alignment = .fill
        candidateStrip.spacing = 8
        candidateStrip.layoutMargins = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 6)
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
        stripRow.addArrangedSubview(scroll)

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
        translationChip.translatesAutoresizingMaskIntoConstraints = false
        translationChipWidth = translationChip.widthAnchor.constraint(equalToConstant: 0)
        translationChipWidth.isActive = true
        stripRow.addArrangedSubview(translationChip)

        expandCandidateButton = toolbarButton("chevron.down", label: "展开更多候选词", id: "candidates.expand")
        expandCandidateButton.translatesAutoresizingMaskIntoConstraints = false
        expandCandidateButton.isHidden = true
        expandCandidateButton.widthAnchor.constraint(equalToConstant: 34).isActive = true
        expandCandidateButton.addAction(UIAction { [weak self] _ in
            self?.toggleExpandedCandidates()
        }, for: .touchUpInside)
        stripRow.addArrangedSubview(expandCandidateButton)

        clearButton = toolbarButton("xmark", label: "取消当前输入", id: "composition.clear")
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.widthAnchor.constraint(equalToConstant: 34).isActive = true
        clearButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if !self.rawInput.isEmpty {
                self.closeExpandedCandidates(animated: false)
                self.handwritingPanel?.clear()
                self.send(.clear)
            } else if !self.predictions.isEmpty {
                self.predictions = []
                self.send(.clearPredictions)
                self.renderCandidates()
            }
        }, for: .touchUpInside)
        stripRow.addArrangedSubview(clearButton)

        tradButton = UIButton(type: .system)
        tradButton.setTitle("简", for: .normal)
        tradButton.accessibilityLabel = "切换简繁体"
        tradButton.addAction(UIAction { [weak self] _ in self?.onTraditionalToggle() }, for: .touchUpInside)

        root.addArrangedSubview(header)
        root.setCustomSpacing(effectiveBarSpacing, after: header)
        heightConstraint = view.heightAnchor.constraint(equalToConstant: effectiveBarHeight + effectiveBarSpacing + keyboardAreaHeight + effectiveBottomInset + CGFloat(preferences.bottomPadding))
        heightConstraint?.priority = .init(999)
        heightConstraint?.isActive = true

        // ── Layer 2：键盘体容器（物理裁切，内部按 z 序分层：2A 键区 < 2B 独占面板宿主 < 2C 轻量浮层）──
        let body = UIView()
        bodyHost = body
        body.backgroundColor = .clear
        body.clipsToBounds = true
        body.translatesAutoresizingMaskIntoConstraints = false
        areaHeight = body.heightAnchor.constraint(equalToConstant: keyboardAreaHeight)
        areaHeight.priority = .init(999)
        areaHeight.isActive = true

        // 2A) 主键区：统一触控表面（双指 Rollover + 零死区热区 + 0ms 按下反馈）
        // calloutHost 严格绑定在 bodyHost 内，物理保证放大气泡绝不会越界遮挡 Layer 1 候选词！
        let area = KeyboardSurfaceView()
        area.backgroundColor = .clear
        area.translatesAutoresizingMaskIntoConstraints = false
        area.accessibilityIdentifier = "keyboard.keys"
        area.clipsToBounds = true
        area.calloutHost = body
        area.hasActiveOverlay = { [weak self] point in
            guard let self else { return false }
            if self.panelHost?.hasActivePanel == true { return true }
            let overlays: [UIView?] = [self.gesturePanel, self.handwritingPanel]
            for overlay in overlays {
                if let overlay, !overlay.isHidden, overlay.superview != nil {
                    let local = self.keyboardArea.convert(point, to: overlay)
                    if overlay.bounds.contains(local) { return true }
                }
            }
            return false
        }
        area.onKeyTouchDown = { [weak self] _ in
            if self?.hapticsEnabled == true { self?.hapticLight.impactOccurred(intensity: 0.35) }
        }
        area.onBackspaceRepeat = { [weak self] in
            self?.onBackspace()
        }
        keyboardArea = area
        body.addSubview(area)

        // 2B) 独占覆盖面板容器：统一托管抽屉、展开候选、设置、工具、剪贴板、蓝牙、语音引导等所有面板
        let host = KeyboardPanelHost()
        host.translatesAutoresizingMaskIntoConstraints = false
        host.onSwipeDismiss = { [weak self] in self?.closeActivePanel() }
        panelHost = host
        body.addSubview(host)

        NSLayoutConstraint.activate([
            area.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            area.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            area.topAnchor.constraint(equalTo: body.topAnchor),
            area.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            host.topAnchor.constraint(equalTo: body.topAnchor),
            host.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])

        let glide = GlidePan(target: self, action: #selector(onGlide(_:)))
        glide.allow = { [weak self] point in
            guard let self, !self.isPureNumericPad, self.activeFieldMode != .secure,
                  self.page == .letters, (self.effectiveEnglish || self.method == .pinyin),
                  self.panelHost?.hasActivePanel != true,
                  let key = self.keyboardArea.keyButton(at: point),
                  let title = key.title(for: .normal),
                  title.count == 1, let first = title.first else { return false }
            return first.isASCII && first.isLetter
        }
        area.addGestureRecognizer(glide)
        root.addArrangedSubview(body)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateGeometry()
        rebuildKeyboardIfNeeded(animated: !layoutSignature.isEmpty)
        checkPendingOTP()
    }

    /// 检查快捷指令写入的待用验证码：作为 Layer 1 顶栏的互斥态（`.otp`）展示，
    /// 一旦用户开始输入进入 `.candidates` 自动让位，绝不会悬浮遮挡候选词。
    func checkPendingOTP() {
        guard let pending = VerificationCodeStore.pending() else { return }
        guard otpChip == nil, let header = chromeHeader else { return }
        let chip = UIView()
        chip.backgroundColor = LianaPalette.card
        chip.layer.cornerRadius = 10
        chip.layer.cornerCurve = .continuous
        chip.translatesAutoresizingMaskIntoConstraints = false

        let codeLabel = LianaUI.label(pending.code, size: 17, weight: .semibold)
        codeLabel.textColor = LianaPalette.ink
        codeLabel.accessibilityIdentifier = "otp.code"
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
            row.topAnchor.constraint(equalTo: chip.topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -4),
        ])
        header.addSubview(chip)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 8),
            chip.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            chip.topAnchor.constraint(equalTo: header.topAnchor, constant: 2),
            chip.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -2),
        ])
        otpChip = chip
        updateGeometry()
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
        updateGeometry()
    }

    private func hideOTPChip() {
        VerificationCodeStore.clear()
        dismissOTPChip()
    }

    /// 计算考虑横屏安全区（灵动岛/刘海）与最大宽封顶后的水平落位。
    private func horizontalBounds(maxWidth: CGFloat? = nil, minInset: CGFloat = 4) -> (leading: CGFloat, trailing: CGFloat, width: CGFloat) {
        let total = view.bounds.width
        let safeL = max(minInset, view.safeAreaInsets.left)
        let safeR = max(minInset, view.safeAreaInsets.right)
        let safeSpan = max(200, total - safeL - safeR)
        let contentW = maxWidth.map { min(safeSpan, $0) } ?? safeSpan
        let slack = max(0, safeSpan - contentW)
        let leading = safeL + slack * CGFloat(preferences.alignment)
        let trailing = max(safeR, total - leading - contentW)
        return (leading, trailing, contentW)
    }

    /// L1 连续性：只有几何签名变化才重建，且重建只换视图、不动输入状态。
    private func rebuildKeyboardIfNeeded(animated: Bool) {
        guard !isAssembling else { return }
        let width = view.bounds.width
        guard width > 0 else { return }

        let compact = isLandscapeCompact
        let safeL = max(4, view.safeAreaInsets.left)
        let safeR = max(4, view.safeAreaInsets.right)
        let safeSpan = max(280, width - safeL - safeR)
        let effectiveWidth: CGFloat
        if compact {
            effectiveWidth = min(safeSpan, Self.landscapeQwertyMaxWidth)
        } else if width >= 600 {
            effectiveWidth = width
        } else {
            effectiveWidth = preferences.contentWidth(in: width)
        }
        let layout = FoldLayout.derive(
            width: effectiveWidth,
            regularWidth: traitCollection.horizontalSizeClass == .regular && !compact,
            rememberedSoloPitch: FoldLayoutMemory.rememberedSoloPitch,
            keyHeight: effectiveKeyHeight
        )
        let signature = layout.signature + "-\(width)-\(Int(safeL))-\(Int(safeR))-\(compact)-\(preferences.alignment)-\(page)-\(currentMode())-\(activeFieldMode.rawValue)-\(phonePadSymbols)-\(preferences.nineKeyLayout.rawValue)-\(needsInputModeSwitchKey)"
        guard signature != layoutSignature else { return }

        layoutSignature = signature
        if layout.mode == .solo && !compact {
            FoldLayoutMemory.rememberSolo(pitch: layout.pitch, width: width)
        }

        isAssembling = true
        let apply: () -> Void = { [weak self] in
            guard let self else { return }
            if self.isPureNumericPad {
                self.assembleNumberPad()
            } else if self.method == .handwriting && !self.effectiveEnglish && self.page == .letters {
                self.assembleHandwriting()
            } else if self.method == .t9 && !self.effectiveEnglish && self.page == .letters {
                self.assembleNineKey(layout)
            } else { switch layout.mode {
            case .solo: self.assembleSolo(layout)
            case .split: self.assembleSplit(layout)
            } }
            self.keyboardArea.layoutIfNeeded()
            self.keyboardArea.invalidateKeyRectCache()
        }
        apply()
        isAssembling = false

        // 重建后：中/简/EN 标题、大小写状态、候选、动作键名都必须原地恢复（L2）
        updateShiftAppearanceInPlace()
        syncModeLabels()
        updateReturnKeyAppearance()
        renderCandidates()
    }

    // MARK: - 布局 A：单块（外屏 / 手机 / 横屏紧凑）

    private func assembleSolo(_ layout: FoldLayout) {
        resetKeyboardArea()

        let avail = layout.clusterWidth
        let p = layout.pitch
        let rows = self.rows

        let column = UIStackView()
        column.axis = .vertical
        column.spacing = effectiveRowSpacing
        column.alignment = .center
        column.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(column)
        let safeL = max(layout.margin, view.safeAreaInsets.left)
        let safeR = max(layout.margin, view.safeAreaInsets.right)
        let slack = max(0, view.bounds.width - safeL - safeR - avail)
        let centerX = safeL + slack * CGFloat(preferences.alignment) + avail / 2
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: keyboardArea.leadingAnchor, constant: centerX),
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

        // 功能行（外屏通栏，拇指公共区；URL/Email 自动切出专属快捷标点）
        column.addArrangedSubview(soloFunctionRow(layout, avail: avail))
    }

    private func soloFunctionRow(_ layout: FoldLayout, avail: CGFloat) -> UIStackView {
        let showGlobe = needsInputModeSwitchKey
        let g = layout.gap
        let returnWidth = min(76, max(58, avail * 0.19))
        if activeFieldMode == .url || activeFieldMode == .email {
            let numWidth: CGFloat = 44
            let globeWidth: CGFloat = showGlobe ? 38 : 0
            let symWidth: CGFloat = 38
            let gapCount: CGFloat = showGlobe ? 5 : 4
            let used = numWidth + globeWidth + symWidth * 2 + returnWidth + gapCount * g
            let spaceWidth = max(72, avail - used)
            var items: [(String, CGFloat, () -> Void)] = [
                (page == .letters ? "123" : "ABC", numWidth, { [weak self] in self?.togglePage() }),
            ]
            if showGlobe { items.append(("🌐", globeWidth, {})) }
            let primarySym = activeFieldMode == .email ? "@" : "/"
            let secondarySym = "."
            items.append((primarySym, symWidth, { [weak self] in self?.insertText(primarySym) }))
            items.append(("空格", spaceWidth, { [weak self] in self?.onSpace() }))
            items.append((secondarySym, symWidth, { [weak self] in self?.insertText(secondarySym) }))
            items.append(("⏎", returnWidth, { [weak self] in self?.onEnter() }))
            let row = letterRow(items, height: layout.keyHeight, gap: g)
            modeButton = nil
            if let dotBtn = row.arrangedSubviews[items.count - 2] as? UIButton {
                dotBtn.menu = UIMenu(children: [".com", ".cn", ".net", ".org", ".io"].map { tld in
                    UIAction(title: tld) { [weak self] _ in self?.insertText(tld) }
                })
                dotBtn.showsMenuAsPrimaryAction = false
            }
            return row
        }
        let numWidth: CGFloat = 44
        let globeWidth: CGFloat = showGlobe ? 38 : 0
        let modeWidth: CGFloat = 42
        let punctWidth: CGFloat = 40
        let gapCount: CGFloat = showGlobe ? 5 : 4
        let used = numWidth + globeWidth + modeWidth + punctWidth + returnWidth + gapCount * g
        let spaceWidth = max(84, avail - used)
        var items: [(String, CGFloat, () -> Void)] = [
            (page == .letters ? "123" : "ABC", numWidth, { [weak self] in self?.togglePage() }),
        ]
        if showGlobe { items.append(("🌐", globeWidth, {})) }
        let modeIndex = items.count
        items.append(("中", modeWidth, { [weak self] in self?.onModeToggle() }))
        items.append(("空格", spaceWidth, { [weak self] in self?.onSpace() }))
        items.append((!effectiveEnglish && method == .mspy ? ";" : (!effectiveEnglish ? "，" : ","), punctWidth, { [weak self] in self?.onPunctuation() }))
        items.append(("⏎", returnWidth, { [weak self] in self?.onEnter() }))
        let row = letterRow(items, height: layout.keyHeight, gap: g)
        modeButton = row.arrangedSubviews[modeIndex] as? UIButton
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
        keyboardArea?.resetTouchTracking()
        gesturePanel?.removeFromSuperview(); gesturePanel = nil
        gestureHint?.removeFromSuperview(); gestureHint = nil
        // 所有覆盖面板均托管在独立的 Layer 2B `panelHost` 内，键区 `keyboardArea` 只存按键子树，
        // 重建键盘时可以干干净净整树清掉，彻底避免旧面板误删或 z-order 错位。
        keyboardArea.subviews.forEach { $0.removeFromSuperview() }
        handwritingPanel = nil
        backspaceButtons.removeAll()
        returnButtons.removeAll()
        letterKeyButtons.removeAll()
        shiftKeyButtons.removeAll()
        t9PunctuationRail = nil
        t9SyllableScroll = nil
        t9SyllableStack = nil
        t9ResetButton = nil
        renderedT9Syllables = []
        renderedSelectedT9Syllable = nil
        wbComposing = nil
        wbGrid = nil
        wbCursor = nil
        wbButtons = []; wbHint = nil
    }

    // MARK: - 视图工厂

    private func syncToolbarState() {
        let drawerActive = drawerPanel != nil || customizerPanel != nil
        for brand in [brandDrawerButton, candidateBrandButton].compactMap({ $0 }) {
            if let icon = brand.viewWithTag(0xB8A2) as? UIImageView {
                let symbol = drawerActive ? "chevron.up" : "leaf.fill"
                icon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))?.withRenderingMode(.alwaysTemplate)
                brand.accessibilityValue = drawerActive ? "已展开" : nil
            }
        }
        let featureOpen = featurePanel != nil
        let states: [(button: UIButton?, active: Bool)] = [
            (deviceEntry, devicePanel != nil || voiceFallbackPanel != nil),
            (clipboardEntry, clipboardPanel != nil),
            (filesEntry, featureOpen && activePanelEntryID == "file.open"),
            (facesEntry, featureOpen && activePanelEntryID == "faces.open"),
            (toolEntry, (featureOpen && (activePanelEntryID == nil || activePanelEntryID == "tools.open")) || commandSheet != nil || coachPanel != nil),
            (layoutEntry, adjustmentPanel != nil || symbolPresetsPanel != nil),
            (toolbarButtonsByEntry[.translate], BilingualSettings.isOn),
            (toolbarButtonsByEntry[.traditional], traditional),
        ]
        for (button, active) in states {
            guard let button, button.isSelected != active else { continue }
            button.isSelected = active; button.accessibilityValue = active ? "已打开" : nil
            if active { button.accessibilityTraits.insert(.selected) } else { button.accessibilityTraits.remove(.selected) }
            if button === toolEntry { button.setImage(UIImage(systemName: active ? "keyboard" : "square.grid.2x2"), for: .normal) }
        }
        if panelHost?.hasActivePanel != true {
            activePanelEntryID = nil
        }
    }

    /// 按 `preferences.toolbarEntries` 动态重建 L1 顶栏快捷图标（0–6 个）。
    private func rebuildEntryDock() {
        guard entryDock != nil else { return }
        for view in entryDock.arrangedSubviews {
            entryDock.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        toolbarButtonsByEntry.removeAll()
        deviceEntry = nil; clipboardEntry = nil; filesEntry = nil
        facesEntry = nil; toolEntry = nil; layoutEntry = nil

        let items = ToolbarEntryID.sanitize(preferences.toolbarEntries)
        for item in items {
            let button = railEntry(item.symbol, title: item.title, label: item.title, id: item.accessibilityID)
            button.addAction(UIAction { [weak self] _ in self?.handleToolbarEntry(item) }, for: .touchUpInside)
            switch item {
            case .voice:
                deviceEntry = button
                button.accessibilityHint = "点按去主 App 录音；长按粘贴上次录音文字"
                button.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(onVoiceHold(_:))))
            case .clipboard:
                clipboardEntry = button
                button.isEnabled = activeFieldMode != .secure
            case .fileTransfer:
                filesEntry = button
            case .emoji:
                facesEntry = button
            case .commands:
                toolEntry = button
                let legacyPress = UILongPressGestureRecognizer(target: self, action: #selector(openLegacyToolsLongPress(_:)))
                legacyPress.minimumPressDuration = 0.4
                button.addGestureRecognizer(legacyPress)
            case .settings:
                layoutEntry = button
            default:
                break
            }
            toolbarButtonsByEntry[item] = button
            entryDock.addArrangedSubview(button)
        }
        dockWidthConstraint?.constant = CGFloat(items.count) * Self.dockEntryWidth
        syncToolbarState()
    }

    private func handleToolbarEntry(_ item: ToolbarEntryID) {
        switch item {
        case .emoji:
            activePanelEntryID = "faces.open"
            openTools(section: 1)
        case .clipboard:
            toggleClipboard()
        case .voice:
            openHostVoice()
        case .phrases:
            activePanelEntryID = "phrases.open"
            openTools(section: 0)
        case .translate:
            BilingualSettings.isOn.toggle()
            refreshTranslation()
            syncToolbarState()
            showGestureHint(BilingualSettings.isOn ? "双语翻译已开" : "双语翻译已关")
        case .fileTransfer:
            activePanelEntryID = "file.open"
            receiveFromDock()
        case .handwriting:
            chooseMethod(.handwriting)
        case .layoutSwitch:
            toggleDrawer(openMethodPicker: true)
        case .traditional:
            onTraditionalToggle()
            syncToolbarState()
            showGestureHint(traditional ? "已切为繁体" : "已切为简体")
        case .oneHanded:
            cycleOneHandedMode()
        case .commands:
            toggleCommands()
        case .settings:
            toggleAdjustments()
        }
    }

    private func oneHandedTitle() -> String {
        if preferences.width >= 0.99 { return "单手模式" }
        return preferences.alignment < 0.5 ? "左手单手" : "右手单手"
    }

    private func cycleOneHandedMode() {
        if preferences.width >= 0.99 {
            preferences.width = 0.86
            preferences.alignment = 1.0
            showGestureHint("已切为右手单手")
        } else if preferences.alignment >= 0.5 {
            preferences.width = 0.86
            preferences.alignment = 0.0
            showGestureHint("已切为左手单手")
        } else {
            preferences.width = 1.0
            preferences.alignment = 0.5
            showGestureHint("已恢复全宽标准")
        }
        applyPreferences()
    }

    /// 展开或收起 L2 键盘抽屉（4×2 分页瓷砖 + 键盘选择 + 定制工具栏）。
    private func toggleDrawer(openMethodPicker: Bool = false) {
        closeGesturePanel()
        if drawerPanel != nil, !openMethodPicker {
            dismissOverlayPanels(animated: true)
            syncToolbarState()
            return
        }
        dismissOverlayPanels()
        let state = KeyboardDrawerPanel.State(
            methodTitle: method.title,
            bilingualOn: BilingualSettings.isOn,
            traditional: traditional,
            oneHandedTitle: oneHandedTitle(),
            currentMethod: method,
            english: english
        )
        let panel = KeyboardDrawerPanel(state: state)
        drawerPanel = panel
        panel.onClose = { [weak self] in self?.closeActivePanel() }
        panel.onSelectMethod = { [weak self] chosen in
            self?.closeActivePanel()
            self?.chooseMethod(chosen)
        }
        panel.onSelectEnglish = { [weak self] in
            self?.closeActivePanel()
            self?.chooseEnglish()
        }
        panel.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .voice:
                self.closeActivePanel()
                self.openHostVoice()
            case .emoji:
                self.activePanelEntryID = "faces.open"
                self.openTools(section: 1)
            case .methodPicker:
                break
            case .customizeToolbar:
                self.openToolbarCustomizer()
            case .clipboard:
                self.toggleClipboard()
            case .phrases:
                self.activePanelEntryID = "phrases.open"
                self.openTools(section: 0)
            case .handwriting:
                self.closeActivePanel()
                self.chooseMethod(.handwriting)
            case .translate:
                BilingualSettings.isOn.toggle()
                self.refreshTranslation()
                self.toggleDrawer()
                self.toggleDrawer()
                self.showGestureHint(BilingualSettings.isOn ? "双语翻译已开" : "双语翻译已关")
            case .traditional:
                self.onTraditionalToggle()
                self.toggleDrawer()
                self.toggleDrawer()
            case .oneHanded:
                self.cycleOneHandedMode()
                self.toggleDrawer()
                self.toggleDrawer()
            case .commands:
                self.toggleCommands()
            case .coach:
                self.showCoachPanel()
            case .adjustments:
                self.toggleAdjustments()
            case .transfer:
                self.activePanelEntryID = "file.open"
                self.receiveFromDock()
            case .hostSettings:
                self.openHostSettings()
            case .dismissKeyboard:
                self.closeActivePanel()
                self.dismissKeyboard()
            }
        }
        installPanel(panel, kind: .drawer)
        if openMethodPicker { panel.showInlineMethodPicker() }
    }

    /// 打开前端「定制工具栏」面板：增删与拖拽改序实时同步到 L1 顶栏并落盘。
    private func openToolbarCustomizer() {
        dismissOverlayPanels()
        let panel = ToolbarCustomizerPanel(pinned: preferences.toolbarEntries)
        customizerPanel = panel
        panel.onChange = { [weak self] updated in
            guard let self else { return }
            self.preferences.toolbarEntries = updated
            self.preferences.save()
            self.rebuildEntryDock()
            self.updateGeometry()
        }
        panel.onBack = { [weak self] in self?.toggleDrawer() }
        panel.onDone = { [weak self] in self?.closeActivePanel() }
        panel.onHint = { [weak self] msg in self?.showGestureHint(msg) }
        installPanel(panel, kind: .customizer)
    }

    /// 优先跳宿主 App 完整设置页；未开完全访问或系统拒绝时平滑退回到键盘内轻设置，绝不闪退。
    private func openHostSettings() {
        KeyboardHostURLOpener.open(urlString: "liana://settings", from: self) { [weak self] opened in
            guard let self, !opened else { return }
            self.toggleAdjustments()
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
        let target: UIUserInterfaceStyle
        switch UserDefaults.standard.integer(forKey: "keyboard.appearance") {
        case 1: target = .light
        case 2: target = .dark
        default:
            switch textDocumentProxy.keyboardAppearance {
            case .dark: target = .dark
            case .light: target = .light
            default: target = .unspecified
            }
        }
        guard overrideUserInterfaceStyle != target else { return }
        let apply = { [self] in
            overrideUserInterfaceStyle = target
        }
        if animated && isViewLoaded && LianaMotion.enabled { UIView.transition(with: view, duration: 0.16, options: [.transitionCrossDissolve, .allowUserInteraction], animations: apply) } else { apply() }
    }

    /// 单层智能顶栏（竖屏 44pt / 横屏游戏紧凑 34pt / 纯数字盘 0pt）+ 饱满 4 行键区：
    /// 高度恒定、输入态不跳动，由 `KeyboardHeaderState` 严格驱动单态互斥展示，
    /// 绝不把空闲栏 / 候选栏 / 验证码条硬叠在同一坐标上。
    private func updateGeometry() {
        let barH = effectiveBarHeight
        let barGap = effectiveBarSpacing
        let bottomPad = isLandscapeCompact ? 0 : CGFloat(preferences.bottomPadding)
        let requested = barH + barGap + keyboardAreaHeight + view.safeAreaInsets.bottom + effectiveBottomInset + bottomPad
        if heightConstraint?.constant != requested { heightConstraint?.constant = requested }
        if let keyboardView = inputView as? KeyboardInputView, keyboardView.requestedHeight != requested { keyboardView.requestedHeight = requested }
        let preferred = CGSize(width: view.bounds.width, height: requested)
        if preferredContentSize != preferred { preferredContentSize = preferred }
        if headerHeightConstraint?.constant != barH { headerHeightConstraint?.constant = barH }
        if chromeHeader?.isHidden != (barH == 0) { chromeHeader?.isHidden = (barH == 0) }
        chromeRoot?.setCustomSpacing(barGap, after: chromeHeader)
        if areaHeight?.constant != keyboardAreaHeight { areaHeight?.constant = keyboardAreaHeight }
        let bottom = -effectiveBottomInset - bottomPad
        if rootBottom?.constant != bottom { rootBottom?.constant = bottom }
        guard entryDock != nil else { return }

        clearSuppressed = false
        let headerState = KeyboardHeaderState.resolve(
            barHeight: barH,
            hasRawInput: !rawInput.isEmpty,
            hasPredictions: !predictions.isEmpty,
            hasPendingOTP: hasPendingOTP,
            isLandscapeCompact: isLandscapeCompact,
            inlineMarkedText: preferences.inlineMarkedText,
            candidateCount: candidates.count,
            hasTranslation: !translationText.isEmpty,
            clearSuppressed: clearSuppressed
        )

        // 严格单态互斥：idleBar / candidateRow / otpChip 同一时刻最多一个可见。
        if idleBar?.isHidden != !headerState.showIdleBar { idleBar?.isHidden = !headerState.showIdleBar }
        if candidateRow?.isHidden != !headerState.showCandidateBar { candidateRow?.isHidden = !headerState.showCandidateBar }
        if otpChip?.isHidden != !headerState.showOTPBanner { otpChip?.isHidden = !headerState.showOTPBanner }

        let safeL = max(6, view.safeAreaInsets.left + 4)
        let safeR = max(6, view.safeAreaInsets.right + 4)

        // Idle bar 几何
        let hideDock = preferences.toolbarEntries.isEmpty || isLandscapeCompact
        if entryDock.isHidden != hideDock { entryDock.isHidden = hideDock }
        if dismissKeyboardButton?.isHidden != isLandscapeCompact {
            dismissKeyboardButton?.isHidden = isLandscapeCompact
        }
        if brandLeadingConstraint?.constant != safeL { brandLeadingConstraint?.constant = safeL }
        if dismissTrailingConstraint?.constant != -safeR { dismissTrailingConstraint?.constant = -safeR }
        let currentDockW = CGFloat(preferences.toolbarEntries.count) * Self.dockEntryWidth
        if dockWidthConstraint?.constant != currentDockW { dockWidthConstraint?.constant = currentDockW }
        let dockMinX = safeL + 46
        let dockMaxRight = safeR + 46
        let freeSpace = max(0, view.bounds.width - currentDockW - dockMinX - dockMaxRight)
        let x = dockMinX + freeSpace * 0.5
        if entryLeading.constant != x { entryLeading.constant = x }

        // Candidate / Prediction bar 几何（UIStackView 自动折叠所有 hidden 槽位，候选条拿满全部剩余净宽）
        if candidateRowLeading?.constant != safeL { candidateRowLeading?.constant = safeL }
        if candidateRowTrailing?.constant != -safeR { candidateRowTrailing?.constant = -safeR }
        if candidateBrandButton?.isHidden != !headerState.showBrandInCandidateBar {
            candidateBrandButton?.isHidden = !headerState.showBrandInCandidateBar
        }
        if composingLabel.isHidden != !headerState.showComposingPill {
            composingLabel.isHidden = !headerState.showComposingPill
        }
        let pillWidth: CGFloat = headerState.showComposingPill ? min(104, max(56, view.bounds.width * 0.26)) : 0
        if compositionWidth.constant != pillWidth { compositionWidth.constant = pillWidth }
        if translationChip?.isHidden != !headerState.showTranslationChip {
            translationChip?.isHidden = !headerState.showTranslationChip
        }
        if expandCandidateButton?.isHidden != !headerState.showExpandButton {
            expandCandidateButton?.isHidden = !headerState.showExpandButton
        }
        if clearButton?.isHidden != !headerState.showClearButton {
            clearButton?.isHidden = !headerState.showClearButton
        }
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

    private func installPanel(_ panel: UIView, kind: KeyboardOverlayKind = .drawer) {
        keyboardArea?.hideCallout()
        panelHost?.present(panel, kind: kind, animated: true)
        syncToolbarState()
    }

    /// 统一的面板关闭路径：下滑手势与各返回键都走这里，不管开着的是哪个面板。
    private func closeActivePanel() {
        if panelHost?.hasActivePanel == true {
            dismissOverlayPanels(animated: true)
            syncToolbarState()
            return
        }
        closeGesturePanel()
        hideGestureHint()
    }

    /// 操作反馈的唯一出口：面板开着就写进面板状态行，没开就用悬浮提示，
    /// 不再出现「点了没反应，提示不知道去哪了」。
    private func announce(_ text: String) {
        if let panel = featurePanel { panel.status(text) } else { showGestureHint(text) }
    }

    /// 语音入口：安全拉起宿主 App 语音识别页；
    /// iOS 键盘扩展严禁在非主线程操作 UIKit，也不应调用 `present(UIAlertController)`（易引发闪退），
    /// 因此未开完全访问或系统拒绝拉起时，直接在键盘内 `panelHost` 展示内联语音引导/粘贴面板。
    private func openHostVoice() {
        closeGesturePanel()
        if voiceFallbackPanel != nil {
            closeActivePanel()
            return
        }
        KeyboardHostURLOpener.open(urlString: "liana://voice", from: self) { [weak self] opened in
            guard let self, !opened else { return }
            self.showVoiceFallbackPanel()
        }
    }

    /// 键盘内联语音面板：替代旧版会闪退的 `UIAlertController`，提供剪贴板一键粘贴 + 蓝牙设备切换 + 开启指引。
    private func showVoiceFallbackPanel() {
        dismissOverlayPanels()
        let panel = UIView()
        panel.backgroundColor = LianaPalette.keyboard
        panel.accessibilityIdentifier = "voice.fallback.panel"

        let title = LianaUI.label("语音输入", size: 15, weight: .semibold)
        let close = toolbarButton("xmark", label: "关闭语音面板", id: "voice.fallback.close")
        close.widthAnchor.constraint(equalToConstant: 44).isActive = true
        close.addAction(UIAction { [weak self] _ in self?.closeActivePanel() }, for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [title, UIView(), close])
        head.alignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(head)

        let body = LianaUI.vertical(spacing: 10)
        body.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(body)

        let reasonText = hasFullAccess
            ? "当前宿主应用暂不允许键盘直接切换出去。你可以切到松萝 App 录音，再回到这里一键粘贴，或连接蓝牙语音设备。"
            : "iOS 不允许键盘扩展自己调用麦克风。请到「设置 → 通用 → 键盘 → 松萝键盘」开启「允许完全访问」即可一键直达松萝语音页。"
        let hint = LianaUI.label(reasonText, size: 13, muted: true)
        body.addArrangedSubview(hint)

        let pasteBtn = LianaUI.button("粘贴刚录好的文字", icon: "doc.on.clipboard", role: .primary, id: "voice.fallback.paste") { [weak self] in
            guard let self else { return }
            guard self.hasFullAccess else {
                self.showGestureHint("请先在系统设置里开启「允许完全访问」以读取剪贴板")
                return
            }
            if let payload = try? KeyboardPayload.read(), payload.kind == "text",
               let text = payload.text, !text.isEmpty {
                self.closeActivePanel()
                self.commitPending()
                self.insertText(text)
                self.showGestureHint("已粘贴语音文字")
                return
            }
            if let text = UIPasteboard.general.string, !text.isEmpty {
                self.closeActivePanel()
                self.commitPending()
                self.insertText(text)
                self.showGestureHint("已粘贴剪贴板文字")
            } else {
                self.showGestureHint("剪贴板是空的，先在松萝 App 里录一句吧")
            }
        }
        let bleBtn = LianaUI.button("连接蓝牙 / BLE 语音设备", icon: "wave.3.right", role: .utility, id: "voice.fallback.ble") { [weak self] in
            self?.toggleDevices()
        }
        let actions = UIStackView(arrangedSubviews: [pasteBtn, bleBtn])
        actions.axis = .horizontal
        actions.spacing = 8
        actions.distribution = .fillEqually
        body.addArrangedSubview(actions)

        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),
            head.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),
            head.topAnchor.constraint(equalTo: panel.topAnchor),
            head.heightAnchor.constraint(equalToConstant: 40),
            body.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),
            body.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -12),
            body.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 4),
            body.bottomAnchor.constraint(lessThanOrEqualTo: panel.bottomAnchor, constant: -12),
        ])

        voiceFallbackPanel = panel
        installPanel(panel, kind: .voiceFallback)
    }

    @objc private func onVoiceHold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        guard hasFullAccess else {
            showGestureHint("开启「允许完全访问」后可长按粘贴语音文字")
            return
        }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showGestureHint("剪贴板是空的：先在松萝 App 录一句再长按粘贴")
            return
        }
        commitPending()
        insertText(text)
        showGestureHint("已粘贴语音文字")
    }

    /// 输入教练：本周做了什么、学会了什么、哪个学错了。
    private func showCoachPanel() {
        dismissOverlayPanels()
        let panel = UIView(); panel.backgroundColor = LianaPalette.background; coachPanel = panel; installPanel(panel, kind: .coach)
        let title = LianaUI.label("输入教练", size: 15, weight: .semibold)
        let done = toolbarButton("xmark", label: "返回键盘", id: "coach.done")
        done.widthAnchor.constraint(equalToConstant: 44).isActive = true
        done.addAction(UIAction { [weak self] _ in
            self?.closeActivePanel()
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

        stack.addArrangedSubview(LianaUI.label("学会的词", size: 15, weight: .semibold))
        let learnedContainer = LianaUI.vertical(spacing: 6)
        learnedContainer.addArrangedSubview(LianaUI.label("正在读取…", size: 12, muted: true))
        stack.addArrangedSubview(learnedContainer)
        engine.learnedWords(preview: true) { [weak self, weak learnedContainer, weak stack] learned in
            guard let self, let learnedContainer, let stack else { return }
            learnedContainer.arrangedSubviews.forEach { $0.removeFromSuperview() }
            if learned.isEmpty {
                learnedContainer.addArrangedSubview(LianaUI.label("还没有学新词。多打几次同一个词，它会自己浮上来。", size: 12, muted: true))
            } else {
                for item in learned {
                    learnedContainer.addArrangedSubview(self.learnedRow(word: item.word, count: item.count, stack: stack))
                }
            }
        }

        let reset = LianaUI.button(coachResetArmed ? "再点一次确认清空" : "清空全部学习记录", icon: "trash", role: coachResetArmed ? .primary : .plain, id: "coach.reset") { [weak self, weak stack] in
            guard let self, let stack else { return }
            if !self.coachResetArmed {
                self.coachResetArmed = true
                self.coachResetWork?.cancel()
                let work = DispatchWorkItem { [weak self, weak stack] in
                    guard let self else { return }
                    self.coachResetArmed = false
                    if let stack { self.renderCoach(into: stack) }
                }
                self.coachResetWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
                self.renderCoach(into: stack)
                self.showGestureHint("再点一次确认清空学习记录（不可撤销）")
                return
            }
            self.coachResetWork?.cancel()
            self.coachResetWork = nil
            self.coachResetArmed = false
            self.send(.resetLearning)
            self.showGestureHint("已清空学习记录")
            self.engine.whenIdle { [weak self, weak stack] in
                guard let self, let stack else { return }
                self.renderCoach(into: stack)
            }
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
        let remove = LianaUI.button("删掉", role: .plain, id: "coach.forget.\(word)") { [weak self, weak stack] in
            guard let self, let stack else { return }
            self.send(.forget(word))
            self.engine.whenIdle { [weak self, weak stack] in
                guard let self, let stack else { return }
                self.renderCoach(into: stack)
            }
        }
        remove.widthAnchor.constraint(equalToConstant: 56).isActive = true
        let row = UIStackView(arrangedSubviews: [name, UIView(), times, remove])
        row.alignment = .center; row.spacing = 8
        return row
    }

    /// 符号页快捷方案面板：在键盘扩展内提供一键切换预设与恢复默认，
    /// 绝不调用带 UITextField 的 `UIAlertController`（键盘扩展内 modal alert 极易引发文本代理死锁与闪退）。
    private func editSymbolRows() {
        dismissOverlayPanels()
        let panel = UIView()
        panel.backgroundColor = LianaPalette.keyboard
        panel.accessibilityIdentifier = "symbols.presets.panel"

        let title = LianaUI.label("符号页方案", size: 15, weight: .semibold)
        let back = toolbarButton("chevron.left", label: "返回布局设置", id: "symbols.back")
        back.widthAnchor.constraint(equalToConstant: 44).isActive = true
        back.addAction(UIAction { [weak self] _ in self?.toggleAdjustments() }, for: .touchUpInside)
        let close = toolbarButton("xmark", label: "完成", id: "symbols.close")
        close.widthAnchor.constraint(equalToConstant: 44).isActive = true
        close.addAction(UIAction { [weak self] _ in self?.closeActivePanel() }, for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [back, title, UIView(), close])
        head.alignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(head)

        let presets: [(name: String, preview: String, rows: [String])] = [
            ("默认中文标点", "[]{}#%^*+= · _\\|~<>€£¥•", KeyboardSymbols.defaultRows),
            ("写作与排版", "《》「」『』【】——… · 、；：“”‘’！？·", ["《》「」『』【】——", "、；：“”‘’！？", "…·～—（）《》"]),
            ("开发与代码", "{}[]()<>`~ · +-*/=_%|&! · :;\"'\\@#$^", ["{}[]()<>`~", "+-*/=_%|&!", ":;\"'\\@#$^"]),
            ("数学与箭头", "±×÷≈≠≤≥∞√∑ · ←→↑↓↔⇒⇐⇔°‰ · ①②③④⑤⑥⑦⑧⑨⑩", ["±×÷≈≠≤≥∞√∑", "←→↑↓↔⇒⇐⇔°‰", "①②③④⑤⑥⑦⑧⑨⑩"]),
        ]

        let scroll = UIScrollView()
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(scroll)

        let stack = LianaUI.vertical(spacing: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        for preset in presets {
            let active = preferences.symbolRows == KeyboardSymbols.sanitize(preset.rows)
            let btn = LianaUI.button(
                active ? "✓ \(preset.name)" : preset.name,
                role: active ? .primary : .utility,
                id: "symbols.preset." + preset.name
            ) { [weak self] in
                guard let self else { return }
                self.preferences.symbolRows = KeyboardSymbols.sanitize(preset.rows)
                self.preferences.save()
                self.rebuildKeyboardIfNeeded(animated: false)
                self.showGestureHint("已切换符号页：\(preset.name)")
                self.editSymbolRows()
            }
            stack.addArrangedSubview(btn)
        }

        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 6),
            head.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),
            head.topAnchor.constraint(equalTo: panel.topAnchor),
            head.heightAnchor.constraint(equalToConstant: 40),
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: head.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -24),
        ])

        symbolPresetsPanel = panel
        installPanel(panel, kind: .symbolPresets)
    }

    private func toggleAdjustments() {
        closeGesturePanel()
        if drawerPanel != nil || customizerPanel != nil || adjustmentPanel != nil {
            dismissOverlayPanels(animated: true)
            syncToolbarState()
            return
        }
        dismissOverlayPanels()
        let panel = UIView(); panel.backgroundColor = LianaTheme.bg; adjustmentPanel = panel; installPanel(panel, kind: .adjustments)
        let title = LianaUI.label("布局与手感", size: 15, weight: .semibold)
        let reset = LianaUI.button("重置", role: .plain, id: "layout.reset") { [weak self] in
            guard let self else { return }
            self.preferences = KeyboardPreferences(); self.hapticsEnabled = true
            UserDefaults.standard.set(true, forKey: "keyboard.haptics")
            UserDefaults.standard.set(0, forKey: "keyboard.appearance")
            self.applyAppearance(animated: true); self.rebuildEntryDock(); self.applyPreferences()
            self.dismissOverlayPanels(animated: false); self.toggleAdjustments()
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
        // 重型配置（30+ 配色、动效、精细滑块、符号表、云端翻译 API）已收敛至宿主 App，
        // 键盘前端仅保留首屏高频轻开关；点击直达 `liana://settings` 改完自动静默同步回键盘。
        stack.addArrangedSubview(LianaUI.button("在松萝 App 中打开完整设置", icon: "arrow.up.forward.app", role: .primary, id: "layout.openHost") { [weak self] in
            self?.openHostSettings()
        })

        let theme = LianaUI.segment(["跟随系统", "雾白", "石墨黑"])
        theme.selectedSegmentIndex = min(2, max(0, UserDefaults.standard.integer(forKey: "keyboard.appearance")))
        theme.accessibilityLabel = "键盘主题"; theme.accessibilityIdentifier = "layout.appearance"
        theme.addAction(UIAction { [weak self, weak theme] _ in
            guard let self, let theme else { return }
            UserDefaults.standard.set(theme.selectedSegmentIndex, forKey: "keyboard.appearance"); self.applyAppearance(animated: true)
        }, for: .valueChanged); stack.addArrangedSubview(theme)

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
        let markedSwitch = UISwitch(); markedSwitch.isOn = preferences.inlineMarkedText; markedSwitch.onTintColor = LianaPalette.primary
        markedSwitch.accessibilityIdentifier = "layout.markedText"; markedSwitch.accessibilityLabel = "输入框内联拼音（游戏等异常输入框可关闭）"
        markedSwitch.addAction(UIAction { [weak self, weak markedSwitch] _ in
            guard let self, let markedSwitch else { return }
            self.preferences.inlineMarkedText = markedSwitch.isOn
            if !markedSwitch.isOn { self.clearMarkedTextIfNeeded() }
            self.applyPreferences()
        }, for: .valueChanged)
        let markedRow = UIStackView(arrangedSubviews: [LianaUI.label("输入框内联拼音", size: 14), markedSwitch]); markedRow.alignment = .center; markedRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true; stack.addArrangedSubview(markedRow)
        let advanced = LianaUI.vertical(spacing: 12); advanced.isHidden = true
        let advancedButton = LianaUI.button("键盘内本地微调（离线兜底）", icon: "slider.horizontal.3", role: .plain, id: "layout.advanced") { [weak advanced] in
            advanced?.isHidden.toggle()
        }; stack.addArrangedSubview(advancedButton); stack.addArrangedSubview(advanced)
        // 重型配色/动效/双语/符号表收进折叠区作离线兜底，主路径走上方宿主 App 完整设置。
        advanced.addArrangedSubview(LianaUI.label("配色", size: 14, weight: .semibold))
        advanced.addArrangedSubview(ColorwayGrid { [weak self] in
            self?.applyAppearance(animated: true)
            self?.rebuildKeyboardIfNeeded(animated: true)
        })
        advanced.addArrangedSubview(LianaUI.label("点击特效", size: 14, weight: .semibold))
        advanced.addArrangedSubview(EffectGrid())
        let bilingualState = BilingualSettings.isOn ? "开" : "关"
        advanced.addArrangedSubview(LianaUI.button("双语模式 · " + bilingualState, icon: "character.bubble", role: .utility, id: "layout.bilingual") { [weak self] in
            guard let self else { return }
            BilingualSettings.isOn.toggle()
            self.refreshTranslation()
            self.toggleAdjustments(); self.toggleAdjustments()
        })
        advanced.addArrangedSubview(LianaUI.button("符号页 · 自定义", icon: "textformat.abc", role: .utility, id: "layout.symbols") { [weak self] in
            self?.editSymbolRows()
        })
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
        if clipboardPanel != nil {
            dismissOverlayPanels(animated: true)
            syncToolbarState()
            return
        }
        dismissOverlayPanels()
        activePanelEntryID = "clip.open"
        let panel = ClipboardPanel(hasFullAccess: { [weak self] in self?.hasFullAccess ?? false })
        clipboardPanel = panel
        installPanel(panel, kind: .clipboard)
        panel.onInsert = { [weak self] text in
            guard let self else { return }
            self.dismissOverlayPanels(animated: true)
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
            guard self.hasFullAccess, config.enabled, config.unusableReason(hasKey: !key.isEmpty) == nil else { return }
            self.cloud.translate(text: source, config: config, apiKey: key, draft: local) { result in
                guard case .success(let text) = result else { return }
                panel?.setTranslationResult(text)
            }
        }
        panel.onClose = { [weak self] in self?.toggleClipboard() }
    }

    private func toggleDevices() {
        closeGesturePanel()
        if devicePanel != nil {
            dismissOverlayPanels(animated: false)
            syncToolbarState()
            return
        }
        dismissOverlayPanels()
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
        installPanel(panel, kind: .devices)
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
        b.isExclusiveTouch = false
        b.surface = .key; b.rounded = 5.5
        b.setTitle(title, for: .normal)
        b.setTitleColor(LianaTheme.text, for: .normal)
        let letter = title.count == 1 && title.first?.isASCII == true && title.first?.isLetter == true
        b.titleLabel?.font = LianaPalette.font(letter ? 22 : 15, weight: letter ? .regular : .medium, maximum: letter ? 26 : 19)
        if ["123", "ABC", "#+=", "中", "符号", "重输", "⌫", "⇧", "⇪", "🌐", "←", "→"].contains(title) { b.surface = .utility }
        if title == "⏎" { b.surface = .primary }
        if title == "空格" { b.titleLabel?.font = LianaPalette.font(14, weight: .regular, maximum: 19) }
        b.layer.cornerRadius = 5.5
        b.accessibilityIdentifier = "key." + title
        b.accessibilityTraits.insert(.keyboardKey)
        if letter, let lower = title.lowercased().first {
            letterKeyButtons.append((b, lower))
        }
        if title == "🌐" {
            b.setTitle(nil, for: .normal)
            b.setImage(UIImage(systemName: "globe"), for: .normal)
            b.tintColor = LianaTheme.text
            b.accessibilityLabel = "切换键盘，长按选择输入法"
            b.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        } else {
            b.addAction(UIAction { [weak self] _ in
                if self?.hapticsEnabled == true, self?.keyboardArea?.isDispatchingSurfaceTap != true {
                    self?.hapticLight.impactOccurred(intensity: 0.35)
                }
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
            if page == .letters && ["⇧", "⇪"].contains(title) { shiftKeyButtons.append(b) }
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
        guard let host = bodyHost ?? keyboardArea else { return }
        let label = LianaUI.label(text, size: 13, weight: .medium)
        label.textColor = LianaPalette.key
        label.backgroundColor = LianaPalette.ink
        label.textAlignment = .center
        label.layer.cornerRadius = 14
        label.layer.cornerCurve = .continuous
        label.clipsToBounds = true
        label.accessibilityIdentifier = "gesture.hint"
        label.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
            label.heightAnchor.constraint(equalToConstant: 28),
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            label.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -24),
        ])
        host.bringSubviewToFront(label)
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
        guard let host = bodyHost ?? keyboardArea else { return }
        let panel = UIView()
        panel.backgroundColor = LianaPalette.card
        panel.layer.cornerRadius = 12
        panel.layer.cornerCurve = .continuous
        panel.accessibilityIdentifier = id
        panel.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(panel)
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
            panel.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 6),
            panel.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -6),
            panel.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -6),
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
        host.bringSubviewToFront(panel)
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
        if page != .letters {
            page = page == .numbers ? .symbols : .numbers
            rebuildKeyboardIfNeeded(animated: false)
            return
        }
        let now = Date.timeIntervalSinceReferenceDate
        if now - lastShiftTap < 0.3 { capsLocked = true; shifted = true }
        else { shifted.toggle(); capsLocked = false }
        lastShiftTap = now
        updateShiftAppearanceInPlace()
    }

    /// 零卡顿原地切换大小写：直接更新键帽标题与 Shift 图标，绝不销毁重建整个键盘视图树。
    private func updateShiftAppearanceInPlace() {
        guard page == .letters else { return }
        UIView.performWithoutAnimation {
            for (button, lower) in letterKeyButtons {
                let target = shifted ? String(lower).uppercased() : String(lower)
                if button.title(for: .normal) != target {
                    button.setTitle(target, for: .normal)
                }
            }
            let symbol = capsLocked ? "capslock.fill" : (shifted ? "shift.fill" : "shift")
            let image = UIImage(systemName: symbol)
            for button in shiftKeyButtons {
                button.setImage(image, for: .normal)
                button.isSelected = shifted || capsLocked
            }
        }
    }

    private func togglePage() {
        commitPending()
        page = page == .letters ? .numbers : .letters
        rebuildKeyboardIfNeeded(animated: false)
    }

    private func onPunctuation() {
        if activeFieldMode == .secure { textDocumentProxy.insertText(","); return }
        if method == .mspy, !effectiveEnglish, page == .letters { send(.feed(";")); return }
        send(.literal(effectiveEnglish ? "," : "，"))
    }

    private func commitPending() {
        if activeFieldMode == .secure || isPureNumericPad { return }
        send(.literal(""))
    }

    private func onLetter(_ ch: Character) {
        if activeFieldMode == .secure {
            textDocumentProxy.insertText(shifted ? String(ch).uppercased() : String(ch))
            if shifted && !capsLocked { shifted = false; updateShiftAppearanceInPlace() }
            return
        }
        if effectiveEnglish || shifted {
            send(.literal(shifted ? String(ch).uppercased() : String(ch)))
            if shifted && !capsLocked { shifted = false; updateShiftAppearanceInPlace() }
            return
        }
        rawInput += String(ch)
        composingLabel?.text = rawInput
        send(.feed(String(ch)))
    }

    private func onBackspace() {
        if activeFieldMode == .secure || isPureNumericPad {
            textDocumentProxy.deleteBackward()
            return
        }
        if method == .handwriting, !effectiveEnglish, !rawInput.isEmpty { handwritingPanel?.undo(); return }
        if !rawInput.isEmpty {
            rawInput.removeLast()
            // 九宫格的 raw 是数字串，不能回填到顶栏；等引擎的拼音 preedit。
            if method != .t9 { composingLabel?.text = rawInput }
        }
        send(.backspace)
    }

    private func onSpace() {
        if activeFieldMode == .secure { textDocumentProxy.insertText(" "); return }
        send(.space)
    }

    private func onEnter() {
        if activeFieldMode == .secure || isPureNumericPad { textDocumentProxy.insertText("\n"); return }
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
        modeButton?.setTitle(effectiveEnglish ? "EN" : method.badge, for: .normal)
        primaryLanguage = effectiveEnglish ? "en-US" : method.textLanguage
        layoutSignature = ""
        rebuildKeyboardIfNeeded(animated: false)
    }

    private func currentMode() -> String { effectiveEnglish ? "en" : method.rawValue }

    /// 视图重建后把状态重新贴回按钮（按钮是新建的，默认显示"中/简"）。
    private func syncModeLabels() {
        modeButton?.setTitle(effectiveEnglish ? "EN" : method.badge, for: .normal)
        tradButton?.setTitle(traditional ? "繁" : "简", for: .normal)
        configureModeMenu()
    }

    private func selectCandidate(_ index: Int) {
        if rawInput.isEmpty && !predictions.isEmpty {
            selectPrediction(index)
            return
        }
        guard candidates.indices.contains(index) else { return }
        closeExpandedCandidates(animated: false)
        InputCoach.shared.noteSelection(index: index)
        send(.select(index, raw: candidateRaw, text: candidates[index]))
        // 上屏加强触觉：形成"上屏了"的身体确认（§3.1）
        if hapticsEnabled { hapticStrong.impactOccurred(intensity: 0.6) }
        // 引擎可能仍留剩余缓冲，候选要立刻跟着变（L2 而不是等下一次按键）
    }

    private func selectPrediction(_ index: Int) {
        guard predictions.indices.contains(index) else { return }
        let word = predictions[index]
        send(.selectPrediction(word))
        if hapticsEnabled { hapticLight.impactOccurred(intensity: 0.5) }
    }

    private func commitRaw() {
        commitPending()
    }

    private func insertText(_ text: String) {
        if activeFieldMode == .secure || isPureNumericPad {
            textDocumentProxy.insertText(text)
            return
        }
        send(.literal(text))
    }

    private func returnKeyTitle() -> String {
        if !rawInput.isEmpty { return "确认" }
        switch textDocumentProxy.returnKeyType {
        case .send: return "发送"
        case .search, .google, .yahoo: return "搜索"
        case .go: return "前往"
        case .done: return "完成"
        case .next: return "下一项"
        case .join: return "加入"
        case .route: return "路线"
        case .continue: return "继续"
        case .emergencyCall: return "紧急呼叫"
        default: return "换行"
        }
    }

    private func updateReturnKeyAppearance() {
        let title = returnKeyTitle()
        let hasSemanticReturn = textDocumentProxy.returnKeyType != .default
        for button in returnButtons {
            button.accessibilityLabel = rawInput.isEmpty ? title : "确认候选"
            // 九键两行合一主按钮始终展示中文动作名；全键盘在有语义 returnKeyType（发送/搜索/前往等）时也展示中文动作名，默认换行保留图标。
            if button.tag == 0x79E7 || hasSemanticReturn {
                if button.image(for: .normal) != nil {
                    UIView.performWithoutAnimation { button.setImage(nil, for: .normal) }
                }
                if button.title(for: .normal) != title {
                    UIView.performWithoutAnimation { button.setTitle(title, for: .normal) }
                }
            } else {
                if button.title(for: .normal) != nil {
                    UIView.performWithoutAnimation { button.setTitle(nil, for: .normal) }
                }
                if button.image(for: .normal) == nil {
                    UIView.performWithoutAnimation { button.setImage(UIImage(systemName: "return"), for: .normal) }
                }
            }
        }
    }

    private func renderT9LeftRail() {
        guard let punctRail = t9PunctuationRail, let sylScroll = t9SyllableScroll, let sylStack = t9SyllableStack else { return }
        let showSyllables = method == .t9 && !english && page == .letters && !rawInput.isEmpty && !t9Syllables.isEmpty
        if punctRail.isHidden != showSyllables { punctRail.isHidden = showSyllables }
        if sylScroll.isHidden != !showSyllables { sylScroll.isHidden = !showSyllables }
        if let reset = t9ResetButton {
            reset.isEnabled = !rawInput.isEmpty
        }
        guard showSyllables else { return }
        guard renderedT9Syllables != t9Syllables || renderedSelectedT9Syllable != selectedT9Syllable else { return }
        renderedT9Syllables = t9Syllables
        renderedSelectedT9Syllable = selectedT9Syllable
        for view in sylStack.arrangedSubviews {
            sylStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for syl in t9Syllables {
            let b = LianaPressButton(frame: .zero)
            b.surface = (syl == selectedT9Syllable) ? .primary : .plain
            b.rounded = 6
            b.setTitle(syl, for: .normal)
            b.titleLabel?.font = LianaPalette.font(15, weight: syl == selectedT9Syllable ? .semibold : .medium, maximum: 18)
            b.accessibilityIdentifier = "t9.syl." + syl
            b.accessibilityLabel = "筛选拼音 " + syl
            b.heightAnchor.constraint(equalToConstant: 36).isActive = true
            b.addAction(UIAction { [weak self] _ in
                if self?.hapticsEnabled == true { self?.hapticLight.impactOccurred(intensity: 0.35) }
                self?.send(.filterT9Syllable(syl))
            }, for: .touchUpInside)
            sylStack.addArrangedSubview(b)
        }
    }

    // MARK: - 候选刷新（状态 → 渲染，候选态与链式联想态共用顶栏）

    private func renderCandidates() {
        renderWorkbench()
        syncToolbarState()
        guard candidateStrip != nil else { return }
        let showingPredictions = rawInput.isEmpty && !predictions.isEmpty
        composingLabel?.text = composingText.isEmpty ? (english ? "松萝  /  EN" : "松萝  /  " + method.title) : composingText
        composingLabel?.textColor = rawInput.isEmpty ? LianaPalette.muted : LianaPalette.ink
        updateGeometry()
        clearButton?.isHidden = (rawInput.isEmpty && predictions.isEmpty) || clearSuppressed
        let expandSymbol = expandedCandidatePanel != nil ? "chevron.up" : "chevron.down"
        expandCandidateButton?.setImage(UIImage(systemName: expandSymbol), for: .normal)
        updateReturnKeyAppearance()
        renderT9LeftRail()
        let items = showingPredictions ? predictions : candidates
        let needRender = renderedCandidates != candidates
            || renderedPredictions != predictions
            || renderedLearned != learnedCandidates
            || renderedCandidateFont != preferences.candidateFont
        guard needRender else { return }
        renderedCandidates = candidates
        renderedPredictions = predictions
        renderedLearned = learnedCandidates
        renderedCandidateFont = preferences.candidateFont
        candidateScroll?.setContentOffset(.zero, animated: false)
        // 译文只跟首位候选走：联想态隐藏译文芯片，避免抢空间
        if showingPredictions {
            setTranslation("")
        } else {
            refreshTranslation()
        }
        while candidateButtons.count < items.count {
            let button = candidateButton("", index: candidateButtons.count)
            candidateButtons.append(button); candidateStrip.addArrangedSubview(button)
        }
        let learned = learnedCandidates
        let baseFontSize = CGFloat(preferences.candidateFont)
        let firstFont = UIFont.systemFont(ofSize: baseFontSize, weight: .semibold)
        let restFont = UIFont.systemFont(ofSize: showingPredictions ? max(15, baseFontSize - 1) : baseFontSize, weight: .regular)
        for (i, button) in candidateButtons.enumerated() {
            button.isHidden = i >= items.count
            if i < items.count {
                let word = items[i]
                let font = (!showingPredictions && i == 0) ? firstFont : restFont
                if button.title(for: .normal) != word || button.titleLabel?.font != font {
                    UIView.performWithoutAnimation { button.setTitle(word, for: .normal) }
                    button.titleLabel?.font = font
                }
                if let chip = button as? CandidateChipButton {
                    if showingPredictions {
                        chip.chipStyle = i == 0 ? .predictionLead : .prediction
                    } else if i == 0 {
                        chip.chipStyle = .primaryCandidate
                    } else {
                        chip.chipStyle = .candidate
                    }
                }
                markLearned(button, isLearned: !showingPredictions && learned.contains(word))
            } else {
                markLearned(button, isLearned: false)
            }
        }
    }

    // MARK: - 展开多行候选网格（单手快速翻选 60 条同音字/长词）

    private func toggleExpandedCandidates() {
        if expandedCandidatePanel != nil {
            closeExpandedCandidates(animated: true)
            return
        }
        guard !candidates.isEmpty else { return }
        dismissOverlayPanels()
        let panel = UIView()
        panel.backgroundColor = LianaPalette.keyboard
        panel.accessibilityIdentifier = "candidates.expanded.panel"

        let headerBar = UIView()
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(headerBar)

        let countLabel = UILabel()
        countLabel.tag = 0xE101
        countLabel.font = .systemFont(ofSize: 12, weight: .medium)
        countLabel.textColor = LianaPalette.muted
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(countLabel)

        let collapseBtn = LianaPressButton(frame: .zero)
        collapseBtn.surface = .utility
        collapseBtn.rounded = 12
        collapseBtn.setTitle("收起", for: .normal)
        collapseBtn.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
        collapseBtn.contentEdgeInsets = UIEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        collapseBtn.translatesAutoresizingMaskIntoConstraints = false
        collapseBtn.addAction(UIAction { [weak self] _ in self?.closeExpandedCandidates(animated: true) }, for: .touchUpInside)
        headerBar.addSubview(collapseBtn)

        let scroll = UIScrollView()
        scroll.tag = 0xE102
        scroll.showsVerticalScrollIndicator = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(scroll)

        let gridStack = UIStackView()
        gridStack.tag = 0xE103
        gridStack.axis = .vertical
        gridStack.spacing = 6
        gridStack.layoutMargins = UIEdgeInsets(top: 4, left: 8, bottom: 12, right: 8)
        gridStack.isLayoutMarginsRelativeArrangement = true
        gridStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(gridStack)

        NSLayoutConstraint.activate([
            headerBar.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            headerBar.topAnchor.constraint(equalTo: panel.topAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 36),
            countLabel.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 12),
            countLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            collapseBtn.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -10),
            collapseBtn.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            gridStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            gridStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            gridStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            gridStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            gridStack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])

        expandedCandidatePanel = panel
        installPanel(panel, kind: .expandedCandidates)
        expandCandidateButton?.setImage(UIImage(systemName: "chevron.up"), for: .normal)
        refreshExpandedCandidates()
    }

    private func refreshExpandedCandidates() {
        guard let panel = expandedCandidatePanel,
              let gridStack = panel.viewWithTag(0xE103) as? UIStackView else { return }
        if let countLabel = panel.viewWithTag(0xE101) as? UILabel {
            countLabel.text = "共 \(candidates.count) 个候选 · 点选即上屏"
        }
        gridStack.arrangedSubviews.forEach {
            gridStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let columns = 4
        var rowStack: UIStackView?
        var usedSlots = 0
        let fontSize = CGFloat(preferences.candidateFont)

        func flushRow() {
            guard let r = rowStack else { return }
            while usedSlots < columns {
                let spacer = UIView()
                spacer.isUserInteractionEnabled = false
                r.addArrangedSubview(spacer)
                usedSlots += 1
            }
            gridStack.addArrangedSubview(r)
            rowStack = nil
            usedSlots = 0
        }

        for (idx, word) in candidates.enumerated() {
            let span = word.count >= 5 ? 2 : 1
            if rowStack == nil || usedSlots + span > columns {
                flushRow()
                let r = UIStackView()
                r.axis = .horizontal
                r.spacing = 6
                r.distribution = span == 2 ? .fillProportionally : .fillEqually
                r.heightAnchor.constraint(equalToConstant: 42).isActive = true
                rowStack = r
            }
            let cell = LianaPressButton(frame: .zero)
            cell.surface = .key
            cell.rounded = 8
            cell.setTitle(word, for: .normal)
            cell.titleLabel?.font = .systemFont(ofSize: fontSize, weight: idx == 0 ? .semibold : .regular)
            cell.titleLabel?.lineBreakMode = .byTruncatingTail
            cell.titleLabel?.adjustsFontSizeToFitWidth = true
            cell.titleLabel?.minimumScaleFactor = 0.78
            if idx == 0 {
                cell.setTitleColor(LianaPalette.primary, for: .normal)
                cell.layer.borderWidth = 1
                cell.layer.borderColor = LianaPalette.primary.withAlphaComponent(0.35).resolvedColor(with: traitCollection).cgColor
            }
            cell.addAction(UIAction { [weak self] _ in
                self?.selectCandidate(idx)
            }, for: .touchUpInside)
            rowStack?.addArrangedSubview(cell)
            usedSlots += span
            if usedSlots >= columns { flushRow() }
        }
        flushRow()
    }

    private func closeExpandedCandidates(animated: Bool) {
        guard expandedCandidatePanel != nil else { return }
        dismissOverlayPanels(animated: animated)
        syncToolbarState()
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
        // 密码框/纯数字框强制关闭译文，保护隐私且不抢占空间
        guard activeFieldMode != .secure, !isPureNumericPad else { setTranslation(""); return }
        // 双语模式关掉时整条隐藏：不多占一行，也不做无用的翻译
        guard BilingualSettings.isOn else { setTranslation(""); return }
        guard let top = candidates.first, !top.isEmpty else { setTranslation(""); return }
        let draft = localTranslator()?.translate(top)
        setTranslation(draft ?? "")
        let config = translationConfig
        let key = translationKey
        guard hasFullAccess, config.enabled, config.unusableReason(hasKey: !key.isEmpty) == nil else { return }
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
        let cap = max(84, min(116, view.bounds.width * 0.28))
        translationChipWidth?.constant = text.isEmpty ? 0 : cap
        let title = text.isEmpty ? "" : TranslationConfig.title(for: translationConfig.target) + " " + text
        translationChip?.setTitle(title, for: .normal)
        updateGeometry()
    }

    private func localTranslator() -> MixedLanguageLine? {
        guard let language = TranslateLanguage(rawValue: translationConfig.target) else { return nil }
        if let translator { translator.language = language; return translator }
        let line = MixedLanguageLine(lexicon: MobileLexicon(bundle: Bundle(for: KeyboardViewController.self)))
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

    /// 候选条目：使用专职 `CandidateChipButton`，与键帽样式引擎解耦，绝不被高亮/主题刷新覆写底色；
    /// 点按选中；上滑 ≥ 24pt 直接将该候选上屏（§3.2）；长按在键区底部展开非侵入详情与忘词条。
    private func candidateButton(_ text: String, index: Int) -> UIButton {
        let b = CandidateChipButton(frame: .zero)
        b.chipStyle = index == 0 ? .primaryCandidate : .candidate
        b.setTitle(text, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: CGFloat(preferences.candidateFont), weight: index == 0 ? .semibold : .regular)
        // 轻盈胶囊留白：44pt 顶栏里舒服好点，单屏多显示 1–2 个候选词
        b.contentEdgeInsets = UIEdgeInsets(top: 5, left: 11, bottom: 5, right: 11)
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        b.tag = index
        b.accessibilityIdentifier = "candidate.\(index)"
        if index == 0 { b.accessibilityValue = "首选词" }
        b.addAction(UIAction { [weak self] _ in self?.selectCandidate(index) }, for: .touchUpInside)
        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(onCandidateSwipeUp(_:)))
        swipeUp.direction = .up
        swipeUp.delaysTouchesEnded = false
        b.addGestureRecognizer(swipeUp)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(onCandidateHold(_:)))
        hold.minimumPressDuration = 0.45
        b.addGestureRecognizer(hold)
        return b
    }

    /// 候选解释（非侵入底部条）：查看排名与学习次数，并支持一键遗忘，零 `UIAlertController`。
    @objc private func onCandidateHold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let view = gesture.view else { return }
        let index = view.tag
        guard candidates.indices.contains(index) else { return }
        let word = candidates[index]
        engine.learnedCount(for: word) { [weak self] learned in
            guard let self, self.visibleForInput else { return }
            let summary = learned > 0
                ? "「\(word)」第\(index + 1)位 · 学过\(learned)次"
                : "「\(word)」第\(index + 1)位 · 词库默认"
            let info = LianaUI.button(summary, role: .plain, id: "candidate.info") {}
            info.isEnabled = false
            var buttons: [UIButton] = [info]
            if learned > 0 {
                buttons.append(LianaUI.button("忘掉学习", icon: "trash", role: .primary, id: "candidate.forget") { [weak self] in
                    self?.closeGesturePanel()
                    self?.send(.forget(word))
                    self?.showGestureHint("已忘掉「\(word)」的学习记录")
                })
            }
            buttons.append(LianaUI.button("上屏", role: .utility, id: "candidate.pick") { [weak self] in
                self?.closeGesturePanel()
                self?.selectCandidate(index)
            })
            buttons.append(LianaUI.button("✕", role: .plain, id: "gesture.close") { [weak self] in
                self?.closeGesturePanel()
            })
            self.showGestureStrip(id: "candidate.explain", buttons: buttons)
        }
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
        dismissOverlayPanels(animated: false)
        applyMode()
    }
    private func pinKeyboard(_ content: UIView, leading: CGFloat = 4, trailing: CGFloat = 4) {
        content.translatesAutoresizingMaskIntoConstraints = false
        keyboardArea.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: keyboardArea.leadingAnchor, constant: leading),
            content.trailingAnchor.constraint(equalTo: keyboardArea.trailingAnchor, constant: -trailing),
            content.topAnchor.constraint(equalTo: keyboardArea.topAnchor),
            content.bottomAnchor.constraint(equalTo: keyboardArea.bottomAnchor),
        ])
    }

    /// 纯数字 / 小数 / 电话 3×4 专属键盘：完全旁路中文与 T9 引擎、零顶栏、直出 ASCII。
    private func assembleNumberPad() {
        resetKeyboardArea()
        let bounds = horizontalBounds(maxWidth: Self.numPadMaxWidth, minInset: 6)
        let rowGap = effectiveRowSpacing
        let colGap: CGFloat = 6
        let keyH = effectiveKeyHeight

        let column = UIStackView()
        column.axis = .vertical
        column.spacing = rowGap
        column.distribution = .fillEqually
        column.alignment = .fill

        let phoneSubs: [String: String] = [
            "2": "ABC", "3": "DEF", "4": "GHI", "5": "JKL",
            "6": "MNO", "7": "PQRS", "8": "TUV", "9": "WXYZ", "0": "+"
        ]

        func numericKey(_ digit: String, subtitle: String? = nil) -> UIButton {
            let b = LianaPressButton(frame: .zero)
            b.isExclusiveTouch = false
            b.surface = .key
            b.rounded = 8
            b.accessibilityIdentifier = "numpad." + digit
            b.accessibilityLabel = digit
            b.accessibilityTraits.insert(.keyboardKey)
            if let subtitle, !subtitle.isEmpty, !isLandscapeCompact {
                let title = NSMutableAttributedString(
                    string: digit + "\n",
                    attributes: [
                        .font: UIFont.systemFont(ofSize: 22, weight: .regular),
                        .foregroundColor: LianaTheme.text,
                    ]
                )
                title.append(NSAttributedString(
                    string: subtitle,
                    attributes: [
                        .font: UIFont.systemFont(ofSize: 9, weight: .medium),
                        .foregroundColor: LianaTheme.secondary,
                    ]
                ))
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                para.lineSpacing = 0
                title.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: title.length))
                b.titleLabel?.numberOfLines = 2
                b.setAttributedTitle(title, for: .normal)
            } else {
                b.setTitle(digit, for: .normal)
                b.setTitleColor(LianaTheme.text, for: .normal)
                b.titleLabel?.font = UIFont.systemFont(ofSize: isLandscapeCompact ? 20 : 24, weight: .regular)
            }
            b.addAction(UIAction { [weak self] _ in
                if self?.hapticsEnabled == true, self?.keyboardArea?.isDispatchingSurfaceTap != true {
                    self?.hapticLight.impactOccurred(intensity: 0.35)
                }
                self?.textDocumentProxy.insertText(digit)
            }, for: .touchUpInside)
            return b
        }

        let gridRows: [[String]]
        if activeFieldMode == .phonePad && phonePadSymbols {
            gridRows = [["+", "*", "#"], [",", ";", "("], [")", "-", " "]]
        } else {
            gridRows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]]
        }

        for rowDigits in gridRows {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = colGap
            row.distribution = .fillEqually
            row.heightAnchor.constraint(equalToConstant: keyH).isActive = true
            for d in rowDigits {
                let sub = (activeFieldMode == .phonePad && !phonePadSymbols) ? phoneSubs[d] : nil
                row.addArrangedSubview(numericKey(d, subtitle: sub))
            }
            column.addArrangedSubview(row)
        }

        // 第 4 行：[左下功能/小数点/逃生口 | 0 | ⌫]
        let bottomRow = UIStackView()
        bottomRow.axis = .horizontal
        bottomRow.spacing = colGap
        bottomRow.distribution = .fillEqually
        bottomRow.heightAnchor.constraint(equalToConstant: keyH).isActive = true

        let bottomLeft: UIButton
        switch activeFieldMode {
        case .decimalPad:
            bottomLeft = numericKey(".")
        case .phonePad:
            let sym = keyButton(phonePadSymbols ? "123" : "+*#") { [weak self] in
                guard let self else { return }
                self.phonePadSymbols.toggle()
                self.rebuildKeyboardIfNeeded(animated: false)
            }
            (sym as? LianaPressButton)?.surface = .utility
            sym.accessibilityIdentifier = "numpad.phoneSymbols"
            sym.accessibilityLabel = phonePadSymbols ? "返回数字" : "电话符号"
            bottomLeft = sym
        default:
            // 逃生口：兼容把含 X 的身份证号误标成 .numberPad 的应用
            let escape = keyButton("中/ABC") { [weak self] in
                guard let self else { return }
                self.fieldOverrideStandard = true
                self.syncFieldTraits()
            }
            (escape as? LianaPressButton)?.surface = .utility
            escape.accessibilityIdentifier = "numpad.escape"
            escape.accessibilityLabel = "切换到常规键盘"
            bottomLeft = escape
        }

        let zeroKey = numericKey("0", subtitle: (activeFieldMode == .phonePad && !phonePadSymbols) ? "+" : nil)
        let backspace = keyButton("⌫") { [weak self] in self?.onBackspace() }

        bottomRow.addArrangedSubview(bottomLeft)
        bottomRow.addArrangedSubview(zeroKey)
        bottomRow.addArrangedSubview(backspace)
        column.addArrangedSubview(bottomRow)

        pinKeyboard(column, leading: bounds.leading, trailing: bounds.trailing)
    }
    private func openSymbolsPage() {
        commitPending()
        page = .symbols
        rebuildKeyboardIfNeeded(animated: false)
    }
    private func basicFunctions(showsNumbers: Bool = true) -> UIStackView {
        let row = UIStackView(); row.spacing = Self.t9ColGap; row.distribution = .fillEqually
        var items: [(String, () -> Void)] = []
        // 九键经典布局的数字 1 已经是页面键，不再需要独立的 123。
        if showsNumbers { items.append(("123", { [weak self] in self?.togglePage() })) }
        if needsInputModeSwitchKey { items.append(("🌐", {})) }
        items += [("中", { [weak self] in self?.onModeToggle() }), ("空格", { [weak self] in self?.onSpace() }), ("⏎", { [weak self] in self?.onEnter() })]
        for (text, action) in items {
            let key = keyButton(text, action: action); row.addArrangedSubview(key); if text == "中" { modeButton = key }
        }
        configureModeMenu(); return row
    }
    private func assembleNineKey(_ layout: FoldLayout) {
        guard preferences.nineKeyLayout == .classic else {
            assembleNineKeySidebar(layout)
            return
        }
        resetKeyboardArea()
        let column = UIStackView(); column.axis = .vertical; column.spacing = Self.rowSpacing; column.distribution = .fillEqually
        let values = [["1 · 符号", "2 ABC", "3 DEF"],["4 GHI", "5 JKL", "6 MNO"],["7 PQRS", "8 TUV", "9 WXYZ"]]
        for titles in values {
            let row = UIStackView(); row.spacing = Self.t9ColGap; row.distribution = .fillEqually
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
    /// 九键 · 侧栏（默认）：黄金 5 列宽比（393pt 下 64 | 79 | 79 | 79 | 64），
    /// 横屏游戏自动套用安全区并封顶宽 ≤ 460pt、单键高 33pt（总高 ≤ 182pt）。
    /// 左列双态（空闲标点 / 输入态竖向拼音选音轨），右列顶部 ⌫ + 重输 + 右下 2 行合一「确认/发送」，
    /// 全面屏下自动隐藏冗余地球键，把底行释放给「符号 | 123 | 空格 | 中/英」。
    private func assembleNineKeySidebar(_ layout: FoldLayout) {
        resetKeyboardArea()
        let rowGap = effectiveRowSpacing
        let colGap = Self.t9ColGap
        let keyH = effectiveKeyHeight
        let hBounds = horizontalBounds(maxWidth: isLandscapeCompact ? Self.landscapeT9MaxWidth : nil, minInset: 4)
        let inner = hBounds.width
        let avail = max(0, inner - 4 * colGap)          // 4 条 5pt 列缝
        let sideWidth = min(72, max(56, (avail * 0.175).rounded()))
        let centerWidth = max(140, inner - 2 * sideWidth - 2 * colGap)

        let grid = UIStackView()
        grid.axis = .horizontal
        grid.spacing = colGap
        grid.alignment = .fill

        // ---- 左列（Row 1–3 双态容器 + Row 4 符号/地球） ----
        let leftCol = UIStackView()
        leftCol.axis = .vertical
        leftCol.spacing = rowGap
        leftCol.alignment = .fill
        leftCol.widthAnchor.constraint(equalToConstant: sideWidth).isActive = true

        let leftTopBox = UIView()
        leftTopBox.translatesAutoresizingMaskIntoConstraints = false
        leftTopBox.heightAnchor.constraint(equalToConstant: 3 * keyH + 2 * rowGap).isActive = true

        // 空闲态：高频中文标点（，。？！）
        let punctRail = UIStackView(arrangedSubviews: [symbolKey("，"), symbolKey("。"), moreSymbolsKey()])
        punctRail.axis = .vertical
        punctRail.spacing = rowGap
        punctRail.distribution = .fillEqually
        punctRail.translatesAutoresizingMaskIntoConstraints = false
        leftTopBox.addSubview(punctRail)
        NSLayoutConstraint.activate([
            punctRail.leadingAnchor.constraint(equalTo: leftTopBox.leadingAnchor),
            punctRail.trailingAnchor.constraint(equalTo: leftTopBox.trailingAnchor),
            punctRail.topAnchor.constraint(equalTo: leftTopBox.topAnchor),
            punctRail.bottomAnchor.constraint(equalTo: leftTopBox.bottomAnchor),
        ])
        t9PunctuationRail = punctRail

        // 输入态：竖向可滚动拼音选音轨（ni / mi / o / n / m）
        let sylScroll = UIScrollView()
        sylScroll.isHidden = true
        sylScroll.showsVerticalScrollIndicator = false
        sylScroll.contentInsetAdjustmentBehavior = .never
        sylScroll.backgroundColor = LianaPalette.utility.withAlphaComponent(0.75)
        sylScroll.layer.cornerCurve = .continuous
        sylScroll.layer.cornerRadius = 8
        sylScroll.accessibilityIdentifier = "t9.syllables"
        sylScroll.translatesAutoresizingMaskIntoConstraints = false
        leftTopBox.addSubview(sylScroll)
        NSLayoutConstraint.activate([
            sylScroll.leadingAnchor.constraint(equalTo: leftTopBox.leadingAnchor),
            sylScroll.trailingAnchor.constraint(equalTo: leftTopBox.trailingAnchor),
            sylScroll.topAnchor.constraint(equalTo: leftTopBox.topAnchor),
            sylScroll.bottomAnchor.constraint(equalTo: leftTopBox.bottomAnchor),
        ])
        let sylStack = UIStackView()
        sylStack.axis = .vertical
        sylStack.spacing = 4
        sylStack.alignment = .fill
        sylStack.layoutMargins = UIEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        sylStack.isLayoutMarginsRelativeArrangement = true
        sylStack.translatesAutoresizingMaskIntoConstraints = false
        sylScroll.addSubview(sylStack)
        NSLayoutConstraint.activate([
            sylStack.leadingAnchor.constraint(equalTo: sylScroll.contentLayoutGuide.leadingAnchor),
            sylStack.trailingAnchor.constraint(equalTo: sylScroll.contentLayoutGuide.trailingAnchor),
            sylStack.topAnchor.constraint(equalTo: sylScroll.contentLayoutGuide.topAnchor),
            sylStack.bottomAnchor.constraint(equalTo: sylScroll.contentLayoutGuide.bottomAnchor),
            sylStack.widthAnchor.constraint(equalTo: sylScroll.frameLayoutGuide.widthAnchor),
        ])
        t9SyllableScroll = sylScroll
        t9SyllableStack = sylStack

        let leftBottom: UIButton
        if needsInputModeSwitchKey {
            leftBottom = keyButton("🌐") {}
        } else {
            leftBottom = keyButton("符号") { [weak self] in self?.openSymbolsPage() }
            leftBottom.accessibilityLabel = "符号页"
        }
        leftBottom.heightAnchor.constraint(equalToConstant: keyH).isActive = true
        leftCol.addArrangedSubview(leftTopBox)
        leftCol.addArrangedSubview(leftBottom)

        // ---- 中间 3 列（3x3 九宫格 + 底行 [123 | 空格 | 中]） ----
        let centerCol = UIStackView()
        centerCol.axis = .vertical
        centerCol.spacing = rowGap
        centerCol.alignment = .fill
        let values = [["1 · 符号", "2 ABC", "3 DEF"], ["4 GHI", "5 JKL", "6 MNO"], ["7 PQRS", "8 TUV", "9 WXYZ"]]
        for titles in values {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = colGap
            row.distribution = .fillEqually
            row.heightAnchor.constraint(equalToConstant: keyH).isActive = true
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
            centerCol.addArrangedSubview(row)
        }
        let bottomMid = UIStackView()
        bottomMid.axis = .horizontal
        bottomMid.spacing = colGap
        bottomMid.alignment = .fill
        bottomMid.heightAnchor.constraint(equalToConstant: keyH).isActive = true
        let auxWidth = max(44, min(54, (centerWidth * 0.21).rounded()))
        let numbersKey = keyButton("123") { [weak self] in self?.togglePage() }
        numbersKey.widthAnchor.constraint(equalToConstant: auxWidth).isActive = true
        let spaceKey = keyButton("空格") { [weak self] in self?.onSpace() }
        let modeKey = keyButton("中") { [weak self] in self?.onModeToggle() }
        modeKey.widthAnchor.constraint(equalToConstant: auxWidth).isActive = true
        modeButton = modeKey
        configureModeMenu()
        bottomMid.addArrangedSubview(numbersKey)
        bottomMid.addArrangedSubview(spaceKey)
        bottomMid.addArrangedSubview(modeKey)
        centerCol.addArrangedSubview(bottomMid)

        // ---- 右列（Row 1 ⌫ + Row 2 重输 + Row 3–4 两行合一确认/发送） ----
        let rightCol = UIStackView()
        rightCol.axis = .vertical
        rightCol.spacing = rowGap
        rightCol.alignment = .fill
        rightCol.widthAnchor.constraint(equalToConstant: sideWidth).isActive = true

        let backspace = keyButton("⌫") { [weak self] in self?.onBackspace() }
        backspace.heightAnchor.constraint(equalToConstant: keyH).isActive = true

        let reset = keyButton("重输") { [weak self] in self?.send(.clear) }
        reset.accessibilityLabel = "重输当前编码"
        reset.heightAnchor.constraint(equalToConstant: keyH).isActive = true
        reset.isEnabled = !rawInput.isEmpty
        t9ResetButton = reset

        let confirm = keyButton("⏎") { [weak self] in self?.onEnter() }
        confirm.tag = 0x79E7
        confirm.setImage(nil, for: .normal)
        confirm.setTitle(returnKeyTitle(), for: .normal)
        confirm.titleLabel?.font = LianaPalette.font(16, weight: .semibold, maximum: 20)
        confirm.heightAnchor.constraint(equalToConstant: 2 * keyH + rowGap).isActive = true

        rightCol.addArrangedSubview(backspace)
        rightCol.addArrangedSubview(reset)
        rightCol.addArrangedSubview(confirm)

        grid.addArrangedSubview(leftCol)
        grid.addArrangedSubview(centerCol)
        grid.addArrangedSubview(rightCol)
        pinKeyboard(grid, leading: hBounds.leading, trailing: hBounds.trailing)
        updateReturnKeyAppearance()
        renderT9LeftRail()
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
                if let key = keyboardArea.keyButton(at: p),
                   let title = key.title(for: .normal)?.lowercased(),
                   title.count == 1, let first = title.first, first.isASCII, first.isLetter {
                    visited.insert(title)
                }
            }
            guard traveled >= 72, visited.count >= 3 else { glidePoints = []; return }
            var centers: [String: CGPoint] = [:]
            func collect(_ view: UIView) {
                if let key = view as? UIButton, let title = key.title(for: .normal)?.lowercased(), title.count == 1, let first = title.first, first.isASCII, first.isLetter { centers[title] = key.convert(CGPoint(x:key.bounds.midX,y:key.bounds.midY),to:keyboardArea) }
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
            dismissOverlayPanels(animated: true); syncToolbarState(); return
        }
        dismissOverlayPanels()
        let panel = KeyboardToolsPanel(method: method, section: section ?? 0, hasFullAccess: { [weak self] in self?.hasFullAccess ?? false }); featurePanel = panel; installPanel(panel, kind: .tools)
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
        if commandSheet != nil {
            dismissOverlayPanels(animated: true); syncToolbarState(); return
        }
        dismissOverlayPanels()
        let sheet = KeyboardCommandSheet(); commandSheet = sheet; installPanel(sheet, kind: .commands)
        sheet.currentText = { [weak self] in self?.textDocumentProxy.documentContextBeforeInput }
        sheet.onClose = { [weak self] in self?.toggleCommands() }
        sheet.onAction = { [weak self] id, text in self?.runCommand(id, text: text) }
        sheet.refresh()
    }
    private func dismissCommands() {
        guard commandSheet != nil else { return }
        dismissOverlayPanels(animated: false); syncToolbarState()
    }
    /// 算子分发。每条都必须真的落到既有能力上——命令台只是换了个入口，
    /// 不新增功能，所以这里不应该出现「占位」。
    private func runCommand(_ id: String, text: String) {
        switch id {
        case "copy":
            guard hasFullAccess else { commandSheet?.status("请先在系统键盘设置中允许完全访问以写入剪贴板。"); return }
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
        var out = counts.keys.sorted().compactMap { key in counts[key].map { "\(key)\t\($0)" } }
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
final class PanelSwipeDown: UISwipeGestureRecognizer, UIGestureRecognizerDelegate {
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
