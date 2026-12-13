import UIKit

final class KeyboardInputView: UIInputView, UIInputViewAudioFeedback {
    /// 遵循 Apple 官方键盘按键音规范：返回 `true` 允许通过 `UIDevice.current.playInputClick()` 播放清脆系统按键音。
    var enableInputClicksWhenVisible: Bool { true }

    var requestedHeight: CGFloat = 257 {
        didSet { if abs(oldValue - requestedHeight) > 0.5 { invalidateIntrinsicContentSize() } }
    }
    override init(frame: CGRect, inputViewStyle: UIInputView.Style) {
        super.init(frame: frame, inputViewStyle: inputViewStyle)
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
    }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: requestedHeight) }
    override func systemLayoutSizeFitting(_ targetSize: CGSize) -> CGSize {
        CGSize(width: targetSize.width, height: requestedHeight)
    }
}
