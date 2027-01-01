// SPDX-License-Identifier: BSD-2-Clause-Patent
// 原生 AppKit / CoreGraphics 中文 T9 九宫格触控键盘视图
// 支持：3x3 中文拼音九宫格、左侧智能标点/拼音音节栏（可滑动筛选）、3x3 大数字键盘、多页标点键盘、
//       长按连删、长按收起弹模式菜单、悬浮窗底部拖动 Grabber、平板直触(.direct)+鼠标双通道去重。

import AppKit
import QuartzCore

@MainActor
protocol OPDT9KeyboardViewDelegate: AnyObject {
    func t9ViewDidAppendDigit(_ digit: Character)
    func t9ViewDidAppendSeparator()
    func t9ViewDidBackspace()
    func t9ViewDidClear()
    func t9ViewDidCommitPrimaryOrSpace()
    func t9ViewDidCommitReturn()
    func t9ViewDidSelectSyllable(_ option: OPDT9SyllableOption)
    func t9ViewDidTypeText(_ text: String)
    func t9ViewDidRequestSwitchToQwerty()
    func t9ViewDidRequestEmoji()
    func t9ViewDidRequestDismiss()
    func t9ViewDidRequestModeMenu(anchorRectInScreen: NSRect)
    func t9ViewDidDragFloating(deltaScreen: NSPoint, ended: Bool)
}

@MainActor
private final class OPDT9DirectTouchGR: NSGestureRecognizer {
    var onDown: ((NSPoint) -> Void)?
    var onMove: ((NSPoint) -> Void)?
    var onUp: ((NSPoint, Bool) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [.direct]
        delaysPrimaryMouseButtonEvents = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func touchesBegan(with event: NSEvent) {
        guard let v = view, let t = event.touches(matching: .began, in: v).first else { return }
        onDown?(t.location(in: v))
        if state == .possible { state = .began }
    }

    override func touchesMoved(with event: NSEvent) {
        guard let v = view, let t = event.touches(matching: .moved, in: v).first else { return }
        onMove?(t.location(in: v))
        if state == .began || state == .changed { state = .changed }
    }

    override func touchesEnded(with event: NSEvent) {
        guard let v = view, let t = event.touches(matching: .ended, in: v).first else {
            onUp?(.zero, true)
            state = .ended
            return
        }
        onUp?(t.location(in: v), false)
        state = .ended
    }

    override func touchesCancelled(with event: NSEvent) {
        onUp?(.zero, true)
        state = .cancelled
    }
}

@MainActor
final class OPDT9KeyboardView: NSView {
    enum SubLayer: Int {
        case pinyin = 0
        case numbers = 1
        case symbols = 2
    }

    private enum KeyKind: Equatable {
        case t9Digit(Character, String)   // 2..9 + 字母提示
        case t9Key1                       // 1 键（有输入时分词，空输入切标点）
        case literal(String)
        case backspace
        case clear
        case emoji
        case spaceOrCommit
        case returnOrCommit
        case switchLayer(SubLayer)
        case switchSymbolPage(Int)
        case switchToQwerty
        case dismiss
    }

    private enum KeyVisualStyle {
        case primary
        case function
        case accent
    }

    private struct KeyCell {
        let id: String
        let title: String
        let subtitle: String?
        let symbolName: String?
        let kind: KeyKind
        let style: KeyVisualStyle
        let frame: NSRect
    }

    private struct LeftRailItem {
        let label: String
        let isHighlighted: Bool
        let syllable: OPDT9SyllableOption?
        let literalText: String?
        let symbolPage: Int?
        let frame: NSRect
    }

    weak var delegate: OPDT9KeyboardViewDelegate?

    var isDarkAppearance: Bool = true {
        didSet { if oldValue != isDarkAppearance { needsDisplay = true } }
    }
    var isFloating: Bool = false {
        didSet {
            if oldValue != isFloating {
                rebuildLayout()
            }
        }
    }
    var isComposing: Bool = false {
        didSet {
            if oldValue != isComposing {
                leftScrollOffsetY = 0
                rebuildLayout()
            }
        }
    }
    var syllables: [OPDT9SyllableOption] = [] {
        didSet {
            if oldValue != syllables {
                leftScrollOffsetY = 0
                rebuildLayout()
            }
        }
    }

