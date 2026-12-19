import UIKit

/// 纯逻辑：零死区 Voronoi 最近键命中测试 + 双指滚键（Rollover）顺序状态机。
/// 与 UIKit 解耦，便于在 `test-logic.sh` 与 `XCTest` 中确定性验证。
struct KeyHitRect<ID: Hashable> {
    let id: ID
    let frame: CGRect

    /// 点到矩形边界的欧氏距离；落在矩形内部时为 0。
    func distance(to point: CGPoint) -> CGFloat {
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return hypot(dx, dy)
    }
}

enum VoronoiKeyHitTester {
    /// 零死区命中：优先直接命中，其次取距落点最近的按键（最大容差 `maxDistance`）。
    static func nearest<ID: Hashable>(
        to point: CGPoint,
        in rects: [KeyHitRect<ID>],
        maxDistance: CGFloat = 24
    ) -> KeyHitRect<ID>? {
        var best: KeyHitRect<ID>?
        var bestDist = maxDistance
        for item in rects {
            let d = item.distance(to: point)
            if d == 0 { return item }
            if d <= bestDist {
                bestDist = d
                best = item
            }
        }
        return best
    }
}

/// 双指滚键（Rollover）状态机：
/// - 当手指 B 在手指 A 尚未抬起时落到键 2，只要手指 A 未进入长按/连删锁定，
///   立即按物理按下先后先结算键 1（commit），再激活键 2（0ms 反馈），彻底消灭高速交替打字吞键与乱序。
/// - 抬手容差外扩至原键框外 `liftForgiveness`（18pt），快速拇指轻微滑出边缘仍准确上屏。
struct RolloverTouchEngine<TouchID: Hashable, KeyID: Hashable> {
    struct Entry {
        let touchID: TouchID
        var keyID: KeyID
        var startPoint: CGPoint
        var committed: Bool = false
        var holdLocked: Bool = false
    }

    struct BeganResult {
        /// 因双指 Rollover 被提前按序结算的旧键列表（严格按按下先后）。
        let rolloverCommits: [KeyID]
        /// 本次新按下的键（用于 0ms 立即高亮 + 触觉反馈）。
        let pressedKey: KeyID?
    }

    var liftForgiveness: CGFloat = 18
    private(set) var entries: [Entry] = []

    mutating func began(
        touchID: TouchID,
        at point: CGPoint,
        in rects: [KeyHitRect<KeyID>],
        maxSnapDistance: CGFloat = 24
    ) -> BeganResult {
        guard let hit = VoronoiKeyHitTester.nearest(to: point, in: rects, maxDistance: maxSnapDistance) else {
            return BeganResult(rolloverCommits: [], pressedKey: nil)
        }
        var commits: [KeyID] = []
        for idx in entries.indices where !entries[idx].committed && !entries[idx].holdLocked {
            entries[idx].committed = true
            commits.append(entries[idx].keyID)
        }
        entries.append(Entry(touchID: touchID, keyID: hit.id, startPoint: point))
        return BeganResult(rolloverCommits: commits, pressedKey: hit.id)
    }

    mutating func markHoldLocked(touchID: TouchID) {
        guard let idx = entries.firstIndex(where: { $0.touchID == touchID }) else { return }
        entries[idx].holdLocked = true
    }

    mutating func markCommitted(touchID: TouchID) {
        guard let idx = entries.firstIndex(where: { $0.touchID == touchID }) else { return }
        entries[idx].committed = true
    }

    /// 移动时若手指未进入长按且移出原键框超过容差，平滑切换高亮到邻近键。
    mutating func moved(
        touchID: TouchID,
        to point: CGPoint,
        in rects: [KeyHitRect<KeyID>]
    ) -> (previousKey: KeyID?, currentKey: KeyID?) {
        guard let idx = entries.firstIndex(where: { $0.touchID == touchID }),
              !entries[idx].committed, !entries[idx].holdLocked else {
            return (nil, nil)
        }
        let currentID = entries[idx].keyID
        if let currentRect = rects.first(where: { $0.id == currentID }),
           currentRect.distance(to: point) <= liftForgiveness {
            return (nil, currentID)
        }
        if let next = VoronoiKeyHitTester.nearest(to: point, in: rects, maxDistance: liftForgiveness),
           next.id != currentID {
            entries[idx].keyID = next.id
            return (currentID, next.id)
        }
        return (nil, currentID)
    }

