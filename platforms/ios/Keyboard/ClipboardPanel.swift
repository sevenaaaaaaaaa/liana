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
    /// 翻译剪贴板文字：source → 立即回调本地译文；云端润色（开启时）稍后经
    /// setTranslationResult 增强。VC 侧实现，面板不关心翻译管线。
    var onTranslate: ((String, @escaping (String?) -> Void) -> Void)?
    /// 「翻译这段话」按下后的实际动作（创建按钮后回填，避免闭包自引用）。
    private var onTranslateTap: (() -> Void)?

    private let preview = UILabel()
    private let translationResult = UILabel()
    private var translationCard: UIView?
    private var translateButton: LianaPressButton?
    private var insertTranslationButton: LianaPressButton?
    private var translatedText: String = ""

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
        // 多语言 P1：剪贴板文字 → 翻译（本地立即出，云端润色若开启则异步增强）
        let translateButton = LianaUI.button("翻译这段话", icon: "character.bubble", role: .utility, id: "clip.translate") { [weak self] in
            self?.onTranslateTap?()
        }
        let insertTranslationButton = LianaUI.button("插入译文", icon: "arrow.turn.down.left", role: .primary, id: "clip.insert.translation") { [weak self] in
            guard let self, !self.translatedText.isEmpty else { return }
            self.onInsert?(self.translatedText)
            self.setTranslationResult(nil)
        }
        insertTranslationButton.isHidden = true
        translationResult.numberOfLines = 4
        translationResult.lineBreakMode = .byTruncatingTail
        translationResult.font = LianaPalette.font(14)
        translationResult.textColor = LianaPalette.ink
        translationCard = LianaUI.card([translationResult], spacing: 4)
        translationCard?.isHidden = true
        self.translateButton = translateButton
        self.insertTranslationButton = insertTranslationButton
        onTranslateTap = { [weak self, weak translateButton] in
            guard let self, let translateButton else { return }
            guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
            translateButton.isEnabled = false
            self.onTranslate?(String(text.prefix(200))) { [weak self, weak translateButton] result in
                translateButton?.isEnabled = true
                self?.setTranslationResult(result)
            }
        }

        let actions = UIStackView(arrangedSubviews: [
            LianaUI.button("发到 Mac", icon: "arrow.up.right", role: .utility, id: "clip.send") { [weak self] in self?.onSendToMac?() },
            LianaUI.button("从 Mac 接收", icon: "arrow.down.left", role: .utility, id: "clip.receive") { [weak self] in self?.onReceiveFromMac?() },
        ])
        actions.spacing = 8
        actions.distribution = .fillEqually
        let note = LianaUI.label("跨设备收发走同一局域网；首次先在 App 配对 Mac。", size: 12, muted: true)

        // 验证码置顶：剪贴板里是一次性验证码时，第一格就是它，一键插入
        var stackViews: [UIView] = [previewCard]
        if let code = VerificationCodeExtractor.extract(from: UIPasteboard.general.string ?? "") {
            let codeButton = LianaUI.button("插入验证码 \(code)", icon: "shield.lefthalf.filled", role: .primary, id: "clip.code") { [weak self] in
                self?.onInsert?(code)
            }
            codeButton.heightAnchor.constraint(equalToConstant: 52).isActive = true
            stackViews.append(codeButton)
        }
        stackViews.append(contentsOf: [insert, translationCard ?? UIView(), insertTranslationButton ?? UIView(), translateButton ?? UIView(), actions, note])

        let stack = LianaUI.vertical(stackViews, spacing: 10)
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

    /// 显示/清除译文结果（云端润色异步回来也走这里）。
    func setTranslationResult(_ text: String?) {
        translatedText = text ?? ""
        translationCard?.isHidden = translatedText.isEmpty
        insertTranslationButton?.isHidden = translatedText.isEmpty
        translationResult.text = translatedText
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
