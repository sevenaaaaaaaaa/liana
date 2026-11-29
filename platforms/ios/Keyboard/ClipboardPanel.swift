import UIKit

/// 「剪贴」入口的落地面板：真正意义上的剪贴板。
///
/// 以前这个入口只是打开工具面板并跳到「同步」tab——用户点「剪贴」想看的是
/// 剪贴板内容本身，不是跨设备同步。现在：
/// - 顶部预览系统剪贴板当前内容（文本），点「插入」直接进输入框；
/// - 跨设备收发（发到 Mac / 从 Mac 接收）仍是面板内的动作，不再冒充剪贴板本身。
final class ClipboardPanel: UIView {
    var onInsert: ((String) -> Void)?
    var onSendToMac: (() -> Void)?
    var onReceiveFromMac: (() -> Void)?
    var onClose: (() -> Void)?

    private let preview = UILabel()

    init() {
        super.init(frame: .zero)
        backgroundColor = LianaPalette.keyboard

        let title = LianaUI.label("剪贴板", size: 15, weight: .semibold)
        let done = toolbarButton("xmark", label: "返回键盘", id: "clip.done")
        done.widthAnchor.constraint(equalToConstant: 44).isActive = true
        done.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [title, UIView(), done])
        head.alignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false
        addSubview(head)

        preview.numberOfLines = 6
        preview.lineBreakMode = .byTruncatingTail
        preview.font = LianaPalette.font(14)
        preview.textColor = LianaPalette.ink
        let previewCard = LianaUI.card([preview], spacing: 4)
        previewCard.translatesAutoresizingMaskIntoConstraints = false
        addSubview(previewCard)

        let insert = LianaUI.button("插入剪贴板内容", icon: "arrow.down.doc", role: .primary, id: "clip.insert") { [weak self] in
            guard let self, let text = UIPasteboard.general.string, !text.isEmpty else { return }
            self.onInsert?(text)
        }
        let actions = UIStackView(arrangedSubviews: [
            LianaUI.button("发到 Mac", icon: "arrow.up.right", role: .utility, id: "clip.send") { [weak self] in self?.onSendToMac?() },
            LianaUI.button("从 Mac 接收", icon: "arrow.down.left", role: .utility, id: "clip.receive") { [weak self] in self?.onReceiveFromMac?() },
        ])
        actions.spacing = 8
        actions.distribution = .fillEqually
        let note = LianaUI.label("跨设备收发走同一局域网；首次先在 App 配对 Mac。", size: 12, muted: true)

        let stack = LianaUI.vertical([previewCard, insert, actions, note], spacing: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            head.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            head.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            head.topAnchor.constraint(equalTo: topAnchor),
            head.heightAnchor.constraint(equalToConstant: 44),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 4),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        refresh()
    }

    /// 每次出现都重读剪贴板：面板外的复制要能看到。
    func refresh() {
        let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty {
            preview.text = "剪贴板是空的。在别处复制一段文字，回来点「插入」。"
            preview.textColor = LianaPalette.muted
        } else {
            preview.text = text
            preview.textColor = LianaPalette.ink
        }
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
}
