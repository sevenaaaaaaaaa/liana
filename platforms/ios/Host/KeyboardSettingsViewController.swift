import UIKit

/// 宿主 App 后端完整设置与管理中心（`liana://settings` 直达入口）：
/// 键盘前端只保留「互动立即可见 / 直接输出」的轻入口，所有重配置与管理项统一收口在此：
/// 1. 词库与字体（下载/导入词库、链式联想、候选字号）
/// 2. 键盘布局、尺寸与触感音效（九键形态、触感、按键音、顶栏快捷入口定制、尺寸滑块、自定义符号页）
/// 3. 外观与皮肤（浅深色、30+ 配色画廊、点击特效）
/// 4. AI 与翻译供应商配置（双语翻译、云端接口、模型、API Key）
/// 5. 输入设备、常用词汇与剪贴板管理（短语、外接设备/连接 Mac、本地密码库、剪贴板清理）
/// 6. 联网功能与隐私选项（离线优先说明、完全访问权限管理）
final class KeyboardSettingsViewController: UIViewController {
    private static let frontendToolbarOptions: [(id: String, title: String)] = [
        ("voice", "语音输入"),
        ("translate", "双语翻译"),
        ("skin", "换皮肤"),
        ("layoutSwitch", "键盘布局"),
        ("emoji", "表情"),
        ("clipboard", "剪贴板"),
        ("phrases", "常用语"),
        ("handwriting", "手写"),
        ("oneHanded", "单手模式"),
        ("traditional", "简繁切换"),
        ("haptics", "触感反馈"),
        ("sound", "按键音"),
    ]
    private static let defaultToolbarIDs = ["emoji", "clipboard", "voice", "phrases", "translate"]

    private var snapshot = KeyboardConfigSync.loadHostMirror()
    private let statusLabel = LianaUI.label("每次修改自动同步到键盘，切回任意输入框即生效。", size: 12, muted: true)
    private var effectButtons: [KeyEffect: LianaPressButton] = [:]
    private var toolbarButtons: [String: LianaPressButton] = [:]
    private let toolbarCountLabel = LianaUI.label("", size: 12, muted: true)
    private var symbolFields: [UITextField] = []
    private let baseURLField = UITextField()
    private let modelField = UITextField()
    private let apiKeyField = UITextField()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "设置与管理中心"
        LianaUI.navigation(self)
        navigationItem.rightBarButtonItem = LianaUI.closeItem(id: "host.settings.done") { [weak self] in
            self?.dismiss(animated: true)
        }
        view.backgroundColor = LianaPalette.background

        let stack = LianaUI.scrollStack(in: self, spacing: 16)
        stack.addArrangedSubview(LianaUI.label("设置与管理中心", size: 22, weight: .semibold))
        statusLabel.accessibilityIdentifier = "host.settings.status"
        stack.addArrangedSubview(statusLabel)

        // 1. 词库与字体
        let predictionsRow = makeToggleRow(
            title: "上屏后显示链式联想词",
            isOn: snapshot.predictionsEnabled ?? true,
            id: "host.settings.predictions"
        ) { [weak self] on in
            self?.snapshot.predictionsEnabled = on
            self?.publishChange()
        }
        let candidateFontSlider = makeSlider(
            title: "候选字号", unit: "pt", id: "host.settings.candidateFont",
            value: Float(snapshot.candidateFont ?? 18), range: 14...24
        ) { [weak self] v in self?.snapshot.candidateFont = Double(v.rounded()); self?.publishChange() }
        let dictRow = LianaActionRow(
            title: "下载与导入词库",
            subtitle: "官方 6 大专业词包 · 支持搜狗 .scel / Rime / TSV / IFD 导入",
            icon: "books.vertical",
            id: "host.settings.dicts"
        ) { [weak self] in
            self?.navigationController?.pushViewController(DictManagerViewController(), animated: true)
        }
        stack.addArrangedSubview(LianaUI.card([
            LianaUI.label("词库与字体", size: 15, weight: .semibold),
            dictRow,
            predictionsRow,
            candidateFontSlider,
        ], spacing: 10))

