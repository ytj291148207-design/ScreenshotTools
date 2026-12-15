import Foundation

/// All user-facing strings, in English and Japanese: the same texts as the web package (`image-markup-kit`).
/// The editor holds one table (`EditorStore.strings`), picked by `MarkupEditorConfiguration.locale`.
struct Strings: Sendable {
    let locale: MarkupLocale

    init(locale: MarkupLocale) {
        self.locale = locale
    }

    static let english = Strings(locale: .english)
    static let japanese = Strings(locale: .japanese)
    static let chinese = Strings(locale: .chinese)

    private func text(_ english: String, _ japanese: String) -> String {
        switch locale {
        case .english: return english
        case .japanese: return japanese
        case .chinese: return Strings.zh[english] ?? english
        }
    }

    /// Chinese translations keyed by the English text.
    static let zh: [String: String] = [
        "Cancel": "取消", "Done": "完成", "Undo": "撤销", "Redo": "重做",
        "Markup": "标注", "Board": "画板",
        "Discard changes?": "放弃修改？", "Your markup will not be saved.": "你的标注不会被保存。",
        "Discard": "放弃", "Keep Editing": "继续编辑",
        "Exporting…": "正在导出…", "Could not save the image.": "无法保存图片。",
        "Delete": "删除", "Duplicate": "复制", "Bring to Front": "置于顶层", "Send to Back": "置于底层",
        "Lock": "锁定", "Unlock": "解锁", "Change Style": "修改样式", "Move": "移动", "Resize": "缩放",
        "Rotate": "旋转", "Adjust Tail": "调整气泡尾巴", "Draw": "绘制", "Highlight": "荧光笔",
        "Add Shape": "添加形状", "Add Arrow": "添加箭头", "Move Endpoint": "移动端点",
        "Add Polyline": "添加折线", "Add Curve": "添加曲线", "Add Point": "添加点", "Move Point": "移动点",
        "Delete Point": "删除点", "Close Shape": "闭合形状", "Open Shape": "打开形状",
        "Add Text": "添加文字", "Edit Text": "编辑文字", "Erase": "擦除", "Arrange": "排列",
        "Add Images": "添加图片", "Select": "选择", "Sketch": "涂鸦", "Shapes": "形状",
        "Arrow / Line": "箭头 / 线", "Polyline": "折线", "Curve": "曲线", "Lines": "线条",
        "Text": "文字", "Note": "便签", "Eraser": "橡皮擦", "Mosaic": "打码", "Magnifier": "放大镜",
        "Add Mosaic": "添加打码", "Add Magnifier": "添加放大镜", "Mosaic Strength": "打码强度", "Zoom": "放大倍数",
        "Shape Style": "样式", "Border Color": "描边颜色", "Fill Color": "填充颜色", "Text Style": "文字样式",
        "Photo Library": "相册", "Camera": "相机", "Row": "横排", "Column": "竖排", "Grid": "网格",
        "Tidy Up": "整理", "Zoom to Fit": "适应屏幕",
        "Square": "正方形", "Rectangle": "矩形", "Rounded Rectangle": "圆角矩形", "Circle": "圆形",
        "Oval": "椭圆", "Triangle": "三角形", "Diamond": "菱形", "Star": "五角星", "Pentagon": "五边形",
        "Speech Bubble": "气泡", "Highlight Box": "高亮框",
        "Finish": "完成", "Line Width": "线条粗细", "Line Style": "线型", "Solid": "实线", "Dashed": "虚线",
        "Dotted": "点线", "Arrowheads": "箭头", "Opacity": "不透明度", "Corners": "圆角", "Shadow": "阴影",
        "None": "无", "Custom…": "自定义…", "Font": "字体", "Size": "字号", "Smaller": "缩小", "Larger": "放大",
        "Bold": "粗体", "Italic": "斜体", "Alignment": "对齐", "Text Color": "文字颜色",
        "System": "系统", "Rounded": "圆体", "Serif": "衬线", "Mono": "等宽",
        "Hiragino Sans": "黑体", "Hiragino Mincho": "明朝",
        "Spotlight": "高亮", "Add Spotlight": "添加高亮", "Highlight Strength": "高亮程度",
    ]

