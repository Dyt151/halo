// Halo 系统设置面板（~/Library/PreferencePanes/Halo.prefPane）
//
// 严格对齐 macOS 27 原生「系统设置」（通用 / 键盘）视觉规范：
// - 内容区宽度 508pt（搭配 232pt 侧边栏 = 原生 740pt 窗口宽度，切换不再撑大/跳动窗口）；
// - 卡片：16pt 连续超椭圆圆角（.continuous）、柔和抬升面、无生硬白框线、14pt 卡间距；
// - 顶部：苹果「通用」同款居中 Hero 简介卡片（52×52 图标 + 标题 + 一行状态说明），去掉违和蓝标签栏；
// - 行高 46pt、28×28 连续圆角彩色徽标（7.5pt 圆角）、13.5pt 正文、标准尺寸 NSSwitch 与行内无边框 NSPopUpButton；
// - 二级页（「剪贴板与屏幕贴图 ›」「状态栏控制中心 ›」）采用原生右箭头下钻 + 顶部返回条。

import AppKit
import PreferencePanes

private let haloBundleID = "com.halo.desktop"
private let nativePaneWidth: CGFloat = 508
private let nativePaneHeight: CGFloat = 752

private func resolveHaloAppURL() -> URL? {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: haloBundleID) {
        return url
    }
    let candidates = [
        "/Applications/Halo.app",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Halo.app").path,
    ]
    for path in candidates where FileManager.default.fileExists(atPath: path) {
        return URL(fileURLWithPath: path)
    }
    return nil
}

private let allStatusBarSections: [(id: String, title: String, icon: String, tint: NSColor)] = [
    ("battery", "电池", "battery.75", .systemGreen),
    ("network", "网络", "wifi", .systemBlue),
    ("bluetooth", "蓝牙", "dot.radiowaves.left.and.right", .systemIndigo),
    ("volume", "音量", "speaker.wave.2.fill", .systemPink),
    ("audio_input", "麦克风", "mic.fill", .systemOrange),
    ("input_source", "输入法", "keyboard", .systemTeal),
]

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 对齐 macOS 27 原生系统设置分组卡片：16pt 连续超椭圆圆角、无生硬描边
private final class AppleSettingsCard: NSView {
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        guard let layer = self.layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.cornerRadius = 15
        if #available(macOS 10.15, *) {
            layer.cornerCurve = .continuous
        }
        layer.masksToBounds = true
        // 实测取色：macOS 27 原生系统设置浅色模式右区为纯白、卡片为 RGB(247,247,247)；深色模式卡片为柔和抬升面
        layer.backgroundColor = isDark
            ? NSColor.white.withAlphaComponent(0.048).cgColor
            : NSColor(srgbRed: 0.9686, green: 0.9686, blue: 0.9686, alpha: 1.0).cgColor
        layer.borderWidth = 0.5
        layer.borderColor = isDark
            ? NSColor.white.withAlphaComponent(0.045).cgColor
            : NSColor.black.withAlphaComponent(0.035).cgColor
    }
}

/// 严格对齐 macOS 27 原生开关（38×21pt 药丸轨道 + 21×17pt 白色胶囊滑块），
/// 即使宿主为非激活贴合窗口也始终保持清晰强调蓝，不再灰白失活。
private final class AppleToggleSwitch: NSControl {
    private let trackLayer = CALayer()
    private let thumbLayer = CALayer()
    private var _state: NSControl.StateValue = .off

    var state: NSControl.StateValue {
        get { _state }
        set {
            guard _state != newValue else { return }
            _state = newValue
            updateVisuals(animated: false)
        }
    }

    override var isEnabled: Bool {
        didSet { updateVisuals(animated: false) }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: frameRect.origin.x, y: frameRect.origin.y, width: 38, height: 21))
        wantsLayer = true
        setupLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 38, height: 21) }

    override func sizeToFit() {
        setFrameSize(NSSize(width: 38, height: 21))
    }

    private func setupLayers() {
        guard let root = self.layer else { return }
        root.masksToBounds = false

        trackLayer.frame = NSRect(x: 0, y: 0, width: 38, height: 21)
        trackLayer.cornerRadius = 10.5
        if #available(macOS 10.15, *) {
            trackLayer.cornerCurve = .continuous
        }
        root.addSublayer(trackLayer)

        thumbLayer.frame = NSRect(x: 2, y: 2, width: 21, height: 17)
        thumbLayer.cornerRadius = 8.5
        if #available(macOS 10.15, *) {
            thumbLayer.cornerCurve = .continuous
        }
        thumbLayer.backgroundColor = NSColor.white.cgColor
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.18
        thumbLayer.shadowRadius = 1.6
        thumbLayer.shadowOffset = CGSize(width: 0, height: -0.6)
        root.addSublayer(thumbLayer)

        updateVisuals(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisuals(animated: false)
    }

    private func updateVisuals(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let on = (_state == .on)
            let offTrack = isDark
                ? NSColor.white.withAlphaComponent(0.18).cgColor
                : NSColor.black.withAlphaComponent(0.12).cgColor
            let onTrack = NSColor.controlAccentColor.cgColor
            let targetX: CGFloat = on ? 15.0 : 2.0

            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            CATransaction.setAnimationDuration(0.16)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            trackLayer.backgroundColor = on ? onTrack : offTrack
            trackLayer.opacity = isEnabled ? 1.0 : 0.45
            thumbLayer.frame = NSRect(x: targetX, y: 2, width: 21, height: 17)
            thumbLayer.opacity = isEnabled ? 1.0 : 0.72
            CATransaction.commit()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        var inside = true
        var completed = false
        while let win = window, win.isVisible {
            guard let next = win.nextEvent(
                matching: [.leftMouseUp, .leftMouseDragged, .appKitDefined],
                until: Date(timeIntervalSinceNow: 2.0),
                inMode: .eventTracking,
                dequeue: true
            ) else {
                break
            }
            if next.type == .appKitDefined {
                if !win.isVisible { break }
                continue
            }
            let pt = convert(next.locationInWindow, from: nil)
            inside = bounds.insetBy(dx: -6, dy: -6).contains(pt)
            if next.type == .leftMouseUp {
                completed = true
                break
            }
        }
        guard completed && inside else { return }
        _state = (_state == .on) ? .off : .on
        updateVisuals(animated: true)
        if let action = self.action {
            sendAction(action, to: self.target)
        }
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .switch }
    override func accessibilityValue() -> Any? { _state == .on ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        _state = (_state == .on) ? .off : .on
        updateVisuals(animated: true)
        if let action = self.action {
            sendAction(action, to: self.target)
        }
        return true
    }
}

/// 对齐苹果系统设置列表 28×28 连续圆角图标徽标（如「关于本机」「软件更新」「隔空投送」）
private final class AppleIconBadge: NSView {
    private let symbolName: String
    private let badgeColor: NSColor
    private let badgeSize: CGFloat

