import UIKit

/// L2 键盘内功能抽屉（参考微信输入法 `IMG_1019` 从容层级）：
/// 顶条极简（收起 + 隔空传送胶囊 + 设置），主体 4×2 大圆角方砖 + 分页点，
/// 只放「打字当下即用」的高频操作与「定制工具栏」，复杂配置归宿主 App。
final class KeyboardDrawerPanel: UIView, UIScrollViewDelegate {
    enum Action: String {
        case voice, emoji, methodPicker, customizeToolbar
        case clipboard, phrases, handwriting, translate
        case traditional, oneHanded, commands, coach
        case adjustments, transfer, hostSettings, dismissKeyboard
    }

    struct State {
        var methodTitle: String
        var bilingualOn: Bool
        var traditional: Bool
        var oneHandedTitle: String
        var currentMethod: MobileInputMethod
        var english: Bool
    }

    var onClose: (() -> Void)?
    var onAction: ((Action) -> Void)?
    var onSelectMethod: ((MobileInputMethod) -> Void)?
    var onSelectEnglish: (() -> Void)?

    private let pager = UIScrollView()
    private let pageControl = UIPageControl()
    private let contentStack = UIStackView()
    private var methodPickerView: UIView?
    private let state: State

    init(state: State) {
        self.state = state
        super.init(frame: .zero)
        backgroundColor = LianaTheme.bg
        accessibilityIdentifier = "keyboard.drawer"
        buildLayout()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildLayout() {
        // 顶条：左收起 ⌃，右隔空传送胶囊 + ⚙︎ 设置
        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        let closeBtn = LianaPressButton(frame: .zero)
        closeBtn.surface = .utility
        closeBtn.rounded = 16
        closeBtn.setImage(UIImage(systemName: "chevron.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        closeBtn.accessibilityIdentifier = "drawer.close"
        closeBtn.accessibilityLabel = "收起功能抽屉"
        closeBtn.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        let transferBtn = LianaPressButton(frame: .zero)
        transferBtn.surface = .utility
        transferBtn.rounded = 15
        transferBtn.setImage(UIImage(systemName: "paperplane", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)), for: .normal)
        transferBtn.setTitle(" 隔空传送", for: .normal)
        transferBtn.titleLabel?.font = LianaPalette.font(12, weight: .medium, maximum: 14)
        transferBtn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        transferBtn.accessibilityIdentifier = "drawer.transfer"
        transferBtn.accessibilityLabel = "隔空传送"
        transferBtn.addAction(UIAction { [weak self] _ in self?.onAction?(.transfer) }, for: .touchUpInside)
        transferBtn.translatesAutoresizingMaskIntoConstraints = false

        let settingsBtn = LianaPressButton(frame: .zero)
        settingsBtn.surface = .utility
        settingsBtn.rounded = 16
        settingsBtn.setImage(UIImage(systemName: "slider.horizontal.3", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)), for: .normal)
        settingsBtn.accessibilityIdentifier = "drawer.settings"
        settingsBtn.accessibilityLabel = "更多设置"
        settingsBtn.addAction(UIAction { [weak self] _ in self?.onAction?(.hostSettings) }, for: .touchUpInside)
        settingsBtn.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(closeBtn)
        header.addSubview(transferBtn)
        header.addSubview(settingsBtn)

        // 分页 4×2 瓷砖区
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

        let page1: [(String, String, Action, Bool)] = [
            ("waveform", "语音输入", .voice, false),
            ("face.smiling", "表情", .emoji, false),
            ("square.grid.3x3", "键盘选择", .methodPicker, false),
            ("sparkles", "定制工具栏", .customizeToolbar, false),
            ("doc.on.clipboard", "剪贴板", .clipboard, false),
            ("text.quote", "常用语", .phrases, false),
            ("pencil.and.scribble", "手写找字", .handwriting, false),
            ("character.bubble", state.bilingualOn ? "翻译 · 开" : "双语翻译", .translate, state.bilingualOn),
        ]
        let page2: [(String, String, Action, Bool)] = [
            ("character", state.traditional ? "繁体" : "简体", .traditional, state.traditional),
            ("hand.raised", state.oneHandedTitle, .oneHanded, state.oneHandedTitle != "单手模式"),
            ("square.grid.2x2", "命令台", .commands, false),
            ("chart.bar", "输入教练", .coach, false),
            ("slider.horizontal.3", "布局微调", .adjustments, false),
            ("tray.and.arrow.down", "隔空接收", .transfer, false),
            ("gearshape", "主 App 设置", .hostSettings, false),
            ("keyboard.chevron.compact.down", "收起键盘", .dismissKeyboard, false),
        ]

        let pages = [page1, page2]
        for items in pages {
            let pageView = makeTilePage(items)
            contentStack.addArrangedSubview(pageView)
            pageView.widthAnchor.constraint(equalTo: pager.frameLayoutGuide.widthAnchor).isActive = true
        }

        pageControl.numberOfPages = pages.count
        pageControl.currentPage = 0
        pageControl.currentPageIndicatorTintColor = LianaPalette.ink
        pageControl.pageIndicatorTintColor = LianaPalette.muted.withAlphaComponent(0.35)
        pageControl.isUserInteractionEnabled = true
        pageControl.addTarget(self, action: #selector(onPageChanged), for: .valueChanged)
        pageControl.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pageControl)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            header.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            header.heightAnchor.constraint(equalToConstant: 36),

            closeBtn.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            closeBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 32),
            closeBtn.heightAnchor.constraint(equalToConstant: 32),

            settingsBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            settingsBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            settingsBtn.widthAnchor.constraint(equalToConstant: 32),
            settingsBtn.heightAnchor.constraint(equalToConstant: 32),

            transferBtn.trailingAnchor.constraint(equalTo: settingsBtn.leadingAnchor, constant: -8),
            transferBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            transferBtn.heightAnchor.constraint(equalToConstant: 30),

            pager.leadingAnchor.constraint(equalTo: leadingAnchor),
            pager.trailingAnchor.constraint(equalTo: trailingAnchor),
            pager.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            pager.bottomAnchor.constraint(equalTo: pageControl.topAnchor, constant: -2),

            contentStack.leadingAnchor.constraint(equalTo: pager.contentLayoutGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: pager.contentLayoutGuide.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: pager.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: pager.contentLayoutGuide.bottomAnchor),
            contentStack.heightAnchor.constraint(equalTo: pager.frameLayoutGuide.heightAnchor),

            pageControl.centerXAnchor.constraint(equalTo: centerXAnchor),
            pageControl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            pageControl.heightAnchor.constraint(equalToConstant: 16),
        ])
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
            if action == .methodPicker {
                self?.showInlineMethodPicker()
            } else {
                self?.onAction?(action)
            }
        }, for: .touchUpInside)
        return tile
    }

    /// 点「键盘选择」原地切换 2×4 方案网格（九宫格 / 全拼 / 双拼 / 五笔 / 手写 / 英文）。
    func showInlineMethodPicker() {
        methodPickerView?.removeFromSuperview()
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
        back.setTitle(" 键盘选择", for: .normal)
        back.titleLabel?.font = LianaPalette.font(14, weight: .semibold, maximum: 16)
        back.accessibilityIdentifier = "drawer.method.back"
        back.addAction(UIAction { [weak overlay, weak self] _ in
            overlay?.removeFromSuperview()
            self?.methodPickerView = nil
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
        methodPickerView = overlay
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        let w = max(1, scrollView.bounds.width)
        pageControl.currentPage = Int((scrollView.contentOffset.x / w).rounded())
    }

    @objc private func onPageChanged() {
        let x = CGFloat(pageControl.currentPage) * pager.bounds.width
        pager.setContentOffset(CGPoint(x: x, y: 0), animated: LianaMotion.enabled)
    }
}