    // Navigation
    var cancel: String { text("Cancel", "キャンセル") }
    var done: String { text("Done", "完了") }
    var undo: String { text("Undo", "取り消す") }
    var redo: String { text("Redo", "やり直す") }
    var titleImage: String { text("Markup", "マークアップ") }
    var titleBoard: String { text("Board", "ボード") }
    var discardTitle: String { text("Discard changes?", "変更を破棄しますか？") }
    var discardMessage: String { text("Your markup will not be saved.", "マークアップは保存されません。") }
    var discard: String { text("Discard", "破棄") }
    var keepEditing: String { text("Keep Editing", "編集を続ける") }
    var exporting: String { text("Exporting…", "書き出し中…") }
    var exportFailed: String { text("Could not save the image.", "画像を保存できませんでした。") }

    // Undo action names
    var actionDelete: String { text("Delete", "削除") }
    var actionDuplicate: String { text("Duplicate", "複製") }
    var actionBringToFront: String { text("Bring to Front", "最前面へ移動") }
    var actionSendToBack: String { text("Send to Back", "最背面へ移動") }
    var actionLock: String { text("Lock", "ロック") }
    var actionUnlock: String { text("Unlock", "ロック解除") }
    var actionStyle: String { text("Change Style", "スタイルの変更") }
    var actionMove: String { text("Move", "移動") }
    var actionResize: String { text("Resize", "サイズ変更") }
    var actionRotate: String { text("Rotate", "回転") }
    var actionAdjustTail: String { text("Adjust Tail", "しっぽの調整") }
    var actionDraw: String { text("Draw", "描画") }
    var actionHighlight: String { text("Highlight", "ハイライト") }
    var actionAddShape: String { text("Add Shape", "図形の追加") }
    var actionAddArrow: String { text("Add Arrow", "矢印の追加") }
    var actionMoveEndpoint: String { text("Move Endpoint", "端点の移動") }
    var actionAddPolyline: String { text("Add Polyline", "折れ線の追加") }
    var actionAddCurve: String { text("Add Curve", "曲線の追加") }
    var actionAddPoint: String { text("Add Point", "点の追加") }
    var actionMovePoint: String { text("Move Point", "点の移動") }
    var actionDeletePoint: String { text("Delete Point", "点の削除") }
    var actionCloseShape: String { text("Close Shape", "図形を閉じる") }
    var actionOpenShape: String { text("Open Shape", "図形を開く") }
    var actionAddText: String { text("Add Text", "テキストの追加") }
    var actionEditText: String { text("Edit Text", "テキストの編集") }
    var actionErase: String { text("Erase", "消去") }
    var actionArrange: String { text("Arrange", "整列") }
    var actionAddImages: String { text("Add Images", "画像の追加") }

    // Tools
    var toolSelect: String { text("Select", "選択") }
    var toolSketch: String { text("Sketch", "スケッチ") }
    var toolHighlight: String { text("Highlight", "ハイライト") }
    var toolSpotlight: String { text("Spotlight", "スポットライト") }
    var actionAddSpotlight: String { text("Add Spotlight", "スポットライトの追加") }
    var spotlightStrength: String { text("Highlight Strength", "ハイライトの強さ") }
    var toolShapes: String { text("Shapes", "図形") }
    var toolArrow: String { text("Arrow / Line", "矢印 / 線") }
    var toolPolyline: String { text("Polyline", "折れ線") }
    var toolCurve: String { text("Curve", "曲線") }
    var toolLines: String { text("Lines", "線") }
    var toolText: String { text("Text", "テキスト") }
    var toolNote: String { text("Note", "メモ") }
    var toolEraser: String { text("Eraser", "消しゴム") }
    var toolMosaic: String { text("Mosaic", "モザイク") }
    var toolMagnifier: String { text("Magnifier", "虫眼鏡") }
    var actionAddMosaic: String { text("Add Mosaic", "モザイクの追加") }
    var actionAddMagnifier: String { text("Add Magnifier", "虫眼鏡の追加") }
    var mosaicStrength: String { text("Mosaic Strength", "モザイクの強さ") }
    var magnifierZoom: String { text("Zoom", "倍率") }
    var shapeStyle: String { text("Shape Style", "図形のスタイル") }
    var borderColor: String { text("Border Color", "枠線の色") }
    var fillColor: String { text("Fill Color", "塗りつぶしの色") }
    var textStyle: String { text("Text Style", "テキストのスタイル") }
    var addImages: String { text("Add Images", "画像を追加") }
    var photoLibrary: String { text("Photo Library", "写真を選択") }
    var camera: String { text("Camera", "カメラ") }
    var arrange: String { text("Arrange", "整列") }
    var arrangeRow: String { text("Row", "横に並べる") }
    var arrangeColumn: String { text("Column", "縦に並べる") }
    var arrangeGrid: String { text("Grid", "グリッド") }
    var arrangeTidy: String { text("Tidy Up", "整頓") }
    var zoomToFit: String { text("Zoom to Fit", "全体を表示") }

