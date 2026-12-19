import UIKit

/// L2 键盘内功能抽屉：严格遵循「前端只放互动立即可见、或互动后直接能输出的入口」。
///
/// - 顶条：左收起 `⌃` + 简/繁轻胶囊；右 触感/按键音即时开关 + `⚙︎` 直达宿主 App 完整设置中心；
/// - 主体：单页 4×2 瓷砖（键盘布局 / 换皮肤 / 语音输入 / 双语翻译 / 表情 / 剪贴板 / 常用语 / 单手模式），
///   不再在键盘前端堆砌复杂配置、滑块、设备管理或供应商表单。
final class KeyboardDrawerPanel: UIView, UIScrollViewDelegate {
    enum Action: String {
        case voice, emoji, methodPicker, skinPicker
        case clipboard, phrases, handwriting, translate
        case traditional, oneHanded, haptics, sound
        case hostSettings, dismissKeyboard
    }

    struct State {
        var methodTitle: String
        var bilingualOn: Bool
        var traditional: Bool
        var hapticsOn: Bool
        var soundOn: Bool
        var appearanceMode: Int
        var oneHandedTitle: String
        var currentMethod: MobileInputMethod
        var english: Bool
    }

    var onClose: (() -> Void)?
    var onAction: ((Action) -> Void)?
    var onSelectMethod: ((MobileInputMethod) -> Void)?
    var onSelectEnglish: (() -> Void)?
    var onSelectAppearance: ((Int) -> Void)?
    var onSelectColorway: ((LianaColorway) -> Void)?

    private let pager = LianaScrollView()
    private let contentStack = UIStackView()
    private var subOverlayView: UIView?
    private var state: State

    /// 前端一键换皮肤精选配色（点选立刻换色；完整 30+ 配色画廊收口在宿主 App 设置）。
    private static let quickColorways: [LianaColorway] = [
        .mist, .pine, .celadon, .salt, .sakura, .matcha, .amber, .obsidian,
    ]

    init(state: State) {
        self.state = state
        super.init(frame: .zero)
        backgroundColor = LianaTheme.bg
        accessibilityIdentifier = "keyboard.drawer"
        buildLayout()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 原地刷新抽屉开关状态与配色，避免旧版「先关再开抽屉」造成的闪烁与重建开销。
    func update(state newState: State, keepSubOverlay: Bool = false) {
        let activeSubID = keepSubOverlay ? subOverlayView?.accessibilityIdentifier : nil
        self.state = newState
        backgroundColor = LianaTheme.bg
        subOverlayView?.removeFromSuperview()
        subOverlayView = nil
        for view in subviews { view.removeFromSuperview() }
        for view in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        buildLayout()
        if activeSubID == "drawer.skinPicker" {
            showInlineSkinPicker()
        } else if activeSubID == "drawer.methodPicker" {
            showInlineMethodPicker()
        }
    }

    private func buildLayout() {
        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        let closeBtn = makeQuickPill(
            symbol: "keyboard",
            title: "键盘",
            active: false,
            id: "drawer.close",
            label: "收起功能抽屉返回键盘"
        ) { [weak self] in self?.onClose?() }

        let tradPill = makeQuickPill(
            symbol: nil,
            title: state.traditional ? "繁" : "简",
            active: state.traditional,
            id: "drawer.pill.traditional",
            label: "切换简繁体"
        ) { [weak self] in self?.onAction?(.traditional) }

        let hapticsPill = makeQuickPill(
            symbol: "iphone.radiowaves.left.and.right",
            title: "触感",
            active: state.hapticsOn,
            id: "drawer.pill.haptics",
            label: state.hapticsOn ? "关闭按键触感" : "开启按键触感"
        ) { [weak self] in self?.onAction?(.haptics) }

        let soundPill = makeQuickPill(
            symbol: state.soundOn ? "speaker.wave.2.fill" : "speaker.slash",
            title: "按键音",
            active: state.soundOn,
            id: "drawer.pill.sound",
            label: state.soundOn ? "关闭按键音" : "开启按键音"
        ) { [weak self] in self?.onAction?(.sound) }

        let settingsBtn = LianaPressButton(frame: .zero)
        settingsBtn.surface = .utility
        settingsBtn.rounded = 16
        settingsBtn.setImage(UIImage(systemName: "gearshape", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)), for: .normal)
        settingsBtn.accessibilityIdentifier = "drawer.settings"
        settingsBtn.accessibilityLabel = "在松萝 App 中打开完整设置"
        settingsBtn.addAction(UIAction { [weak self] _ in self?.onAction?(.hostSettings) }, for: .touchUpInside)
        settingsBtn.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(closeBtn)
        header.addSubview(tradPill)
        header.addSubview(hapticsPill)
        header.addSubview(soundPill)
        header.addSubview(settingsBtn)

        // 单页清爽 4×2 瓷砖区：全员均为「点一下立刻看到变化，或点一下就能直接输出内容」的入口
        pager.isPagingEnabled = true
        pager.showsHorizontalScrollIndicator = false
        pager.contentInsetAdjustmentBehavior = .never
        pager.delegate = self
        pager.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pager)

