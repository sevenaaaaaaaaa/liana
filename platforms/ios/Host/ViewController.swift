import UIKit

final class ViewController: UIViewController, UITextViewDelegate {
    private let testInput = LianaEditorView()
    private let placeholder = LianaUI.label("点这里，试着输入 nihao…", size: 16, muted: true)
    private weak var scroll: UIScrollView?
    private weak var previewControl: UISegmentedControl?
    private weak var previewKeyboard: KeyboardPreviewView?
    private var didChoosePreviewTheme=false
    private let guideSlot = UIStackView()
    private static let guideKeyboardKey = "home.onboard.keyboard"
    private static let guideTriedKey = "home.onboard.tried"
    override func viewDidLoad() {
        super.viewDidLoad()
        let stack = LianaUI.scrollStack(in: self, spacing: 20); scroll = stack.superview as? UIScrollView
        let heading = LianaUI.vertical([LianaUI.label("松萝输入法", size: 32, weight: .semibold),LianaUI.label("让输入回到顺手的节奏。", size: 14, muted: true)],spacing:8)
        let help = LianaUI.button("", icon:"questionmark.circle", role:.plain,id:"home.guide") { [weak self] in self?.showGuide() }
        help.accessibilityLabel = "启用与使用指南"; help.widthAnchor.constraint(equalToConstant:44).isActive = true
        let header = UIStackView(arrangedSubviews:[heading,help]); header.alignment = .center; stack.addArrangedSubview(header)

        let preview = KeyboardPreviewView(); previewKeyboard=preview; preview.heightAnchor.constraint(equalToConstant:176).isActive = true
        let theme = LianaUI.segment(["雾白","石墨黑"]); previewControl=theme; theme.widthAnchor.constraint(equalToConstant:148).isActive = true
        theme.selectedSegmentIndex = traitCollection.userInterfaceStyle == .dark ? 1 : 0
        theme.accessibilityIdentifier = "home.preview.theme"; theme.accessibilityLabel = "预览键盘主题"
        preview.overrideUserInterfaceStyle = theme.selectedSegmentIndex == 0 ? .light : .dark
        theme.addAction(UIAction { [weak self, weak theme, weak preview] _ in
            self?.didChoosePreviewTheme=true
            guard let theme, let preview else { return }
            let change = { preview.overrideUserInterfaceStyle = theme.selectedSegmentIndex == 0 ? .light : .dark }
            if LianaMotion.enabled { UIView.transition(with:preview,duration:0.16,options:[.transitionCrossDissolve,.allowUserInteraction],animations:change) } else { change() }
        },for:.valueChanged)
        let caption = LianaUI.label("键盘预览",size:13,weight:.medium,muted:true)
        let previewTop = UIStackView(arrangedSubviews:[caption,theme]); previewTop.alignment = .center; previewTop.spacing = 12
        // 首次上手：一条能走完的路径，而不是把所有卡片平铺在这里让人自己找
        guideSlot.axis = .vertical
        stack.addArrangedSubview(guideSlot)
        refreshGuide()

        testInput.delegate = self; testInput.accessibilityIdentifier = "typing-test"; testInput.accessibilityLabel = "松萝试打输入框"
        testInput.font = LianaPalette.font(17); testInput.adjustsFontForContentSizeCategory = true
        testInput.backgroundColor = LianaPalette.soft; testInput.textColor = LianaPalette.ink; testInput.tintColor = LianaPalette.ink
        testInput.layer.cornerRadius = 12; testInput.textContainerInset = UIEdgeInsets(top:14,left:10,bottom:14,right:10)
        testInput.autocorrectionType = .no; testInput.smartQuotesType = .no
        placeholder.isUserInteractionEnabled = false; placeholder.translatesAutoresizingMaskIntoConstraints = false; testInput.addSubview(placeholder)
        NSLayoutConstraint.activate([placeholder.leadingAnchor.constraint(equalTo:testInput.leadingAnchor,constant:14),placeholder.trailingAnchor.constraint(lessThanOrEqualTo:testInput.trailingAnchor,constant:-14),placeholder.topAnchor.constraint(equalTo:testInput.topAnchor,constant:14)])
        stack.addArrangedSubview(LianaUI.card([LianaUI.label("试试真实输入",size:17,weight:.semibold),LianaUI.label("点输入框，长按地球键切换到松萝。",size:13,muted:true),testInput]))

        let settingsTile = LianaActionTile(title: "键盘设置", subtitle: "外观 · 布局 · 联想词", icon: "slider.horizontal.3", primary: true, id: "home.settings") { [weak self] in self?.presentSheet(KeyboardSettingsViewController()) }
        let dictTile = LianaActionTile(title: "词库管理", subtitle: "领域词包 · .scel 导入", icon: "books.vertical", id: "home.dicts") { [weak self] in self?.presentSheet(DictManagerViewController()) }
        let row1 = UIStackView(arrangedSubviews: [settingsTile, dictTile]); row1.distribution = .fillEqually; row1.spacing = 12

        let tools = LianaActionTile(title: "实用工具", subtitle: "语音 · 短语 · 密码库", icon: "square.grid.2x2", id: "mobile.tools") { [weak self] in self?.showTools() }
        let mac = LianaActionTile(title: "连接桌宠", subtitle: "Mac / Windows 文件与文字互传", icon: "laptopcomputer", id: "mac.open") { [weak self] in self?.showMacLink() }
        let row2 = UIStackView(arrangedSubviews: [tools, mac]); row2.distribution = .fillEqually; row2.spacing = 12
        stack.addArrangedSubview(LianaUI.vertical([row1, row2], spacing: 12))

        // 键盘预览是「看看效果」，不是上手步骤：放到工具入口之后
        stack.addArrangedSubview(LianaUI.card([previewTop,preview],spacing:12))
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let foot = LianaUI.label("本地输入，本地学习。\nLiana \(version) (\(build))",size:12,muted:true); foot.textAlignment = .center; stack.addArrangedSubview(foot)
    }
    override func viewWillAppear(_ animated:Bool) { super.viewWillAppear(animated); updatePreviewForEnvironment() }
    override func traitCollectionDidChange(_ previousTraitCollection:UITraitCollection?) { super.traitCollectionDidChange(previousTraitCollection); updatePreviewForEnvironment() }
    private func updatePreviewForEnvironment() {
        guard !didChoosePreviewTheme,let previewControl,let previewKeyboard else { return }
        let dark=traitCollection.userInterfaceStyle == .dark
        previewControl.selectedSegmentIndex=dark ? 1 : 0; previewKeyboard.overrideUserInterfaceStyle=dark ? .dark : .light
    }
    func textViewDidChange(_ textView:UITextView) {
        placeholder.isHidden = !textView.text.isEmpty
        // 真的打出一两个字就算完成第二步，不用让用户点「我学会了」
        if !textView.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
           !UserDefaults.standard.bool(forKey:Self.guideTriedKey) {
            UserDefaults.standard.set(true, forKey:Self.guideTriedKey)
            refreshGuide()
        }
    }

