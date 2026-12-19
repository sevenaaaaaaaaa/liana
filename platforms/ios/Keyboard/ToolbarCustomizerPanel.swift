import UIKit

/// 前端「定制工具栏」面板：
/// - 上半预览区 1:1 映射真实 L1 顶栏：固定最左品牌键 + 已选快捷图标（点按移除，水平拖动实时换序）；
/// - 下半候选池：4 列网格展示未固定功能（点按直接添加到顶栏，最多 6 个）。
final class ToolbarCustomizerPanel: UIView {
    private(set) var editor: ToolbarOrderEditor
    var onChange: (([ToolbarEntryID]) -> Void)?
    var onBack: (() -> Void)?
    var onDone: (() -> Void)?
    var onHint: ((String) -> Void)?

    private let titleLabel = UILabel()
    private let pinnedStrip = UIView()
    private let emptyHint = UILabel()
    private let poolScroll = LianaScrollView()
    private let poolStack = UIStackView()

    private var pinnedChips: [UIButton] = []
    private var draggingIndex: Int?
    private var dragOffsetX: CGFloat = 0

    init(pinned: [ToolbarEntryID]) {
        self.editor = ToolbarOrderEditor(pinned: pinned)
        super.init(frame: .zero)
        backgroundColor = LianaTheme.bg
        accessibilityIdentifier = "toolbar.customizer"
        buildLayout()
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 供无障碍与单测直接触发换序并即时同步。
    @discardableResult
    func movePinned(from source: Int, to destination: Int) -> Bool {
        guard editor.move(from: source, to: destination) else { return false }
        render()
        onChange?(editor.pinned)
        return true
    }

    private func buildLayout() {
        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        let back = LianaPressButton(frame: .zero)
        back.surface = .plain
        back.setImage(UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)), for: .normal)
        back.accessibilityIdentifier = "customizer.back"
        back.accessibilityLabel = "返回功能抽屉"
        back.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)
        back.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = LianaPalette.font(13, weight: .semibold, maximum: 15)
        titleLabel.textColor = LianaPalette.ink
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let reset = LianaPressButton(frame: .zero)
        reset.surface = .plain
        reset.setTitle("重置", for: .normal)
        reset.titleLabel?.font = LianaPalette.font(12, weight: .medium, maximum: 14)
        reset.accessibilityIdentifier = "customizer.reset"
        reset.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.editor.resetDefault()
            self.render()
            self.onChange?(self.editor.pinned)
        }, for: .touchUpInside)
        reset.translatesAutoresizingMaskIntoConstraints = false

        let done = LianaPressButton(frame: .zero)
        done.surface = .primary
        done.rounded = 12
        done.setTitle("完成", for: .normal)
        done.titleLabel?.font = LianaPalette.font(12, weight: .semibold, maximum: 14)
        done.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        done.accessibilityIdentifier = "customizer.done"
        done.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .touchUpInside)
        done.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(back)
        header.addSubview(titleLabel)
        header.addSubview(reset)
        header.addSubview(done)

        // 顶部 1:1 预览槽（点按移除，水平拖动调序）
        pinnedStrip.backgroundColor = LianaPalette.utility.withAlphaComponent(0.55)
        pinnedStrip.layer.cornerCurve = .continuous
        pinnedStrip.layer.cornerRadius = 12
        pinnedStrip.accessibilityIdentifier = "customizer.pinnedStrip"
        pinnedStrip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pinnedStrip)

        emptyHint.text = "顶栏已清空（点下方 + 添加，拖动可改序）"
        emptyHint.font = LianaPalette.font(11, weight: .regular, maximum: 13)
        emptyHint.textColor = LianaPalette.muted
        emptyHint.textAlignment = .center
        emptyHint.translatesAutoresizingMaskIntoConstraints = false
        pinnedStrip.addSubview(emptyHint)

        // 下方未选候选池
        poolScroll.showsVerticalScrollIndicator = false
        poolScroll.contentInsetAdjustmentBehavior = .never
        poolScroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(poolScroll)

        poolStack.axis = .vertical
        poolStack.spacing = 6
        poolStack.translatesAutoresizingMaskIntoConstraints = false
        poolScroll.addSubview(poolStack)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            header.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            header.heightAnchor.constraint(equalToConstant: 32),

            back.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            back.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            back.widthAnchor.constraint(equalToConstant: 30),
            back.heightAnchor.constraint(equalToConstant: 30),

            titleLabel.leadingAnchor.constraint(equalTo: back.trailingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            done.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            done.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            done.heightAnchor.constraint(equalToConstant: 26),

            reset.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -8),
            reset.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            reset.heightAnchor.constraint(equalToConstant: 26),

            pinnedStrip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            pinnedStrip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            pinnedStrip.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            pinnedStrip.heightAnchor.constraint(equalToConstant: 48),

            emptyHint.leadingAnchor.constraint(equalTo: pinnedStrip.leadingAnchor, constant: 46),
            emptyHint.trailingAnchor.constraint(equalTo: pinnedStrip.trailingAnchor, constant: -8),
            emptyHint.centerYAnchor.constraint(equalTo: pinnedStrip.centerYAnchor),

            poolScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            poolScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            poolScroll.topAnchor.constraint(equalTo: pinnedStrip.bottomAnchor, constant: 6),
            poolScroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),

            poolStack.leadingAnchor.constraint(equalTo: poolScroll.contentLayoutGuide.leadingAnchor),
            poolStack.trailingAnchor.constraint(equalTo: poolScroll.contentLayoutGuide.trailingAnchor),
            poolStack.topAnchor.constraint(equalTo: poolScroll.contentLayoutGuide.topAnchor),
            poolStack.bottomAnchor.constraint(equalTo: poolScroll.contentLayoutGuide.bottomAnchor),
            poolStack.widthAnchor.constraint(equalTo: poolScroll.frameLayoutGuide.widthAnchor),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutPinnedChips(animated: false)
    }

    private func render() {
        titleLabel.text = "定制工具栏（\(editor.pinned.count)/\(ToolbarEntryID.maxPinned)）"
        emptyHint.isHidden = !editor.pinned.isEmpty

        for v in pinnedStrip.subviews where v !== emptyHint { v.removeFromSuperview() }
        pinnedChips.removeAll()

        // 左侧永久锚定松萝键（不可删）
        let lockLogo = UIImageView(image: UIImage(systemName: "leaf.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))?.withRenderingMode(.alwaysTemplate))
        lockLogo.tintColor = LianaPalette.onPrimary
        lockLogo.backgroundColor = LianaPalette.primary
        lockLogo.contentMode = .center
        lockLogo.layer.cornerRadius = 16
        lockLogo.clipsToBounds = true
        lockLogo.frame = CGRect(x: 8, y: 8, width: 32, height: 32)
        lockLogo.accessibilityLabel = "松萝抽屉入口（固定）"
        pinnedStrip.addSubview(lockLogo)

        for (index, item) in editor.pinned.enumerated() {
            let chip = makePinnedChip(item: item, index: index)
            pinnedStrip.addSubview(chip)
            pinnedChips.append(chip)
        }
        layoutPinnedChips(animated: false)

        // 重建下方可用候选池（4 列）
        for row in poolStack.arrangedSubviews {
            poolStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        let avail = editor.available
        for start in stride(from: 0, to: avail.count, by: 4) {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 6
            row.distribution = .fillEqually
            let slice = Array(avail[start..<min(start + 4, avail.count)])
            for item in slice {
                row.addArrangedSubview(makePoolTile(item))
            }
            for _ in slice.count..<4 {
                let spacer = UIView()
                spacer.isUserInteractionEnabled = false
                row.addArrangedSubview(spacer)
            }
            row.heightAnchor.constraint(equalToConstant: 44).isActive = true
            poolStack.addArrangedSubview(row)
        }
    }

    private func makePinnedChip(item: ToolbarEntryID, index: Int) -> UIButton {
        let chip = LianaPressButton(frame: CGRect(x: 0, y: 0, width: 38, height: 38))
        chip.surface = .key
        chip.rounded = 17
        chip.tag = index
        chip.setImage(UIImage(systemName: item.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)), for: .normal)
        chip.accessibilityIdentifier = "customizer.pinned." + item.rawValue
        chip.accessibilityLabel = "移除 \(item.title)，拖动可调整顺序"

        let minus = UILabel()
        minus.text = "−"
        minus.font = .systemFont(ofSize: 10, weight: .bold)
        minus.textColor = .white
        minus.backgroundColor = .systemRed
        minus.textAlignment = .center
        minus.layer.cornerRadius = 6.5
        minus.clipsToBounds = true
        minus.frame = CGRect(x: 24, y: 0, width: 13, height: 13)
        minus.isUserInteractionEnabled = false
        chip.addSubview(minus)

        chip.addAction(UIAction { [weak self] _ in
            guard let self, self.draggingIndex == nil else { return }
            if self.editor.remove(item) {
                self.render()
                self.onChange?(self.editor.pinned)
            }
        }, for: .touchUpInside)

        // 水平拖拽改序
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onDragPinned(_:)))
        chip.addGestureRecognizer(pan)

        chip.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "向左移动", actionHandler: { [weak self] _ in
                guard let self, let idx = self.editor.pinned.firstIndex(of: item), idx > 0 else { return false }
                return self.movePinned(from: idx, to: idx - 1)
            }),
            UIAccessibilityCustomAction(name: "向右移动", actionHandler: { [weak self] _ in
                guard let self, let idx = self.editor.pinned.firstIndex(of: item), idx + 1 < self.editor.pinned.count else { return false }
                return self.movePinned(from: idx, to: idx + 1)
            }),
        ]
        return chip
    }

    private func makePoolTile(_ item: ToolbarEntryID) -> UIButton {
        let tile = LianaPressButton(frame: .zero)
        tile.surface = .utility
        tile.rounded = 10
        tile.accessibilityIdentifier = "customizer.add." + item.rawValue
        tile.accessibilityLabel = "添加 \(item.title) 到顶栏"

        let icon = UIImageView(image: UIImage(systemName: item.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))?.withRenderingMode(.alwaysTemplate))
        icon.tintColor = LianaPalette.ink
        icon.contentMode = .scaleAspectFit
        icon.isUserInteractionEnabled = false
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = UILabel()
        label.text = "+ " + item.title
        label.font = LianaPalette.font(10, weight: .medium, maximum: 12)
        label.textColor = LianaPalette.muted
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false

        tile.addSubview(icon)
        tile.addSubview(label)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
            icon.topAnchor.constraint(equalTo: tile.topAnchor, constant: 6),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 2),
            label.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -2),
        ])

        tile.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.editor.add(item) {
                self.render()
                self.onChange?(self.editor.pinned)
            } else {
                self.onHint?("顶栏最多固定 \(ToolbarEntryID.maxPinned) 个图标，先点上方移出一个")
            }
        }, for: .touchUpInside)
        return tile
    }

    private func slotFrame(for index: Int) -> CGRect {
        let count = max(1, pinnedChips.count)
        let startX: CGFloat = 50
        let availW = max(44, pinnedStrip.bounds.width - startX - 8)
        let slotW = min(46, availW / CGFloat(count))
        let totalW = slotW * CGFloat(count)
        let originX = startX + max(0, (availW - totalW) / 2)
        let size: CGFloat = 36
        let x = originX + CGFloat(index) * slotW + (slotW - size) / 2
        let y = (pinnedStrip.bounds.height - size) / 2
        return CGRect(x: x, y: y, width: size, height: size)
    }

    private func layoutPinnedChips(animated: Bool) {
        let update = {
            for (idx, chip) in self.pinnedChips.enumerated() where idx != self.draggingIndex {
                chip.frame = self.slotFrame(for: idx)
            }
        }
        if animated && LianaMotion.enabled {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .allowUserInteraction], animations: update)
        } else {
            update()
        }
    }

    @objc private func onDragPinned(_ pan: UIPanGestureRecognizer) {
        guard let chip = pan.view as? UIButton else { return }
        let loc = pan.location(in: pinnedStrip)
        switch pan.state {
        case .began:
            guard let idx = pinnedChips.firstIndex(of: chip) else { return }
            draggingIndex = idx
            dragOffsetX = chip.center.x - loc.x
            pinnedStrip.bringSubviewToFront(chip)
            UIView.animate(withDuration: 0.12) { chip.transform = CGAffineTransform(scaleX: 1.12, y: 1.12) }
        case .changed:
            guard let cur = draggingIndex else { return }
            let clampedX = min(max(66, loc.x + dragOffsetX), pinnedStrip.bounds.width - 22)
            chip.center = CGPoint(x: clampedX, y: pinnedStrip.bounds.midY)
            // 按中心点实时计算目标槽位并平滑交换
            var target = cur
            for i in pinnedChips.indices {
                if abs(clampedX - slotFrame(for: i).midX) < abs(clampedX - slotFrame(for: target).midX) {
                    target = i
                }
            }
            if target != cur {
                _ = editor.move(from: cur, to: target)
                let moved = pinnedChips.remove(at: cur)
                pinnedChips.insert(moved, at: target)
                draggingIndex = target
                layoutPinnedChips(animated: true)
                onChange?(editor.pinned)
            }
        default:
            draggingIndex = nil
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut]) {
                chip.transform = .identity
            }
            layoutPinnedChips(animated: true)
        }
    }
}
