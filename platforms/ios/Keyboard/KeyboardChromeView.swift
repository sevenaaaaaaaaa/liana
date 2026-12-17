import UIKit

/// 松萝 iOS 键盘四层根框架外壳（物理隔离 Layer 1 顶栏与 Layer 2 键区舞台）：
///
/// ```
/// KeyboardChromeView
///  ├── Layer 1: headerBar (KeyboardHeaderBar, clipsToBounds = true)
///  │    └── 单态互斥：IdleToolbar / CandidateStrip / OTPBanner
///  └── Layer 2: bodyStage (UIView, clipsToBounds = true)
///       ├── 2A: surfaceView (KeyboardSurfaceView, 主键区)
///       ├── 2B: panelHost (KeyboardPanelHost, 独占覆盖面板宿主)
///       └── 2C: transientLayer (KeyboardTransientLayer, 按键气泡 / 手势条 / 提示条)
/// ```
///
/// 不变量：
/// 1. `headerBar` 与 `bodyStage` 通过显式垂直间距约束上下拼接，坐标系零重叠；
/// 2. 优先级阶梯：`headerHeight (999) > bodyHeight (998) > bodyBottom (997)`，
///    即使宿主 App 强行压缩键盘高度，顶栏候选条也绝不会被挤压成 0 或被键区盖住；
/// 3. 任何放大气泡、覆盖面板、底部提示条都位于 `bodyStage` 内部且 `clipsToBounds = true`，
///    从物理视图树层面杜绝任何遮罩盖住 Layer 1 候选词。
final class KeyboardChromeView: UIView {
    let headerBar = KeyboardHeaderBar()
    let bodyStage = UIView()
    let surfaceView = KeyboardSurfaceView()
    let panelHost = KeyboardPanelHost()
    let transientLayer = KeyboardTransientLayer()

    private var headerHeightConstraint: NSLayoutConstraint!
    private var bodyTopSpacingConstraint: NSLayoutConstraint!
    private var bodyHeightConstraint: NSLayoutConstraint!
    private var bodyBottomConstraint: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        accessibilityIdentifier = "keyboard.chrome"
        assembleLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func assembleLayers() {
        // Layer 1: 单态互斥顶栏
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerBar)

        // Layer 2: 物理裁切的键区舞台
        bodyStage.backgroundColor = .clear
        bodyStage.clipsToBounds = true
        bodyStage.isMultipleTouchEnabled = true
        bodyStage.accessibilityIdentifier = "keyboard.body"
        bodyStage.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bodyStage)

        // 2A) 主键区触控表面
        surfaceView.backgroundColor = .clear
        surfaceView.clipsToBounds = true
        surfaceView.accessibilityIdentifier = "keyboard.keys"
        surfaceView.calloutHost = transientLayer
        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        bodyStage.addSubview(surfaceView)

        // 2B) 独占覆盖面板宿主（严格位于 2A 之上）
        panelHost.translatesAutoresizingMaskIntoConstraints = false
        bodyStage.addSubview(panelHost)

        // 2C) 瞬态浮层（严格位于 2B 之上、物理裁切在 bodyStage 内）
        transientLayer.translatesAutoresizingMaskIntoConstraints = false
        bodyStage.addSubview(transientLayer)

        headerHeightConstraint = headerBar.heightAnchor.constraint(equalToConstant: 44)
        headerHeightConstraint.priority = .init(999)

        bodyTopSpacingConstraint = bodyStage.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 4)
        bodyTopSpacingConstraint.priority = .init(999)

        bodyHeightConstraint = bodyStage.heightAnchor.constraint(equalToConstant: 208)
        bodyHeightConstraint.priority = .init(998)

        bodyBottomConstraint = bodyStage.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8)
        bodyBottomConstraint.priority = .init(997)

        NSLayoutConstraint.activate([
            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBar.topAnchor.constraint(equalTo: topAnchor),
            headerHeightConstraint,

            bodyStage.leadingAnchor.constraint(equalTo: leadingAnchor),
            bodyStage.trailingAnchor.constraint(equalTo: trailingAnchor),
            bodyTopSpacingConstraint,
            bodyHeightConstraint,
            bodyBottomConstraint,

            surfaceView.leadingAnchor.constraint(equalTo: bodyStage.leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: bodyStage.trailingAnchor),
            surfaceView.topAnchor.constraint(equalTo: bodyStage.topAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bodyStage.bottomAnchor),

            panelHost.leadingAnchor.constraint(equalTo: bodyStage.leadingAnchor),
            panelHost.trailingAnchor.constraint(equalTo: bodyStage.trailingAnchor),
            panelHost.topAnchor.constraint(equalTo: bodyStage.topAnchor),
            panelHost.bottomAnchor.constraint(equalTo: bodyStage.bottomAnchor),

            transientLayer.leadingAnchor.constraint(equalTo: bodyStage.leadingAnchor),
            transientLayer.trailingAnchor.constraint(equalTo: bodyStage.trailingAnchor),
            transientLayer.topAnchor.constraint(equalTo: bodyStage.topAnchor),
            transientLayer.bottomAnchor.constraint(equalTo: bodyStage.bottomAnchor),
        ])
    }

    func apply(metrics: KeyboardChromeMetrics) {
        if headerHeightConstraint.constant != metrics.headerHeight {
            headerHeightConstraint.constant = metrics.headerHeight
        }
        let hideHeader = metrics.headerHeight == 0
        if headerBar.isHidden != hideHeader {
            headerBar.isHidden = hideHeader
        }
        if bodyTopSpacingConstraint.constant != metrics.headerBodySpacing {
            bodyTopSpacingConstraint.constant = metrics.headerBodySpacing
        }
        if bodyHeightConstraint.constant != metrics.bodyHeight {
            bodyHeightConstraint.constant = metrics.bodyHeight
        }
        let targetBottom = -metrics.bottomInset
        if bodyBottomConstraint.constant != targetBottom {
            bodyBottomConstraint.constant = targetBottom
        }
    }

    func refreshTheme() {
        headerBar.refreshTheme()
    }
}