    /// 首次上手的三步：只在没走完时出现，走完就收成一句状态。
    private func refreshGuide() {
        guideSlot.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let addedKeyboard = UserDefaults.standard.bool(forKey:Self.guideKeyboardKey)
        let tried = UserDefaults.standard.bool(forKey:Self.guideTriedKey)

        if addedKeyboard && tried {
            guideSlot.addArrangedSubview(LianaUI.card([
                LianaUI.label("已经可以用了", size:16, weight:.semibold),
                LianaUI.label("长按地球键切换松萝并开始输入。要调词库、短语或布局，去下面的「输入工具」。", size:13, muted:true)
            ], spacing:6))
            return
        }

        let title = LianaUI.label(addedKeyboard ? "还差一步：切到松萝打一句" : "三步开始用松萝", size:17, weight:.semibold)
        let detail = LianaUI.label(
            addedKeyboard
                ? "长按键盘左下角的地球键，选「松萝」，然后在下面的输入框里打一句。"
                : "设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → 松萝",
            size:13, muted:true)
        let progress = LianaUI.label(addedKeyboard ? "1 / 2 已完成" : "0 / 2 已完成", size:12, weight:.medium, muted:true)

        let action = LianaUI.button(addedKeyboard ? "去试打" : "去设置",
                                    icon: addedKeyboard ? "keyboard" : "gearshape",
                                    role: .primary, id: "home.guide.action") { [weak self] in
            guard let self else { return }
            if UserDefaults.standard.bool(forKey:Self.guideKeyboardKey) {
                self.testInput.becomeFirstResponder()
                if let scroll=self.scroll {
                    scroll.scrollRectToVisible(self.testInput.convert(self.testInput.bounds,to:scroll).insetBy(dx:0,dy:-16),animated:LianaMotion.enabled)
                }
            } else {
                self.openAppSettings()
            }
        }

        var cardViews: [UIView] = [title, detail, progress, action]
        if !addedKeyboard {
            cardViews.append(LianaUI.button("我已经添加好了", role:.plain, id:"home.guide.mark") { [weak self] in
                UserDefaults.standard.set(true, forKey:Self.guideKeyboardKey)
                self?.refreshGuide()
            })
        }
        guideSlot.addArrangedSubview(LianaUI.card(cardViews, spacing:8))
    }
    func textViewDidBeginEditing(_ textView:UITextView) { DispatchQueue.main.async { [weak self] in guard let self,let scroll=self.scroll else { return }; self.view.layoutIfNeeded(); scroll.scrollRectToVisible(self.testInput.convert(self.testInput.bounds,to:scroll).insetBy(dx:0,dy:-16),animated:LianaMotion.enabled) } }
    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
    private func showGuide() { presentSheet(LianaGuideViewController()) }
    private func showTools() { presentSheet(MobileToolsHomeViewController()) }