    /// 抬手：若尚未通过 Rollover 或长按消费，且抬手点在原键 `liftForgiveness` 内，则提交该键。
    mutating func ended(
        touchID: TouchID,
        at point: CGPoint,
        in rects: [KeyHitRect<KeyID>]
    ) -> (releasedKey: KeyID?, committedKey: KeyID?) {
        guard let idx = entries.firstIndex(where: { $0.touchID == touchID }) else {
            return (nil, nil)
        }
        let entry = entries.remove(at: idx)
        guard !entry.committed, !entry.holdLocked else {
            return (entry.keyID, nil)
        }
        if let rect = rects.first(where: { $0.id == entry.keyID }),
           rect.distance(to: point) <= liftForgiveness {
            return (entry.keyID, entry.keyID)
        }
        if let fallback = VoronoiKeyHitTester.nearest(to: point, in: rects, maxDistance: liftForgiveness) {
            return (entry.keyID, fallback.id)
        }
        return (entry.keyID, nil)
    }

    mutating func cancelled(touchID: TouchID) -> KeyID? {
        guard let idx = entries.firstIndex(where: { $0.touchID == touchID }) else { return nil }
        return entries.remove(at: idx).keyID
    }

    mutating func reset() {
        entries.removeAll()
    }
}

/// 键盘统一触控表面：
/// 1. `isMultipleTouchEnabled = true` + 双指 Rollover 滚键（不吞第二根手指、不乱序）；
/// 2. 零死区 Voronoi 最近键命中（点在 5–6pt 缝隙照样精确命中）；
/// 3. 0ms `touchesBegan` 立即高亮与轻触觉反馈，抬手 18pt 容差防偏滑丢键；
/// 4. 完整兼容覆盖面板、地球键（`handleInputModeList`）、`UIMenu`、`GlidePan` 与 `HoldSwipeGestureRecognizer`。
final class KeyboardSurfaceView: UIView {
    /// 当存在手写板/设置/工具等覆盖层时返回 true，表面停止拦截触摸。
    var hasActiveOverlay: ((CGPoint) -> Bool)?
    /// 0ms 按下即时触觉回调（避免与抬手重复触发）。
    var onKeyTouchDown: ((UIButton) -> Void)?
    /// 退格长按连删回调。
    var onBackspaceRepeat: (() -> Void)?
    /// 退格连删停止回调。
    var onBackspaceRepeatEnd: (() -> Void)?
    /// 浮动放大气泡宿主视图（指向根键盘视图，避免顶行字母气泡被 keyboardArea 裁切）。
    weak var calloutHost: UIView?
    /// 正在通过统一表面派发点击（让 button action 知道触觉已在 touchDown 播放过）。
    private(set) var isDispatchingSurfaceTap = false