    init(symbol: String, color: NSColor, size: CGFloat = 28, frame: NSRect) {
        self.symbolName = symbol
        self.badgeColor = color
        self.badgeSize = size
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let radius = round(badgeSize * 0.27 * 2) * 0.5
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        badgeColor.setFill()
        path.fill()

        let grad = NSGradient(
            starting: NSColor.white.withAlphaComponent(0.22),
            ending: NSColor.black.withAlphaComponent(0.06)
        )
        grad?.draw(in: path, angle: 90)

        let ptSize = round(badgeSize * 0.50)
        let cfg = NSImage.SymbolConfiguration(pointSize: ptSize, weight: .semibold)
        if let raw = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil),
           let sym = raw.withSymbolConfiguration(cfg) ?? Optional(raw) {
            let tinted = sym.copy() as! NSImage
            tinted.lockFocus()
            NSColor.white.set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()

            let ix = round((bounds.width - tinted.size.width) * 0.5)
            let iy = round((bounds.height - tinted.size.height) * 0.5)
            tinted.draw(
                in: NSRect(x: ix, y: iy, width: tinted.size.width, height: tinted.size.height),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
        }
    }
}

private final class HairlineSeparator: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.065)
            : NSColor.black.withAlphaComponent(0.065)).cgColor
    }
}

/// 原生列表可点击下钻行（带悬停反馈与右侧 `›` 箭头，完全对齐苹果「关于本机 ›」「登录项与扩展 ›」）
private final class DrillDownRowView: NSView {
    var onClick: (() -> Void)?
    private var hovered = false
    private var track: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = track { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        track = t
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if hovered {
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.045)
                : NSColor.black.withAlphaComponent(0.04)).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

/// 统一承载 Halo 全部系统设置 UI 的根视图：
/// 同时供 `Halo.prefPane`（首次打开原生宿主）与 `Halo.app`（macOS 27 二次切回零重启无缝呈现）复用，保证 100% 像素一致。
@objc(HaloSettingsContentView)
public final class HaloSettingsContentView: NSView {
    private enum Page {
        case root
        case clipboard
        case statusbar
    }

    private let embeddedScroll: Bool
    private var currentPage: Page = .root
    private var scrollView: NSScrollView?
    private var docContainer: FlippedView!

    private var rootPageView: FlippedView!
    private var clipboardPageView: FlippedView!
    private var statusbarPageView: FlippedView!

    // 顶部二级页返回栏
    private var subNavBar: FlippedView!
    private var subNavTitle: NSTextField!

    // 首页 Hero 与提醒
    private var heroSubtitle: NSTextField!
    private var heroStatusDot: NSView!
    private var axBanner: NSView!
    private var screenBanner: NSView!
    private var coreCard: AppleSettingsCard!
    private var subpagesCard: AppleSettingsCard!
    private var systemCard: AppleSettingsCard!
    private var footerCard: AppleSettingsCard!

    // 首页副标题摘要（显示在 › 左侧）
    private var clipboardSummaryLbl: NSTextField!
    private var statusbarSummaryLbl: NSTextField!

    // 控件引用
    private var shotHotkeyPop: NSPopUpButton!
    private var aiTargetPop: NSPopUpButton!
    private var selBarSwitch: AppleToggleSwitch!
    private var snapGapPop: NSPopUpButton!
    private var snapSwitch: AppleToggleSwitch!
    private var notchShelfSwitch: AppleToggleSwitch!
    private var icloudSwitch: AppleToggleSwitch!
    private var icloudShortcutsBtn: NSButton!
    private var icloudRebuildBtn: NSButton!
    private var finderSwitch: AppleToggleSwitch!
    private var keepAwakePop: NSPopUpButton!
    private var loginSwitch: AppleToggleSwitch!
    private var soundSwitch: AppleToggleSwitch!
    private var themePop: NSPopUpButton!
    private var clipActionBtn: NSButton!
    private var quitActionBtn: NSButton!
    private var launchActionBtn: NSButton!

    // 剪贴板子页
    private var monitorSwitch: AppleToggleSwitch!
    private var plainSwitch: AppleToggleSwitch!
    private var autoCloseSwitch: AppleToggleSwitch!
    private var numHotkeySwitch: AppleToggleSwitch!
    private var boardStylePop: NSPopUpButton!
    private var boardPosPop: NSPopUpButton!
    private var sensitivityPop: NSPopUpButton!

    // 状态栏子页
    private var statusBarSwitch: AppleToggleSwitch!
    private var glyphColorSwitch: AppleToggleSwitch!
    private var glyphCenterPop: NSPopUpButton!
    private var sectionSwitches: [String: AppleToggleSwitch] = [:]

    // 状态
    private var isRunning = false
    private var axGranted = true
    private var screenGranted = true
    private var statusBarSections: [String] = allStatusBarSections.map(\.id)
    private var suppressActions = false
    private var noticeText: String? = nil
    private var pollTimer: Timer?
    private var lastContentW: CGFloat = 0
    private var lastUserWriteAt: Date = .distantPast
    private var ipcToken: String = ""