    private var currentLayer: SubLayer = .pinyin {
        didSet {
            if oldValue != currentLayer {
                leftScrollOffsetY = 0
                rebuildLayout()
            }
        }
    }
    private var symbolPageIndex: Int = 0 {
        didSet {
            if oldValue != symbolPageIndex {
                rebuildLayout()
            }
        }
    }

    private static let idlePunctuations: [String] = [
        "，", "。", "？", "！", "、", "：", "；", "“", "”", "（", "）", "……"
    ]
    private static let symbolPages: [(name: String, keys: [String])] = [
        ("中文", ["，", "。", "？", "！", "、", "：", "；", "“", "”"]),
        ("括号", ["（", "）", "【", "】", "《", "》", "——", "……", "·"]),
        ("英文", [",", ".", "?", "!", "@", "#", "/", ":", "_"]),
        ("常用", ["~", "%", "&", "(", ")", "[", "]", "=", "¥"]),
    ]

    private var cells: [KeyCell] = []
    private var leftRailRect: NSRect = .zero
    private var leftItems: [LeftRailItem] = []
    private var leftContentHeight: CGFloat = 0
    private var leftScrollOffsetY: CGFloat = 0
    private var grabberRect: NSRect = .zero

    // 交互状态
    private var pressedKeyID: String?
    private var pressedLeftIndex: Int?
    private var isDraggingGrabber: Bool = false
    private var isDraggingLeftRail: Bool = false
    private var dragStartLocalPt: NSPoint = .zero
    private var dragLastScreenPt: NSPoint = .zero
    private var dragLastLocalY: CGFloat = 0
    private var lastDirectTouchTime: CFTimeInterval = 0

    // 长按定时器（退格连删 / 收起键长按弹模式菜单）
    private var repeatTimer: Timer?
    private var longPressTimer: Timer?
    private var longPressFired: Bool = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        allowedTouchTypes = [.direct]

        let gr = OPDT9DirectTouchGR()
        gr.onDown = { [weak self] pt in
            self?.lastDirectTouchTime = CACurrentMediaTime()
            self?.handlePointerDown(at: pt)
        }
        gr.onMove = { [weak self] pt in
            self?.lastDirectTouchTime = CACurrentMediaTime()
            self?.handlePointerMove(to: pt)
        }
        gr.onUp = { [weak self] pt, cancelled in
            self?.lastDirectTouchTime = CACurrentMediaTime()
            self?.handlePointerUp(at: pt, cancelled: cancelled)
        }
        addGestureRecognizer(gr)
        rebuildLayout()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func layout() {
        super.layout()
        rebuildLayout()
    }

    /// 供外层判断当前是否正停留在九宫格大数字页（安全输入框不打断用户输数字）
    var isNumbersLayer: Bool { currentLayer == .numbers }

    func resetToPinyinLayer() {
        if currentLayer != .pinyin {
            currentLayer = .pinyin
        }
    }

    func cancelActiveTimers() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        longPressTimer?.invalidate()
        longPressTimer = nil
        pressedKeyID = nil
        pressedLeftIndex = nil
        isDraggingGrabber = false
        isDraggingLeftRail = false
        needsDisplay = true
    }

    // MARK: - 布局计算