    private var engine = RolloverTouchEngine<ObjectIdentifier, ObjectIdentifier>()
    private var buttonByID: [ObjectIdentifier: UIButton] = [:]
    private var startTimes: [ObjectIdentifier: TimeInterval] = [:]
    private var startPoints: [ObjectIdentifier: CGPoint] = [:]
    private var repeatTimers: [ObjectIdentifier: Timer] = [:]
    private var repeatDelayTimers: [ObjectIdentifier: Timer] = [:]
    private var cachedRects: [KeyHitRect<ObjectIdentifier>] = []
    private var layoutCacheValid = false
    private var calloutAutoHideWork: DispatchWorkItem?
    private lazy var calloutView: UIView = {
        let box = UIView()
        box.isUserInteractionEnabled = false
        box.isHidden = true
        box.layer.cornerCurve = .continuous
        box.layer.cornerRadius = 11
        box.layer.borderWidth = 0.5
        box.layer.shadowColor = UIColor.black.cgColor
        box.layer.shadowOpacity = 0.18
        box.layer.shadowRadius = 8
        box.layer.shadowOffset = CGSize(width: 0, height: 3)
        box.accessibilityIdentifier = "key.callout"
        let label = UILabel()
        label.tag = 1
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 30, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isMultipleTouchEnabled = true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutCacheValid = false
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            resetTouchTracking()
        }
    }

    func invalidateKeyRectCache() {
        layoutCacheValid = false
    }

    /// 键盘重建后清理旧触摸状态，避免残留定时器或高亮。
    func resetTouchTracking() {
        for (_, timer) in repeatTimers { timer.invalidate() }
        for (_, timer) in repeatDelayTimers { timer.invalidate() }
        repeatTimers.removeAll()
        repeatDelayTimers.removeAll()
        for entry in engine.entries {
            if let btn = buttonByID[entry.keyID] {
                btn.isHighlighted = false
                holdGesture(on: btn)?.cancel()
            }
        }
        engine.reset()
        buttonByID.removeAll()
        startTimes.removeAll()
        startPoints.removeAll()
        cachedRects.removeAll()
        layoutCacheValid = false
        hideCallout()
    }

    /// 0ms 按下放大气泡：仅对单字符字母/符号键显示（避免遮挡拇指下方窄键），
    /// 坐标严格约束在 `calloutHost`（键区 `bodyHost`）之内，绝不向上溢出遮挡顶栏候选词。
    func showCallout(for button: UIButton) {
        guard let title = button.title(for: .normal),
              title.count == 1,
              button.bounds.width < 60,
              let host = calloutHost ?? superview else {
            hideCallout()
            return
        }
        if calloutView.superview !== host {
            calloutView.removeFromSuperview()
            host.addSubview(calloutView)
        }
        calloutView.backgroundColor = LianaPalette.key
        calloutView.layer.borderColor = LianaPalette.stroke.resolvedColor(with: traitCollection).cgColor
        if let label = calloutView.viewWithTag(1) as? UILabel {
            label.text = title
            label.textColor = LianaPalette.ink
        }
        let rect = button.convert(button.bounds, to: host)
        calloutView.frame = KeyboardCalloutGeometry.frame(forKeyRect: rect, inBodySize: host.bounds.size)
        calloutView.isHidden = false
        host.bringSubviewToFront(calloutView)
        calloutAutoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.engine.entries.isEmpty else { return }
            self.hideCallout()
        }
        calloutAutoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    func hideCallout() {
        calloutAutoHideWork?.cancel()
        calloutAutoHideWork = nil
        calloutView.isHidden = true
    }

    /// 查找落点对应的按键（支持零死区最近键吸附，供滑行输入等协同组件复用）。
    func keyButton(at point: CGPoint) -> UIButton? {
        guard bounds.contains(point), hasActiveOverlay?(point) != true else { return nil }
        let rects = collectKeyRects()
        guard let hit = VoronoiKeyHitTester.nearest(to: point, in: rects, maxDistance: 24) else { return nil }
        return buttonByID[hit.id]
    }

    // MARK: - 零死区命中测试

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, isUserInteractionEnabled, alpha > 0.01, bounds.contains(point) else {
            return nil
        }
        if hasActiveOverlay?(point) == true {
            return super.hitTest(point, with: event)
        }
        // 触控路由铁律：凡原生命中任意 UIScrollView（如九宫格左栏选音轨、分体工作台候选区）
        // 或非 .keyboardKey 的交互控件，一律原生放行，绝不被 Voronoi 键帽吸附劫持。
        if let nativeTarget = super.hitTest(point, with: event),
           nativeTarget !== self,
           Self.shouldPassThroughToNative(nativeTarget, stoppingAt: self) {
            return nativeTarget
        }
        let rects = collectKeyRects()
        guard let hit = VoronoiKeyHitTester.nearest(to: point, in: rects, maxDistance: 24),
              let btn = buttonByID[hit.id],
              Self.isEffectivelyVisibleKey(btn, stoppingAt: self) else {
            return super.hitTest(point, with: event)
        }
        // 地球键（handleInputModeList）与带 UIMenu 的键（中/英、？！、.com 等）交由系统按钮原生处理。
        if Self.requiresNativeButtonHandling(btn) {
            return btn
        }
        return self
    }

    private static func shouldPassThroughToNative(_ view: UIView, stoppingAt root: UIView) -> Bool {
        if let control = view as? UIControl, !control.accessibilityTraits.contains(.keyboardKey) {
            return true
        }
        var cursor: UIView? = view
        while let current = cursor, current !== root {
            if current is UIScrollView { return true }
            cursor = current.superview
        }
        return false
    }

    private static func isEffectivelyVisibleKey(_ button: UIButton, stoppingAt root: UIView) -> Bool {
        guard button.isEnabled, button.accessibilityTraits.contains(.keyboardKey) else { return false }
        var cursor: UIView? = button
        while let current = cursor {
            if current.isHidden || current.alpha < 0.01 { return false }
            if current === root { return true }
            cursor = current.superview
        }
        return false
    }

    private static func requiresNativeButtonHandling(_ button: UIButton) -> Bool {
        if button.accessibilityIdentifier == "key.🌐" { return true }
        if button.menu != nil { return true }
        return false
    }

    // MARK: - 统一多点触控（0ms 反馈 + 双指 Rollover + 18pt 抬手容差）

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let rects = collectKeyRects()
        for touch in touches {
            let point = touch.location(in: self)
            let tid = ObjectIdentifier(touch)
            let result = engine.began(touchID: tid, at: point, in: rects, maxSnapDistance: 24)
            // 先按时间序结算因 Rollover 被提前触发的旧键
            for committedID in result.rolloverCommits {
                if let prevBtn = buttonByID[committedID] {
                    cancelTimers(forKeyID: committedID)
                    holdGesture(on: prevBtn)?.cancel()
                    prevBtn.isHighlighted = false
                    dispatchTap(prevBtn)
                }
            }
            if let pressedID = result.pressedKey, let btn = buttonByID[pressedID] {
                startTimes[tid] = CACurrentMediaTime()
                startPoints[tid] = point
                // 0ms 即时视觉高亮 + 按下放大气泡 + 触觉反馈
                btn.isHighlighted = true
                showCallout(for: btn)
                onKeyTouchDown?(btn)
                if let hold = holdGesture(on: btn) {
                    hold.begin(at: convert(point, to: btn))
                }
                if btn.accessibilityIdentifier == "key.⌫" {
                    scheduleBackspaceRepeat(touchID: tid, button: btn)
                }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let rects = cachedRects.isEmpty ? collectKeyRects() : cachedRects
        for touch in touches {
            let tid = ObjectIdentifier(touch)
            let point = touch.location(in: self)
            if let entry = engine.entries.first(where: { $0.touchID == tid }),
               let btn = buttonByID[entry.keyID],
               let hold = holdGesture(on: btn),
               let startTime = startTimes[tid],
               let startPoint = startPoints[tid] {
                let delta = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
                hold.update(elapsed: CACurrentMediaTime() - startTime, translation: delta, fromTouch: false)
                if hold.isArmed {
                    engine.markHoldLocked(touchID: tid)
                    stopRepeatTimer(for: tid)
                }
                if hold.hasFired {
                    engine.markCommitted(touchID: tid)
                    btn.isHighlighted = false
                    continue
                }
            }
            let move = engine.moved(touchID: tid, to: point, in: rects)
            if let oldID = move.previousKey, let oldBtn = buttonByID[oldID] {
                oldBtn.isHighlighted = false
                holdGesture(on: oldBtn)?.cancel()
                stopRepeatTimer(for: tid)
                if let newID = move.currentKey, let newBtn = buttonByID[newID] {
                    newBtn.isHighlighted = true
                    showCallout(for: newBtn)
                    if let hold = holdGesture(on: newBtn) {
                        startTimes[tid] = CACurrentMediaTime()
                        startPoints[tid] = point
                        hold.begin(at: convert(point, to: newBtn))
                    }
                }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let rects = cachedRects.isEmpty ? collectKeyRects() : cachedRects
        for touch in touches {
            let tid = ObjectIdentifier(touch)
            let point = touch.location(in: self)
            stopRepeatTimer(for: tid)
            startTimes.removeValue(forKey: tid)
            startPoints.removeValue(forKey: tid)
            if let entry = engine.entries.first(where: { $0.touchID == tid }),
               let btn = buttonByID[entry.keyID],
               let hold = holdGesture(on: btn) {
                let fired = hold.hasFired
                hold.finish()
                if fired { engine.markCommitted(touchID: tid) }
            }
            let result = engine.ended(touchID: tid, at: point, in: rects)
            if let releasedID = result.releasedKey {
                buttonByID[releasedID]?.isHighlighted = false
            }
            if engine.entries.isEmpty { hideCallout() }
            if let commitID = result.committedKey, let btn = buttonByID[commitID] {
                dispatchTap(btn)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let tid = ObjectIdentifier(touch)
            stopRepeatTimer(for: tid)
            startTimes.removeValue(forKey: tid)
            startPoints.removeValue(forKey: tid)
            if let keyID = engine.cancelled(touchID: tid), let btn = buttonByID[keyID] {
                btn.isHighlighted = false
                holdGesture(on: btn)?.cancel()
            }
        }
        if engine.entries.isEmpty { hideCallout() }
    }

    // MARK: - 内部工具

    private func dispatchTap(_ button: UIButton) {
        guard Self.isEffectivelyVisibleKey(button, stoppingAt: self) else { return }
        isDispatchingSurfaceTap = true
        button.sendActions(for: .touchUpInside)
        isDispatchingSurfaceTap = false
    }

    private func holdGesture(on button: UIButton) -> HoldSwipeGestureRecognizer? {
        button.gestureRecognizers?.compactMap { $0 as? HoldSwipeGestureRecognizer }.first
    }

    private func scheduleBackspaceRepeat(touchID: ObjectIdentifier, button: UIButton) {
        stopRepeatTimer(for: touchID)
        let delay = Timer.scheduledTimer(withTimeInterval: 0.30, repeats: false) { [weak self, weak button] _ in
            guard let self, let button else { return }
            if self.holdGesture(on: button)?.isArmed == true { return }
            self.engine.markHoldLocked(touchID: touchID)
            self.onBackspaceRepeat?()
            let rep = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self, weak button] _ in
                guard let self, let button else { return }
                if self.holdGesture(on: button)?.isArmed == true {
                    self.stopRepeatTimer(for: touchID)
                    return
                }
                self.onBackspaceRepeat?()
            }
            self.repeatTimers[touchID] = rep
        }
        repeatDelayTimers[touchID] = delay
    }

    private func stopRepeatTimer(for touchID: ObjectIdentifier) {
        let hadRepeat = repeatTimers[touchID] != nil
        repeatDelayTimers.removeValue(forKey: touchID)?.invalidate()
        repeatTimers.removeValue(forKey: touchID)?.invalidate()
        if hadRepeat { onBackspaceRepeatEnd?() }
    }

    private func cancelTimers(forKeyID keyID: ObjectIdentifier) {
        for entry in engine.entries where entry.keyID == keyID {
            stopRepeatTimer(for: entry.touchID)
        }
    }

    private func collectKeyRects() -> [KeyHitRect<ObjectIdentifier>] {
        if layoutCacheValid, !cachedRects.isEmpty {
            return cachedRects
        }
        var rects: [KeyHitRect<ObjectIdentifier>] = []
        var map: [ObjectIdentifier: UIButton] = [:]
        func walk(_ view: UIView) {
            if view.isHidden || view.alpha < 0.01 { return }
            if let button = view as? UIButton,
               button.isEnabled,
               button.accessibilityTraits.contains(.keyboardKey) {
                let frame = button.convert(button.bounds, to: self)
                if !frame.isEmpty {
                    let id = ObjectIdentifier(button)
                    map[id] = button
                    rects.append(KeyHitRect(id: id, frame: frame))
                }
                return
            }
            for sub in view.subviews { walk(sub) }
        }
        for sub in subviews { walk(sub) }
        buttonByID = map
        cachedRects = rects
        layoutCacheValid = !rects.isEmpty
        return rects
    }
}
