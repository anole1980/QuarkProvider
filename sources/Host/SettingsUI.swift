import AppKit
import FileProvider

// MARK: - 夸克网盘多账号设置窗口

private final class QKSidebarNavItem: NSControl {
    var onSelect: (() -> Void)?
    private let iconView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private let dotView: NSView?
    private let guideView = NSView()
    private let isChild: Bool
    var leafSelected = false { didSet { applyAppearance() } }
    var parentActive = false { didSet { applyAppearance() } }
    private var hovered = false { didSet { applyAppearance() } }

    init(title: String, symbol: String, indent: CGFloat = 0, dotColor: NSColor? = nil, toolTipText: String? = nil, onSelect: @escaping () -> Void) {
        self.isChild = indent > 0
        self.onSelect = onSelect
        if let dotColor {
            let d = NSView()
            d.wantsLayer = true
            d.layer?.cornerRadius = 3.5
            d.layer?.backgroundColor = dotColor.cgColor
            d.translatesAutoresizingMaskIntoConstraints = false
            self.dotView = d
        } else {
            self.dotView = nil
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = toolTipText

        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: isChild ? 12 : 13.5, weight: .regular)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        labelField.stringValue = title
        labelField.font = .systemFont(ofSize: isChild ? 12.5 : 13, weight: isChild ? .regular : .medium)
        labelField.lineBreakMode = .byTruncatingTail
        labelField.translatesAutoresizingMaskIntoConstraints = false
        guideView.wantsLayer = true
        guideView.layer?.backgroundColor = NSColor.separatorColor.cgColor
        guideView.isHidden = !isChild
        guideView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(guideView)
        addSubview(iconView)
        addSubview(labelField)
        var constraints = [
            heightAnchor.constraint(equalToConstant: isChild ? 28 : 33),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12 + indent),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: isChild ? 14 : 17),
            iconView.heightAnchor.constraint(equalToConstant: isChild ? 14 : 17),
            labelField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
            guideView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            guideView.topAnchor.constraint(equalTo: topAnchor),
            guideView.bottomAnchor.constraint(equalTo: bottomAnchor),
            guideView.widthAnchor.constraint(equalToConstant: 1),
        ]
        labelField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: dotView != nil ? -24 : -10).isActive = true
        if let d = dotView {
            addSubview(d)
            constraints.append(contentsOf: [
                d.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                d.centerYAnchor.constraint(equalTo: centerYAnchor),
                d.widthAnchor.constraint(equalToConstant: 7),
                d.heightAnchor.constraint(equalToConstant: 7),
            ])
        }
        NSLayoutConstraint.activate(constraints)
        applyAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyAppearance() {
        if leafSelected {
            layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        } else if parentActive {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        } else if hovered {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        labelField.textColor = leafSelected ? .white : .labelColor
        labelField.font = .systemFont(ofSize: isChild ? 12.5 : 13, weight: (leafSelected || parentActive || !isChild) ? .medium : .regular)
        iconView.contentTintColor = leafSelected ? .white : (parentActive ? .controlAccentColor : .secondaryLabelColor)
        guideView.isHidden = !isChild || leafSelected
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { onSelect?() }
}

private final class QKAccentButton: NSButton {
    private var hovered = false { didSet { applyStyle() } }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }
    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        setup()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func setup() {
        bezelStyle = .rounded
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        setButtonType(.momentaryPushIn)
        font = .systemFont(ofSize: 12.5, weight: .medium)
        applyStyle()
    }
    override var intrinsicContentSize: NSSize {
        var s = super.intrinsicContentSize
        s.width += 22
        s.height = 28
        return s
    }
    private func applyStyle() {
        let base = NSColor.controlAccentColor
        let color = isHighlighted ? base.blended(withFraction: 0.16, of: .black) : (hovered ? base.blended(withFraction: 0.1, of: .white) : base)
        layer?.backgroundColor = (color ?? base).cgColor
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override var isHighlighted: Bool {
        didSet { applyStyle() }
    }
}

private final class SettingsCardView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
    }
}

private final class QKWindowBarView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }
}