    private func rebuildLayout() {
        cells.removeAll(keepingCapacity: true)
        leftItems.removeAll(keepingCapacity: true)

        let w = bounds.width
        let h = bounds.height
        guard w > 40 && h > 40 else { return }

        let grabH: CGFloat = isFloating ? 20.0 : 0.0
        grabberRect = isFloating ? NSRect(x: 0, y: h - grabH, width: w, height: grabH) : .zero

        let padX: CGFloat = isFloating ? 5.0 : 8.0
        let padTop: CGFloat = 5.0
        let padBot: CGFloat = isFloating ? 2.0 : 7.0
        let gapX: CGFloat = isFloating ? 4.5 : 6.0
        let gapY: CGFloat = isFloating ? 4.5 : 6.0

        let usableW = w - padX * 2
        let usableH = h - grabH - padTop - padBot
        let rowH = floor((usableH - gapY * 3) / 4.0)

        // 5 列权重：左栏 | 格1 | 格2 | 格3 | 右功能栏
        let weights: [CGFloat] = [1.05, 1.45, 1.45, 1.45, 1.15]
        let totalWeight = weights.reduce(0, +)
        let colSpace = usableW - gapX * 4
        var colX: [CGFloat] = []
        var colW: [CGFloat] = []
        var cx = padX
        for (idx, wt) in weights.enumerated() {
            let cw = (idx == weights.count - 1) ? max(24, (padX + usableW) - cx) : floor(colSpace * wt / totalWeight)
            colX.append(cx)
            colW.append(cw)
            cx += cw + gapX
        }

        func rectFor(row: Int, col: Int) -> NSRect {
            let y = padTop + CGFloat(row) * (rowH + gapY)
            return NSRect(x: colX[col], y: y, width: colW[col], height: rowH)
        }

        // 左侧竖栏占据前 3 行（行 0..2），第 4 行列 0 是左下角「26键 / 返回」按钮
        let leftH = rowH * 3 + gapY * 2
        leftRailRect = NSRect(x: colX[0], y: padTop, width: colW[0], height: leftH)
        buildLeftRailItems()

        // 构建中间 3×3（行 0..2, 列 1..3）
        switch currentLayer {
        case .pinyin:
            let k1Sub = isComposing ? "分词" : "，。？"
            cells.append(KeyCell(id: "t9_1", title: k1Sub, subtitle: "1", symbolName: nil, kind: .t9Key1, style: .primary, frame: rectFor(row: 0, col: 1)))
            let grid: [(Int, Int, Character, String)] = [
                (0, 2, "2", "ABC"),  (0, 3, "3", "DEF"),
                (1, 1, "4", "GHI"),  (1, 2, "5", "JKL"),  (1, 3, "6", "MNO"),
                (2, 1, "7", "PQRS"), (2, 2, "8", "TUV"),  (2, 3, "9", "WXYZ"),
            ]
            for (r, c, d, letters) in grid {
                cells.append(KeyCell(
                    id: "t9_\(d)",
                    title: letters,
                    subtitle: String(d),
                    symbolName: nil,
                    kind: .t9Digit(d, letters),
                    style: .primary,
                    frame: rectFor(row: r, col: c)
                ))
            }

            // 底行（行 3）
            cells.append(KeyCell(id: "to_qwerty", title: "26键", subtitle: nil, symbolName: nil, kind: .switchToQwerty, style: .function, frame: rectFor(row: 3, col: 0)))
            cells.append(KeyCell(id: "to_sym", title: "符号", subtitle: nil, symbolName: nil, kind: .switchLayer(.symbols), style: .function, frame: rectFor(row: 3, col: 1)))
            cells.append(KeyCell(id: "space", title: isComposing ? "选词" : "空格", subtitle: nil, symbolName: nil, kind: .spaceOrCommit, style: .primary, frame: rectFor(row: 3, col: 2)))
            cells.append(KeyCell(id: "dismiss", title: "", subtitle: nil, symbolName: "keyboard.chevron.compact.down", kind: .dismiss, style: .function, frame: rectFor(row: 3, col: 3)))

            // 右侧功能列（列 4）
            cells.append(KeyCell(id: "bs", title: "", subtitle: nil, symbolName: "delete.left", kind: .backspace, style: .function, frame: rectFor(row: 0, col: 4)))
            if isComposing {
                cells.append(KeyCell(id: "clear", title: "重输", subtitle: nil, symbolName: nil, kind: .clear, style: .function, frame: rectFor(row: 1, col: 4)))
            } else {
                cells.append(KeyCell(id: "emoji", title: "", subtitle: nil, symbolName: "face.smiling", kind: .emoji, style: .function, frame: rectFor(row: 1, col: 4)))
            }
            cells.append(KeyCell(id: "to_num", title: "123", subtitle: nil, symbolName: nil, kind: .switchLayer(.numbers), style: .function, frame: rectFor(row: 2, col: 4)))
            cells.append(KeyCell(
                id: "ret",
                title: isComposing ? "确认" : "换行",
                subtitle: nil,
                symbolName: nil,
                kind: .returnOrCommit,
                style: .accent,
                frame: rectFor(row: 3, col: 4)
            ))

        case .numbers:
            let nums = [
                ["1", "2", "3"],
                ["4", "5", "6"],
                ["7", "8", "9"],
            ]
            for r in 0..<3 {
                for c in 0..<3 {
                    let s = nums[r][c]
                    cells.append(KeyCell(id: "num_\(s)", title: s, subtitle: nil, symbolName: nil, kind: .literal(s), style: .primary, frame: rectFor(row: r, col: c + 1)))
                }
            }
            cells.append(KeyCell(id: "back_py", title: "返回", subtitle: nil, symbolName: nil, kind: .switchLayer(.pinyin), style: .function, frame: rectFor(row: 3, col: 0)))
            cells.append(KeyCell(id: "num_dot", title: ".", subtitle: nil, symbolName: nil, kind: .literal("."), style: .primary, frame: rectFor(row: 3, col: 1)))
            cells.append(KeyCell(id: "num_0", title: "0", subtitle: nil, symbolName: nil, kind: .literal("0"), style: .primary, frame: rectFor(row: 3, col: 2)))
            cells.append(KeyCell(id: "dismiss", title: "", subtitle: nil, symbolName: "keyboard.chevron.compact.down", kind: .dismiss, style: .function, frame: rectFor(row: 3, col: 3)))

            cells.append(KeyCell(id: "bs", title: "", subtitle: nil, symbolName: "delete.left", kind: .backspace, style: .function, frame: rectFor(row: 0, col: 4)))
            cells.append(KeyCell(id: "num_colon", title: ":", subtitle: nil, symbolName: nil, kind: .literal(":"), style: .function, frame: rectFor(row: 1, col: 4)))
            cells.append(KeyCell(id: "to_sym", title: "符号", subtitle: nil, symbolName: nil, kind: .switchLayer(.symbols), style: .function, frame: rectFor(row: 2, col: 4)))
            cells.append(KeyCell(id: "ret", title: "换行", subtitle: nil, symbolName: nil, kind: .returnOrCommit, style: .accent, frame: rectFor(row: 3, col: 4)))

        case .symbols:
            let pageIdx = min(max(symbolPageIndex, 0), Self.symbolPages.count - 1)
            let syms = Self.symbolPages[pageIdx].keys
            for i in 0..<min(9, syms.count) {
                let r = i / 3
                let c = i % 3
                let s = syms[i]
                cells.append(KeyCell(id: "sym_\(pageIdx)_\(i)", title: s, subtitle: nil, symbolName: nil, kind: .literal(s), style: .primary, frame: rectFor(row: r, col: c + 1)))
            }
            cells.append(KeyCell(id: "back_py", title: "返回", subtitle: nil, symbolName: nil, kind: .switchLayer(.pinyin), style: .function, frame: rectFor(row: 3, col: 0)))
            cells.append(KeyCell(id: "to_num", title: "123", subtitle: nil, symbolName: nil, kind: .switchLayer(.numbers), style: .function, frame: rectFor(row: 3, col: 1)))
            cells.append(KeyCell(id: "space", title: "空格", subtitle: nil, symbolName: nil, kind: .spaceOrCommit, style: .primary, frame: rectFor(row: 3, col: 2)))
            cells.append(KeyCell(id: "dismiss", title: "", subtitle: nil, symbolName: "keyboard.chevron.compact.down", kind: .dismiss, style: .function, frame: rectFor(row: 3, col: 3)))

            cells.append(KeyCell(id: "bs", title: "", subtitle: nil, symbolName: "delete.left", kind: .backspace, style: .function, frame: rectFor(row: 0, col: 4)))
            cells.append(KeyCell(id: "to_qwerty", title: "26键", subtitle: nil, symbolName: nil, kind: .switchToQwerty, style: .function, frame: rectFor(row: 1, col: 4)))
            cells.append(KeyCell(id: "back_py2", title: "九键", subtitle: nil, symbolName: nil, kind: .switchLayer(.pinyin), style: .function, frame: rectFor(row: 2, col: 4)))
            cells.append(KeyCell(id: "ret", title: "换行", subtitle: nil, symbolName: nil, kind: .returnOrCommit, style: .accent, frame: rectFor(row: 3, col: 4)))
        }

        needsDisplay = true
    }

