import Foundation

/// 命令行逻辑测试的 MobileWord 替身：正式定义在 KeyboardPayload.swift（依赖 UIKit），
/// swiftc 直编的测试编不进它，用同签名最小结构体代替。
/// 只给 test-logic.sh 的 t9-refresh-raw 一个测试编译；不要加进 App/键盘 target
///（那边用 KeyboardPayload.swift 的正式定义），也不要和内嵌替身的测试同编译单元。
struct MobileWord: Codable, Equatable {
    var word: String
    var code: String
    var frequency: Int = 1000
    var kind: String = "pinyin"
    var reading: String? = nil
}
