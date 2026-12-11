import UIKit

/// 顶栏入口：44pt 触控热区内的简洁线性图标按钮（无厚重底圆，仅选中/按下浮现轻胶囊）。
final class ToolbarEntryButton: LianaPressButton {
    private let pill = UIView()
    private let iconView = UIImageView()
    private let storedTitle: String

    var entryTitle: String { storedTitle }

    init(symbol: String, title: String, id: String) {
        self.storedTitle = title
        super.init(frame: .zero)
        surface = .plain
        rounded = 16
        accessibilityIdentifier = id
        accessibilityLabel = title
        pill.isUserInteractionEnabled = false
        pill.layer.cornerCurve = .continuous
        pill.layer.cornerRadius = 15
        pill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)
        let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        iconView.image = UIImage(systemName: symbol, withConfiguration: config)?.withRenderingMode(.alwaysTemplate)
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = LianaPalette.ink
        iconView.isUserInteractionEnabled = false
        iconView.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(iconView)
        let preferredSize = pill.heightAnchor.constraint(equalToConstant: 32)
        preferredSize.priority = .init(900)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: centerXAnchor),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),
            preferredSize,
            pill.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, constant: -6),
            pill.widthAnchor.constraint(equalToConstant: 36),
            iconView.centerXAnchor.constraint(equalTo: pill.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),
        ])
        refreshAppearance()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        pill.layer.cornerRadius = min(14, pill.bounds.height / 2)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 会话里切换图标（「输入工具」打开时换成键盘图标）仍走 `setImage`。
    override func setImage(_ image: UIImage?, for state: UIControl.State) {
        super.setImage(nil, for: state)
        iconView.image = image?.withRenderingMode(.alwaysTemplate)
    }

    override func refreshAppearance(animate: Bool = false) {
        super.refreshAppearance(animate: animate)
        backgroundColor = .clear
        let prominent = surface == .primary || isSelected
        pill.backgroundColor = isHighlighted
            ? LianaPalette.pressed.withAlphaComponent(0.75)
            : (prominent ? LianaPalette.primary : .clear)
        iconView.tintColor = prominent ? LianaPalette.onPrimary : LianaPalette.ink.withAlphaComponent(0.86)
    }
}