        // 2. 键盘布局、顶栏快捷入口、尺寸与触感音效
        let nineKeySeg = LianaUI.segment(["九键 · 侧栏", "九键 · 经典"])
        nineKeySeg.selectedSegmentIndex = (snapshot.nineKeyLayout == "classic") ? 1 : 0
        nineKeySeg.accessibilityIdentifier = "host.settings.ninekey"
        nineKeySeg.addAction(UIAction { [weak self, weak nineKeySeg] _ in
            guard let self, let seg = nineKeySeg else { return }
            self.snapshot.nineKeyLayout = seg.selectedSegmentIndex == 1 ? "classic" : "sidebar"
            self.publishChange()
        }, for: .valueChanged)

        let hapticsRow = makeToggleRow(
            title: "按键触觉反馈",
            isOn: snapshot.haptics ?? true,
            id: "host.settings.haptics"
        ) { [weak self] on in
            self?.snapshot.haptics = on
            self?.publishChange()
        }

        let soundRow = makeToggleRow(
            title: "键盘按键音",
            isOn: snapshot.soundEnabled ?? false,
            id: "host.settings.sound"
        ) { [weak self] on in
            self?.snapshot.soundEnabled = on
            self?.publishChange()
        }

        let markedRow = makeToggleRow(
            title: "输入框内联拼音（游戏兼容可关）",
            isOn: snapshot.inlineMarkedText ?? true,
            id: "host.settings.markedText"
        ) { [weak self] on in
            self?.snapshot.inlineMarkedText = on
            self?.publishChange()
        }

        let toolbarPicker = makeToolbarEntriesGrid()
        var feelViews: [UIView] = [
            LianaUI.label("布局、顶栏、尺寸与音效", size: 15, weight: .semibold),
            nineKeySeg,
            hapticsRow,
            soundRow,
            markedRow,
            LianaUI.label("键盘顶栏快捷入口（仅含即时互动项，最多 6 个）", size: 13, weight: .medium),
            toolbarCountLabel,
            toolbarPicker,
        ]
        feelViews.append(makeSlider(
            title: "按键高度", unit: "pt", id: "host.settings.keyHeight",
            value: Float(snapshot.keyHeight ?? 46), range: 44...64
        ) { [weak self] v in self?.snapshot.keyHeight = Double(v.rounded()); self?.publishChange() })
        feelViews.append(makeSlider(
            title: "键盘宽度", unit: "%", id: "host.settings.width",
            value: Float((snapshot.width ?? 1.0) * 100), range: 78...100
        ) { [weak self] v in self?.snapshot.width = Double(v.rounded()) / 100.0; self?.publishChange() })
        feelViews.append(makeSlider(
            title: "底部留白", unit: "pt", id: "host.settings.bottomPadding",
            value: Float(snapshot.bottomPadding ?? 0), range: 0...24
        ) { [weak self] v in self?.snapshot.bottomPadding = Double(v.rounded()); self?.publishChange() })
        feelViews.append(makeSlider(
            title: "手势长按时长", unit: "×0.1s", id: "host.settings.gestureHold",
            value: Float((snapshot.gestureHold ?? 1.0) * 10), range: 5...20
        ) { [weak self] v in self?.snapshot.gestureHold = Double(v.rounded()) / 10.0; self?.publishChange() })
        stack.addArrangedSubview(LianaUI.card(feelViews, spacing: 10))

        // 3. 外观、皮肤与按键动效
        let appearanceSeg = LianaUI.segment(["跟随系统", "浅色", "深色"])
        appearanceSeg.selectedSegmentIndex = min(2, max(0, snapshot.appearance ?? 0))
        appearanceSeg.accessibilityIdentifier = "host.settings.appearance"
        appearanceSeg.addAction(UIAction { [weak self, weak appearanceSeg] _ in
            guard let self, let seg = appearanceSeg else { return }
            self.snapshot.appearance = seg.selectedSegmentIndex
            self.publishChange()
        }, for: .valueChanged)

        let colorwayRow = LianaActionRow(
            title: "30+ 皮肤配色画廊",
            subtitle: "当前：\(LianaColorway(rawValue: snapshot.colorway ?? "")?.title ?? LianaPalette.colorway.title)",
            icon: "paintpalette",
            id: "host.settings.colorways"
        ) { [weak self] in
            let gallery = ColorwayGalleryViewController()
            let nav = UINavigationController(rootViewController: gallery)
            nav.modalPresentationStyle = .pageSheet
            self?.present(nav, animated: true)
        }

        let effectGrid = makeEffectGrid()
        stack.addArrangedSubview(LianaUI.card([
            LianaUI.label("外观、皮肤与动效", size: 15, weight: .semibold),
            appearanceSeg,
            colorwayRow,
            LianaUI.label("点击特效", size: 13, muted: true),
            effectGrid,
        ], spacing: 10))