    // Shapes
    func shapeName(_ kind: ShapeKind, lockAspect: Bool) -> String {
        switch (kind, lockAspect) {
        case (.rectangle, true): return text("Square", "正方形")
        case (.rectangle, false): return text("Rectangle", "長方形")
        case (.roundedRectangle, _): return text("Rounded Rectangle", "角丸長方形")
        case (.ellipse, true): return text("Circle", "円")
        case (.ellipse, false): return text("Oval", "楕円")
        case (.triangle, _): return text("Triangle", "三角形")
        case (.diamond, _): return text("Diamond", "ひし形")
        case (.star, _): return text("Star", "星")
        case (.pentagon, _): return text("Pentagon", "五角形")
        case (.speechBubble, _): return text("Speech Bubble", "吹き出し")
        case (.highlightBox, _): return text("Highlight Box", "ハイライトボックス")
        }
    }

    // Selection action bar
    var editText: String { text("Edit Text", "テキストを編集") }
    var duplicate: String { text("Duplicate", "複製") }
    var bringToFront: String { text("Bring to Front", "最前面へ") }
    var sendToBack: String { text("Send to Back", "最背面へ") }
    var lock: String { text("Lock", "ロック") }
    var unlock: String { text("Unlock", "ロック解除") }
    var delete: String { text("Delete", "削除") }
    var finishPath: String { text("Finish", "完了") }
    var closeShape: String { text("Close Shape", "図形を閉じる") }
    var openShape: String { text("Open Shape", "図形を開く") }
    var deletePoint: String { text("Delete Point", "点を削除") }

    // Panels
    var lineWidth: String { text("Line Width", "線の太さ") }
    var lineStyle: String { text("Line Style", "線の種類") }
    var solid: String { text("Solid", "実線") }
    var dashed: String { text("Dashed", "破線") }
    var dotted: String { text("Dotted", "点線") }
    var arrowheads: String { text("Arrowheads", "矢印") }
    var opacity: String { text("Opacity", "不透明度") }
    var cornerRadius: String { text("Corners", "角の丸み") }
    var shadow: String { text("Shadow", "影") }
    var noColor: String { text("None", "なし") }
    var customColor: String { text("Custom…", "カスタム…") }
    var font: String { text("Font", "フォント") }
    var fontSize: String { text("Size", "サイズ") }
    var smaller: String { text("Smaller", "小さく") }
    var larger: String { text("Larger", "大きく") }
    var bold: String { text("Bold", "太字") }
    var italic: String { text("Italic", "斜体") }
    var alignment: String { text("Alignment", "配置") }
    var textColor: String { text("Text Color", "文字の色") }

    func fontFamilyName(_ family: FontFamily) -> String {
        switch family {
        case .system: return text("System", "システム")
        case .rounded: return text("Rounded", "ラウンド")
        case .serif: return text("Serif", "セリフ")
        case .monospaced: return text("Mono", "等幅")
        case .hiraginoSans: return text("Hiragino Sans", "ゴシック")
        case .hiraginoMincho: return text("Hiragino Mincho", "明朝")
        }
    }
}