    /// 键盘上的麦克风键跳过来：直接进语音页，少点两层。
    /// iOS 不允许键盘扩展自己录音，所以录音这一半只能在宿主里发生。
    func startVoiceFromKeyboard() {
        presentSheet(MobileToolsViewController(section: .voice))
    }

    /// 键盘 L2 抽屉右上角设置按钮跳过来：直达主 App「键盘完整设置」页。
    func openToolsFromKeyboard() {
        presentSheet(KeyboardSettingsViewController())
    }

    /// 键盘跳转到主 App「词库管理」页（下载/导入词库）。
    func openDictsFromKeyboard() {
        presentSheet(DictManagerViewController())
    }

    /// 键盘跳转到主 App「常用短语管理」页。
    func openPhrasesFromKeyboard() {
        presentSheet(MobileToolsViewController(section: .dictionary))
    }

    /// 键盘跳转到主 App「外接输入设备与连接 Mac」管理页。
    func openDevicesFromKeyboard() {
        presentSheet(MobileToolsViewController(section: .sync))
    }

    /// 键盘跳转到主 App「实用工具」一级页。
    func openUtilitiesFromKeyboard() {
        presentSheet(MobileToolsHomeViewController())
    }
    private func presentSheet(_ controller: UIViewController) {
        let show = { [weak self] in
            guard let self else { return }
            let navigation = UINavigationController(rootViewController: controller)
            navigation.sheetPresentationController?.detents = [.large()]
            navigation.sheetPresentationController?.prefersGrabberVisible = true
            self.present(navigation, animated: true)
        }
        if presentedViewController != nil {
            dismiss(animated: false, completion: show)
        } else {
            show()
        }
    }
    func showMacLink(file: URL? = nil) {
        if let navigation=presentedViewController as? UINavigationController,let existing=navigation.viewControllers.first as? PetLinkViewController {
            if let file { existing.receiveFile(file) }; return
        }
        let show = { [weak self] in
            guard let self else { return }; let link=PetLinkViewController(); if let file { link.receiveFile(file) }; self.presentSheet(link)
        }
        if presentedViewController != nil { dismiss(animated:false,completion:show) } else { show() }
    }
}
