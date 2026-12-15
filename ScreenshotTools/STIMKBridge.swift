import UIKit

@MainActor
@objc(STIMKBridge)
public final class STIMKBridge: NSObject, MarkupEditorDelegate {
    private var onFinish: ((UIImage) -> Void)?
    private var onCancel: (() -> Void)?
    private static var active: STIMKBridge?

    @objc(makeEditorWithImage:onFinish:onCancel:)
    public static func makeEditor(
        with image: UIImage,
        onFinish: @escaping (UIImage) -> Void,
        onCancel: @escaping () -> Void
    ) -> UIViewController {
        let bridge = STIMKBridge()
        bridge.onFinish = onFinish
        bridge.onCancel = onCancel
        var configuration = MarkupEditorConfiguration()
        configuration.locale = .chinese
        configuration.navigationTexts = MarkupNavigationTexts(
            done: "完成",
            cancel: "取消",
            discardTitle: "放弃修改？",
            discardMessage: "修改不会保存。",
            discard: "放弃",
            keepEditing: "继续编辑"
        )
        configuration.exportOptions = MarkupExportOptions(format: .png)
        configuration.features = .all
        guard let editor = try? MarkupEditorViewController(image: image, configuration: configuration) else {
            return UIViewController()
        }
        editor.delegate = bridge
        let navigation = editor.embeddedInNavigationController()
        navigation.modalPresentationStyle = .overFullScreen
        active = bridge
        return navigation
    }

    public func markupEditor(_ editor: MarkupEditorViewController, didFinishWith result: MarkupResult) {
        let finish = onFinish
        clear()
        finish?(result.image)
    }

    public func markupEditorDidCancel(_ editor: MarkupEditorViewController) {
        let cancel = onCancel
        clear()
        cancel?()
    }

    public func markupEditor(_ editor: MarkupEditorViewController, didFailWith error: Error) {
        let cancel = onCancel
        clear()
        cancel?()
    }

    private func clear() {
        onFinish = nil
        onCancel = nil
        if STIMKBridge.active === self { STIMKBridge.active = nil }
    }
}