        contentStack.axis = .horizontal
        contentStack.distribution = .fillEqually
        contentStack.spacing = 0
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        pager.addSubview(contentStack)

        let tiles: [(String, String, Action, Bool)] = [
            ("square.grid.3x3", "键盘布局", .methodPicker, false),
            ("paintpalette", "换皮肤", .skinPicker, false),
            ("waveform", "语音输入", .voice, false),
            ("character.bubble", state.bilingualOn ? "翻译 · 开" : "双语翻译", .translate, state.bilingualOn),
            ("face.smiling", "表情", .emoji, false),
            ("doc.on.clipboard", "剪贴板", .clipboard, false),
            ("text.quote", "常用语", .phrases, false),
            ("hand.raised", state.oneHandedTitle, .oneHanded, state.oneHandedTitle != "单手模式"),
        ]

        let pageView = makeTilePage(tiles)
        contentStack.addArrangedSubview(pageView)
        pageView.widthAnchor.constraint(equalTo: pager.frameLayoutGuide.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            header.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            header.heightAnchor.constraint(equalToConstant: 36),

            closeBtn.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            closeBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeBtn.heightAnchor.constraint(equalToConstant: 30),

            tradPill.leadingAnchor.constraint(equalTo: closeBtn.trailingAnchor, constant: 6),
            tradPill.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            tradPill.heightAnchor.constraint(equalToConstant: 30),

            settingsBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            settingsBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            settingsBtn.widthAnchor.constraint(equalToConstant: 32),
            settingsBtn.heightAnchor.constraint(equalToConstant: 32),

            soundPill.trailingAnchor.constraint(equalTo: settingsBtn.leadingAnchor, constant: -6),
            soundPill.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            soundPill.heightAnchor.constraint(equalToConstant: 30),

            hapticsPill.trailingAnchor.constraint(equalTo: soundPill.leadingAnchor, constant: -6),
            hapticsPill.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            hapticsPill.heightAnchor.constraint(equalToConstant: 30),

            pager.leadingAnchor.constraint(equalTo: leadingAnchor),
            pager.trailingAnchor.constraint(equalTo: trailingAnchor),
            pager.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            pager.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            contentStack.leadingAnchor.constraint(equalTo: pager.contentLayoutGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: pager.contentLayoutGuide.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: pager.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: pager.contentLayoutGuide.bottomAnchor),
            contentStack.heightAnchor.constraint(equalTo: pager.frameLayoutGuide.heightAnchor),
        ])
    }

    private func makeQuickPill(
        symbol: String?,
        title: String,
        active: Bool,
        id: String,
        label: String,
        action: @escaping () -> Void
    ) -> LianaPressButton {
        let btn = LianaPressButton(frame: .zero)
        btn.surface = active ? .primary : .utility
        btn.rounded = 15
        if let symbol {
            btn.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)), for: .normal)
            btn.setTitle(" " + title, for: .normal)
        } else {
            btn.setTitle(title, for: .normal)
        }
        btn.titleLabel?.font = LianaPalette.font(12, weight: .medium, maximum: 14)
        btn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        btn.accessibilityIdentifier = id
        btn.accessibilityLabel = label
        btn.addAction(UIAction { _ in action() }, for: .touchUpInside)
        btn.translatesAutoresizingMaskIntoConstraints = false
        return btn
    }

    private func makeTilePage(_ items: [(String, String, Action, Bool)]) -> UIView {
        let container = UIStackView()
        container.axis = .vertical
        container.spacing = 8
        container.distribution = .fillEqually
        container.layoutMargins = UIEdgeInsets(top: 2, left: 10, bottom: 2, right: 10)
        container.isLayoutMarginsRelativeArrangement = true

        for rowStart in stride(from: 0, to: items.count, by: 4) {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8
            row.distribution = .fillEqually
            for item in items[rowStart..<min(rowStart + 4, items.count)] {
                row.addArrangedSubview(makeTile(symbol: item.0, title: item.1, action: item.2, active: item.3))
            }
            container.addArrangedSubview(row)
        }
        return container
    }

    private func makeTile(symbol: String, title: String, action: Action, active: Bool) -> UIButton {
        let tile = LianaPressButton(frame: .zero)
        tile.surface = active ? .primary : .utility
        tile.rounded = 12
        tile.accessibilityIdentifier = "drawer.tile." + action.rawValue
        tile.accessibilityLabel = title

        let icon = UIImageView(image: UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))?.withRenderingMode(.alwaysTemplate))
        icon.contentMode = .scaleAspectFit
        icon.tintColor = active ? LianaPalette.onPrimary : LianaPalette.ink
        icon.isUserInteractionEnabled = false
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = UILabel()
        label.text = title
        label.font = LianaPalette.font(11, weight: .medium, maximum: 13)
        label.textColor = active ? LianaPalette.onPrimary : LianaPalette.muted
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false

        tile.addSubview(icon)
        tile.addSubview(label)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: tile.centerYAnchor, constant: -8),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 22),
            label.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 4),
            label.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -4),
        ])

        tile.addAction(UIAction { [weak self] _ in
            switch action {
            case .methodPicker:
                self?.showInlineMethodPicker()
            case .skinPicker:
                self?.showInlineSkinPicker()
            default:
                self?.onAction?(action)
            }
        }, for: .touchUpInside)
        return tile
    }

    /// 点「键盘布局」原地切换 2×4 方案网格（九宫格 / 全拼 / 双拼 / 五笔 / 手写 / 英文）。
    func showInlineMethodPicker() {
        subOverlayView?.removeFromSuperview()
        let overlay = UIView()
        overlay.backgroundColor = LianaTheme.bg
        overlay.accessibilityIdentifier = "drawer.methodPicker"
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let back = LianaPressButton(frame: .zero)
        back.surface = .plain
        back.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        back.setTitle(" 键盘布局", for: .normal)
        back.titleLabel?.font = LianaPalette.font(14, weight: .semibold, maximum: 16)
        back.accessibilityIdentifier = "drawer.method.back"
        back.addAction(UIAction { [weak overlay, weak self] _ in
            overlay?.removeFromSuperview()
            self?.subOverlayView = nil
        }, for: .touchUpInside)
        back.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(back)

        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 8
        grid.distribution = .fillEqually
        grid.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(grid)

        let choices: [(String, String, Bool, () -> Void)] = [
            ("九宫格", "method.t9", !state.english && state.currentMethod == .t9, { [weak self] in self?.onSelectMethod?(.t9) }),
            ("全拼", "method.pinyin", !state.english && state.currentMethod == .pinyin, { [weak self] in self?.onSelectMethod?(.pinyin) }),
            ("小鹤双拼", "method.flypy", !state.english && state.currentMethod == .flypy, { [weak self] in self?.onSelectMethod?(.flypy) }),
            ("微软双拼", "method.mspy", !state.english && state.currentMethod == .mspy, { [weak self] in self?.onSelectMethod?(.mspy) }),
            ("自然码", "method.zrm", !state.english && state.currentMethod == .zrm, { [weak self] in self?.onSelectMethod?(.zrm) }),
            ("五笔 86", "method.wubi", !state.english && state.currentMethod == .wubi, { [weak self] in self?.onSelectMethod?(.wubi) }),
            ("手写", "method.handwriting", !state.english && state.currentMethod == .handwriting, { [weak self] in self?.onSelectMethod?(.handwriting) }),
            ("English", "method.en", state.english, { [weak self] in self?.onSelectEnglish?() }),
        ]

        for rowStart in stride(from: 0, to: choices.count, by: 4) {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8
            row.distribution = .fillEqually
            for (title, id, selected, handler) in choices[rowStart..<min(rowStart + 4, choices.count)] {
                let b = LianaPressButton(frame: .zero)
                b.surface = selected ? .primary : .utility
                b.rounded = 10
                b.setTitle(title, for: .normal)
                b.titleLabel?.font = LianaPalette.font(13, weight: selected ? .semibold : .medium, maximum: 15)
                b.accessibilityIdentifier = "drawer." + id
                b.addAction(UIAction { _ in handler() }, for: .touchUpInside)
                row.addArrangedSubview(b)
            }
            grid.addArrangedSubview(row)
        }

        NSLayoutConstraint.activate([
            back.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 10),
            back.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 2),
            back.heightAnchor.constraint(equalToConstant: 36),
            grid.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 10),
            grid.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -10),
            grid.topAnchor.constraint(equalTo: back.bottomAnchor, constant: 6),
            grid.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -10),
        ])
        subOverlayView = overlay
    }

    /// 点「换皮肤」原地即时切换浅/深色与精选配色（点一下键盘当场变色），完整画廊与动效在宿主 App。
    func showInlineSkinPicker() {
        subOverlayView?.removeFromSuperview()
        let overlay = UIView()
        overlay.backgroundColor = LianaTheme.bg
        overlay.accessibilityIdentifier = "drawer.skinPicker"
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let back = LianaPressButton(frame: .zero)
        back.surface = .plain
        back.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        back.setTitle(" 换皮肤", for: .normal)
        back.titleLabel?.font = LianaPalette.font(14, weight: .semibold, maximum: 16)
        back.accessibilityIdentifier = "drawer.skin.back"
        back.addAction(UIAction { [weak overlay, weak self] _ in
            overlay?.removeFromSuperview()
            self?.subOverlayView = nil
        }, for: .touchUpInside)
        back.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(back)

        let moreBtn = LianaPressButton(frame: .zero)
        moreBtn.surface = .plain
        moreBtn.setTitle("更多配色 ↗", for: .normal)
        moreBtn.titleLabel?.font = LianaPalette.font(12, weight: .medium, maximum: 14)
        moreBtn.accessibilityIdentifier = "drawer.skin.more"
        moreBtn.addAction(UIAction { [weak self] _ in self?.onAction?(.hostSettings) }, for: .touchUpInside)
        moreBtn.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(moreBtn)

        let modeSeg = LianaUI.segment(["跟随系统", "浅色", "深色"])
        modeSeg.selectedSegmentIndex = min(2, max(0, state.appearanceMode))
        modeSeg.accessibilityIdentifier = "drawer.skin.appearance"
        modeSeg.translatesAutoresizingMaskIntoConstraints = false
        modeSeg.addAction(UIAction { [weak self, weak modeSeg] _ in
            guard let self, let modeSeg else { return }
            self.onSelectAppearance?(modeSeg.selectedSegmentIndex)
        }, for: .valueChanged)
        overlay.addSubview(modeSeg)

        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 6
        grid.distribution = .fillEqually
        grid.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(grid)

        let activeColorway = LianaPalette.colorway
        let items = Self.quickColorways
        for rowStart in stride(from: 0, to: items.count, by: 4) {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8
            row.distribution = .fillEqually
            for colorway in items[rowStart..<min(rowStart + 4, items.count)] {
                let selected = colorway == activeColorway
                let btn = LianaPressButton(frame: .zero)
                btn.surface = selected ? .primary : .utility
                btn.rounded = 10
                btn.accessibilityIdentifier = "drawer.skin." + colorway.rawValue
                btn.accessibilityLabel = colorway.title

                let dot = UIView()
                dot.isUserInteractionEnabled = false
                dot.backgroundColor = UIColor { traits in
                    colorway.color(.primary, dark: traits.userInterfaceStyle == .dark)
                }
                dot.layer.cornerRadius = 6
                dot.layer.borderWidth = 1
                dot.layer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
                dot.translatesAutoresizingMaskIntoConstraints = false

                let name = UILabel()
                name.text = colorway.title
                name.font = LianaPalette.font(11, weight: selected ? .semibold : .medium, maximum: 13)
                name.textColor = selected ? LianaPalette.onPrimary : LianaPalette.ink
                name.textAlignment = .center
                name.isUserInteractionEnabled = false
                name.translatesAutoresizingMaskIntoConstraints = false

                btn.addSubview(dot)
                btn.addSubview(name)
                NSLayoutConstraint.activate([
                    dot.centerXAnchor.constraint(equalTo: btn.centerXAnchor),
                    dot.centerYAnchor.constraint(equalTo: btn.centerYAnchor, constant: -8),
                    dot.widthAnchor.constraint(equalToConstant: 12),
                    dot.heightAnchor.constraint(equalToConstant: 12),
                    name.topAnchor.constraint(equalTo: dot.bottomAnchor, constant: 3),
                    name.leadingAnchor.constraint(equalTo: btn.leadingAnchor, constant: 2),
                    name.trailingAnchor.constraint(equalTo: btn.trailingAnchor, constant: -2),
                ])

                btn.addAction(UIAction { [weak self] _ in
                    self?.onSelectColorway?(colorway)
                }, for: .touchUpInside)
                row.addArrangedSubview(btn)
            }
            grid.addArrangedSubview(row)
        }

        NSLayoutConstraint.activate([
            back.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 10),
            back.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 2),
            back.heightAnchor.constraint(equalToConstant: 32),

            moreBtn.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -10),
            moreBtn.centerYAnchor.constraint(equalTo: back.centerYAnchor),
            moreBtn.heightAnchor.constraint(equalToConstant: 32),

            modeSeg.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 10),
            modeSeg.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -10),
            modeSeg.topAnchor.constraint(equalTo: back.bottomAnchor, constant: 4),
            modeSeg.heightAnchor.constraint(equalToConstant: 30),

            grid.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 10),
            grid.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -10),
            grid.topAnchor.constraint(equalTo: modeSeg.bottomAnchor, constant: 8),
            grid.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -8),
        ])
        subOverlayView = overlay
    }
}