    private func buildLeftRailItems() {
        leftItems.removeAll(keepingCapacity: true)
        let visibleSlots: CGFloat = 4.0
        let itemH = floor(leftRailRect.height / visibleSlots)
        guard itemH > 12 else { return }

        switch currentLayer {
        case .pinyin:
            if isComposing && !syllables.isEmpty {
                for (i, opt) in syllables.enumerated() {
                    let r = NSRect(x: 0, y: CGFloat(i) * itemH, width: leftRailRect.width, height: itemH)
                    leftItems.append(LeftRailItem(
                        label: opt.displayLabel,
                        isHighlighted: opt.isLocked,
                        syllable: opt,
                        literalText: nil,
                        symbolPage: nil,
                        frame: r
                    ))
                }
            } else {
                for (i, p) in Self.idlePunctuations.enumerated() {
                    let r = NSRect(x: 0, y: CGFloat(i) * itemH, width: leftRailRect.width, height: itemH)
                    leftItems.append(LeftRailItem(
                        label: p,
                        isHighlighted: false,
                        syllable: nil,
                        literalText: p,
                        symbolPage: nil,
                        frame: r
                    ))
                }
            }

        case .numbers:
            let ops = ["+", "-", "*", "/"]
            for (i, op) in ops.enumerated() {
                let r = NSRect(x: 0, y: CGFloat(i) * itemH, width: leftRailRect.width, height: itemH)
                leftItems.append(LeftRailItem(label: op, isHighlighted: false, syllable: nil, literalText: op, symbolPage: nil, frame: r))
            }

        case .symbols:
            for (i, page) in Self.symbolPages.enumerated() {
                let r = NSRect(x: 0, y: CGFloat(i) * itemH, width: leftRailRect.width, height: itemH)
                leftItems.append(LeftRailItem(label: page.name, isHighlighted: i == symbolPageIndex, syllable: nil, literalText: nil, symbolPage: i, frame: r))
            }
        }

        leftContentHeight = CGFloat(leftItems.count) * itemH
        let maxScroll = max(0, leftContentHeight - leftRailRect.height)
        leftScrollOffsetY = min(max(leftScrollOffsetY, 0), maxScroll)
    }