        // 4. AI 与翻译供应商配置
        let bilingualRow = makeToggleRow(
            title: "双语模式（候选旁实时展示译文）",
            isOn: snapshot.bilingualOn ?? false,
            id: "host.settings.bilingual"
        ) { [weak self] on in
            self?.snapshot.bilingualOn = on
            self?.publishChange()
        }
        let cloudRow = makeToggleRow(
            title: "启用云端 AI / 翻译润色（默认关闭，仅手动启用时联网）",
            isOn: snapshot.cloudEnabled ?? false,
            id: "host.settings.cloudEnabled"
        ) { [weak self] on in
            self?.snapshot.cloudEnabled = on
            self?.publishChange()
        }
        let targets = [("en", "EN"), ("ja", "JA"), ("ko", "KO"), ("es", "ES")]
        let targetSeg = LianaUI.segment(targets.map(\.1))
        let currentTarget = snapshot.translationTarget ?? "en"
        targetSeg.selectedSegmentIndex = targets.firstIndex(where: { $0.0 == currentTarget }) ?? 0
        targetSeg.accessibilityIdentifier = "host.settings.translationTarget"
        targetSeg.addAction(UIAction { [weak self, weak targetSeg] _ in
            guard let self, let seg = targetSeg else { return }
            self.snapshot.translationTarget = targets[seg.selectedSegmentIndex].0
            self.publishChange()
        }, for: .valueChanged)

        configureField(baseURLField, placeholder: "OpenAI 兼容接口地址（https://…/v1）", text: snapshot.cloudBaseURL ?? "", id: "host.settings.baseURL")
        configureField(modelField, placeholder: "模型名称（如 gpt-4o-mini / deepseek-chat）", text: snapshot.cloudModel ?? "", id: "host.settings.model")
        configureField(apiKeyField, placeholder: "API Key（仅本机加密同步进钥匙串）", text: "", id: "host.settings.apiKey")
        apiKeyField.isSecureTextEntry = true

        stack.addArrangedSubview(LianaUI.card([
            LianaUI.label("AI 与翻译供应商配置", size: 15, weight: .semibold),
            bilingualRow,
            targetSeg,
            cloudRow,
            baseURLField,
            modelField,
            apiKeyField,
            LianaUI.button("保存供应商配置并同步", icon: "arrow.triangle.2.circlepath", role: .primary, id: "host.settings.saveCloud") { [weak self] in
                guard let self else { return }
                self.snapshot.cloudBaseURL = self.baseURLField.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                self.snapshot.cloudModel = self.modelField.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = self.apiKeyField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !key.isEmpty { self.snapshot.cloudAPIKey = key }
                self.publishChange()
                self.apiKeyField.text = ""
            },
        ], spacing: 8))

