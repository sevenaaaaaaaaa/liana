import UIKit

final class KeyboardInputView: UIInputView {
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
