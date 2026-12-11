import UIKit

/// 宿主 App 后端完整键盘设置页（`liana://settings` 直达入口）：
/// 将低频、多步、重型配置（30+ 配色、动效、手感滑块、自定义符号表、云端翻译 API）
/// 从 250pt 的小键盘收敛至主 App 大屏编辑，并通过 `KeyboardConfigSync` 双通道静默同步到键盘。
final class KeyboardSettingsViewController: UIViewController {
    private var snapshot = KeyboardConfigSync.loadHostMirror()
    private let statusLabel = LianaUI.label("每次修改自动同步到键盘，切回任意输入框即生效。", size: 12, muted: true)
    private var effectButtons: [KeyEffect: LianaPressButton] = [:]
    private var symbolFields: [UITextField] = []
    private let baseURLField = UITextField()
    private let modelField = UITextField()
    private let apiKeyField = UITextField()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "键盘设置"
        LianaUI.navigation(self)
        navigationItem.rightBarButtonItem = LianaUI.closeItem(id: "host.settings.done") { [weak self] in
            self?.dismiss(animated: true)
        }
        view.backgroundColor = LianaPalette.background

        let stack = LianaUI.scrollStack(in: self, spacing: 16)
        stack.addArrangedSubview(LianaUI.label("键盘与输入设置", size: 22, weight: .semibold))
        statusLabel.accessibilityIdentifier = "host.settings.status"
        stack.addArrangedSubview(statusLabel)

        // 0. 候选词、联想与词库（最高频、最核心）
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
            title: "词库与领域词包管理",
            subtitle: "官方 6 大专业词包 · 支持搜狗 .scel / Rime / TSV / IFD 导入",
            icon: "books.vertical",
            id: "host.settings.dicts"
        ) { [weak self] in
            self?.navigationController?.pushViewController(DictManagerViewController(), animated: true)
        }
        stack.addArrangedSubview(LianaUI.card([
            LianaUI.label("候选、联想与词库", size: 15, weight: .semibold),
            predictionsRow,
            candidateFontSlider,
            dictRow,
        ], spacing: 10))

        // 1. 外观、配色与按键动效
        let appearanceSeg = LianaUI.segment(["跟随系统", "浅色", "深色"])
        appearanceSeg.selectedSegmentIndex = min(2, max(0, snapshot.appearance ?? 0))
        appearanceSeg.accessibilityIdentifier = "host.settings.appearance"
        appearanceSeg.addAction(UIAction { [weak self, weak appearanceSeg] _ in
            guard let self, let seg = appearanceSeg else { return }
            self.snapshot.appearance = seg.selectedSegmentIndex
            self.publishChange()
        }, for: .valueChanged)

        let colorwayRow = LianaActionRow(
            title: "30+ 配色画廊",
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
            LianaUI.label("外观与动效", size: 15, weight: .semibold),
            appearanceSeg,
            colorwayRow,
            LianaUI.label("点击特效", size: 13, muted: true),
            effectGrid,
        ], spacing: 10))

        // 2. 手感与几何滑块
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

        let markedRow = makeToggleRow(
            title: "输入框内联拼音（游戏兼容可关）",
            isOn: snapshot.inlineMarkedText ?? true,
            id: "host.settings.markedText"
        ) { [weak self] on in
            self?.snapshot.inlineMarkedText = on
            self?.publishChange()
        }

        var feelViews: [UIView] = [
            LianaUI.label("手感与几何", size: 15, weight: .semibold),
            nineKeySeg,
            hapticsRow,
            markedRow,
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

        // 3. 自定义符号页（3 行大屏表单）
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

        // 4. 双语与云端翻译 API
        let bilingualRow = makeToggleRow(
            title: "双语模式（候选旁展示译文）",
            isOn: snapshot.bilingualOn ?? false,
            id: "host.settings.bilingual"
        ) { [weak self] on in
            self?.snapshot.bilingualOn = on
            self?.publishChange()
        }
        let cloudRow = makeToggleRow(
            title: "启用云端翻译润色",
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
        configureField(modelField, placeholder: "模型名称（如 gpt-4o-mini）", text: snapshot.cloudModel ?? "", id: "host.settings.model")
        configureField(apiKeyField, placeholder: "API Key（仅本机同步进钥匙串）", text: "", id: "host.settings.apiKey")
        apiKeyField.isSecureTextEntry = true

        stack.addArrangedSubview(LianaUI.card([
            LianaUI.label("双语与云端翻译", size: 15, weight: .semibold),
            bilingualRow,
            targetSeg,
            cloudRow,
            baseURLField,
            modelField,
            apiKeyField,
            LianaUI.button("保存翻译配置并同步", icon: "arrow.triangle.2.circlepath", role: .primary, id: "host.settings.saveCloud") { [weak self] in
                guard let self else { return }
                self.snapshot.cloudBaseURL = self.baseURLField.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                self.snapshot.cloudModel = self.modelField.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = self.apiKeyField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !key.isEmpty { self.snapshot.cloudAPIKey = key }
                self.publishChange()
                self.apiKeyField.text = ""
            },
        ], spacing: 8))

        // 5. 恢复默认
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
                symbolRows: ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"],
                bilingualOn: false,
                translationTarget: "en",
                cloudEnabled: false
            )
            self.publishChange()
        })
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