        // 5. 输入设备、常用词汇与剪贴板管理
        let phrasesManageRow = LianaActionRow(
            title: "常用短语与词汇管理",
            subtitle: "批量编辑常用语、导入自定义词汇并同步到键盘",
            icon: "text.quote",
            id: "host.settings.phrases"
        ) { [weak self] in
            self?.navigationController?.pushViewController(MobileToolsViewController(section: .dictionary), animated: true)
        }
        let devicesManageRow = LianaActionRow(
            title: "输入设备与连接 Mac",
            subtitle: "管理外接输入设备、局域网 E2EE 配对与跨设备剪贴板同步",
            icon: "laptopcomputer",
            id: "host.settings.devices"
        ) { [weak self] in
            self?.navigationController?.pushViewController(MobileToolsViewController(section: .sync), animated: true)
        }
        let vaultManageRow = LianaActionRow(
            title: "本地密码与隐私片段",
            subtitle: "仅存于本机钥匙串，面容 ID 解锁后可一键输入",
            icon: "lock.shield",
            id: "host.settings.vault"
        ) { [weak self] in
            self?.navigationController?.pushViewController(PasswordVaultViewController(), animated: true)
        }
        let clearClipboardBtn = LianaUI.button("清空当前系统剪贴板", icon: "trash", role: .utility, id: "host.settings.clearClipboard") { [weak self] in
            UIPasteboard.general.string = ""
            self?.statusLabel.text = "✓ 已清空当前系统剪贴板"
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        stack.addArrangedSubview(LianaUI.card([
            LianaUI.label("设备、常用词汇与剪贴板管理", size: 15, weight: .semibold),
            phrasesManageRow,
            devicesManageRow,
            vaultManageRow,
            clearClipboardBtn,
        ], spacing: 10))

        // 6. 自定义符号页
        let defaults = ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"]
        let currentRows = snapshot.symbolRows ?? defaults
        var symViews: [UIView] = [
            LianaUI.label("自定义符号页", size: 15, weight: .semibold),
            LianaUI.label("每行最多 10 个符号，保存后自动同步到键盘。", size: 12, muted: true),
        ]
        symbolFields.removeAll()
        for i in 0..<3 {
            let field = makeTextField(placeholder: "第 \(i + 1) 行符号", text: i < currentRows.count ? currentRows[i] : defaults[i], id: "host.settings.symbol.\(i)")
            symbolFields.append(field)
            symViews.append(field)
        }
        symViews.append(LianaUI.button("保存符号页并同步", icon: "checkmark.circle", role: .utility, id: "host.settings.saveSymbols") { [weak self] in
            guard let self else { return }
            self.snapshot.symbolRows = self.symbolFields.map { $0.text ?? "" }
            self.publishChange()
        })
        stack.addArrangedSubview(LianaUI.card(symViews, spacing: 8))

        // 7. 联网功能与隐私选项
        let openSystemSettingsBtn = LianaUI.button("前往系统设置管理「完全访问」权限", icon: "hand.raised", role: .utility, id: "host.settings.privacy") {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        }
        stack.addArrangedSubview(LianaUI.card([
            LianaUI.label("联网功能与隐私选项", size: 15, weight: .semibold),
            LianaUI.label(
                "• 拼音解码、词频学习、离线语音与剪贴板历史默认 100% 留在本机，无服务端上传。\n• 仅当你手动开启上方「云端 AI / 翻译」或主动与配对 Mac 局域网同步时才会发起网络请求。\n• 关闭系统「允许完全访问」仍可完整离线打字。",
                size: 12, muted: true
            ),
            openSystemSettingsBtn,
        ], spacing: 10))

        // 8. 恢复默认
        stack.addArrangedSubview(LianaUI.button("恢复键盘默认设置", role: .plain, id: "host.settings.resetAll") { [weak self] in
            guard let self else { return }
            self.snapshot = KeyboardConfigSnapshot(
                appearance: 0,
                colorway: LianaColorway.mist.rawValue,
                keyEffect: KeyEffect.ripple.rawValue,
                keyHeight: 46,
                width: 1.0,
                alignment: 0.5,
                candidateFont: 18,
                bottomPadding: 0,
                entryPosition: 1.0,
                nineKeyLayout: "sidebar",
                gestureHold: 1.0,
                inlineMarkedText: true,
                haptics: true,
                soundEnabled: false,
                symbolRows: ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"],
                toolbarEntries: Self.defaultToolbarIDs,
                bilingualOn: false,
                translationTarget: "en",
                cloudEnabled: false
            )
            self.refreshToolbarButtons()
            self.publishChange()
        })
    }

    private func makeToolbarEntriesGrid() -> UIView {
        if snapshot.toolbarEntries == nil {
            snapshot.toolbarEntries = Self.defaultToolbarIDs
        }
        let stack = LianaUI.vertical(spacing: 6)
        toolbarButtons.removeAll()
        let items = Self.frontendToolbarOptions
        for start in stride(from: 0, to: items.count, by: 3) {
            let row = UIStackView()
            row.spacing = 6
            row.distribution = .fillEqually
            let slice = items[start..<min(start + 3, items.count)]
            for item in slice {
                let b = LianaUI.button(item.title, role: .utility, id: "host.toolbar.\(item.id)") { [weak self] in
                    self?.toggleToolbarEntry(item.id)
                }
                toolbarButtons[item.id] = b
                row.addArrangedSubview(b)
            }
            for _ in slice.count..<3 {
                let spacer = UIView()
                spacer.isUserInteractionEnabled = false
                row.addArrangedSubview(spacer)
            }
            stack.addArrangedSubview(row)
        }
        refreshToolbarButtons()
        return stack
    }