    // MARK: - CoreGraphics 渲染

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let radius: CGFloat = isFloating ? 7.5 : 9.0

        // 1. 绘制左侧智能竖栏槽（带独立圆角背景和裁剪滚动）
        drawLeftRail(in: ctx, radius: radius)

        // 2. 绘制所有常规与功能按键
        for cell in cells {
            let pressed = (pressedKeyID == cell.id)
            drawKeyCell(cell, pressed: pressed, radius: radius, in: ctx)
        }

        // 3. 悬浮模式底部拖动 Grabber 条
        if isFloating && !grabberRect.isEmpty {
            let gw: CGFloat = 46.0
            let gh: CGFloat = 4.5
            let gr = NSRect(
                x: round(grabberRect.midX - gw * 0.5),
                y: round(grabberRect.midY - gh * 0.5),
                width: gw,
                height: gh
            )
            let path = CGPath(roundedRect: gr, cornerWidth: gh * 0.5, cornerHeight: gh * 0.5, transform: nil)
            let col = isDarkAppearance
                ? NSColor(white: 1.0, alpha: isDraggingGrabber ? 0.65 : 0.34).cgColor
                : NSColor(white: 0.0, alpha: isDraggingGrabber ? 0.45 : 0.22).cgColor
            ctx.setFillColor(col)
            ctx.addPath(path)
            ctx.fillPath()
        }
    }

    private func drawLeftRail(in ctx: CGContext, radius: CGFloat) {
        guard !leftRailRect.isEmpty else { return }
        let railBg = isDarkAppearance
            ? NSColor(white: 0.22, alpha: 0.72).cgColor
            : NSColor(white: 0.84, alpha: 0.76).cgColor
        let railPath = CGPath(roundedRect: leftRailRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.addPath(railPath)
        ctx.setFillColor(railBg)
        ctx.fillPath()

        ctx.addPath(railPath)
        ctx.clip()

        let sepColor = isDarkAppearance
            ? NSColor(white: 1.0, alpha: 0.09).cgColor
            : NSColor(white: 0.0, alpha: 0.08).cgColor
        let textColor = isDarkAppearance ? NSColor(white: 0.96, alpha: 0.96) : NSColor(white: 0.12, alpha: 0.96)
        let font = NSFont.systemFont(ofSize: isFloating ? 14.5 : 16.5, weight: .medium)

        for (idx, item) in leftItems.enumerated() {
            let drawRect = NSRect(
                x: leftRailRect.minX,
                y: leftRailRect.minY + item.frame.minY - leftScrollOffsetY,
                width: leftRailRect.width,
                height: item.frame.height
            )
            if drawRect.maxY < leftRailRect.minY || drawRect.minY > leftRailRect.maxY { continue }

            let isPressed = (pressedLeftIndex == idx)
            if item.isHighlighted {
                let hiRect = drawRect.insetBy(dx: 3, dy: 2.5)
                let hiPath = CGPath(roundedRect: hiRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
                ctx.setFillColor(NSColor.systemBlue.withAlphaComponent(isPressed ? 0.95 : 0.82).cgColor)
                ctx.addPath(hiPath)
                ctx.fillPath()
            } else if isPressed {
                let hiRect = drawRect.insetBy(dx: 2, dy: 2)
                let hiPath = CGPath(roundedRect: hiRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
                let pCol = isDarkAppearance ? NSColor(white: 1.0, alpha: 0.22).cgColor : NSColor(white: 0.0, alpha: 0.12).cgColor
                ctx.setFillColor(pCol)
                ctx.addPath(hiPath)
                ctx.fillPath()
            }

            if idx > 0 {
                ctx.setFillColor(sepColor)
                ctx.fill(CGRect(x: drawRect.minX + 8, y: drawRect.minY, width: drawRect.width - 16, height: 0.5))
            }

            let fg = item.isHighlighted ? NSColor.white : textColor
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
            let str = item.label as NSString
            let sz = str.size(withAttributes: attrs)
            let pt = NSPoint(
                x: round(drawRect.midX - sz.width * 0.5),
                y: round(drawRect.midY - sz.height * 0.5)
            )
            str.draw(at: pt, withAttributes: attrs)
        }
        ctx.restoreGState()
    }

    private func drawKeyCell(_ cell: KeyCell, pressed: Bool, radius: CGFloat, in ctx: CGContext) {
        let r = cell.frame
        let fill: NSColor
        let fg: NSColor
        let subFg: NSColor

        switch cell.style {
        case .primary:
            if isDarkAppearance {
                fill = pressed ? NSColor(white: 0.52, alpha: 0.95) : NSColor(white: 0.34, alpha: 0.86)
                fg = NSColor(white: 0.98, alpha: 1.0)
                subFg = NSColor(white: 0.78, alpha: 0.85)
            } else {
                fill = pressed ? NSColor(white: 0.82, alpha: 0.98) : NSColor(white: 1.0, alpha: 0.94)
                fg = NSColor(white: 0.08, alpha: 1.0)
                subFg = NSColor(white: 0.42, alpha: 0.90)
            }
        case .function:
            if isDarkAppearance {
                fill = pressed ? NSColor(white: 0.42, alpha: 0.92) : NSColor(white: 0.22, alpha: 0.78)
                fg = NSColor(white: 0.94, alpha: 0.96)
                subFg = NSColor(white: 0.72, alpha: 0.85)
            } else {
                fill = pressed ? NSColor(white: 0.76, alpha: 0.96) : NSColor(white: 0.84, alpha: 0.82)
                fg = NSColor(white: 0.14, alpha: 0.96)
                subFg = NSColor(white: 0.40, alpha: 0.90)
            }
        case .accent:
            let alpha: CGFloat = pressed ? 0.78 : 0.94
            fill = NSColor.systemBlue.withAlphaComponent(alpha)
            fg = NSColor.white
            subFg = NSColor(white: 1.0, alpha: 0.85)
        }

        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        // 轻微阴影（原生键帽立体感）
        let shadowRect = CGRect(x: r.minX, y: r.maxY - 1.0, width: r.width, height: 1.5)
        ctx.setFillColor(NSColor(white: 0.0, alpha: isDarkAppearance ? 0.30 : 0.16).cgColor)
        ctx.addPath(CGPath(roundedRect: shadowRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()

        // 顶部 0.5pt 高光线
        ctx.setStrokeColor(NSColor(white: 1.0, alpha: isDarkAppearance ? 0.13 : 0.55).cgColor)
        ctx.setLineWidth(0.6)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        // 绘制图标或文字
        if let sym = cell.symbolName,
           let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: cell.id) {
            let ptSize: CGFloat = isFloating ? 16.5 : 19.5
            let cfg = NSImage.SymbolConfiguration(pointSize: ptSize, weight: .medium)
            let img = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            let tinted = NSImage(size: img.size, flipped: false) { rect in
                img.draw(in: rect)
                fg.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let drawR = NSRect(
                x: round(r.midX - tinted.size.width * 0.5),
                y: round(r.midY - tinted.size.height * 0.5),
                width: tinted.size.width,
                height: tinted.size.height
            )
            tinted.draw(in: drawR, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            return
        }

        if let sub = cell.subtitle, !sub.isEmpty {
            // 经典手机中文九宫格风格：上方柔和数字角标 + 中下方大号字母 (ABC / DEF ...)
            let subFont = NSFont.systemFont(ofSize: isFloating ? 10.5 : 11.5, weight: .semibold)
            let mainFont = NSFont.systemFont(
                ofSize: cell.title.count >= 4 ? (isFloating ? 15.0 : 18.0) : (isFloating ? 16.5 : 20.0),
                weight: .medium
            )
            let subAttrs: [NSAttributedString.Key: Any] = [.font: subFont, .foregroundColor: subFg]
            let mainAttrs: [NSAttributedString.Key: Any] = [.font: mainFont, .foregroundColor: fg]
            let subStr = sub as NSString
            let mainStr = cell.title as NSString
            let subSz = subStr.size(withAttributes: subAttrs)
            let mainSz = mainStr.size(withAttributes: mainAttrs)

            let totalH = subSz.height + mainSz.height - 2.0
            let startY = round(r.midY - totalH * 0.5)
            subStr.draw(at: NSPoint(x: round(r.midX - subSz.width * 0.5), y: startY), withAttributes: subAttrs)
            mainStr.draw(at: NSPoint(x: round(r.midX - mainSz.width * 0.5), y: startY + subSz.height - 2.0), withAttributes: mainAttrs)
        } else if !cell.title.isEmpty {
            let isLargeNum = (currentLayer == .numbers && cell.style == .primary)
            let fSize: CGFloat
            if isLargeNum {
                fSize = isFloating ? 20.0 : 24.0
            } else if cell.title.count == 1 {
                fSize = isFloating ? 17.0 : 20.0
            } else {
                fSize = isFloating ? 13.5 : 15.5
            }
            let mainFont = NSFont.systemFont(ofSize: fSize, weight: cell.style == .accent ? .semibold : .medium)
            let attrs: [NSAttributedString.Key: Any] = [.font: mainFont, .foregroundColor: fg]
            let str = cell.title as NSString
            let sz = str.size(withAttributes: attrs)
            str.draw(at: NSPoint(x: round(r.midX - sz.width * 0.5), y: round(r.midY - sz.height * 0.5)), withAttributes: attrs)
        }
    }

    // MARK: - 触控与鼠标事件处理（双通道去重）

    override func mouseDown(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        handlePointerDown(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        handlePointerMove(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        handlePointerUp(at: convert(event.locationInWindow, from: nil), cancelled: false)
    }

    private func screenPoint(for localPt: NSPoint) -> NSPoint {
        guard let win = window else { return localPt }
        let winPt = convert(localPt, to: nil)
        return win.convertPoint(toScreen: winPt)
    }

    private func hitTestKey(at pt: NSPoint) -> KeyCell? {
        for c in cells {
            if c.frame.contains(pt) { return c }
        }
        return nil
    }

    private func hitTestLeftIndex(at pt: NSPoint) -> Int? {
        guard leftRailRect.contains(pt) else { return nil }
        let localY = pt.y - leftRailRect.minY + leftScrollOffsetY
        for (idx, item) in leftItems.enumerated() {
            if localY >= item.frame.minY && localY < item.frame.maxY {
                return idx
            }
        }
        return nil
    }

    private func handlePointerDown(at pt: NSPoint) {
        cancelActiveTimers()
        longPressFired = false
        dragStartLocalPt = pt
        dragLastLocalY = pt.y
        dragLastScreenPt = screenPoint(for: pt)

        // 1. 悬浮拖动条检测
        if isFloating && grabberRect.contains(pt) {
            isDraggingGrabber = true
            needsDisplay = true
            return
        }

        // 2. 左侧智能竖栏检测
        if let lIdx = hitTestLeftIndex(at: pt) {
            pressedLeftIndex = lIdx
            isDraggingLeftRail = false
            needsDisplay = true
            return
        }

        // 3. 普通/功能键检测
        if let cell = hitTestKey(at: pt) {
            pressedKeyID = cell.id
            needsDisplay = true

            // 退格键长按连删
            if case .backspace = cell.kind {
                let capturedID = cell.id
                longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.pressedKeyID == capturedID else { return }
                        self.longPressFired = true
                        self.delegate?.t9ViewDidBackspace()
                        self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                            Task { @MainActor [weak self] in
                                guard let self, self.pressedKeyID == capturedID else { return }
                                self.delegate?.t9ViewDidBackspace()
                            }
                        }
                    }
                }
            } else if case .dismiss = cell.kind {
                // 收起键长按 0.38s 弹出停靠/悬浮/26键模式菜单
                let capturedID = cell.id
                let capturedFrame = cell.frame
                longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.pressedKeyID == capturedID, let win = self.window else { return }
                        self.longPressFired = true
                        self.pressedKeyID = nil
                        self.needsDisplay = true
                        let winR = self.convert(capturedFrame, to: nil)
                        let scrR = win.convertToScreen(winR)
                        self.delegate?.t9ViewDidRequestModeMenu(anchorRectInScreen: scrR)
                    }
                }
            }
        }
    }

    private func handlePointerMove(to pt: NSPoint) {
        if isDraggingGrabber {
            let scr = screenPoint(for: pt)
            let delta = NSPoint(x: scr.x - dragLastScreenPt.x, y: scr.y - dragLastScreenPt.y)
            dragLastScreenPt = scr
            if abs(delta.x) > 0.2 || abs(delta.y) > 0.2 {
                delegate?.t9ViewDidDragFloating(deltaScreen: delta, ended: false)
            }
            return
        }

        if pressedLeftIndex != nil {
            let dy = pt.y - dragLastLocalY
            dragLastLocalY = pt.y
            if !isDraggingLeftRail && abs(pt.y - dragStartLocalPt.y) > 8.0 && leftContentHeight > leftRailRect.height + 1 {
                isDraggingLeftRail = true
                pressedLeftIndex = nil
            }
            if isDraggingLeftRail {
                let maxScroll = max(0, leftContentHeight - leftRailRect.height)
                leftScrollOffsetY = min(max(leftScrollOffsetY - dy, 0), maxScroll)
                needsDisplay = true
            }
            return
        }
    }

    private func handlePointerUp(at pt: NSPoint, cancelled: Bool) {
        let wasGrabber = isDraggingGrabber
        let wasDraggingRail = isDraggingLeftRail
        let pLeft = pressedLeftIndex
        let pKeyID = pressedKeyID
        let wasLongPress = longPressFired

        repeatTimer?.invalidate()
        repeatTimer = nil
        longPressTimer?.invalidate()
        longPressTimer = nil
        isDraggingGrabber = false
        isDraggingLeftRail = false
        pressedLeftIndex = nil
        pressedKeyID = nil
        longPressFired = false
        needsDisplay = true

        if wasGrabber {
            delegate?.t9ViewDidDragFloating(deltaScreen: .zero, ended: true)
            return
        }
        guard !cancelled else { return }

        if let idx = pLeft, !wasDraggingRail, idx < leftItems.count {
            let item = leftItems[idx]
            if let syl = item.syllable {
                delegate?.t9ViewDidSelectSyllable(syl)
            } else if let text = item.literalText {
                delegate?.t9ViewDidTypeText(text)
            } else if let p = item.symbolPage {
                symbolPageIndex = p
            }
            return
        }

        guard let keyID = pKeyID, !wasLongPress else { return }
        // 允许手指轻微滑出（容差 14pt），更符合触屏打字宽容度
        guard let cell = cells.first(where: { $0.id == keyID }) else { return }
        if !cell.frame.insetBy(dx: -14, dy: -14).contains(pt) { return }

        triggerCell(cell)
    }

    private func triggerCell(_ cell: KeyCell) {
        switch cell.kind {
        case .t9Digit(let d, _):
            delegate?.t9ViewDidAppendDigit(d)
        case .t9Key1:
            if isComposing {
                delegate?.t9ViewDidAppendSeparator()
            } else {
                currentLayer = .symbols
            }
        case .literal(let s):
            delegate?.t9ViewDidTypeText(s)
        case .backspace:
            delegate?.t9ViewDidBackspace()
        case .clear:
            delegate?.t9ViewDidClear()
        case .emoji:
            delegate?.t9ViewDidRequestEmoji()
        case .spaceOrCommit:
            delegate?.t9ViewDidCommitPrimaryOrSpace()
        case .returnOrCommit:
            delegate?.t9ViewDidCommitReturn()
        case .switchLayer(let target):
            currentLayer = target
        case .switchSymbolPage(let p):
            symbolPageIndex = p
        case .switchToQwerty:
            delegate?.t9ViewDidRequestSwitchToQwerty()
        case .dismiss:
            delegate?.t9ViewDidRequestDismiss()
        }
    }
}