private final class QKFlippedDocView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private enum PageMode { case account, accountsManage, global }

    private unowned let app: AppDelegate
    private(set) var window: NSWindow!
    private var settings: ProviderSettings
    private var selectedAccountID: String?
    private var page: PageMode = .account
    private var tabIndex = 0
    private var sidebarStack: NSStackView!
    private var manageNavItem: QKSidebarNavItem?
    private var globalNavItem: QKSidebarNavItem?
    private var scrollView: NSScrollView!
    private var docStack: NSStackView!
    private var tvStatusLabel: NSTextField?
    private var labelField: NSTextField?
    private var displayNameField: NSTextField?

    private var brandDisplayName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "夸克网盘"
    }

    private let intKeys: [String: WritableKeyPath<ProviderSettings, Int>] = [
        "requestTimeoutSec": \.requestTimeoutSec, "partialMinMB": \.partialMinMB,
        "partialMaxMB": \.partialMaxMB, "partialTimeoutSec": \.partialTimeoutSec,
        "uploadChunkMB": \.uploadChunkMB, "localThumbMaxMB": \.localThumbMaxMB,
        "thumbDirCacheTTLMin": \.thumbDirCacheTTLMin, "dlConcurrency": \.dlConcurrency,
        "dlChunkMB": \.dlChunkMB,
        "dirRefreshSec": \.dirRefreshSec, "manualRefreshCooldownSec": \.manualRefreshCooldownSec,
    ]
    private let boolKeys: [String: WritableKeyPath<ProviderSettings, Bool>] = [
        "inPlacePlayback": \.inPlacePlayback,
    ]
    private var intOptionValues: [String: [Int]] = [:]
    private var globalPlayerOrderValues: [String] = ["auto", "iina", "vlc", "quicktime", "builtin"]
    private var globalIdleMinutesValues: [Int] = [1, 5, 15, 30, 0]
    private var globalVideoOpenModeValues: [String] = ["partial", "streamCache"]
    private var globalStreamCloseValues: [String] = ["pause", "continue", "discard"]

    private static let tabTitles: [(String, String)] = [
        ("账户与连接", "person.circle"),
        ("Finder 与挂载", "folder"),
        ("传输与流式", "bolt"),
        ("缩略图与预览", "photo"),
        ("高级与维护", "gearshape"),
    ]

    init(app: AppDelegate) {
        self.app = app
        AccountStore.ensureLegacyMigration()
        let accounts = AccountStore.loadAccounts()
        let initial = accounts.first(where: { $0.id == AccountStore.defaultAccountID }) ?? accounts.first
        self.selectedAccountID = initial?.id
        self.settings = initial.flatMap { SharedConfig.load(accountID: $0.id)?.settings } ?? .defaults
        super.init()
        applySpotlightDefaults()
        buildWindow()
    }

    private var isSnapshot: Bool { CommandLine.arguments.contains("--snapshot-settings") }

    private var selectedAccount: AccountInfo? {
        if let id = selectedAccountID, let a = AccountStore.account(forID: id) { return a }
        let all = AccountStore.loadAccounts()
        return all.first(where: { $0.id == AccountStore.defaultAccountID }) ?? all.first
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func currentSelectedAccount() -> AccountInfo? { selectedAccount }

    private func loadSettingsForSelected() {
        if let a = selectedAccount {
            selectedAccountID = a.id
            settings = ProviderSettings.effective(SharedConfig.load(accountID: a.id)?.settings)
            app.cookieField?.stringValue = SharedConfig.load(accountID: a.id)?.cookie ?? ""
        } else {
            settings = ProviderSettings.effective(nil)
            app.cookieField?.stringValue = ""
        }
    }

    // MARK: - 窗口与侧边栏

    private func buildWindow() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 740),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = "夸克网盘 设置"
        win.minSize = NSSize(width: 980, height: 620)
        win.delegate = self
        win.isReleasedWhenClosed = false
        let root = NSView()
        win.contentView = root

        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .active
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)
        let sideSep = NSBox()
        sideSep.boxType = .separator
        sideSep.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sideSep)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.wantsLayer = true
        scroll.contentView.clipsToBounds = true
        scroll.backgroundColor = .windowBackgroundColor
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        scrollView = scroll

        let bottomBar = QKWindowBarView()
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bottomBar)
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sep)

        app.statusLabel = NSTextField(labelWithString: "修改自动保存，热生效参数约 2 秒内应用；每个账号使用独立 Finder 域")
        app.statusLabel.font = .systemFont(ofSize: 11)
        app.statusLabel.textColor = .secondaryLabelColor
        app.statusLabel.lineBreakMode = .byTruncatingTail
        app.statusLabel.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(app.statusLabel)

        // 侧边栏底部固定区：管理入口 + 添加账号
        let bottomSep = NSBox()
        bottomSep.boxType = .separator
        bottomSep.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(bottomSep)

        let m1 = QKSidebarNavItem(title: "账号管理", symbol: "person.2") { [weak self] in
            guard let self else { return }
            self.page = .accountsManage
            self.renderCurrent()
        }
        let m2 = QKSidebarNavItem(title: "通用设置", symbol: "slider.horizontal.3") { [weak self] in
            guard let self else { return }
            self.page = .global
            self.renderCurrent()
        }
        manageNavItem = m1
        globalNavItem = m2

        let bottomNavStack = NSStackView(views: [m1, m2])
        bottomNavStack.orientation = .vertical
        bottomNavStack.alignment = .leading
        bottomNavStack.spacing = 2
        bottomNavStack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        bottomNavStack.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(bottomNavStack)
        m1.widthAnchor.constraint(equalTo: bottomNavStack.widthAnchor, constant: -20).isActive = true
        m2.widthAnchor.constraint(equalTo: bottomNavStack.widthAnchor, constant: -20).isActive = true

        let bottomAdd = NSButton(title: "＋ 添加账号", target: self, action: #selector(addAccountButtonPressed))
        bottomAdd.bezelStyle = .rounded
        bottomAdd.font = .systemFont(ofSize: 12.5, weight: .medium)
        bottomAdd.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(bottomAdd)

        // 侧边栏顶部品牌区
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        if let p = Bundle.main.path(forResource: "AppIcon", ofType: "icns"), let img = NSImage(contentsOfFile: p) {
            iconView.image = img
        } else {
            iconView.image = NSImage(named: NSImage.applicationIconName)
        }
        let nameLabel = NSTextField(labelWithString: "夸克网盘")
        nameLabel.font = .systemFont(ofSize: 14, weight: .bold)
        let verLabel = NSTextField(labelWithString: "多账号 File Provider")
        verLabel.font = .systemFont(ofSize: 11)
        verLabel.textColor = .secondaryLabelColor
        iconView.widthAnchor.constraint(equalToConstant: 32).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 32).isActive = true
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        verLabel.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(iconView)
        sidebar.addSubview(nameLabel)
        sidebar.addSubview(verLabel)

        let sideScroll = NSScrollView()
        sideScroll.hasVerticalScroller = true
        sideScroll.hasHorizontalScroller = false
        sideScroll.scrollerStyle = .overlay
        sideScroll.autohidesScrollers = true
        sideScroll.drawsBackground = false
        sideScroll.borderType = .noBorder
        sideScroll.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(sideScroll)

        let sideDoc = QKFlippedDocView()
        sideDoc.translatesAutoresizingMaskIntoConstraints = false
        let sStack = NSStackView()
        sStack.orientation = .vertical
        sStack.alignment = .leading
        sStack.spacing = 2
        sStack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 8, right: 10)
        sStack.translatesAutoresizingMaskIntoConstraints = false
        sideDoc.addSubview(sStack)
        sideScroll.documentView = sideDoc
        sidebarStack = sStack

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 228),

            bottomBar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 30),

            sep.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            sep.topAnchor.constraint(equalTo: bottomBar.topAnchor),

            scroll.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: sep.topAnchor),

            sideSep.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sideSep.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sideSep.topAnchor.constraint(equalTo: root.topAnchor),
            sideSep.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            app.statusLabel.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 28),
            app.statusLabel.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -16),
            app.statusLabel.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            iconView.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            iconView.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 18),
            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            nameLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor, constant: -8),
            verLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            verLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),

            bottomAdd.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            bottomAdd.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -16),
            bottomAdd.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -12),
            bottomAdd.heightAnchor.constraint(equalToConstant: 28),

            bottomNavStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            bottomNavStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            bottomNavStack.bottomAnchor.constraint(equalTo: bottomAdd.topAnchor, constant: -6),

            bottomSep.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            bottomSep.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            bottomSep.bottomAnchor.constraint(equalTo: bottomNavStack.topAnchor),

            sideScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            sideScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sideScroll.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 12),
            sideScroll.bottomAnchor.constraint(equalTo: bottomSep.topAnchor),

            sStack.leadingAnchor.constraint(equalTo: sideDoc.leadingAnchor),
            sStack.trailingAnchor.constraint(equalTo: sideDoc.trailingAnchor),
            sStack.topAnchor.constraint(equalTo: sideDoc.topAnchor),
            sStack.bottomAnchor.constraint(equalTo: sideDoc.bottomAnchor),
            sideDoc.widthAnchor.constraint(equalTo: sideScroll.contentView.widthAnchor),
        ])

        let d = QKFlippedDocView()
        d.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        d.addSubview(stack)
        scroll.documentView = d
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: d.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: d.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: d.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: d.bottomAnchor, constant: -28),
            d.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        docStack = stack
        window = win
        window.isRestorable = false
        loadSettingsForSelected()
        renderCurrent()
    }

    private func rebuildSidebar() {
        for v in sidebarStack.arrangedSubviews { sidebarStack.removeArrangedSubview(v); v.removeFromSuperview() }

        let groupLabel = NSTextField(labelWithString: "账号")
        groupLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        groupLabel.textColor = .secondaryLabelColor
        let labelWrap = NSView()
        labelWrap.translatesAutoresizingMaskIntoConstraints = false
        groupLabel.translatesAutoresizingMaskIntoConstraints = false
        labelWrap.addSubview(groupLabel)
        NSLayoutConstraint.activate([
            groupLabel.leadingAnchor.constraint(equalTo: labelWrap.leadingAnchor, constant: 12),
            groupLabel.topAnchor.constraint(equalTo: labelWrap.topAnchor, constant: 2),
            groupLabel.bottomAnchor.constraint(equalTo: labelWrap.bottomAnchor, constant: -4),
        ])
        sidebarStack.addArrangedSubview(labelWrap)
        labelWrap.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -20).isActive = true
        if let last = sidebarStack.arrangedSubviews.last { sidebarStack.setCustomSpacing(4, after: last) }

        let accounts = AccountStore.loadAccounts()
        let contextAccountID = selectedAccountID ?? accounts.first?.id
        for a in accounts {
            let item = QKSidebarNavItem(
                title: a.label,
                symbol: "person.circle",
                dotColor: a.enabled ? .systemGreen : NSColor.gray.withAlphaComponent(0.6),
                toolTipText: "\(a.displayName) · \(a.domainID)" + (a.enabled ? "" : "（未挂载）")
            ) { [weak self] in
                guard let self else { return }
                self.selectedAccountID = a.id
                self.page = .account
                self.loadSettingsForSelected()
                self.renderCurrent()
            }
            let isCurrent = a.id == contextAccountID
            item.parentActive = isCurrent && page == .account
            sidebarStack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -20).isActive = true

            if isCurrent {
                sidebarStack.setCustomSpacing(2, after: item)
                for (idx, (t, sym)) in Self.tabTitles.enumerated() {
                    let child = QKSidebarNavItem(title: t, symbol: sym, indent: 26) { [weak self] in
                        guard let self else { return }
                        self.selectedAccountID = a.id
                        self.page = .account
                        self.tabIndex = idx
                        self.loadSettingsForSelected()
                        self.renderCurrent()
                    }
                    child.leafSelected = page == .account && tabIndex == idx
                    sidebarStack.addArrangedSubview(child)
                    child.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -20).isActive = true
                }
            }
        }
        if accounts.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: "尚未添加账号，点击下方「＋ 添加账号」开始。")
            empty.font = .systemFont(ofSize: 11.5)
            empty.textColor = .secondaryLabelColor
            sidebarStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -44).isActive = true
        }

        manageNavItem?.leafSelected = page == .accountsManage
        globalNavItem?.leafSelected = page == .global
    }

    func windowWillClose(_ notification: Notification) {
        // 窗口与控制器常驻复用：AppKit 在 close 栈内回调时释放最后强引用会导致窗口/控制器提前析构
        app.windowCreated = false
    }

    private func renderCurrent() {
        rebuildSidebar()
        switch page {
        case .account:
            renderTab(tabIndex)
            window.title = "夸克网盘 — \(selectedAccount?.label ?? "账号") · \(Self.tabTitles[min(4, max(0, tabIndex))].0)"
        case .accountsManage:
            renderAccountsManagePage()
            window.title = "夸克网盘 — 账号管理"
        case .global:
            renderGlobalPage()
            window.title = "夸克网盘 — 通用设置"
        }
        window.layoutIfNeeded()
        resetScrollToTop()
    }

    private func resetScrollToTop() {
        guard let scrollView else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - 快照

    func selectTabForSnapshot(_ index: Int) {
        page = .account
        tabIndex = index
        renderCurrent()
    }

    func snapshotAllTabs(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let accounts = AccountStore.loadAccounts()
        selectedAccountID = (accounts.first(where: { $0.id == AccountStore.defaultAccountID }) ?? accounts.first)?.id
        loadSettingsForSelected()
        let win = window!
        win.appearance = NSAppearance(named: .darkAqua)
        // 放在屏幕坐标之外渲染，绝不抢焦点、不弹模态
        win.setFrameOrigin(NSPoint(x: -6000, y: -6000))
        win.orderBack(nil)
        for i in 0..<5 {
            selectTabForSnapshot(i)
            resetScrollToTop()
            captureView(win.contentView, to: URL(fileURLWithPath: "\(dir)/tab\(i).png"))
        }
        page = .accountsManage
        renderCurrent()
        resetScrollToTop()
        captureView(win.contentView, to: URL(fileURLWithPath: "\(dir)/accounts-manage.png"))
        page = .global
        renderCurrent()
        resetScrollToTop()
        captureView(win.contentView, to: URL(fileURLWithPath: "\(dir)/global.png"))

        // 浅色模式抽查
        win.appearance = NSAppearance(named: .aqua)
        page = .account
        tabIndex = 0
        renderCurrent()
        resetScrollToTop()
        captureView(win.contentView, to: URL(fileURLWithPath: "\(dir)/tab0-light.png"))
        win.appearance = NSAppearance(named: .darkAqua)

        // 添加账号 sheet 仅离屏渲染内容视图，不调用 runModal / beginSheet
        let sheet = makeAddAccountSheet()
        if let content = sheet.contentView {
            sheet.appearance = NSAppearance(named: .darkAqua)
            sheet.setFrameOrigin(NSPoint(x: -6000, y: -6000))
            sheet.orderBack(nil)
            sheet.layoutIfNeeded()
            captureView(content, to: URL(fileURLWithPath: "\(dir)/add-account-sheet.png"))
            sheet.orderOut(nil)
        }
        win.orderOut(nil)
    }

    private func captureView(_ view: NSView?, to url: URL) {
        guard let view else { return }
        view.layoutSubtreeIfNeeded()
        if let win = view.window { win.layoutIfNeeded() }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        }
    }

    // MARK: - 账号 Tab 0-4

    private func renderTab(_ index: Int) {
        for v in docStack.arrangedSubviews { docStack.removeArrangedSubview(v); v.removeFromSuperview() }
        tvStatusLabel = nil
        labelField = nil
        displayNameField = nil
        guard let account = selectedAccount else {
            addHeader("尚无账号", "添加第一个夸克账号以创建独立的 Finder 挂载。")
            addCard("快速开始", [
                buttonRow("添加账号", "每个夸克账号对应独立的 Finder 域与数据目录", [
                    makeButton("＋ 添加夸克账号", #selector(addAccountButtonPressed), primary: true)
                ])
            ])
            return
        }

        let context = "\(account.label)  ·  \(account.domainID)"
        let mountBadge: (String, NSColor) = account.enabled ? ("已启用挂载", .systemGreen) : ("未启用挂载", .secondaryLabelColor)

        switch index {
        case 0:
            addHeader("账户与连接", "管理当前账号的显示名称与登录凭证；凭证操作互不影响其他账号。",
                      context: context, badge: mountBadge)
            let brand = brandDisplayName
            let namingNote = "单账号时 Finder 侧边栏显示品牌名「\(brand)」，多账号时系统拼为「\(brand) — 域显示名」。"
            addCard("名称与 Finder 显示", [
                textFieldRow("账号备注名", "显示在左侧账号列表中，便于区分多个账号", text: account.label, action: #selector(accountLabelEdited(_:)), ref: &labelField),
                infoRow("Finder 品牌名", brand),
                textFieldRow("域显示名", "目录名后缀；多账号时也作侧边栏后缀，各账号唯一",
                             text: account.displayName, action: #selector(displayNameEdited(_:)), ref: &displayNameField),
                infoRow("挂载目录", mountPath(for: account)),
            ], note: namingNote + (account.id == AccountStore.defaultAccountID ? "默认域保留原标识（com.guobin.quarkpan.main）与原文件视图。" : ""))
            displayNameField?.toolTip = "对应 NSFileProviderDomain.displayName：非空、不含 / 或 :、各账号唯一；修改后点击「连接并启用该账号」原地更新（不卸载重建）"

            addCard("网页 Cookie", [
                cookieRow(for: account),
            ], note: "Cookie 中的 __pus 约 4 天过期，仅影响网页列表与上传；原画与缩略图使用下方独立 TV Token。",
               footerLeft: [makeButton("卸载本账号挂载", #selector(disableSelectedAccountUI), destructive: true)],
               footerRight: [
                   makeButton("仅保存凭证", #selector(saveCredentialsOnlyPressed)),
                   makeButton("连接并启用该账号", #selector(connectSelectedAccountUI), primary: true),
               ])

            addCard("TV 原画通道", [
                statusLabelRow("授权状态", "检测中…", ref: &tvStatusLabel),
            ], note: "凭证存于本账号 tvstate.json，仅同步至本账号预览副本；更新后扩展约 2 秒内自动热重载。",
               footerRight: [
                   makeButton("立即刷新", #selector(tvRefreshPressed)),
                   makeButton("扫码授权 / 重新授权", #selector(tvQRPressed)),
               ])

        case 1:
            addHeader("Finder 与挂载", "管理本账号的 Finder 挂载入口与远端目录刷新策略。",
                      context: context, badge: mountBadge)
            addCard("挂载目录", [
                infoRow("挂载路径", mountPath(for: account)),
                infoRow("域显示名", account.displayName),
                infoRow("域标识", account.domainID),
            ], note: "「唤醒同步」仅向本账号域发送 workingSet 信号，不触发全量重新导入，也不影响其他账号。",
               footerRight: [
                   makeButton("打开挂载目录", #selector(openMountPressed)),
                   makeButton("刷新目录", #selector(refreshNowPressed)),
                   makeButton("唤醒同步", #selector(wakeSyncPressed)),
               ])
            addCard("远端目录自动刷新", [
                popupRow("轮询刷新间隔", "后台轮询最近浏览过的目录，自动刷新外部变更", key: "dirRefreshSec", options: [("30 秒", 30), ("60 秒（默认）", 60), ("2 分钟", 120), ("5 分钟", 300), ("10 分钟", 600), ("关闭自动刷新", 0)], current: settings.dirRefreshSec),
                popupRow("增量刷新对账间隔", "enumerateChanges 时先查远端的最小间隔", key: "manualRefreshCooldownSec", options: [("1 秒", 1), ("3 秒（默认）", 3), ("5 秒", 5), ("10 秒", 10), ("关闭增量远端对账", 0)], current: settings.manualRefreshCooldownSec),
            ])

        case 2:
            addHeader("传输与流式", "分片拉取、并发下载与上传参数；修改后约 2 秒热生效。",
                      context: context, badge: mountBadge)
            addCard("分片拉取与播放", [
                popupRow("最小预取块大小", "读取一小段时最少拉取的字节数", key: "partialMinMB", options: [("1 MB", 1), ("2 MB（默认）", 2), ("4 MB", 4), ("8 MB", 8)], current: settings.partialMinMB),
                popupRow("单次拉取上限", "单次 HTTP Range 请求最大跨度", key: "partialMaxMB", options: [("16 MB", 16), ("32 MB", 32), ("64 MB（默认）", 64), ("128 MB", 128)], current: settings.partialMaxMB),
                popupRow("分片下载超时", "单次 Range 数据请求超时时间", key: "partialTimeoutSec", options: [("20 秒", 20), ("30 秒（默认）", 30), ("60 秒", 60)], current: settings.partialTimeoutSec),
                toggleRow("双击视频原地流式播放", "由宿主回环代理接管视频播放，只走分片拉取", key: "inPlacePlayback", value: settings.inPlacePlayback),
            ], note: "播放器选择为跨账号全局设置，请在左侧「通用设置」中配置。")
            addCard("下载、上传与网络", [
                sliderRow("并发连接数", "整文件下载的并发 Worker 数量（1–8）", key: "dlConcurrency", min: 1, max: 8, current: settings.dlConcurrency),
                popupRow("下载分块大小", "整文件下载每个并发 Worker 的 Range 块大小", key: "dlChunkMB", options: [("4 MB", 4), ("8 MB（默认）", 8), ("16 MB", 16)], current: settings.dlChunkMB),
                popupRow("上传分块兜底值", "服务端未下发 part_size 时使用的分块大小", key: "uploadChunkMB", options: [("4 MB", 4), ("8 MB（默认）", 8), ("16 MB", 16), ("32 MB", 32)], current: settings.uploadChunkMB),
                popupRow("API 接口请求超时", "目录列表、上传预请求等 Web 接口超时时间", key: "requestTimeoutSec", options: [("30 秒", 30), ("60 秒（默认）", 60), ("120 秒", 120)], current: settings.requestTimeoutSec),
            ])

        case 3:
            addHeader("缩略图与预览", "TV 缩略图索引缓存、文档封面生成上限与预览工具。",
                      context: context, badge: mountBadge)
            addCard("缩略图与预览", [
                popupRow("缩略图索引缓存时长", "fid → 缩略图 URL 缓存时间，遇 401/403 自动重列", key: "thumbDirCacheTTLMin", options: [("5 分钟", 5), ("10 分钟（默认）", 10), ("30 分钟", 30), ("60 分钟", 60)], current: settings.thumbDirCacheTTLMin),
                popupRow("本地文档缩略图上限", "PDF / Office 本地封面生成的最大体积（0 为关闭）", key: "localThumbMaxMB", options: [("32 MB", 32), ("64 MB（默认）", 64), ("128 MB", 128), ("关闭本地生成", 0)], current: settings.localThumbMaxMB),
            ], note: "「重新加载配置」重存本账号 config.json 并唤醒同步，全程热重载，不影响其他账号的在途下载。",
               footerRight: [
                   makeButton("视频预览窗口", #selector(videoPreviewPressed)),
                   makeButton("重新加载配置", #selector(reloadConfigPressed)),
               ])

        default:
            addHeader("高级与维护", "本账号数据目录、脱敏配置导出与诊断。",
                      context: context, badge: mountBadge)
            addCard("数据与诊断", [
                infoRow("数据目录", SharedConfig.accountDir(account.id)),
            ], note: "脱敏导出会将 Cookie 掩码为 \"***\" 且不包含 TV Token。播放器与 Spotlight 等全局项在「通用设置」配置。",
               footerRight: [
                   makeButton("导出脱敏配置", #selector(exportSettingsPressed)),
                   makeButton("打开数据目录", #selector(openDataDirPressed)),
               ])
        }
        updateTVStatusLabel()
    }

    // MARK: - 账号管理页

    private func renderAccountsManagePage() {
        for v in docStack.arrangedSubviews { docStack.removeArrangedSubview(v); v.removeFromSuperview() }
        let accounts = AccountStore.loadAccounts()
        addHeader("账号管理", "每个夸克账号拥有独立的 Finder 域、Cookie 与 TV Token。",
                  badge: ("\(accounts.count) 个账号", .controlAccentColor))
        addCard("添加与检测", [
            buttonRow("多账号挂载", "「全部测试连接」只读验证各账号 Cookie，不改动域挂载", [
                makeButton("＋ 添加夸克账号", #selector(addAccountButtonPressed), primary: true),
                makeButton("全部测试连接", #selector(testAllAccountsPressed)),
            ]),
        ])

        let map = AccountStore.loadMountMap()
        if accounts.isEmpty {
            addCard("暂无账号", [infoRow("提示", "点击上方「＋ 添加夸克账号」添加第一个夸克网盘账号")])
            return
        }
        for a in accounts {
            let tvPath = AccountStore.accountDir(a.id) + "/tvstate.json"
            let tvLocalOK = ((try? Data(contentsOf: URL(fileURLWithPath: tvPath))).flatMap { try? JSONDecoder().decode(QuarkTVState.self, from: $0) }?.accessToken?.isEmpty == false)
            let cookieOK = (SharedConfig.load(accountID: a.id)?.cookie.isEmpty == false)
            let mp = map.first(where: { $0.accountID == a.id })?.mountPath ?? AccountStore.fallbackCloudStoragePath(displayName: a.displayName)

            let sw = NSSwitch()
            sw.state = a.enabled ? .on : .off
            sw.identifier = NSUserInterfaceItemIdentifier("enable:\(a.id)")
            sw.target = self
            sw.action = #selector(accountEnableSwitchChanged(_:))

            addCard(a.label, [
                infoRow("凭证状态", "\(cookieOK ? "Cookie 已配置" : "Cookie 未配置")  ·  TV \(tvLocalOK ? "已授权" : "未授权")"),
                infoRow("挂载目录", mp),
                infoRow("域标识", a.domainID),
            ], note: (a.id == AccountStore.defaultAccountID ? "默认域平滑迁移账号 · " : "") + "域显示名：\(a.displayName)",
               footerLeft: [labeledSwitchControl(sw, label: "启用挂载")],
               footerRight: [
                   makeButton("编辑设置", #selector(editAccountCardPressed), identifier: "edit:\(a.id)"),
                   makeButton("在 Finder 中显示", #selector(revealAccountCardPressed), identifier: "reveal:\(a.id)"),
                   makeButton("移除账号…", #selector(removeAccountCardPressed), destructive: true, identifier: "remove:\(a.id)"),
               ])
        }

        addCard("多账号隔离说明", [
            noteRow("域隔离", "每个账号注册独立 NSFileProviderDomain，互不收删对方 Finder 挂载。"),
            noteRow("进程内隔离", "目录缓存、下载分片器、取消与刷新队列、路径映射均按域隔离。"),
            noteRow("凭证隔离", "Cookie 存于 accounts/<id>/config.json；TV Token 独立保存并仅同步给本账号预览。"),
        ])
    }

    @objc private func accountEnableSwitchChanged(_ sender: NSSwitch) {
        let id = String((sender.identifier?.rawValue ?? "").dropFirst("enable:".count))
        guard let account = AccountStore.account(forID: id) else { return }
        let turnOn = sender.state == .on
        app.setStatus(turnOn ? "正在启用账号「\(account.label)」…" : "正在卸载账号「\(account.label)」挂载…", .systemBlue)
        Task {
            do {
                if turnOn {
                    _ = try await AccountOperations.enableAccount(account)
                    await MainActor.run { self.app.setStatus("✅ 账号「\(account.label)」挂载已启用", .systemGreen) }
                } else {
                    _ = try await AccountOperations.disableAccount(account)
                    await MainActor.run { self.app.setStatus("已卸载账号「\(account.label)」挂载（保留账号数据）", .secondaryLabelColor) }
                }
                await MainActor.run { self.renderCurrent() }
            } catch {
                await MainActor.run {
                    self.app.setStatus("操作失败: \(error.localizedDescription)", .systemRed)
                    sender.state = turnOn ? .off : .on
                }
            }
        }
    }

    @objc private func editAccountCardPressed(_ sender: NSButton) {
        guard let aid = sender.identifier?.rawValue.split(separator: ":").dropFirst().first.map(String.init) else { return }
        selectedAccountID = aid
        page = .account
        tabIndex = 0
        loadSettingsForSelected()
        renderCurrent()
    }

    @objc private func revealAccountCardPressed(_ sender: NSButton) {
        guard let aid = sender.identifier?.rawValue.split(separator: ":").dropFirst().first.map(String.init),
              let account = AccountStore.account(forID: aid) else { return }
        let mp = mountPath(for: account)
        NSWorkspace.shared.open(URL(fileURLWithPath: mp, isDirectory: true))
    }

    @objc private func removeAccountCardPressed(_ sender: NSButton) {
        guard let aid = sender.identifier?.rawValue.split(separator: ":").dropFirst().first.map(String.init),
              let account = AccountStore.account(forID: aid) else { return }
        let alert = NSAlert()
        alert.messageText = "移除账号「\(account.label)」？"
        alert.informativeText = "仅卸载该账号的 Finder 域（\(account.domainID)），其他账号不受影响。\n本账号配置目录将移至 RemovedAccounts 可逆备份，云端文件不会被删除。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "移除账号")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            do {
                let backup = try await AccountOperations.removeAccount(account)
                await MainActor.run {
                    let remaining = AccountStore.loadAccounts()
                    self.selectedAccountID = remaining.first?.id
                    self.loadSettingsForSelected()
                    self.page = remaining.isEmpty ? .accountsManage : .accountsManage
                    self.app.setStatus("已移除账号「\(account.label)」，数据备份至 \(backup)", .systemGreen)
                    self.renderCurrent()
                }
            } catch {
                await MainActor.run { self.app.setStatus("移除账号失败: \(error.localizedDescription)", .systemRed) }
            }
        }
    }

    @objc private func testAllAccountsPressed() {
        let accounts = AccountStore.loadAccounts()
        guard !accounts.isEmpty else { app.setStatus("暂无账号可测试", .systemOrange); return }
        app.setStatus("正在只读测试 \(accounts.count) 个账号连接…", .systemBlue)
        Task {
            var okCount = 0
            var details: [String] = []
            for a in accounts {
                guard let cfg = SharedConfig.load(accountID: a.id), !cfg.cookie.isEmpty else {
                    details.append("\(a.label):未配置Cookie")
                    continue
                }
                do {
                    let list = try await QuarkClient(config: cfg).list(nil)
                    okCount += 1
                    details.append("\(a.label):\(list.count)项")
                } catch {
                    details.append("\(a.label):失败")
                }
            }
            await MainActor.run {
                self.app.setStatus("连接测试 \(okCount)/\(accounts.count) 通过（" + details.joined(separator: "，") + "）",
                                   okCount == accounts.count ? .systemGreen : .systemOrange)
            }
        }
    }

    // MARK: - 添加账号 Sheet

    private var addSheetWindow: NSWindow?
    private var addLabelField: NSTextField?
    private var addCookieField: NSSecureTextField?
    private var addDisplayField: NSTextField?
    private var inheritParamsSwitch: NSSwitch?
    private var bindTVSwitch: NSSwitch?
    private var addSheetStatusLabel: NSTextField?
    private var addDisplayEditedManually = false

    @objc private func addAccountButtonPressed() {
        if let existing = addSheetWindow, let parent = existing.sheetParent {
            parent.endSheet(existing)
            addSheetWindow = nil
        }
        let sheet = makeAddAccountSheet()
        addSheetWindow = sheet
        window.beginSheet(sheet, completionHandler: nil)
    }

    private func makeAddAccountSheet() -> NSWindow {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "添加夸克账号"
        sheet.isReleasedWhenClosed = false
        sheet.isOpaque = true
        sheet.backgroundColor = .windowBackgroundColor
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        sheet.contentView = container

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
        ])

        addHeader("添加夸克账号", "独立域与配置目录；不复制其他账号的 Cookie 或 TV Token。", into: stack)

        var lf: NSTextField? = nil
        var df: NSTextField? = nil
        var cf: NSSecureTextField? = nil
        addLabelField = nil
        addDisplayField = nil

        let labelRow = sheetTextRow("账号备注名", "如：主号 / 工作号 / 小号", initial: "", placeholder: "例如：小号",
                                    action: #selector(addLabelEdited(_:)), ref: &lf)
        let cookieField = NSSecureTextField()
        cookieField.font = .systemFont(ofSize: 12)
        cookieField.placeholderString = "粘贴 pan.quark.cn 完整 Cookie"
        cookieField.translatesAutoresizingMaskIntoConstraints = false
        cookieField.widthAnchor.constraint(equalToConstant: 250).isActive = true
        let pasteBtn = makeButton("粘贴", #selector(pasteIntoAddCookie))
        let cookieStack = NSStackView(views: [cookieField, pasteBtn])
        cookieStack.orientation = .horizontal
        cookieStack.spacing = 8
        cookieStack.translatesAutoresizingMaskIntoConstraints = false
        cf = cookieField

        let displayRow = sheetTextRow("域显示名", "目录后缀与多账号侧边栏后缀（唯一）", initial: "", placeholder: "夸克网盘 - 小号",
                                      action: #selector(addDisplayEdited(_:)), ref: &df)
        if df != nil { df!.stringValue = "夸克网盘 - 新账号" }

        addCard("账号凭证与域显示名", [
            labelRow,
            sheetWrapRow("网页 Cookie", "独立存于本账号目录 config.json（0600）", cookieStack),
            displayRow,
        ], into: stack)

        let inh = NSSwitch()
        inh.state = .on
        inh.translatesAutoresizingMaskIntoConstraints = false
        let bind = NSSwitch()
        bind.state = .off
        bind.translatesAutoresizingMaskIntoConstraints = false
        inheritParamsSwitch = inh
        bindTVSwitch = bind

        addCard("参数与 TV 授权选项", [
            sheetWrapRow("沿用当前账号参数", "分片、上传与缩略图参数；不含 Cookie 与 TV Token", inh),
            sheetWrapRow("添加后立即扫码绑定 TV Token", "TV 原画与 TV 缩略图需要本账号独立授权", bind),
        ], note: "不扫码也可先用 Cookie 浏览与下载文件，TV 原画播放需另行扫码授权。", into: stack)

        let status = NSTextField(wrappingLabelWithString: "验证通过后会先注册新域再写入 accounts.json；失败自动清理，不残留半注册域。")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false
        addSheetStatusLabel = status

        let verifyBtn = makeButton("验证并挂载新账号", #selector(verifyAndMountNewAccountPressed), primary: true)
        verifyBtn.keyEquivalent = "\r"
        let cancelBtn = makeButton("取消", #selector(cancelAddAccountSheet))
        let btnStack = NSStackView(views: [cancelBtn, verifyBtn])
        btnStack.orientation = .horizontal
        btnStack.spacing = 8

        let bottomWrap = NSView()
        bottomWrap.translatesAutoresizingMaskIntoConstraints = false
        bottomWrap.addSubview(status)
        bottomWrap.addSubview(btnStack)
        btnStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: bottomWrap.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: bottomWrap.trailingAnchor),
            status.topAnchor.constraint(equalTo: bottomWrap.topAnchor),

            btnStack.trailingAnchor.constraint(equalTo: bottomWrap.trailingAnchor),
            btnStack.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 10),
            btnStack.bottomAnchor.constraint(equalTo: bottomWrap.bottomAnchor),
        ])
        stack.addArrangedSubview(bottomWrap)
        bottomWrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        stack.setCustomSpacing(14, after: stack.arrangedSubviews[stack.arrangedSubviews.count - 2])

        addLabelField = lf
        addCookieField = cf
        addDisplayField = df
        addDisplayEditedManually = false

        container.layoutSubtreeIfNeeded()
        let fitH = stack.fittingSize.height + 20 + 20
        sheet.setContentSize(NSSize(width: 600, height: fitH))
        return sheet
    }

    private func sheetTextRow(_ label: String, _ sub: String, initial: String, placeholder: String, action: Selector, ref: inout NSTextField?) -> NSView {
        let tf = NSTextField()
        tf.isEditable = true
        tf.isBezeled = true
        tf.stringValue = initial
        tf.placeholderString = placeholder
        tf.target = self
        tf.action = action
        tf.delegate = self
        tf.font = .systemFont(ofSize: 12.5)
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.widthAnchor.constraint(equalToConstant: 280).isActive = true
        ref = tf
        return sheetWrapRow(label, sub, tf)
    }

    private func sheetWrapRow(_ label: String, _ sub: String, _ ctrl: NSView) -> NSView {
        wrapRow(label, sub, ctrl)
    }

    @objc private func addLabelEdited(_ sender: NSTextField) {
        if !addDisplayEditedManually, let df = addDisplayField {
            let l = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            df.stringValue = l.isEmpty ? "夸克网盘" : "夸克网盘 - \(l)"
        }
    }

    @objc private func addDisplayEdited(_ sender: NSTextField) {
        addDisplayEditedManually = true
    }

    nonisolated func controlTextDidChange(_ obj: Notification) {
        MainActor.assumeIsolated {
            guard let tf = obj.object as? NSTextField, tf === addLabelField else { return }
            addLabelEdited(tf)
        }
    }

    @objc private func pasteIntoAddCookie() {
        if let s = NSPasteboard.general.string(forType: .string), !s.isEmpty {
            addCookieField?.stringValue = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @objc private func cancelAddAccountSheet() {
        if let s = addSheetWindow, let p = s.sheetParent { p.endSheet(s); addSheetWindow = nil }
    }

    @objc private func verifyAndMountNewAccountPressed() {
        let label = (addLabelField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = label.isEmpty ? "夸克账号" : label
        let cookie = (addCookieField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDisplay = (addDisplayField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalDisplay = rawDisplay.isEmpty ? "夸克网盘 - \(finalLabel)" : rawDisplay
        guard !cookie.isEmpty else {
            addSheetStatusLabel?.stringValue = "请填写网页 Cookie"
            addSheetStatusLabel?.textColor = .systemRed
            return
        }
        let displayName: String
        do {
            displayName = try AccountOperations.validateDisplayName(finalDisplay, excludingAccountID: nil)
        } catch {
            addSheetStatusLabel?.stringValue = error.localizedDescription
            addSheetStatusLabel?.textColor = .systemRed
            return
        }

        let newID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let newDomainID = "com.guobin.quarkpan.acct." + newID
        let baseSettings: ProviderSettings = (inheritParamsSwitch?.state == .on)
            ? settings : .defaults
        var acctSettings = baseSettings
        // 全局键由 GlobalSettings 统一覆盖，此处保持副本一致
        acctSettings = ProviderSettings.effective(acctSettings)
        let cfg = QuarkConfig(cookie: cookie, settings: acctSettings)
        let account = AccountInfo(id: newID, label: finalLabel, domainID: newDomainID, displayName: displayName, enabled: true)

        addSheetStatusLabel?.stringValue = "正在验证 Cookie（只读列出根目录）…"
        addSheetStatusLabel?.textColor = .systemBlue

        Task {
            do {
                // 1. 先只读验证，不写配置、不注册域
                let entries = try await QuarkClient(config: cfg).list(nil)
                await MainActor.run { self.addSheetStatusLabel?.stringValue = "验证通过（根目录 \(entries.count) 项），正在注册独立域…" }

                // 2. 保存独立配置（0600）并仅添加新域；任何失败清理回滚
                try SharedConfig.save(cfg, accountID: newID)
                let newDomain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: newDomainID), displayName: displayName)
                do {
                    try await NSFileProviderManager.add(newDomain)
                } catch {
                    try? FileManager.default.removeItem(atPath: AccountStore.accountDir(newID))
                    try? await NSFileProviderManager.remove(newDomain)
                    throw error
                }

                // 3. 写入 accounts.json 并刷新 mountmap / QL 同步
                var all = AccountStore.loadAccounts()
                all.append(account)
                try AccountStore.saveAccounts(all)
                _ = await Task.detached(priority: .utility) { AccountStore.refreshMountMapAndTVSync(accounts: all) }.value

                let wantTVQR = self.bindTVSwitch?.state == .on
                await MainActor.run {
                    if let s = self.addSheetWindow, let p = s.sheetParent { p.endSheet(s); self.addSheetWindow = nil }
                    self.selectedAccountID = newID
                    self.page = .account
                    self.tabIndex = 0
                    self.loadSettingsForSelected()
                    self.renderCurrent()
                    self.app.setStatus("✅ 新账号「\(finalLabel)」已挂载（根目录 \(entries.count) 项）。TV 原画需扫码绑定 TV Token", .systemGreen)
                    if wantTVQR { self.presentTVQRSheet(for: account) }
                }
            } catch {
                await MainActor.run {
                    self.addSheetStatusLabel?.stringValue = "添加失败（已清理，无残留域）: \(error.localizedDescription)"
                    self.addSheetStatusLabel?.textColor = .systemRed
                }
            }
        }
    }

    // MARK: - 通用设置页（全局项）

    private var globalSettings: GlobalSettings { GlobalSettingsStore.current }

    private func renderGlobalPage() {
        for v in docStack.arrangedSubviews { docStack.removeArrangedSubview(v); v.removeFromSuperview() }
        addHeader("通用设置", "以下设置跨所有夸克账号生效，保存在宿主 global-settings.json 中。")
        let g = globalSettings
        addCard("播放与系统", [
            popupRow("播放器选择", "双击挂载内视频时使用的播放器（对所有账号生效）", key: "g_playerOrder",
                     options: [("自动（跟随系统默认）", "auto"), ("指定 IINA", "iina"), ("指定 VLC", "vlc"), ("指定 QuickTime Player", "quicktime"), ("内置 AVPlayer 窗口", "builtin")],
                     current: g.playerOrder),
            popupRow("视频打开模式", "边下边存：边播边后台下满整文件并物化，关闭播放器后可续传", key: "g_videoOpenMode",
                     options: [("纯分片流（按需拉取，不落盘）", "partial"), ("边下边存（全量落盘 + 实时转发）", "streamCache")],
                     current: g.videoOpenMode),
            popupRow("关闭播放器后动作", "边下边存模式下，所有播放器断开连接 25 秒后执行（暂停后下次播放自动续传）", key: "g_streamCloseAction",
                     options: [("暂停下载并保留进度（默认）", "pause"), ("继续后台下载", "continue"), ("停止并丢弃未下完缓存", "discard")],
                     current: g.streamCloseAction),
            toggleRow("阻止 Spotlight 索引拉取文件", "免物化 mdworker 进程，防止后台索引触发整文件下载", key: "g_spotlightNoMat", value: g.spotlightNoMat),
            popupRow("后台服务空闲自动退出", "静默拉起宿主后，空闲多久自动退出", key: "g_idleExitMinutes",
                     options: [("1 分钟", 1), ("5 分钟（默认）", 5), ("15 分钟", 15), ("30 分钟", 30), ("永不自动退出", 0)], current: g.idleExitMinutes),
        ])

        addCard("跨账号参数同步", [
            infoRow("当前源账号", selectedAccount?.label ?? "未选择"),
        ], note: "将源账号的分片、超时、上传/下载并发与分块、缩略图等参数同步到其他全部账号；各账号 Cookie 保持不变，约 2 秒内热生效。",
           footerRight: [makeButton("同步到所有其他账号", #selector(syncTransferParamsPressed))])

        addCard("数据目录", [
            infoRow("扩展数据目录", SharedConfig.appSupportDir),
        ], footerRight: [makeButton("打开数据目录", #selector(openGlobalDataDirPressed))])
    }

    @objc private func syncTransferParamsPressed() {
        guard let src = selectedAccount else { app.setStatus("请先选择源账号", .systemOrange); return }
        let srcSettings = SharedConfig.load(accountID: src.id)?.settings ?? settings
        let all = AccountStore.loadAccounts().filter { $0.id != src.id }
        var synced = 0
        for target in all {
            guard var cfg = SharedConfig.load(accountID: target.id) else { continue }
            let cookie = cfg.cookie // 保留各账号自己的 Cookie
            var s = cfg.settings ?? .defaults
            s.partialMinMB = srcSettings.partialMinMB
            s.partialMaxMB = srcSettings.partialMaxMB
            s.partialTimeoutSec = srcSettings.partialTimeoutSec
            s.uploadChunkMB = srcSettings.uploadChunkMB
            s.dlConcurrency = srcSettings.dlConcurrency
            s.dlChunkMB = srcSettings.dlChunkMB
            s.localThumbMaxMB = srcSettings.localThumbMaxMB
            s.thumbDirCacheTTLMin = srcSettings.thumbDirCacheTTLMin
            s.thumbQualityOrder = srcSettings.thumbQualityOrder
            s.healThresholdKB = srcSettings.healThresholdKB
            s.healCooldownSec = srcSettings.healCooldownSec
            cfg = QuarkConfig(cookie: cookie, settings: s)
            if (try? SharedConfig.save(cfg, accountID: target.id)) != nil { synced += 1 }
        }
        ProviderSettingsStore.invalidate()
        app.setStatus("✅ 已将账号「\(src.label)」的传输/缩略图参数同步到 \(synced)/\(all.count) 个其他账号（Cookie 不变）", .systemGreen)
    }

    @objc private func openGlobalDataDirPressed() {
        try? FileManager.default.createDirectory(atPath: SharedConfig.appSupportDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: SharedConfig.appSupportDir, isDirectory: true))
    }

    // MARK: - 控件动作（账号级）

    @objc private func popupChanged(_ sender: NSPopUpButton) {
        guard let key = sender.identifier?.rawValue else { return }
        let idx = sender.indexOfSelectedItem
        if key == "g_playerOrder" {
            guard globalPlayerOrderValues.indices.contains(idx) else { return }
            GlobalSettingsStore.update { $0.playerOrder = globalPlayerOrderValues[idx] }
            app.setStatus("已保存全局播放器顺序", .systemGreen)
            return
        }
        if key == "g_videoOpenMode" {
            guard globalVideoOpenModeValues.indices.contains(idx) else { return }
            GlobalSettingsStore.update { $0.videoOpenMode = globalVideoOpenModeValues[idx] }
            app.setStatus("已保存全局视频打开模式", .systemGreen)
            return
        }
        if key == "g_streamCloseAction" {
            guard globalStreamCloseValues.indices.contains(idx) else { return }
            GlobalSettingsStore.update { $0.streamCloseAction = globalStreamCloseValues[idx] }
            app.setStatus("已保存关闭播放器后的下载动作", .systemGreen)
            return
        }
        if key == "g_idleExitMinutes" {
            guard globalIdleMinutesValues.indices.contains(idx) else { return }
            GlobalSettingsStore.update { $0.idleExitMinutes = globalIdleMinutesValues[idx] }
            app.resetIdleExitTimer()
            app.setStatus("已保存全局空闲退出时间", .systemGreen)
            return
        }
        if let kp = intKeys[key], idx >= 0, idx < (intOptionValues[key]?.count ?? 0) {
            settings[keyPath: kp] = intOptionValues[key]![idx]
        } else { return }
        saveSettings()
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        guard let key = sender.identifier?.rawValue, let kp = intKeys[key] else { return }
        settings[keyPath: kp] = Int(sender.intValue)
        for case let lbl as NSTextField in sender.superview?.subviews ?? [] { lbl.stringValue = "\(sender.intValue)" }
        saveSettings()
    }

    @objc private func toggleChanged(_ sender: NSSwitch) {
        guard let key = sender.identifier?.rawValue else { return }
        let on = sender.state == .on
        if key == "g_spotlightNoMat" {
            GlobalSettingsStore.update { $0.spotlightNoMat = on }
            applySpotlightDefaults()
            app.setStatus("已保存 Spotlight 免物化全局设置", .systemGreen)
            return
        }
        guard let kp = boolKeys[key] else { return }
        settings[keyPath: kp] = on
        saveSettings()
    }

    @objc private func accountLabelEdited(_ sender: NSTextField) {
        guard let account = selectedAccount else { return }
        let newLabel = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newLabel.isEmpty, newLabel != account.label else { return }
        var all = AccountStore.loadAccounts()
        if let idx = all.firstIndex(where: { $0.id == account.id }) {
            all[idx].label = newLabel
            try? AccountStore.saveAccounts(all)
            app.setStatus("已更新账号备注名为「\(newLabel)」", .systemGreen)
            rebuildSidebar()
        }
    }

    @objc private func displayNameEdited(_ sender: NSTextField) {
        guard let account = selectedAccount else { return }
        do {
            let valid = try AccountOperations.validateDisplayName(sender.stringValue, excludingAccountID: account.id)
            var all = AccountStore.loadAccounts()
            if let idx = all.firstIndex(where: { $0.id == account.id }) {
                all[idx].displayName = valid
                try? AccountStore.saveAccounts(all)
                awaitTaskRefreshMountMap()
            }
            app.setStatus("已保存域显示名「\(valid)」；若该账号已挂载，点击「连接并启用该账号」原地更新", .systemGreen)
        } catch {
            app.setStatus(error.localizedDescription, .systemRed)
        }
    }

    private func awaitTaskRefreshMountMap() {
        Task.detached(priority: .utility) { AccountStore.refreshMountMapAndTVSync() }
    }

    private func mountPath(for account: AccountInfo) -> String {
        AccountStore.loadMountMap().first(where: { $0.accountID == account.id })?.mountPath
            ?? AccountStore.fallbackCloudStoragePath(displayName: account.displayName)
    }

    private func currentFormLabelAndDisplay() -> (String?, String?) {
        let l = labelField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let d = displayNameField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return (l?.isEmpty == true ? nil : l, d?.isEmpty == true ? nil : d)
    }

    @objc func connectSelectedAccountUI() {
        guard let account = selectedAccount else { app.setStatus("请先选择或添加一个账号", .systemOrange); return }
        let cookie = (app.cookieField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookie.isEmpty else { app.setStatus("Cookie 不能为空", .systemRed); return }
        let (lbl, disp) = currentFormLabelAndDisplay()
        app.setStatus("正在验证 Cookie 并启用账号「\(account.label)」…", .systemBlue)
        Task {
            do {
                let (count, renamed) = try await AccountOperations.connectAccount(account, cookie: cookie, label: lbl, displayName: disp)
                await MainActor.run {
                    self.loadSettingsForSelected()
                    self.renderCurrent()
                    self.app.setStatus("✅ 账号「\(account.label)」已启用（根目录 \(count) 项）\(renamed ? "，已原地更新域显示名" : "")", .systemGreen)
                }
            } catch {
                await MainActor.run { self.app.setStatus("连接失败（配置已保存）: \(error.localizedDescription)", .systemRed) }
            }
        }
    }

    @objc func disableSelectedAccountUI() {
        guard let account = selectedAccount else { return }
        app.setStatus("正在卸载账号「\(account.label)」的挂载…", .systemBlue)
        Task {
            do {
                _ = try await AccountOperations.disableAccount(account)
                await MainActor.run {
                    self.renderCurrent()
                    self.app.setStatus("已卸载账号「\(account.label)」挂载（账号与配置保留）", .secondaryLabelColor)
                }
            } catch {
                await MainActor.run { self.app.setStatus("卸载失败: \(error.localizedDescription)", .systemRed) }
            }
        }
    }

    @objc private func pasteCookiePressed() {
        if let s = NSPasteboard.general.string(forType: .string), !s.isEmpty {
            app.cookieField?.stringValue = s.trimmingCharacters(in: .whitespacesAndNewlines)
            app.setStatus("已从剪贴板粘贴 Cookie，点击「保存本账号 Cookie」或「连接并启用该账号」生效", .secondaryLabelColor)
        }
    }

    @objc private func saveCookiePressed() {
        guard let account = selectedAccount else { return }
        let cookie = (app.cookieField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookie.isEmpty else { app.setStatus("Cookie 不能为空", .systemRed); return }
        saveCookieAndNames(for: account, cookie: cookie)
    }

    @objc private func saveCredentialsOnlyPressed() {
        guard let account = selectedAccount else { return }
        let cookie = (app.cookieField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        saveCookieAndNames(for: account, cookie: cookie)
    }

    private func saveCookieAndNames(for account: AccountInfo, cookie: String) {
        do {
            let (lbl, disp) = currentFormLabelAndDisplay()
            if let disp { _ = try AccountOperations.validateDisplayName(disp, excludingAccountID: account.id) }
            let finalCookie = cookie.isEmpty ? (SharedConfig.load(accountID: account.id)?.cookie ?? "") : cookie
            let cfg = QuarkConfig(cookie: finalCookie, settings: settings)
            try SharedConfig.save(cfg, accountID: account.id)
            if lbl != nil || disp != nil {
                var all = AccountStore.loadAccounts()
                if let idx = all.firstIndex(where: { $0.id == account.id }) {
                    if let lbl { all[idx].label = lbl }
                    if let disp { all[idx].displayName = disp }
                    try? AccountStore.saveAccounts(all)
                }
            }
            app.cookieField?.stringValue = finalCookie
            ProviderSettingsStore.invalidate()
            renderCurrent()
            app.setStatus("✅ 已保存账号「\(account.label)」配置（未更新已挂载域）", .systemGreen)
        } catch {
            app.setStatus("保存失败: \(error.localizedDescription)", .systemRed)
        }
    }

    @objc private func videoPreviewPressed() {
        guard let aid = selectedAccount?.id else { return }
        let pc = PlayerWindowController(tvClient: makeAccountTVClient(for: aid))
        app.playerController = pc
        pc.showWindow(nil)
        pc.start()
    }

    @objc private func openMountPressed() {
        guard let account = selectedAccount else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: mountPath(for: account), isDirectory: true))
    }

    @objc private func wakeSyncPressed() {
        guard let account = selectedAccount else { return }
        Task {
            await AccountOperations.signalWorkingSet(for: account)
            await MainActor.run { self.app.setStatus("✅ 已向账号「\(account.label)」发送 workingSet 唤醒信号（仅限本账号域）", .systemGreen) }
        }
    }

    @objc private func refreshNowPressed() {
        guard let account = selectedAccount else { return }
        let aid = account.id
        app.setStatus("正在从夸克拉取账号「\(account.label)」根目录并刷新 Finder…", .systemBlue)
        DispatchQueue.global().async {
            let resp = performRemoteRefresh(target: nil, accountID: aid)
            DispatchQueue.main.async {
                if let resp {
                    self.app.setStatus((resp.ok ? "✅ " : "❌ ") + resp.summary, resp.ok ? .systemGreen : .systemRed)
                } else {
                    self.app.setStatus("刷新超时：请确认该账号已挂载并至少打开过一次目录", .systemOrange)
                }
            }
        }
    }

    @objc private func reloadConfigPressed() {
        guard let account = selectedAccount else { return }
        let aid = account.id
        do {
            let cookie = SharedConfig.load(accountID: aid)?.cookie ?? ""
            try SharedConfig.save(QuarkConfig(cookie: cookie, settings: settings), accountID: aid)
            ProviderSettingsStore.invalidate()
            Task {
                await AccountOperations.signalWorkingSet(for: account)
                await MainActor.run {
                    self.app.setStatus("✅ 已重存账号「\(account.label)」配置并唤醒本账号同步，扩展约 2 秒内热重载", .systemGreen)
                }
            }
        } catch {
            app.setStatus("保存失败: \(error.localizedDescription)", .systemRed)
        }
    }

    @objc private func openDataDirPressed() {
        guard let account = selectedAccount else { return }
        let p = AccountStore.accountDir(account.id)
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: p, isDirectory: true))
    }

    @objc private func exportSettingsPressed() {
        guard let account = selectedAccount else { return }
        let cfg = QuarkConfig(cookie: "***", settings: settings)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(cfg),
              let json = String(data: data, encoding: .utf8) else { return }
        let safeLabel = account.label.replacingOccurrences(of: "/", with: "-")
        let out = NSHomeDirectory() + "/Desktop/QuarkPan-Settings-\(safeLabel).json"
        do {
            try json.write(toFile: out, atomically: true, encoding: .utf8)
            app.setStatus("✅ 账号「\(account.label)」脱敏配置已导出到桌面（Cookie = \"***\"）", .systemGreen)
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: out)])
        } catch {
            app.setStatus("导出失败: \(error.localizedDescription)", .systemRed)
        }
    }

    // MARK: - TV 扫码授权与刷新（每账号显式 statePath + extraSyncPaths，不杀进程）

    private func updateTVStatusLabel() {
        guard let account = selectedAccount else { tvStatusLabel?.stringValue = "—"; return }
        let aid = account.id
        let tvPath = AccountStore.accountDir(aid) + "/tvstate.json"
        let localToken = ((try? Data(contentsOf: URL(fileURLWithPath: tvPath))).flatMap { try? JSONDecoder().decode(QuarkTVState.self, from: $0) }?.accessToken) ?? ""
        tvStatusLabel?.stringValue = localToken.isEmpty ? "未授权" : "已授权 · 本账号独立"
        tvStatusLabel?.textColor = localToken.isEmpty ? .systemOrange : .systemGreen
        guard !isSnapshot else { return }

        let tv = makeAccountTVClient(for: aid)
        Task { [weak self] in
            let ok = await tv.verify()
            await MainActor.run {
                guard let self, self.selectedAccount?.id == aid else { return }
                self.tvStatusLabel?.stringValue = ok ? "已授权 · 本账号独立" : "未授权"
                self.tvStatusLabel?.textColor = ok ? .systemGreen : .systemOrange
            }
        }
    }

    private func bumpConfigAndSignal(_ account: AccountInfo) {
        if let cfg = SharedConfig.load(accountID: account.id) {
            try? SharedConfig.save(cfg, accountID: account.id)
        }
        ProviderSettingsStore.invalidate()
        Task.detached(priority: .utility) { AccountStore.refreshMountMapAndTVSync() }
        Task { await AccountOperations.signalWorkingSet(for: account) }
    }

    @objc private func tvRefreshPressed() {
        guard let account = selectedAccount else { return }
        let aid = account.id
        app.setStatus("正在刷新账号「\(account.label)」TV Token…", .secondaryLabelColor)
        Task {
            let tv = makeAccountTVClient(for: aid)
            do {
                try await tv.refresh()
                await MainActor.run {
                    self.bumpConfigAndSignal(account)
                    self.app.setStatus("✅ 账号「\(account.label)」TV Token 已刷新（扩展 2 秒内自动重载）", .systemGreen)
                    self.updateTVStatusLabel()
                }
            } catch {
                await MainActor.run { self.app.setStatus("Token 刷新失败（需重新扫码）: \(error.localizedDescription)", .systemRed) }
            }
        }
    }

    @objc private func tvQRPressed() {
        guard let account = selectedAccount else { return }
        presentTVQRSheet(for: account)
    }

    private var qrSheetWindow: NSWindow?
    private func presentTVQRSheet(for account: AccountInfo) {
        guard let parent = window else { return }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 420),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "扫码登录夸克（\(account.label)）"
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 420))
        let hint = NSTextField(wrappingLabelWithString: "请用夸克手机 App 扫码（账号：\(account.label)），Token 仅绑定本账号")
        hint.frame = NSRect(x: 16, y: 372, width: 308, height: 36)
        v.addSubview(hint)
        let qrView = NSImageView(frame: NSRect(x: 50, y: 110, width: 240, height: 240))
        qrView.imageScaling = .scaleProportionallyUpOrDown
        v.addSubview(qrView)
        let status = NSTextField(wrappingLabelWithString: "获取二维码中…")
        status.frame = NSRect(x: 16, y: 64, width: 308, height: 32)
        status.textColor = .secondaryLabelColor
        v.addSubview(status)
        let cancel = NSButton(title: "取消", target: self, action: #selector(closeQRSheet(_:)))
        cancel.bezelStyle = .rounded
        cancel.frame = NSRect(x: 120, y: 16, width: 100, height: 28)
        v.addSubview(cancel)
        sheet.contentView = v
        qrSheetWindow = sheet

        parent.beginSheet(sheet, completionHandler: nil)
        // 显式绑定当前账号 statePath 与 QL/默认旧路径同步，绝不使用默认单例路径或结束扩展进程
        let tv = makeAccountTVClient(for: account.id)
        Task {
            do {
                let (qrData, queryToken) = try await tv.loginQR()
                await MainActor.run {
                    qrView.image = NSImage(data: qrData)
                    status.stringValue = "等待扫码确认…"
                }
                _ = try await tv.pollCode(queryToken: queryToken)
                await MainActor.run {
                    self.closeQRSheetIfOpen()
                    self.bumpConfigAndSignal(account)
                    self.app.setStatus("✅ 账号「\(account.label)」扫码授权成功！Token 已写入本账号并同步预览扩展", .systemGreen)
                    self.renderCurrent()
                }
            } catch {
                await MainActor.run {
                    self.closeQRSheetIfOpen()
                    self.app.setStatus("扫码授权未完成: \(error.localizedDescription)", .systemRed)
                }
            }
        }
    }

    @objc private func closeQRSheet(_ sender: Any?) { closeQRSheetIfOpen() }
    private func closeQRSheetIfOpen() {
        if let s = qrSheetWindow, let p = s.sheetParent { p.endSheet(s); qrSheetWindow = nil }
    }

    // MARK: - 工具

    private func saveSettings() {
        guard let account = selectedAccount else { return }
        let cookie = SharedConfig.load(accountID: account.id)?.cookie ?? app.cookieField?.stringValue ?? ""
        let cfg = QuarkConfig(cookie: cookie, settings: settings)
        do {
            try SharedConfig.save(cfg, accountID: account.id)
            ProviderSettingsStore.invalidate()
            app.setStatus("已自动保存账号「\(account.label)」设置 · 热生效参数约 2 秒内应用", .systemGreen)
        } catch {
            app.setStatus("保存失败: \(error.localizedDescription)", .systemRed)
        }
    }

    private func applySpotlightDefaults() {
        if isSnapshot { return }
        if let d = UserDefaults(suiteName: "com.guobin.quarkpan.fileprovider") {
            let on = GlobalSettingsStore.current.spotlightNoMat
            d.set(on ? ["mdworker_shared", "mdworker", "mds"] : [], forKey: "NSFileProviderExtensionNonMaterializingProcessNames")
            d.synchronize()
        }
    }

    // MARK: - 布局构建器

    private func addHeader(_ title: String, _ sub: String, context: String? = nil, badge: (String, NSColor)? = nil, into target: NSStackView? = nil) {
        let s0 = target ?? docStack!
        let titleRow = NSView()
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 21, weight: .bold)
        t.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addSubview(t)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor),
            t.topAnchor.constraint(equalTo: titleRow.topAnchor),
            t.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor),
        ])
        if let badge {
            let pill = makeStatusPill(badge.0, color: badge.1)
            titleRow.addSubview(pill)
            NSLayoutConstraint.activate([
                pill.leadingAnchor.constraint(greaterThanOrEqualTo: t.trailingAnchor, constant: 12),
                pill.trailingAnchor.constraint(equalTo: titleRow.trailingAnchor),
                pill.centerYAnchor.constraint(equalTo: t.centerYAnchor),
            ])
        }
        s0.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: s0.widthAnchor).isActive = true
        s0.setCustomSpacing(context != nil ? 4 : 5, after: titleRow)

        if let context, !context.isEmpty {
            let c = NSTextField(labelWithString: context)
            c.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            c.textColor = .secondaryLabelColor
            c.lineBreakMode = .byTruncatingTail
            s0.addArrangedSubview(c)
            s0.setCustomSpacing(3, after: c)
        }
        let s = NSTextField(wrappingLabelWithString: sub)
        s.font = .systemFont(ofSize: 12)
        s.textColor = .secondaryLabelColor
        s.translatesAutoresizingMaskIntoConstraints = false
        s0.addArrangedSubview(s)
        s.widthAnchor.constraint(equalTo: s0.widthAnchor).isActive = true
        s0.setCustomSpacing(18, after: s)
    }

    private func makeStatusPill(_ text: String, color: NSColor) -> NSView {
        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 11
        pill.layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.translatesAutoresizingMaskIntoConstraints = false
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11, weight: .medium)
        l.textColor = .labelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(dot)
        pill.addSubview(l)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 22),
            dot.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 9),
            dot.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            l.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            l.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -9),
            l.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        return pill
    }

    private func makeSeparator(inset: CGFloat) -> NSView {
        let sepWrap = NSView()
        sepWrap.translatesAutoresizingMaskIntoConstraints = false
        sepWrap.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let s = NSBox()
        s.boxType = .separator
        s.translatesAutoresizingMaskIntoConstraints = false
        sepWrap.addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: sepWrap.leadingAnchor, constant: inset),
            s.trailingAnchor.constraint(equalTo: sepWrap.trailingAnchor, constant: -inset),
            s.topAnchor.constraint(equalTo: sepWrap.topAnchor),
            s.bottomAnchor.constraint(equalTo: sepWrap.bottomAnchor),
        ])
        return sepWrap
    }

    private func addCard(_ title: String, _ rows: [NSView], note: String? = nil, into target: NSStackView? = nil,
                         footerLeft: [NSView] = [], footerRight: [NSView] = []) {
        let s0 = target ?? docStack!
        if let last = s0.arrangedSubviews.last { s0.setCustomSpacing(18, after: last) }
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 12.5, weight: .semibold)
        lbl.textColor = .labelColor
        lbl.translatesAutoresizingMaskIntoConstraints = false
        s0.addArrangedSubview(lbl)
        s0.setCustomSpacing(7, after: lbl)

        let box = SettingsCardView()
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 0
        v.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            v.topAnchor.constraint(equalTo: box.topAnchor),
            v.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        for (i, r) in rows.enumerated() {
            v.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
            if i < rows.count - 1 || !footerLeft.isEmpty || !footerRight.isEmpty {
                let sepWrap = makeSeparator(inset: (i == rows.count - 1) ? 0 : 18)
                v.addArrangedSubview(sepWrap)
                sepWrap.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
            }
        }

        if !footerLeft.isEmpty || !footerRight.isEmpty {
            let f = NSView()
            f.translatesAutoresizingMaskIntoConstraints = false
            f.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
            if !footerLeft.isEmpty {
                let ls = NSStackView(views: footerLeft)
                ls.orientation = .horizontal
                ls.spacing = 10
                ls.alignment = .centerY
                ls.translatesAutoresizingMaskIntoConstraints = false
                f.addSubview(ls)
                NSLayoutConstraint.activate([
                    ls.leadingAnchor.constraint(equalTo: f.leadingAnchor, constant: 18),
                    ls.centerYAnchor.constraint(equalTo: f.centerYAnchor),
                ])
                if !footerRight.isEmpty {
                    // 由下方右侧栈约束共同限定
                }
            }
            if !footerRight.isEmpty {
                let rs = NSStackView(views: footerRight)
                rs.orientation = .horizontal
                rs.spacing = 8
                rs.alignment = .centerY
                rs.translatesAutoresizingMaskIntoConstraints = false
                f.addSubview(rs)
                NSLayoutConstraint.activate([
                    rs.trailingAnchor.constraint(equalTo: f.trailingAnchor, constant: -18),
                    rs.centerYAnchor.constraint(equalTo: f.centerYAnchor),
                    rs.leadingAnchor.constraint(greaterThanOrEqualTo: f.leadingAnchor, constant: 140),
                ])
            }
            v.addArrangedSubview(f)
            f.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
        }

        s0.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: s0.widthAnchor).isActive = true
        s0.setCustomSpacing(note != nil ? 6 : 18, after: box)
        if let note {
            let n = NSTextField(wrappingLabelWithString: note)
            n.font = .systemFont(ofSize: 11)
            n.textColor = .secondaryLabelColor
            n.translatesAutoresizingMaskIntoConstraints = false
            s0.addArrangedSubview(n)
            n.widthAnchor.constraint(equalTo: s0.widthAnchor).isActive = true
            s0.setCustomSpacing(18, after: n)
        }
    }

    private func noteRow(_ title: String, _ body: String) -> NSView {
        let r = NSView()
        r.translatesAutoresizingMaskIntoConstraints = false
        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 12, weight: .medium)
        t.textColor = .labelColor
        let b = NSTextField(wrappingLabelWithString: body)
        b.font = .systemFont(ofSize: 11.5)
        b.textColor = .secondaryLabelColor
        t.translatesAutoresizingMaskIntoConstraints = false
        b.translatesAutoresizingMaskIntoConstraints = false
        r.addSubview(t)
        r.addSubview(b)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: r.leadingAnchor, constant: 18),
            t.topAnchor.constraint(equalTo: r.topAnchor, constant: 9),
            t.trailingAnchor.constraint(equalTo: r.trailingAnchor, constant: -18),
            b.leadingAnchor.constraint(equalTo: t.leadingAnchor),
            b.trailingAnchor.constraint(equalTo: t.trailingAnchor),
            b.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 2),
            b.bottomAnchor.constraint(equalTo: r.bottomAnchor, constant: -9),
        ])
        return r
    }

    private func wrapRow(_ label: String, _ sub: String, _ ctrl: NSView) -> NSView {
        let r = NSView()
        r.translatesAutoresizingMaskIntoConstraints = false
        r.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        r.setContentHuggingPriority(.defaultHigh, for: .vertical)
        let l = NSTextField(labelWithString: label)
        l.font = .systemFont(ofSize: 13, weight: .medium)
        l.textColor = .labelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        ctrl.translatesAutoresizingMaskIntoConstraints = false
        ctrl.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        r.addSubview(l)
        r.addSubview(ctrl)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: r.leadingAnchor, constant: 18),
            l.trailingAnchor.constraint(lessThanOrEqualTo: ctrl.leadingAnchor, constant: -18),
            ctrl.trailingAnchor.constraint(equalTo: r.trailingAnchor, constant: -18),
            ctrl.centerYAnchor.constraint(equalTo: r.centerYAnchor),
            ctrl.topAnchor.constraint(greaterThanOrEqualTo: r.topAnchor, constant: 8),
            ctrl.bottomAnchor.constraint(lessThanOrEqualTo: r.bottomAnchor, constant: -8),
        ])
        if sub.isEmpty {
            NSLayoutConstraint.activate([
                l.centerYAnchor.constraint(equalTo: r.centerYAnchor),
                r.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            ])
        } else {
            let s = NSTextField(wrappingLabelWithString: sub)
            s.font = .systemFont(ofSize: 11.5)
            s.textColor = .secondaryLabelColor
            s.translatesAutoresizingMaskIntoConstraints = false
            r.addSubview(s)
            NSLayoutConstraint.activate([
                l.topAnchor.constraint(equalTo: r.topAnchor, constant: 10),
                s.leadingAnchor.constraint(equalTo: l.leadingAnchor),
                s.topAnchor.constraint(equalTo: l.bottomAnchor, constant: 3),
                s.trailingAnchor.constraint(equalTo: ctrl.leadingAnchor, constant: -18),
                s.bottomAnchor.constraint(equalTo: r.bottomAnchor, constant: -10),
                r.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
            ])
        }
        return r
    }

    private func infoRow(_ label: String, _ value: String) -> NSView {
        let l = NSTextField(labelWithString: value)
        l.font = .systemFont(ofSize: 12)
        l.textColor = .labelColor
        l.alignment = .right
        l.isSelectable = true
        l.lineBreakMode = .byTruncatingMiddle
        l.toolTip = value
        l.translatesAutoresizingMaskIntoConstraints = false
        l.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        l.widthAnchor.constraint(lessThanOrEqualToConstant: 520).isActive = true
        return wrapRow(label, "", l)
    }

    private func statusLabelRow(_ label: String, _ value: String, ref: inout NSTextField?) -> NSView {
        let l = NSTextField(labelWithString: value)
        l.font = .systemFont(ofSize: 13, weight: .semibold)
        l.textColor = .labelColor
        l.alignment = .right
        l.translatesAutoresizingMaskIntoConstraints = false
        ref = l
        return wrapRow(label, "本账号独立授权与存储，不影响其他账号的 TV Token", l)
    }

    private func textFieldRow(_ label: String, _ sub: String, text: String, action: Selector, ref: inout NSTextField?) -> NSView {
        let tf = NSTextField()
        tf.isEditable = true
        tf.isBezeled = true
        tf.stringValue = text
        tf.target = self
        tf.action = action
        tf.font = .systemFont(ofSize: 12.5)
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.widthAnchor.constraint(equalToConstant: 280).isActive = true
        ref = tf
        return wrapRow(label, sub, tf)
    }

    private func cookieRow(for account: AccountInfo) -> NSView {
        let cf = app.cookieField ?? NSSecureTextField()
        cf.font = .systemFont(ofSize: 12)
        cf.placeholderString = "粘贴 pan.quark.cn 完整 Cookie（含 __pus / __puus）"
        // 始终绑定当前选中账号 Cookie，避免切账号串号
        cf.stringValue = SharedConfig.load(accountID: account.id)?.cookie ?? ""
        cf.translatesAutoresizingMaskIntoConstraints = false
        cf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        app.cookieField = cf
        let pasteBtn = makeButton("粘贴剪贴板", #selector(pasteCookiePressed))
        let ctrl = NSStackView(views: [cf, pasteBtn])
        ctrl.orientation = .horizontal
        ctrl.spacing = 8
        ctrl.translatesAutoresizingMaskIntoConstraints = false
        ctrl.widthAnchor.constraint(equalToConstant: 350).isActive = true
        return wrapRow("Cookie 字符串", "仅写入账号「\(account.label)」的 config.json（0600）", ctrl)
    }

    private func toggleRow(_ label: String, _ sub: String, key: String, value: Bool) -> NSView {
        let sw = NSSwitch()
        sw.state = value ? .on : .off
        sw.target = self
        sw.action = #selector(toggleChanged(_:))
        sw.identifier = NSUserInterfaceItemIdentifier(key)
        return wrapRow(label, sub, sw)
    }

    private func labeledSwitchControl(_ sw: NSSwitch, label: String) -> NSView {
        let l = NSTextField(labelWithString: label)
        l.font = .systemFont(ofSize: 12.5, weight: .medium)
        l.textColor = .labelColor
        let stack = NSStackView(views: [sw, l])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        return stack
    }

    private func popupRow(_ label: String, _ sub: String, key: String, options: [(String, Any)], current: Any) -> NSView {
        let p = NSPopUpButton()
        p.font = .systemFont(ofSize: 12.5)
        p.translatesAutoresizingMaskIntoConstraints = false
        p.widthAnchor.constraint(equalToConstant: 280).isActive = true
        p.identifier = NSUserInterfaceItemIdentifier(key)
        p.target = self
        p.action = #selector(popupChanged(_:))
        var sel = 0
        var ints: [Int] = []
        for (i, (title, val)) in options.enumerated() {
            p.addItem(withTitle: title)
            if let iv = val as? Int { ints.append(iv); if String(describing: current) == String(describing: iv) { sel = i } }
            if let sv = val as? String, let cs = current as? String, cs == sv { sel = i }
        }
        p.selectItem(at: sel)
        if !ints.isEmpty { intOptionValues[key] = ints }
        return wrapRow(label, sub, p)
    }

    private func sliderRow(_ label: String, _ sub: String, key: String, min: Int, max: Int, current: Int) -> NSView {
        let s = NSSlider(value: Double(current), minValue: Double(min), maxValue: Double(max), target: self, action: #selector(sliderChanged(_:)))
        s.numberOfTickMarks = max - min + 1
        s.allowsTickMarkValuesOnly = true
        s.identifier = NSUserInterfaceItemIdentifier(key)
        s.translatesAutoresizingMaskIntoConstraints = false
        s.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let valLbl = NSTextField(labelWithString: "\(current)")
        valLbl.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        valLbl.alignment = .right
        valLbl.translatesAutoresizingMaskIntoConstraints = false
        valLbl.widthAnchor.constraint(equalToConstant: 26).isActive = true
        let stack = NSStackView(views: [s as NSView, valLbl as NSView])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        return wrapRow(label, sub, stack)
    }

    private func buttonRow(_ label: String, _ sub: String, _ buttons: [NSButton], note: String? = nil) -> NSView {
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        return wrapRow(label, sub, stack)
    }

    private func buttonRow(_ label: String, _ sub: String, _ buttons: [NSView]) -> NSView {
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        return wrapRow(label, sub, stack)
    }

    private func makeButton(_ title: String, _ action: Selector, primary: Bool = false, destructive: Bool = false, identifier: String? = nil) -> NSButton {
        if primary {
            let b = QKAccentButton(title: title, target: self, action: action)
            if let identifier { b.identifier = NSUserInterfaceItemIdentifier(identifier) }
            return b
        }
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.font = .systemFont(ofSize: 12.5)
        if destructive {
            b.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5),
                .foregroundColor: NSColor.systemRed,
            ])
        }
        if let identifier { b.identifier = NSUserInterfaceItemIdentifier(identifier) }
        return b
    }
}
