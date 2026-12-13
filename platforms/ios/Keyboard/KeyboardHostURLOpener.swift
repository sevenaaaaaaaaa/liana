import ObjectiveC
import UIKit

/// 键盘扩展安全跳转宿主 App（`liana://...`）的跨版本兼容工具。
///
/// 为什么不能直接调旧代码里的 `extensionContext?.open(url)` 或 `perform(#selector(openURL:))`：
/// 1. Apple 官方仅支持 Today Extension 使用 `NSExtensionContext.open(_:completionHandler:)`，
///    在 Keyboard Extension 中它常直接返回 `false`，且回调线程不保证在主线程；
/// 2. iOS 18+ 已移除旧版无参数 `UIApplication.openURL(_:)`，继续通过 `perform` 调用会失败甚至崩溃；
/// 3. 本工具统一：
///    - 先校验 `HostURLOpenPolicy`（白名单 scheme + `hasFullAccess`）；
///    - 始终在主线程运行与回调；
///    - 优先通过响应链找到支持现代三参方法 `open(_:options:completionHandler:)` 的 responder，
///      使用 Objective-C Runtime 校验 IMP 后按严格 C 函数签名安全调用；
///    - 找不到时平滑降级到 `extensionContext?.open(url)`（强制主线程回调），任何版本均不闪退。
enum KeyboardHostURLOpener {
    private typealias OpenURLOptionsIMP = @convention(c) (
        AnyObject,
        Selector,
        NSURL,
        NSDictionary,
        @escaping @convention(block) (Bool) -> Void
    ) -> Void

    static func open(
        urlString: String,
        from controller: UIInputViewController,
        completion: @escaping (Bool) -> Void
    ) {
        let deliver: (Bool) -> Void = { ok in
            if Thread.isMainThread {
                completion(ok)
            } else {
                DispatchQueue.main.async { completion(ok) }
            }
        }

        let run = {
            let decision = HostURLOpenPolicy.evaluate(
                urlString: urlString,
                hasFullAccess: controller.hasFullAccess
            )
            guard case .allow(let url) = decision else {
                deliver(false)
                return
            }

            if tryOpenViaResponderChain(url, startingAt: controller, completion: deliver) {
                return
            }

            guard let context = controller.extensionContext else {
                deliver(false)
                return
            }
            context.open(url) { opened in
                deliver(opened)
            }
        }

        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    private static func tryOpenViaResponderChain(
        _ url: URL,
        startingAt start: UIResponder,
        completion: @escaping (Bool) -> Void
    ) -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var current: UIResponder? = start
        var steps = 0
        while let responder = current, steps < 32 {
            steps += 1
            if responder.responds(to: selector),
               let cls: AnyClass = object_getClass(responder),
               let method = class_getInstanceMethod(cls, selector) {
                let imp = method_getImplementation(method)
                let fn = unsafeBitCast(imp, to: OpenURLOptionsIMP.self)
                fn(responder, selector, url as NSURL, NSDictionary(), { opened in
                    completion(opened)
                })
                return true
            }
            current = responder.next
        }
        return false
    }
}