    private var bridgeURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".halo/settings-bridge.json")
    }

    public override var isFlipped: Bool { true }

    public convenience override init(frame frameRect: NSRect) {
        self.init(frame: frameRect, embeddedScroll: true)
    }

    public init(frame frameRect: NSRect, embeddedScroll: Bool) {
        self.embeddedScroll = embeddedScroll
        super.init(frame: frameRect)
        autoresizingMask = embeddedScroll ? [.width, .height] : [.width]
        setupScrollStructure()
        rebuildLayout(forWidth: max(nativePaneWidth, frameRect.width))
        reloadFromBridge()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopPolling()
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastContentW) >= 2 {
            rebuildLayout(forWidth: max(nativePaneWidth, newSize.width))
            reloadFromBridge()
        } else if embeddedScroll {
            syncScrollViewport()
        }
    }

    @objc public func startPolling() {
        reloadFromBridge(force: true)
        sendCommand("refresh_bridge", onlyIfRunning: true)
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: true) { [weak self] _ in
            self?.reloadFromBridge(force: false)
        }
    }

    @objc public func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    @objc public func resetToRootAndRefresh() {
        switchToPage(.root, animated: false)
        reloadFromBridge()
    }

    // MARK: - 滚动容器与页面搭建

    private func setupScrollStructure() {
        // 二级页顶部返回栏（默认隐藏，进入剪贴板/状态栏子页时显示）
        subNavBar = FlippedView(frame: NSRect(x: 0, y: 0, width: bounds.width, height: 38))
        subNavBar.autoresizingMask = [.width]
        subNavBar.isHidden = true

        let backBtn = NSButton(title: "‹ Halo", target: self, action: #selector(onBackToRoot))
        backBtn.isBordered = false
        backBtn.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        backBtn.contentTintColor = .controlAccentColor
        backBtn.frame = NSRect(x: 16, y: 8, width: 72, height: 22)
        subNavBar.addSubview(backBtn)

        subNavTitle = makeLabel("", size: 13.5, weight: .semibold, color: .labelColor)
        subNavTitle.alignment = .center
        subNavTitle.frame = NSRect(x: 100, y: 10, width: max(120, bounds.width - 200), height: 18)
        subNavTitle.autoresizingMask = [.width]
        subNavBar.addSubview(subNavTitle)

        let navDiv = HairlineSeparator(frame: NSRect(x: 20, y: 37.5, width: max(100, bounds.width - 40), height: 0.5))
        navDiv.autoresizingMask = [.width]
        subNavBar.addSubview(navDiv)
        addSubview(subNavBar)

        docContainer = FlippedView(frame: bounds)
        if embeddedScroll {
            let sv = NSScrollView(frame: bounds)
            sv.autoresizingMask = [.width, .height]
            sv.drawsBackground = false
            sv.borderType = .noBorder
            sv.hasVerticalScroller = true
            sv.hasHorizontalScroller = false
            sv.autohidesScrollers = true
            sv.scrollerStyle = .overlay
            sv.documentView = docContainer
            addSubview(sv)
            scrollView = sv
        } else {
            // 在系统设置 .prefPane 宿主中，macOS 自身已包了一层占满整窗高度的原生滚动区：
            // 取消内层固定高度小滚动框，让全部卡片自然铺满整个设置窗口，彻底消除底部大片空黑区与双滚动条。
            docContainer.autoresizingMask = [.width]
            addSubview(docContainer)
            scrollView = nil
        }
    }

    private func rebuildLayout(forWidth fullW: CGFloat) {
        lastContentW = fullW
        for sub in docContainer.subviews { sub.removeFromSuperview() }

        let padX: CGFloat = 20
        let cardW = min(620, max(360, fullW - padX * 2))
        let originX = round((fullW - cardW) * 0.5)

        rootPageView = buildRootPage(originX: originX, cardW: cardW)
        clipboardPageView = buildClipboardPage(originX: originX, cardW: cardW)
        statusbarPageView = buildStatusBarPage(originX: originX, cardW: cardW)

        docContainer.addSubview(rootPageView)
        docContainer.addSubview(clipboardPageView)
        docContainer.addSubview(statusbarPageView)

        layoutRootCards()
        switchToPage(currentPage, animated: false)
    }

    // MARK: - 首页（严格对齐苹果「通用」结构：Hero 卡 + 分组卡 + › 下钻卡）

    private func buildRootPage(originX: CGFloat, cardW: CGFloat) -> FlippedView {
        let wrap = FlippedView(frame: NSRect(x: 0, y: 0, width: lastContentW, height: 700))

        // 1. 苹果「通用」同款居中 Hero 卡片（紧凑比例，确保 5 张卡一屏自然铺满）
        let heroH: CGFloat = 112
        let heroCard = AppleSettingsCard(frame: NSRect(x: originX, y: 10, width: cardW, height: heroH))
        wrap.addSubview(heroCard)

        let iconSize: CGFloat = 46
        let iconView = NSImageView(frame: NSRect(x: round((cardW - iconSize) * 0.5), y: 12, width: iconSize, height: iconSize))
        iconView.image = loadAppIcon()
        iconView.imageScaling = .scaleProportionallyUpOrDown
        heroCard.addSubview(iconView)

        let heroTitle = makeLabel("Halo", size: 16.5, weight: .bold, color: .labelColor)
        heroTitle.alignment = .center
        heroTitle.frame = NSRect(x: 20, y: 63, width: cardW - 40, height: 21)
        heroCard.addSubview(heroTitle)

        heroStatusDot = NSView(frame: NSRect(x: 0, y: 90, width: 7, height: 7))
        heroStatusDot.wantsLayer = true
        heroStatusDot.layer?.cornerRadius = 3.5
        heroStatusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        heroCard.addSubview(heroStatusDot)

        heroSubtitle = makeLabel("运行中 · 截图长图、苹果翻译、Gemini 与刘海联动", size: 12, weight: .regular, color: .secondaryLabelColor)
        heroSubtitle.alignment = .center
        heroSubtitle.frame = NSRect(x: 24, y: 85, width: cardW - 48, height: 18)
        heroCard.addSubview(heroSubtitle)
        repositionHeroDot(cardW: cardW)

        // 2. 权限提醒（仅缺权限时显示）
        axBanner = makeAlertCard(
            x: originX, width: cardW,
            icon: "hand.raised.fill",
            text: "需要「辅助功能」权限以启用划词、回贴与刘海分屏",
            buttonTitle: "授权",
            action: #selector(onRequestAX)
        )
        axBanner.isHidden = true
        wrap.addSubview(axBanner)

        screenBanner = makeAlertCard(
            x: originX, width: cardW,
            icon: "record.circle",
            text: "快捷截屏需要有效的「录屏与系统录音」权限",
            buttonTitle: "修复",
            action: #selector(onRepairScreenCapture)
        )
        screenBanner.isHidden = true
        wrap.addSubview(screenBanner)

        // 3. 核心桌面效率卡片（44pt 行高 + 28×28 连续圆角图标徽标）
        let rowH: CGFloat = 44
        coreCard = AppleSettingsCard(frame: NSRect(x: originX, y: 0, width: cardW, height: rowH * 7))
        wrap.addSubview(coreCard)

        shotHotkeyPop = makePopup(["⌃⌘A", "⌥A", "⌘⇧A", "关闭"], action: #selector(onShotHotkeyChanged))
        let shotBtn = makePillButton("截屏", action: #selector(onScreenshotNow))
        addRow(to: coreCard, index: 0, rowH: rowH, symbol: "crop", badgeColor: .systemGreen, title: "快捷截图", accessories: [shotHotkeyPop, shotBtn])

        aiTargetPop = makePopup(["Gemini 小窗", "Siri AI"], action: #selector(onSelectionBarChanged))
        selBarSwitch = makeSwitch(action: #selector(onSelectionBarChanged))
        addRow(to: coreCard, index: 1, rowH: rowH, symbol: "sparkles", badgeColor: .systemPurple, title: "划词 AI 与翻译", accessories: [aiTargetPop, selBarSwitch])

        snapGapPop = makePopup(["紧贴 (0)", "适中 (8)", "宽松 (14)"], action: #selector(onSnapChanged))
        snapSwitch = makeSwitch(action: #selector(onSnapChanged))
        addRow(to: coreCard, index: 2, rowH: rowH, symbol: "rectangle.split.2x1.fill", badgeColor: .systemBlue, title: "刘海分屏岛", accessories: [snapGapPop, snapSwitch])

        notchShelfSwitch = makeSwitch(action: #selector(onNotchShelfChanged))
        addRow(to: coreCard, index: 3, rowH: rowH, symbol: "tray.and.arrow.down.fill", badgeColor: .systemCyan, title: "刘海暂存 · iPhone 拍", accessories: [notchShelfSwitch])

        icloudRebuildBtn = makePillButton("重建索引", action: #selector(onRebuildICloudIndex))
        icloudShortcutsBtn = makePillButton("快捷指令", action: #selector(onOpenICloudShortcuts))
        icloudSwitch = makeSwitch(action: #selector(onICloudSyncChanged))
        addRow(to: coreCard, index: 4, rowH: rowH, symbol: "icloud.fill", badgeColor: .systemBlue, title: "iCloud 散件联动", accessories: [icloudRebuildBtn, icloudShortcutsBtn, icloudSwitch])

        finderSwitch = makeSwitch(action: #selector(onFinderChanged))
        addRow(to: coreCard, index: 5, rowH: rowH, symbol: "folder.fill", badgeColor: .systemTeal, title: "访达右键菜单", accessories: [finderSwitch])

        keepAwakePop = makePopup(["关闭", "30 分钟", "1 小时", "一直"], action: #selector(onKeepAwakeChanged))
        addRow(to: coreCard, index: 6, rowH: rowH, symbol: "cup.and.saucer.fill", badgeColor: .systemOrange, title: "防休眠", accessories: [keepAwakePop])

        // 4. 原生下钻子页卡片（完全对齐苹果「关于本机 › / 软件更新 › / 储存空间 ›」）
        subpagesCard = AppleSettingsCard(frame: NSRect(x: originX, y: 0, width: cardW, height: rowH * 2))
        wrap.addSubview(subpagesCard)

        clipboardSummaryLbl = makeLabel("已开启", size: 13, weight: .regular, color: .secondaryLabelColor)
        addDrillDownRow(
            to: subpagesCard, index: 0, rowH: rowH,
            symbol: "doc.on.clipboard.fill", badgeColor: .systemIndigo,
            title: "剪贴板与屏幕贴图",
            summaryLabel: clipboardSummaryLbl
        ) { [weak self] in
            self?.switchToPage(.clipboard, animated: true)
        }

        statusbarSummaryLbl = makeLabel("6 项模块", size: 13, weight: .regular, color: .secondaryLabelColor)
        addDrillDownRow(
            to: subpagesCard, index: 1, rowH: rowH,
            symbol: "menubar.rectangle", badgeColor: .systemPink,
            title: "状态栏控制中心",
            summaryLabel: statusbarSummaryLbl
        ) { [weak self] in
            self?.switchToPage(.statusbar, animated: true)
        }

        // 5. 系统设置卡片
        let sysRowH: CGFloat = 42
        systemCard = AppleSettingsCard(frame: NSRect(x: originX, y: 0, width: cardW, height: sysRowH * 3))
        wrap.addSubview(systemCard)

        loginSwitch = makeSwitch(action: #selector(onLoginChanged))
        addRow(to: systemCard, index: 0, rowH: sysRowH, symbol: nil, badgeColor: nil, title: "登录时自动启动", accessories: [loginSwitch])

        soundSwitch = makeSwitch(action: #selector(onSoundChanged))
        addRow(to: systemCard, index: 1, rowH: sysRowH, symbol: nil, badgeColor: nil, title: "操作提示音", accessories: [soundSwitch])

        themePop = makePopup(["跟随系统", "深色", "浅色"], action: #selector(onThemeChanged))
        addRow(to: systemCard, index: 2, rowH: sysRowH, symbol: nil, badgeColor: nil, title: "外观", accessories: [themePop])

        // 6. 底部快捷动作卡
        footerCard = AppleSettingsCard(frame: NSRect(x: originX, y: 0, width: cardW, height: sysRowH))
        wrap.addSubview(footerCard)

        clipActionBtn = makePillButton("打开剪贴板", action: #selector(onOpenClipboard))
        quitActionBtn = makePillButton("退出 Halo", action: #selector(onQuit))
        launchActionBtn = makePillButton("启动 Halo", action: #selector(onLaunch))
        launchActionBtn.isHidden = true
        addRow(to: footerCard, index: 0, rowH: sysRowH, symbol: nil, badgeColor: nil, title: "应用控制", accessories: [clipActionBtn, quitActionBtn, launchActionBtn])

        return wrap
    }

    private func repositionHeroDot(cardW: CGFloat) {
        let text = heroSubtitle.stringValue as NSString
        let textW = text.size(withAttributes: [.font: heroSubtitle.font ?? NSFont.systemFont(ofSize: 12)]).width
        let dotX = round((cardW - textW) * 0.5) - 12
        heroStatusDot.frame.origin.x = max(12, dotX)
    }

    private func layoutRootCards() {
        var y: CGFloat = 10 + 112 + 12

        axBanner.isHidden = axGranted
        if !axGranted {
            axBanner.frame.origin.y = y
            y += axBanner.frame.height + 10
        }

        screenBanner.isHidden = screenGranted
        if !screenGranted {
            screenBanner.frame.origin.y = y
            y += screenBanner.frame.height + 10
        }

        coreCard.frame.origin.y = y
        y += coreCard.frame.height + 12

        subpagesCard.frame.origin.y = y
        y += subpagesCard.frame.height + 12

        systemCard.frame.origin.y = y
        y += systemCard.frame.height + 12

        footerCard.frame.origin.y = y
        y += footerCard.frame.height + 16

        rootPageView.frame = NSRect(x: 0, y: 0, width: lastContentW, height: y)
        if currentPage == .root {
            updateDocumentHeight(y)
        }
    }

    // MARK: - 剪贴板子页

    private func buildClipboardPage(originX: CGFloat, cardW: CGFloat) -> FlippedView {
        let wrap = FlippedView(frame: NSRect(x: 0, y: 0, width: lastContentW, height: 520))
        let rowH: CGFloat = 44
        var y: CGFloat = 14

        let h1 = makeSectionHeader("记录与回贴")
        h1.frame = NSRect(x: originX + 12, y: y, width: cardW - 24, height: 16)
        wrap.addSubview(h1)
        y += 22

        let c1 = AppleSettingsCard(frame: NSRect(x: originX, y: y, width: cardW, height: rowH * 4))
        wrap.addSubview(c1)

        monitorSwitch = makeSwitch(action: #selector(onMonitorChanged))
        addRow(to: c1, index: 0, rowH: rowH, symbol: nil, badgeColor: nil, title: "自动记录剪贴板历史", accessories: [monitorSwitch])

        plainSwitch = makeSwitch(action: #selector(onPlainChanged))
        addRow(to: c1, index: 1, rowH: rowH, symbol: nil, badgeColor: nil, title: "默认以纯文本回贴（随时可按 ⇧⏎）", accessories: [plainSwitch])

        autoCloseSwitch = makeSwitch(action: #selector(onAutoCloseChanged))
        addRow(to: c1, index: 2, rowH: rowH, symbol: nil, badgeColor: nil, title: "复制或回贴后自动收起面板", accessories: [autoCloseSwitch])

        numHotkeySwitch = makeSwitch(action: #selector(onNumHotkeyChanged))
        addRow(to: c1, index: 3, rowH: rowH, symbol: nil, badgeColor: nil, title: "面板内 ⌘1~9 快速回贴", accessories: [numHotkeySwitch])

        y += c1.frame.height + 18

        let h2 = makeSectionHeader("面板与隐私")
        h2.frame = NSRect(x: originX + 12, y: y, width: cardW - 24, height: 16)
        wrap.addSubview(h2)
        y += 22

        let c2 = AppleSettingsCard(frame: NSRect(x: originX, y: y, width: cardW, height: rowH * 4))
        wrap.addSubview(c2)

        boardStylePop = makePopup(["列表", "横向卡片", "纵向卡片"], action: #selector(onBoardStyleChanged))
        addRow(to: c2, index: 0, rowH: rowH, symbol: nil, badgeColor: nil, title: "面板布局", accessories: [boardStylePop])

        boardPosPop = makePopup(["贴底居中", "跟随光标", "屏幕居中"], action: #selector(onBoardPosChanged))
        addRow(to: c2, index: 1, rowH: rowH, symbol: nil, badgeColor: nil, title: "出现位置", accessories: [boardPosPop])

        sensitivityPop = makePopup(["脱敏入库", "加密入库", "仅打标记", "忽略"], action: #selector(onSensitivityChanged))
        addRow(to: c2, index: 2, rowH: rowH, symbol: nil, badgeColor: nil, title: "敏感内容策略", accessories: [sensitivityPop])

        let closePinsBtn = makePillButton("关闭全部贴图", action: #selector(onCloseAllPins))
        addRow(to: c2, index: 3, rowH: rowH, symbol: nil, badgeColor: nil, title: "屏幕置顶贴图与便签", accessories: [closePinsBtn])

        y += c2.frame.height + 24
        wrap.frame = NSRect(x: 0, y: 0, width: lastContentW, height: y)
        return wrap
    }

    // MARK: - 状态栏子页

    private func buildStatusBarPage(originX: CGFloat, cardW: CGFloat) -> FlippedView {
        let wrap = FlippedView(frame: NSRect(x: 0, y: 0, width: lastContentW, height: 520))
        let rowH: CGFloat = 44
        var y: CGFloat = 14

        let h1 = makeSectionHeader("菜单栏图标")
        h1.frame = NSRect(x: originX + 12, y: y, width: cardW - 24, height: 16)
        wrap.addSubview(h1)
        y += 22

        let c1 = AppleSettingsCard(frame: NSRect(x: originX, y: y, width: cardW, height: rowH * 3))
        wrap.addSubview(c1)

        statusBarSwitch = makeSwitch(action: #selector(onStatusBarEnabledChanged))
        addRow(to: c1, index: 0, rowH: rowH, symbol: nil, badgeColor: nil, title: "在菜单栏显示 Halo 图标", accessories: [statusBarSwitch])

        glyphColorSwitch = makeSwitch(action: #selector(onGlyphColorChanged))
        addRow(to: c1, index: 1, rowH: rowH, symbol: nil, badgeColor: nil, title: "使用彩色状态图标", accessories: [glyphColorSwitch])

        glyphCenterPop = makePopup(["自动切换", "网络", "蓝牙", "剪贴板"], action: #selector(onGlyphCenterChanged))
        addRow(to: c1, index: 2, rowH: rowH, symbol: nil, badgeColor: nil, title: "图标中心图形", accessories: [glyphCenterPop])

        y += c1.frame.height + 18

        let h2 = makeSectionHeader("下拉控制中心模块")
        h2.frame = NSRect(x: originX + 12, y: y, width: cardW - 24, height: 16)
        wrap.addSubview(h2)
        y += 22

        let secRowH: CGFloat = 46
        let c2 = AppleSettingsCard(frame: NSRect(x: originX, y: y, width: cardW, height: secRowH * CGFloat(allStatusBarSections.count)))
        wrap.addSubview(c2)

        sectionSwitches = [:]
        for (i, sec) in allStatusBarSections.enumerated() {
            let sw = makeSwitch(action: #selector(onSectionSwitchChanged(_:)))
            sw.identifier = NSUserInterfaceItemIdentifier(sec.id)
            addRow(to: c2, index: i, rowH: secRowH, symbol: sec.icon, badgeColor: sec.tint, title: sec.title, accessories: [sw])
            sectionSwitches[sec.id] = sw
        }

        y += c2.frame.height + 24
        wrap.frame = NSRect(x: 0, y: 0, width: lastContentW, height: y)
        return wrap
    }

    private func switchToPage(_ page: Page, animated: Bool) {
        currentPage = page
        let isSub = (page != .root)
        subNavBar.isHidden = !isSub
        if page == .clipboard { subNavTitle.stringValue = "剪贴板与屏幕贴图" }
        else if page == .statusbar { subNavTitle.stringValue = "状态栏控制中心" }

        rootPageView.isHidden = (page != .root)
        clipboardPageView.isHidden = (page != .clipboard)
        statusbarPageView.isHidden = (page != .statusbar)

        syncScrollViewport()
        if let sv = scrollView {
            sv.contentView.scroll(to: .zero)
            sv.reflectScrolledClipView(sv.contentView)
        }
        _ = animated
    }

    private func activePageHeight() -> CGFloat {
        switch currentPage {
        case .root: return rootPageView?.frame.height ?? nativePaneHeight
        case .clipboard: return clipboardPageView?.frame.height ?? 520
        case .statusbar: return statusbarPageView?.frame.height ?? 520
        }
    }

    private func syncScrollViewport() {
        let isSub = (currentPage != .root)
        let topOffset: CGFloat = isSub ? 38 : 0
        let activeH = activePageHeight()
        if let sv = scrollView {
            sv.frame = NSRect(x: 0, y: topOffset, width: bounds.width, height: max(100, bounds.height - topOffset))
            updateDocumentHeight(activeH)
        } else {
            // 在非翻转的 NSRemoteView 宿主里缩小 frame.height 会把视图顶边向下拉出大片空洞，
            // 始终保持至少 nativePaneHeight，确保子页导航条紧贴顶部零下沉、零跳动。
            let totalH = max(nativePaneHeight, topOffset + activeH)
            docContainer.frame = NSRect(x: 0, y: topOffset, width: lastContentW, height: activeH)
            if abs(frame.height - totalH) >= 1 {
                super.setFrameSize(NSSize(width: frame.width, height: totalH))
            }
        }
    }

    private func updateDocumentHeight(_ h: CGFloat) {
        if let sv = scrollView {
            let targetH = max(sv.bounds.height, h)
            if abs(docContainer.frame.width - lastContentW) >= 0.5 || abs(docContainer.frame.height - targetH) >= 0.5 {
                docContainer.frame = NSRect(x: 0, y: 0, width: lastContentW, height: targetH)
            }
        } else {
            let topOffset: CGFloat = (currentPage != .root) ? 38 : 0
            let totalH = max(nativePaneHeight, topOffset + h)
            docContainer.frame = NSRect(x: 0, y: topOffset, width: lastContentW, height: h)
            if abs(frame.height - totalH) >= 1 {
                super.setFrameSize(NSSize(width: frame.width, height: totalH))
            }
        }
    }

    // MARK: - 原生控件工厂（对齐 macOS 27 尺寸与质感）

    private func addRow(
        to card: AppleSettingsCard,
        index: Int,
        rowH: CGFloat,
        symbol: String?,
        badgeColor: NSColor?,
        title: String,
        accessories: [NSView]
    ) {
        let y = CGFloat(index) * rowH
        let w = card.bounds.width
        let hasBadge = (symbol != nil && badgeColor != nil)
        let textX: CGFloat = hasBadge ? 56 : 16

        if index > 0 {
            let sep = HairlineSeparator(frame: NSRect(x: textX, y: y, width: w - textX - 16, height: 0.5))
            card.addSubview(sep)
        }

        if let sym = symbol, let color = badgeColor {
            let badge = AppleIconBadge(
                symbol: sym,
                color: color,
                size: 28,
                frame: NSRect(x: 16, y: y + round((rowH - 28) * 0.5), width: 28, height: 28)
            )
            card.addSubview(badge)
        }

        var rightX = w - 16
        for acc in accessories.reversed() {
            let sz = acc.frame.size
            rightX -= sz.width
            acc.frame = NSRect(x: round(rightX), y: y + round((rowH - sz.height) * 0.5), width: sz.width, height: sz.height)
            card.addSubview(acc)
            rightX -= 10
        }

        let titleLbl = makeLabel(title, size: 13.5, weight: .regular, color: .labelColor)
        titleLbl.lineBreakMode = .byTruncatingTail
        titleLbl.frame = NSRect(x: textX, y: y + round((rowH - 18) * 0.5), width: max(80, rightX - textX - 4), height: 18)
        card.addSubview(titleLbl)
    }

    private func addDrillDownRow(
        to card: AppleSettingsCard,
        index: Int,
        rowH: CGFloat,
        symbol: String,
        badgeColor: NSColor,
        title: String,
        summaryLabel: NSTextField,
        onClick: @escaping () -> Void
    ) {
        let y = CGFloat(index) * rowH
        let w = card.bounds.width
        let row = DrillDownRowView(frame: NSRect(x: 0, y: y, width: w, height: rowH))
        row.onClick = onClick
        card.addSubview(row)

        if index > 0 {
            let sep = HairlineSeparator(frame: NSRect(x: 56, y: 0, width: w - 56 - 16, height: 0.5))
            row.addSubview(sep)
        }

        let badge = AppleIconBadge(
            symbol: symbol,
            color: badgeColor,
            size: 28,
            frame: NSRect(x: 16, y: round((rowH - 28) * 0.5), width: 28, height: 28)
        )
        row.addSubview(badge)

        let chevron = NSImageView(frame: NSRect(x: w - 28, y: round((rowH - 13) * 0.5), width: 12, height: 13))
        if let raw = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            chevron.image = raw.withSymbolConfiguration(cfg) ?? raw
            chevron.contentTintColor = .tertiaryLabelColor
        }
        row.addSubview(chevron)

        summaryLabel.alignment = .right
        summaryLabel.frame = NSRect(x: w - 140, y: round((rowH - 17) * 0.5), width: 104, height: 17)
        row.addSubview(summaryLabel)

        let titleLbl = makeLabel(title, size: 13.5, weight: .regular, color: .labelColor)
        titleLbl.frame = NSRect(x: 56, y: round((rowH - 18) * 0.5), width: w - 200, height: 18)
        row.addSubview(titleLbl)
    }

    private func makeAlertCard(x: CGFloat, width: CGFloat, icon: String, text: String, buttonTitle: String, action: Selector) -> NSView {
        let box = AppleSettingsCard(frame: NSRect(x: x, y: 0, width: width, height: 48))
        let badge = AppleIconBadge(symbol: icon, color: .systemOrange, size: 28, frame: NSRect(x: 16, y: 10, width: 28, height: 28))
        box.addSubview(badge)
        let btn = makePillButton(buttonTitle, action: action)
        btn.frame.origin = NSPoint(x: width - 16 - btn.frame.width, y: round((48 - btn.frame.height) * 0.5))
        box.addSubview(btn)
        let lbl = makeLabel(text, size: 12.5, weight: .medium, color: .labelColor)
        lbl.lineBreakMode = .byTruncatingTail
        lbl.frame = NSRect(x: 54, y: 15, width: width - 54 - btn.frame.width - 26, height: 18)
        box.addSubview(lbl)
        return box
    }

    private func makeSectionHeader(_ text: String) -> NSTextField {
        return makeLabel(text, size: 13, weight: .semibold, color: .labelColor)
    }

    private func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.isEditable = false
        l.isSelectable = false
        l.drawsBackground = false
        l.isBezeled = false
        return l
    }

    private func makeSwitch(action: Selector) -> AppleToggleSwitch {
        let s = AppleToggleSwitch(frame: .zero)
        s.sizeToFit()
        s.target = self
        s.action = action
        return s
    }

    private func makePillButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .regular
        b.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        b.sizeToFit()
        b.frame.size.width = max(b.frame.width + 6, 54)
        return b
    }

    private func makePopup(_ items: [String], action: Selector) -> NSPopUpButton {
        let pop = NSPopUpButton(frame: .zero, pullsDown: false)
        pop.isBordered = false
        pop.alignment = .right
        pop.controlSize = .regular
        pop.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        pop.addItems(withTitles: items)
        pop.target = self
        pop.action = action
        pop.sizeToFit()
        var sz = pop.frame.size
        sz.width = max(sz.width + 4, 72)
        sz.height = 24
        pop.frame = NSRect(origin: .zero, size: sz)
        return pop
    }

    private func loadAppIcon() -> NSImage? {
        if let url = Bundle(for: HaloSettingsContentView.self).url(forResource: "Halo", withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let appURL = resolveHaloAppURL() {
            return NSWorkspace.shared.icon(forFile: appURL.path)
        }
        return nil
    }

    // MARK: - 数据同步

    @objc public func reloadFromBridge() {
        reloadFromBridge(force: true)
    }

    private func reloadFromBridge(force: Bool) {
        // 用户刚改动开关 0.7s 内跳过周期轮询，避免旧 bridge 快照把刚拨开的开关瞬时弹回
        if !force && Date().timeIntervalSince(lastUserWriteAt) < 0.7 {
            return
        }
        isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: haloBundleID).isEmpty
        heroStatusDot.layer?.backgroundColor = (isRunning ? NSColor.systemGreen : NSColor.secondaryLabelColor).cgColor
        heroSubtitle.stringValue = noticeText ?? (isRunning
            ? "运行中 · 截图长图、苹果翻译、Gemini 与刘海联动"
            : "未运行 · 点击下方「启动 Halo」立即启用全部功能")
        repositionHeroDot(cardW: coreCard.bounds.width)

        clipActionBtn.isHidden = !isRunning
        quitActionBtn.isHidden = !isRunning
        launchActionBtn.isHidden = isRunning

        guard let data = try? Data(contentsOf: bridgeURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if let tok = root["ipc_token"] as? String, !tok.isEmpty {
            ipcToken = tok
        }

        suppressActions = true
        defer { suppressActions = false }

        axGranted = (root["accessibility_granted"] as? Bool) ?? true
        screenGranted = (root["screen_capture_granted"] as? Bool) ?? true
        layoutRootCards()

        loginSwitch.state = ((root["login_item_enabled"] as? Bool) ?? false) ? .on : .off
        finderSwitch.state = ((root["finder_enabled"] as? Bool) ?? false) ? .on : .off

        if let ka = root["keep_awake"] as? [String: Any] {
            let active = (ka["active"] as? Bool) ?? false
            let preset = active ? ((ka["preset_minutes"] as? Int) ?? 0) : 0
            keepAwakePop.selectItem(at: [0, 30, 60, -1].firstIndex(of: preset) ?? 0)
        }

        if let cfg = root["config"] as? [String: Any] {
            let snapOn = (cfg["snap_island_enabled"] as? Bool) ?? true
            snapSwitch.state = snapOn ? .on : .off
            let gap = (cfg["snap_gap"] as? Int) ?? 8
            snapGapPop.selectItem(at: [0, 8, 14].firstIndex(of: gap) ?? 1)
            snapGapPop.isEnabled = snapOn

            notchShelfSwitch.state = ((cfg["notch_shelf_enabled"] as? Bool) ?? true) ? .on : .off
            let icloudAvail = (root["icloud_available"] as? Bool) ?? true
            let icloudOn = ((cfg["icloud_sync_enabled"] as? Bool) ?? true) && icloudAvail
            icloudSwitch.state = icloudOn ? .on : .off
            icloudSwitch.isEnabled = icloudAvail
            icloudShortcutsBtn.isEnabled = icloudAvail
            icloudRebuildBtn.isEnabled = icloudAvail && isRunning

            let selOn = (cfg["selection_bar_enabled"] as? Bool) ?? true
            selBarSwitch.state = selOn ? .on : .off
            let aiTarget = (cfg["selection_ai_target"] as? String) ?? "gemini"
            aiTargetPop.selectItem(at: (aiTarget == "siri") ? 1 : 0)
            aiTargetPop.isEnabled = selOn

            if let hk = cfg["hotkeys"] as? [String: Any], let sh = hk["screenshot"] as? String {
                shotHotkeyPop.selectItem(at: ["Control+Command+A", "Option+A", "Command+Shift+A", ""].firstIndex(of: sh) ?? 0)
            }

            soundSwitch.state = ((cfg["sound_enabled"] as? Bool) ?? true) ? .on : .off
            let theme = (cfg["theme"] as? String) ?? "system"
            themePop.selectItem(at: ["system", "dark", "light"].firstIndex(of: theme) ?? 0)

            let monOn = (cfg["monitor_enabled"] as? Bool) ?? true
            monitorSwitch.state = monOn ? .on : .off
            clipboardSummaryLbl.stringValue = monOn ? "已开启" : "已暂停"

            plainSwitch.state = ((cfg["paste_as_plain"] as? Bool) ?? false) ? .on : .off
            autoCloseSwitch.state = ((cfg["auto_close_after_paste"] as? Bool) ?? true) ? .on : .off
            numHotkeySwitch.state = ((cfg["num_hotkey_enabled"] as? Bool) ?? true) ? .on : .off

            let bStyle = (cfg["board_style"] as? String) ?? "list"
            boardStylePop.selectItem(at: ["list", "horizontal", "vertical"].firstIndex(of: bStyle) ?? 0)
            let bPos = (cfg["board_position"] as? String) ?? "bottom"
            boardPosPop.selectItem(at: ["bottom", "follow_cursor", "screen"].firstIndex(of: bPos) ?? 0)
            let sens = (cfg["sensitivity"] as? String) ?? "mask"
            sensitivityPop.selectItem(at: ["mask", "encrypt", "flag", "ignore"].firstIndex(of: sens) ?? 0)

            if let sb = cfg["statusbar"] as? [String: Any] {
                let sbOn = (sb["enabled"] as? Bool) ?? true
                statusBarSwitch.state = sbOn ? .on : .off
                glyphColorSwitch.state = ((sb["glyph_colored"] as? Bool) ?? true) ? .on : .off
                glyphColorSwitch.isEnabled = sbOn
                let center = (sb["glyph_center"] as? String) ?? "auto"
                glyphCenterPop.selectItem(at: ["auto", "wifi", "bluetooth", "clipboard"].firstIndex(of: center) ?? 0)
                glyphCenterPop.isEnabled = sbOn
                if let secs = sb["sections"] as? [String] {
                    statusBarSections = secs
                    for (id, sw) in sectionSwitches {
                        sw.state = secs.contains(id) ? .on : .off
                    }
                    statusbarSummaryLbl.stringValue = sbOn ? "\(secs.count) 项模块" : "已隐藏"
                } else {
                    statusbarSummaryLbl.stringValue = sbOn ? "已显示" : "已隐藏"
                }
            }
        }
    }

    // MARK: - 交互事件

    @objc private func onBackToRoot() { switchToPage(.root, animated: true) }
    @objc private func onOpenClipboard() { openHaloURL("halo-finder://open?page=panel", activates: true) }
    @objc private func onQuit() { sendCommand("quit") }

    @objc private func onLaunch() {
        guard let url = resolveHaloAppURL() else {
            flash("未找到 Halo.app，请先将其移入「应用程序」目录")
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { [weak self] _, err in
            DispatchQueue.main.async {
                if let err {
                    self?.flash("启动 Halo 失败：\(err.localizedDescription)")
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self?.reloadFromBridge(force: true) }
                }
            }
        }
        flash("正在启动 Halo…")
    }

    @objc private func onRequestAX() { sendCommand("request_ax") }
    @objc private func onRepairScreenCapture() { sendCommand("repair_screen_capture") }
    @objc private func onScreenshotNow() { sendCommand("screenshot") }
    @objc private func onCloseAllPins() { sendCommand("close_all_pins") }

    @objc private func onShotHotkeyChanged() {
        guard !suppressActions else { return }
        let values = ["Control+Command+A", "Option+A", "Command+Shift+A", ""]
        let idx = max(0, min(shotHotkeyPop.indexOfSelectedItem, values.count - 1))
        pushPatch(["hotkeys": ["screenshot": values[idx]]])
    }

    @objc private func onSelectionBarChanged() {
        guard !suppressActions else { return }
        let on = selBarSwitch.state == .on
        aiTargetPop.isEnabled = on
        let target = aiTargetPop.indexOfSelectedItem == 1 ? "siri" : "gemini"
        pushPatch(["selection_bar_enabled": on, "selection_ai_target": target])
    }

    @objc private func onSnapChanged() {
        guard !suppressActions else { return }
        let on = snapSwitch.state == .on
        snapGapPop.isEnabled = on
        let gaps = [0, 8, 14]
        let idx = max(0, min(snapGapPop.indexOfSelectedItem, gaps.count - 1))
        pushPatch(["snap_island_enabled": on, "snap_gap": gaps[idx]])
    }

    @objc private func onNotchShelfChanged() {
        guard !suppressActions else { return }
        pushPatch(["notch_shelf_enabled": notchShelfSwitch.state == .on])
    }

    @objc private func onICloudSyncChanged() {
        guard !suppressActions else { return }
        pushPatch(["icloud_sync_enabled": icloudSwitch.state == .on])
    }

    @objc private func onOpenICloudShortcuts() {
        sendCommand("open_icloud_shortcuts")
    }

    @objc private func onRebuildICloudIndex() {
        sendCommand("rebuild_icloud_index")
        flash("正在从 iCloud 散件库重建本地索引…")
    }

    @objc private func onFinderChanged() {
        guard !suppressActions else { return }
        sendCommand(finderSwitch.state == .on ? "finder_on" : "finder_off")
    }

    @objc private func onKeepAwakeChanged() {
        guard !suppressActions else { return }
        let vals = [0, 30, 60, -1]
        let idx = max(0, min(keepAwakePop.indexOfSelectedItem, vals.count - 1))
        sendCommand("keep_awake_\(vals[idx])")
    }

    @objc private func onLoginChanged() {
        guard !suppressActions else { return }
        sendCommand(loginSwitch.state == .on ? "login_on" : "login_off")
    }

    @objc private func onSoundChanged() {
        guard !suppressActions else { return }
        pushPatch(["sound_enabled": soundSwitch.state == .on])
    }

    @objc private func onThemeChanged() {
        guard !suppressActions else { return }
        let vals = ["system", "dark", "light"]
        let idx = max(0, min(themePop.indexOfSelectedItem, vals.count - 1))
        pushPatch(["theme": vals[idx]])
    }

    @objc private func onMonitorChanged() {
        guard !suppressActions else { return }
        pushPatch(["monitor_enabled": monitorSwitch.state == .on])
    }

    @objc private func onPlainChanged() {
        guard !suppressActions else { return }
        pushPatch(["paste_as_plain": plainSwitch.state == .on])
    }

    @objc private func onAutoCloseChanged() {
        guard !suppressActions else { return }
        pushPatch(["auto_close_after_paste": autoCloseSwitch.state == .on])
    }

    @objc private func onNumHotkeyChanged() {
        guard !suppressActions else { return }
        pushPatch(["num_hotkey_enabled": numHotkeySwitch.state == .on])
    }

    @objc private func onBoardStyleChanged() {
        guard !suppressActions else { return }
        let vals = ["list", "horizontal", "vertical"]
        let idx = max(0, min(boardStylePop.indexOfSelectedItem, vals.count - 1))
        pushPatch(["board_style": vals[idx]])
    }

    @objc private func onBoardPosChanged() {
        guard !suppressActions else { return }
        let vals = ["bottom", "follow_cursor", "screen"]
        let idx = max(0, min(boardPosPop.indexOfSelectedItem, vals.count - 1))
        pushPatch(["board_position": vals[idx]])
    }

    @objc private func onSensitivityChanged() {
        guard !suppressActions else { return }
        let vals = ["mask", "encrypt", "flag", "ignore"]
        let idx = max(0, min(sensitivityPop.indexOfSelectedItem, vals.count - 1))
        pushPatch(["sensitivity": vals[idx]])
    }

    @objc private func onStatusBarEnabledChanged() {
        guard !suppressActions else { return }
        let on = statusBarSwitch.state == .on
        glyphColorSwitch.isEnabled = on
        glyphCenterPop.isEnabled = on
        pushPatch(["statusbar": ["enabled": on]])
    }

    @objc private func onGlyphColorChanged() {
        guard !suppressActions else { return }
        pushPatch(["statusbar": ["glyph_colored": glyphColorSwitch.state == .on]])
    }

    @objc private func onGlyphCenterChanged() {
        guard !suppressActions else { return }
        let vals = ["auto", "wifi", "bluetooth", "clipboard"]
        let idx = max(0, min(glyphCenterPop.indexOfSelectedItem, vals.count - 1))
        pushPatch(["statusbar": ["glyph_center": vals[idx]]])
    }

    @objc private func onSectionSwitchChanged(_ sender: AppleToggleSwitch) {
        guard !suppressActions, let id = sender.identifier?.rawValue else { return }
        var next = statusBarSections
        if sender.state == .on {
            if !next.contains(id) {
                let order = allStatusBarSections.map(\.id)
                next.append(id)
                next.sort { (order.firstIndex(of: $0) ?? 99) < (order.firstIndex(of: $1) ?? 99) }
            }
        } else {
            next.removeAll { $0 == id }
        }
        statusBarSections = next
        pushPatch(["statusbar": ["sections": next]])
    }

    // MARK: - IPC

    private func ensureIpcToken() -> String {
        if !ipcToken.isEmpty { return ipcToken }
        if let data = try? Data(contentsOf: bridgeURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tok = root["ipc_token"] as? String {
            ipcToken = tok
        }
        return ipcToken
    }

    private func pushPatch(_ patch: [String: Any]) {
        guard isRunning else {
            flash("Halo 未运行，请先点击「启动 Halo」")
            return
        }
        lastUserWriteAt = Date()
        guard let data = try? JSONSerialization.data(withJSONObject: patch, options: []) else { return }
        let encoded = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        openHaloURL("halo-finder://config?payload=\(encoded)", activates: false, confirmMessage: "设置已立即生效")
    }

    private func sendCommand(_ name: String, onlyIfRunning: Bool = false) {
        if onlyIfRunning && !isRunning { return }
        if name != "refresh_bridge" {
            lastUserWriteAt = Date()
        }
        openHaloURL("halo-finder://command?name=\(name)", activates: false)
    }

    private func openHaloURL(_ raw: String, activates: Bool, confirmMessage: String? = nil) {
        let tok = ensureIpcToken()
        let fullRaw: String
        if !tok.isEmpty {
            let sep = raw.contains("?") ? "&" : "?"
            fullRaw = "\(raw)\(sep)token=\(tok)"
        } else {
            fullRaw = raw
        }
        guard let url = URL(string: fullRaw) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activates
        cfg.addsToRecentItems = false
        NSWorkspace.shared.open(url, configuration: cfg) { [weak self] _, error in
            DispatchQueue.main.async {
                if let error {
                    self?.flash("无法与 Halo 通信：\(error.localizedDescription)")
                } else {
                    if let confirmMessage {
                        self?.flash(confirmMessage)
                    }
                    // 延迟同步且遵守 lastUserWriteAt 防抖，避免旧 bridge 快照把开关瞬时弹回
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
                        self?.reloadFromBridge(force: false)
                    }
                }
            }
        }
    }

    private func flash(_ msg: String) {
        noticeText = msg
        heroSubtitle.stringValue = msg
        repositionHeroDot(cardW: coreCard.bounds.width)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.noticeText == msg else { return }
            self.noticeText = nil
            self.reloadFromBridge()
        }
    }
}

/// 供 Halo.app 通过 NSBundle 动态加载、与 Halo.prefPane 共用同一套像素级一致的设置视图
@objc(HaloSettingsViewFactory)
public final class HaloSettingsViewFactory: NSObject {
    @objc public static func createViewWithFrame(_ frame: NSRect) -> NSView {
        return HaloSettingsContentView(frame: frame)
    }

    @objc public static func startView(_ view: NSView) {
        (view as? HaloSettingsContentView)?.startPolling()
    }

    @objc public static func stopView(_ view: NSView) {
        (view as? HaloSettingsContentView)?.stopPolling()
    }

    @objc public static func resetView(_ view: NSView) {
        (view as? HaloSettingsContentView)?.resetToRootAndRefresh()
    }
}

// MARK: - NSPreferencePane 宿主入口

@objc(HaloPrefPane)
public final class HaloPrefPane: NSPreferencePane {
    private var contentView: HaloSettingsContentView?

    private var paneStateURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".halo/prefpane-state")
    }

    private func writePaneState(_ state: String) {
        let dir = paneStateURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? state.write(to: paneStateURL, atomically: true, encoding: .utf8)
    }

    public override func loadMainView() -> NSView {
        if let existing = contentView {
            self.mainView = existing
            return existing
        }
        let view = HaloSettingsContentView(
            frame: NSRect(x: 0, y: 0, width: nativePaneWidth, height: nativePaneHeight),
            embeddedScroll: false
        )
        self.contentView = view
        self.mainView = view
        self.mainViewDidLoad()
        return view
    }

    public override func mainViewDidLoad() {
        super.mainViewDidLoad()
        contentView?.reloadFromBridge()
    }

    public override func willSelect() {
        super.willSelect()
        writePaneState("active")
        contentView?.startPolling()
    }

    public override func didSelect() {
        super.didSelect()
        writePaneState("active")
    }

    public override func didUnselect() {
        super.didUnselect()
        writePaneState("unselected")
        contentView?.stopPolling()
    }
}