    private func toggleToolbarEntry(_ id: String) {
        var current = snapshot.toolbarEntries ?? Self.defaultToolbarIDs
        if let idx = current.firstIndex(of: id) {
            current.remove(at: idx)
        } else {
            guard current.count < 6 else {
                statusLabel.text = "顶栏最多固定 6 个快捷图标，请先取消一个再添加"
                return
            }
            current.append(id)
        }
        snapshot.toolbarEntries = current
        refreshToolbarButtons()
        publishChange()
    }

    private func refreshToolbarButtons() {
        let selected = Set(snapshot.toolbarEntries ?? Self.defaultToolbarIDs)
        for (id, btn) in toolbarButtons {
            btn.surface = selected.contains(id) ? .primary : .utility
        }
        toolbarCountLabel.text = "已固定 \(selected.count) / 6 项（点按增减，实时同步到键盘顶栏）"
    }

    private func publishChange() {
        snapshot.updatedAt = Date().timeIntervalSinceReferenceDate
        KeyboardConfigSync.saveHostMirror(snapshot)
        let channel = KeyboardConfigSync.publish(snapshot)
        let note = channel == .appGroup
            ? "✓ 已通过共享通道即时同步到键盘"
            : "✓ 已写入本机同步快照，切回任意输入框自动生效"
        statusLabel.text = note
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func makeEffectGrid() -> UIView {
        let current = KeyEffect(rawValue: snapshot.keyEffect ?? "") ?? KeyEffectSettings.current
        let stack = LianaUI.vertical(spacing: 6)
        let all = KeyEffect.allCases
        for start in stride(from: 0, to: all.count, by: 2) {
            let row = UIStackView()
            row.spacing = 8
            row.distribution = .fillEqually
            for effect in all[start..<min(start + 2, all.count)] {
                let b = LianaUI.button(effect.title, role: effect == current ? .primary : .utility, id: "host.effect.\(effect.rawValue)") { [weak self] in
                    guard let self else { return }
                    KeyEffectSettings.current = effect
                    self.snapshot.keyEffect = effect.rawValue
                    for (k, btn) in self.effectButtons { btn.surface = (k == effect) ? .primary : .utility }
                    self.publishChange()
                }
                effectButtons[effect] = b
                row.addArrangedSubview(b)
            }
            stack.addArrangedSubview(row)
        }
        return stack
    }

    private func makeToggleRow(title: String, isOn: Bool, id: String, onChange: @escaping (Bool) -> Void) -> UIView {
        let toggle = UISwitch()
        toggle.isOn = isOn
        toggle.onTintColor = LianaPalette.primary
        toggle.accessibilityIdentifier = id
        toggle.addAction(UIAction { [weak toggle] _ in
            guard let toggle else { return }
            onChange(toggle.isOn)
        }, for: .valueChanged)
        let row = UIStackView(arrangedSubviews: [LianaUI.label(title, size: 14), toggle])
        row.alignment = .center
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        return row
    }

    private func makeSlider(title: String, unit: String, id: String, value: Float, range: ClosedRange<Float>, onChange: @escaping (Float) -> Void) -> UIView {
        let label = LianaUI.label("\(title)  \(Int(value.rounded())) \(unit)", size: 13, weight: .medium)
        let slider = UISlider()
        slider.minimumValue = range.lowerBound
        slider.maximumValue = range.upperBound
        slider.value = value
        slider.tintColor = LianaPalette.ink
        slider.accessibilityIdentifier = id
        slider.addAction(UIAction { [weak slider, weak label] _ in
            guard let slider else { return }
            label?.text = "\(title)  \(Int(slider.value.rounded())) \(unit)"
            onChange(slider.value)
        }, for: .valueChanged)
        return LianaUI.vertical([label, slider], spacing: 4)
    }

    private func makeTextField(placeholder: String, text: String, id: String) -> UITextField {
        let tf = UITextField()
        configureField(tf, placeholder: placeholder, text: text, id: id)
        return tf
    }

    private func configureField(_ tf: UITextField, placeholder: String, text: String, id: String) {
        tf.placeholder = placeholder
        tf.text = text
        tf.font = LianaPalette.font(14)
        tf.textColor = LianaPalette.ink
        tf.backgroundColor = LianaPalette.soft
        tf.layer.cornerRadius = 8
        tf.autocorrectionType = .no
        tf.autocapitalizationType = .none
        tf.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        tf.leftViewMode = .always
        tf.heightAnchor.constraint(equalToConstant: 38).isActive = true
        tf.accessibilityIdentifier = id
    }
}
