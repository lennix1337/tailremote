import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// One native window per desktop, in place of the browser that upstream's `openViewerURL` launches.
/// Fork code stays in this file so upstream merges touch a single line of App.swift.
@MainActor
final class ViewerWindows {
    static let shared = ViewerWindows()
    private var viewers: [String: ViewerWindowController] = [:]

    func open(
        _ url: URL,
        id: String,
        peerName: String,
        peerOS: String,
        completion: @MainActor ((opened: Bool, focusedExisting: Bool)) -> Void
    ) {
        if let mainMenu = NSApp.mainMenu { Self.installEditMenu(in: mainMenu) }
        let existing = viewers[id]
        let viewer = existing ?? ViewerWindowController(url: url, peerName: peerName, sendsAltTab: peerOS != "macOS") { [weak self] in
            self?.viewers[id] = nil
        }
        viewers[id] = viewer
        viewer.show()
        completion((true, existing != nil))
    }

    /// Cmd+V reaches the remote page as a paste event only through an Edit menu.
    static func installEditMenu(in mainMenu: NSMenu) {
        let title = "Edit"
        guard !mainMenu.items.contains(where: { $0.submenu?.title == title }) else { return }
        let menu = NSMenu(title: title)
        menu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = menu
        mainMenu.addItem(item)
    }

    static func hideDockIconIfNoWindows(closing closingWindow: NSWindow) {
        DispatchQueue.main.async {
            let hasWindow = NSApp.windows.contains {
                $0 !== closingWindow && ($0.isVisible || $0.isMiniaturized) && $0.canBecomeMain && !($0 is NSPanel)
            }
            if !hasWindow { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

/// Connection messages reuse the web viewer's bundled translations; its English ones live in JavaScript, hence the copies here.
@MainActor
struct ViewerText {
    private static let english = [
        "conn.connectingTo": "Connecting to {name}…",
        "conn.failed": "Couldn’t connect to the remote desktop.",
        "conn.reconnect": "Reconnect",
        "control.peer": "Controlling {name}",
        "control.mac": "Controlling this Mac"
    ]
    private let translated: [String: String]

    init(webRoot: URL? = Bundle.main.resourceURL?.appendingPathComponent("Web"), code: String? = nil) {
        let code = code ?? AppLanguage.shared.resolvedCode
        // English has no pack, and a missing one falls back to English.
        let pack = webRoot.flatMap { try? Data(contentsOf: $0.appendingPathComponent("i18n/\(code).json")) }
        translated = pack.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    func callAsFunction(_ key: String, name: String = "") -> String {
        (translated[key] ?? Self.english[key] ?? key).replacingOccurrences(of: "{name}", with: name)
    }
}

/// Exposes the Mac pasteboard as `navigator.clipboard` so clipboard sync works without WebKit's per-read "Paste" prompt.
@MainActor
final class ViewerClipboard: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "clipboard"
    /// The Windows host's limit for an encoded clipboard image.
    nonisolated static let maxImageBytes = 32 * 1024 * 1024
    static let script = """
    (() => {
      const call = (op, text) => webkit.messageHandlers.clipboard.postMessage({ op, text });
      const item = (parts) => ({
        types: Object.keys(parts),
        getType: async (type) => {
          if (type !== 'image/png') return new Blob([parts[type]], { type });
          return new Blob([Uint8Array.from(atob(parts[type]), (c) => c.charCodeAt(0))], { type });
        },
      });
      Object.defineProperty(navigator, 'clipboard', { value: {
        writesInBackground: true,
        readText: () => call('readText'),
        writeText: (text) => call('writeText', String(text)),
        read: async () => {
          const parts = await call('read');
          return Object.keys(parts).length ? [item(parts)] : [];
        },
        write: async ([item]) => {
          const blob = await item.getType('image/png');
          const url = await new Promise((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => resolve(reader.result);
            reader.onerror = () => reject(reader.error);
            reader.readAsDataURL(blob);
          });
          await call('writeImage', url.slice(url.indexOf(',') + 1));
        },
      } });
    })();
    """

    private let pasteboard: NSPasteboard
    private let host: String?
    private let isActive: () -> Bool

    init(host: String?, pasteboard: NSPasteboard = .general, isActive: @escaping () -> Bool) {
        self.host = host
        self.pasteboard = pasteboard
        self.isActive = isActive
    }

    func userContentController(
        _ controller: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == host else {
            return (nil, "Clipboard is only available to the desktop's own page")
        }
        let body = message.body as? [String: Any]
        let op = body?["op"] as? String
        // Something copied on the PC may arrive while another Mac app has the focus, so only reading needs it.
        guard isActive() || op == "writeText" || op == "writeImage" else {
            return (nil, "Clipboard can only be read by the focused desktop")
        }
        switch op {
        case "readText":
            return (pasteboard.string(forType: .string) ?? "", nil)
        case "writeText":
            guard let text = body?["text"] as? String else { return (nil, "Missing text") }
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string) ? (true, nil) : (nil, "Clipboard write failed")
        case "writeImage":
            guard let base64 = body?["text"] as? String, let png = Self.png(fromBase64: base64) else {
                return (nil, "The image is damaged or larger than 32 MB")
            }
            pasteboard.clearContents()
            return pasteboard.setData(png, forType: .png) ? (true, nil) : (nil, "Clipboard write failed")
        case "read":
            guard let parts = Self.contents(of: pasteboard) else { return (nil, "The image is larger than 32 MB") }
            return (parts, nil)
        default:
            return (nil, "Unknown clipboard operation")
        }
    }

    static func png(fromBase64 base64: String, maxBytes: Int = maxImageBytes) -> Data? {
        guard base64.utf8.count <= (maxBytes + 2) / 3 * 4,
              let data = Data(base64Encoded: base64), data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) > 0 else { return nil }
        return data
    }

    /// Returns nil when the image exceeds the limit.
    static func contents(of pasteboard: NSPasteboard, maxImageBytes: Int = maxImageBytes) -> [String: String]? {
        var parts: [String: String] = [:]
        parts["text/plain"] = pasteboard.string(forType: .string)
        parts["text/html"] = pasteboard.string(forType: .html)
        // A copied file carries its icon as an image; the file itself reaches the page through the paste event.
        guard pasteboard.types?.contains(.fileURL) != true else { return parts }
        let png = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)
            .flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
        guard (png?.count ?? 0) <= maxImageBytes else { return nil }
        parts["image/png"] = png?.base64EncodedString()
        return parts
    }
}

final class ViewerNSWindow: NSWindow {
    /// The remote desktop receives every other shortcut, so full screen is handled before the page sees it.
    static func isFullScreenShortcut(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .control]
            && event.charactersIgnoringModifiers?.lowercased() == "f"
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.isFullScreenShortcut(event) {
            if !event.isARepeat { toggleFullScreen(nil) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Rewrites Cmd+Tab as Alt+Tab, and holds Alt until Cmd is released so the remote switcher stays open.
struct ViewerAppSwitch {
    private static let tab: UInt16 = 48
    private static let leftOption: UInt16 = 58
    private static let commands: Set<UInt16> = [54, 55]
    private static let rightCommandFlag: UInt = 0x10
    private var active = false

    /// Returns the events the page gets instead, or nil when the event is not part of an app switch.
    mutating func translate(_ event: NSEvent, windowNumber: Int) -> [NSEvent]? {
        let flags = event.modifierFlags
        func key(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent? {
            let hasText = type != .flagsChanged
            return NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: event.timestamp,
                windowNumber: windowNumber, context: nil,
                characters: hasText ? event.characters ?? "" : "",
                charactersIgnoringModifiers: hasText ? event.charactersIgnoringModifiers ?? "" : "",
                isARepeat: hasText && event.isARepeat, keyCode: code
            )
        }
        let shift = flags.intersection(.shift)
        let asOption = shift.union(.option)
        if !active {
            guard event.type == .keyDown, event.keyCode == Self.tab,
                  flags.intersection([.command, .control, .option]) == .command else { return nil }
            active = true
            let command: UInt16 = flags.rawValue & Self.rightCommandFlag != 0 ? 54 : 55
            // Alt goes down first: a Windows key released on its own would open the Start menu.
            return [
                key(.flagsChanged, Self.leftOption, asOption.union(.command)),
                key(.flagsChanged, command, asOption),
                key(.keyDown, Self.tab, asOption)
            ].compactMap { $0 }
        }
        guard flags.contains(.command) else {
            active = false
            return [key(.flagsChanged, Self.leftOption, shift)].compactMap { $0 }
        }
        if Self.commands.contains(event.keyCode) { return [] }
        return [key(event.type, event.keyCode, asOption)].compactMap { $0 }
    }
}

/// macOS switches its own apps on Cmd+Tab before any window sees the keys, so only an event tap can take them.
@MainActor
final class ViewerCmdTabTap {
    private static var requestedAccess = false
    private weak var window: NSWindow?
    private var appSwitch = ViewerAppSwitch()
    private var port: CFMachPort?
    private var source: CFRunLoopSource?

    /// Returns nil without the Accessibility permission.
    init?(window: NSWindow) {
        guard AXIsProcessTrusted() else { return nil }
        self.window = window
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<ViewerCmdTabTap>.fromOpaque(info).takeUnretainedValue()
            // The tap runs on the main run loop.
            let taken = MainActor.assumeIsolated { tap.take(type, event) }
            return taken ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: types.reduce(0) { $0 | 1 << CGEventMask($1.rawValue) },
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        self.port = port
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
    }

    static func requestAccessOnce() {
        guard !requestedAccess else { return }
        requestedAccess = true
        _ = PlatformPermissions.request("control")
    }

    private func take(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        guard let window, window.isKeyWindow, let key = NSEvent(cgEvent: event),
              let events = appSwitch.translate(key, windowNumber: window.windowNumber) else { return false }
        events.forEach(window.sendEvent)
        return true
    }
}

/// Reports when the page's connection screen comes and goes; the page sends no keys while it is up.
@MainActor
final class ViewerConnection: NSObject, WKScriptMessageHandler {
    static let handlerName = "connection"
    static let script = """
    (() => {
      const screen = document.getElementById('connection');
      if (!screen) return;
      const report = () => webkit.messageHandlers.connection.postMessage(screen.hidden);
      new MutationObserver(report).observe(screen, { attributeFilter: ['hidden'] });
      report();
    })()
    """
    private let onChange: (Bool) -> Void

    init(onChange: @escaping (Bool) -> Void) { self.onChange = onChange }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let connected = message.body as? Bool else { return }
        onChange(connected)
    }
}

/// Shows which computer has the keyboard: a border while it is the remote one, and a short notice on each change.
@MainActor
final class ViewerControlIndicator: NSView {
    private let border = NSView()
    private let notice = NSView()
    private let label = HubTheme.makeLabel(size: 15, weight: .semibold, color: .white)
    private var hideNotice: Task<Void, Never>?
    private(set) var message = ""
    var showsBorder: Bool { !border.isHidden }

    init() {
        super.init(frame: .zero)
        border.wantsLayer = true
        border.layer?.borderWidth = 3
        border.layer?.borderColor = NSColor.systemBlue.cgColor
        border.isHidden = true
        notice.wantsLayer = true
        notice.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.92).cgColor
        notice.layer?.cornerRadius = 18
        notice.alphaValue = 0
        notice.addSubview(label)
        for view in [border, notice] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            border.leadingAnchor.constraint(equalTo: leadingAnchor),
            border.trailingAnchor.constraint(equalTo: trailingAnchor),
            border.topAnchor.constraint(equalTo: topAnchor),
            border.bottomAnchor.constraint(equalTo: bottomAnchor),
            notice.centerXAnchor.constraint(equalTo: centerXAnchor),
            notice.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -72),
            notice.heightAnchor.constraint(equalToConstant: 36),
            notice.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            label.leadingAnchor.constraint(equalTo: notice.leadingAnchor, constant: 18),
            label.trailingAnchor.constraint(equalTo: notice.trailingAnchor, constant: -18),
            label.centerYAnchor.constraint(equalTo: notice.centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Every click belongs to the page underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(connected: Bool, focused: Bool, peerName: String, text: ViewerText) {
        border.isHidden = !(connected && focused)
        let message = connected ? text(focused ? "control.peer" : "control.mac", name: peerName) : ""
        guard message != self.message else { return }
        self.message = message
        hideNotice?.cancel()
        guard connected else {
            notice.alphaValue = 0
            return
        }
        label.stringValue = message
        notice.alphaValue = 1
        hideNotice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let notice = self?.notice else { return }
            notice.animator().alphaValue = 0
        }
    }
}

@MainActor
final class ViewerWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let window: ViewerNSWindow
    let webView: WKWebView
    private let url: URL
    private let peerName: String
    private let text: ViewerText
    private let onClose: () -> Void
    private let status = NSStackView()
    private let spinner = NSProgressIndicator()
    private let icon = NSImageView()
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    let retryButton: NSButton
    /// WebKit can stop presenting decoded frames a few seconds after a receiver's jitterBufferTarget is set, which the
    /// page does when latency rises. Without the property the page leaves the delay to WebKit.
    static let videoScript = "delete RTCRtpReceiver.prototype.jitterBufferTarget"
    /// On by default in the app, so Cmd+C and Cmd+V work on a PC. The page keeps a choice made in its menu.
    static let keyboardScript = """
    try { localStorage.getItem('tailremote.cmdAsCtrl') ?? localStorage.setItem('tailremote.cmdAsCtrl', '1') } catch {}
    """
    /// Makes the page measure again how fast it can draw, and ask the host for that frame rate.
    static let displayChangeScript = "window.dispatchEvent(new Event('tailremote:displaychange')); 0"
    private var downloads: [ObjectIdentifier: URL] = [:]
    private var powerObserver: NSObjectProtocol?
    private let sendsAltTab: Bool
    private var cmdTabTap: ViewerCmdTabTap?
    private let controlIndicator = ViewerControlIndicator()
    private var connected = false

    init(url: URL, peerName: String, sendsAltTab: Bool = false, onClose: @escaping () -> Void) {
        self.sendsAltTab = sendsAltTab
        self.url = url
        self.peerName = peerName
        text = ViewerText()
        self.onClose = onClose
        let window = ViewerNSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        self.window = window
        let configuration = WKWebViewConfiguration()
        configuration.preferences.allowFullRefreshRate()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.videoScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.keyboardScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        configuration.userContentController.addUserScript(
            WKUserScript(source: ViewerClipboard.script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        configuration.userContentController.addScriptMessageHandler(
            ViewerClipboard(host: url.host, isActive: { [weak window] in window?.isKeyWindow == true }),
            contentWorld: .page,
            name: ViewerClipboard.handlerName
        )
        webView = WKWebView(frame: .zero, configuration: configuration)
        titleLabel = HubTheme.makeLabel(size: 17, weight: .semibold)
        detailLabel = HubTheme.makeLabel(size: 13, color: .secondaryLabelColor, singleLine: false)
        retryButton = NSButton(title: text("conn.reconnect"), target: nil, action: nil)
        super.init()
        configuration.userContentController.addUserScript(
            WKUserScript(source: ViewerConnection.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        configuration.userContentController.add(
            ViewerConnection { [weak self] in self?.connectionChanged($0) },
            name: ViewerConnection.handlerName
        )
        configureWindow()
        load()
    }

    func show() {
        NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func configureWindow() {
        window.title = peerName
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.titlebarAppearsTransparent = true
        window.contentMinSize = NSSize(width: 640, height: 400)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        window.setFrameAutosaveName("Viewer-\(url.host ?? peerName)")
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.displayRateMayHaveChanged() }
        }

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.underPageBackgroundColor = .black

        spinner.style = .spinning
        spinner.setAccessibilityLabel(peerName)
        icon.image = NSImage(systemSymbolName: "wifi.exclamationmark", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 34, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        detailLabel.alignment = .center
        retryButton.target = self
        retryButton.action = #selector(load)
        retryButton.controlSize = .large
        retryButton.keyEquivalent = "\r"

        status.orientation = .vertical
        status.spacing = 12
        for view in [spinner, icon, titleLabel, detailLabel, retryButton] { status.addArrangedSubview(view) }
        status.setCustomSpacing(20, after: detailLabel)

        let content = NSView()
        for view in [webView, status, controlIndicator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.topAnchor.constraint(equalTo: content.topAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            controlIndicator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            controlIndicator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            controlIndicator.topAnchor.constraint(equalTo: content.topAnchor),
            controlIndicator.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            status.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420)
        ])
        window.contentView = content
    }

    @objc private func load() {
        showStatus(error: nil)
        webView.load(URLRequest(url: url, timeoutInterval: 15))
    }

    private func showStatus(error: Error?) {
        connectionChanged(false)
        webView.isHidden = true
        status.isHidden = false
        let failed = error != nil
        titleLabel.stringValue = failed ? text("conn.failed") : text("conn.connectingTo", name: peerName)
        detailLabel.stringValue = error?.localizedDescription ?? ""
        for view in [icon, detailLabel, retryButton] { view.isHidden = !failed }
        spinner.isHidden = failed
        if failed {
            spinner.stopAnimation(nil)
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: "\(titleLabel.stringValue). \(detailLabel.stringValue)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        } else {
            spinner.startAnimation(nil)
        }
    }

    // MARK: Navigation

    static func isSameOrigin(_ target: URL, as url: URL) -> Bool {
        target.scheme == url.scheme && target.host == url.host && target.port == url.port
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let target = action.request.url else { return .cancel }
        if target.scheme == "blob" || target.absoluteString == "about:blank" {
            return action.shouldPerformDownload ? .download : .allow
        }
        guard Self.isSameOrigin(target, as: url) else {
            openExternally(target)
            return .cancel
        }
        return action.shouldPerformDownload ? .download : .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        response.canShowMIMEType ? .allow : .download
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        spinner.stopAnimation(nil)
        status.isHidden = true
        webView.isHidden = false
        window.makeFirstResponder(webView)
    }

    /// The page only asks after a click on its microphone button, and macOS still asks for the app itself.
    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        type == .microphone && frame.isMainFrame && origin.host == url.host ? .grant : .deny
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Low Power Mode blocks video that starts without a click. A script run by the app counts as one.
        webView.evaluateJavaScript("document.getElementById('screen')?.play().catch(() => {}); 0")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // Raised when a navigation turns into a download or is replaced by a newer one; neither is a failure.
        let nsError = error as NSError
        let replaced = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
        let becameDownload = nsError.domain == "WebKitErrorDomain" && nsError.code == 102
        guard !replaced, !becameDownload else { return }
        showStatus(error: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        load()
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let target = action.request.url { openExternally(target) }
        return nil
    }

    // WebKit asks the app before it locks the pointer, and refuses the page when nobody answers.
    @objc(_webViewDidRequestPointerLock:completionHandler:)
    func webViewDidRequestPointerLock(_ webView: WKWebView, completionHandler: @escaping (Bool) -> Void) {
        completionHandler(window.isKeyWindow)
    }

    private func openExternally(_ target: URL) {
        guard ["https", "http", "mailto"].contains(target.scheme ?? "") else { return }
        NSWorkspace.shared.open(target)
    }

    // MARK: Files

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    static func availableURL(
        for filename: String,
        in directory: URL,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        let safe = (filename as NSString).lastPathComponent
        let name = ["", ".", "..", "/"].contains(safe) ? "download" : safe
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var index = 2
        while exists(candidate) {
            candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
            index += 1
        }
        return candidate
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String
    ) async -> URL? {
        guard let directory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return nil }
        let reserved = Set(downloads.values)
        let destination = Self.availableURL(for: suggestedFilename, in: directory) {
            reserved.contains($0) || FileManager.default.fileExists(atPath: $0.path)
        }
        downloads[ObjectIdentifier(download)] = destination
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let destination = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        // Bounces the Downloads stack in the Dock, as browsers do.
        DistributedNotificationCenter.default().post(
            name: Notification.Name("com.apple.DownloadFileFinished"), object: destination.path
        )
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.removeValue(forKey: ObjectIdentifier(download))
        NSAlert(error: error).beginSheetModal(for: window)
    }

    // MARK: Window

    func windowDidBecomeKey(_ notification: Notification) { focusChanged() }
    func windowDidResignKey(_ notification: Notification) { focusChanged() }
    func windowDidEnterFullScreen(_ notification: Notification) { updateCmdTabTap() }
    func windowDidExitFullScreen(_ notification: Notification) { updateCmdTabTap() }

    private func focusChanged() {
        updateCmdTabTap()
        updateControlIndicator()
    }

    private func connectionChanged(_ connected: Bool) {
        self.connected = connected
        updateControlIndicator()
    }

    private func updateControlIndicator() {
        controlIndicator.update(connected: connected, focused: window.isKeyWindow, peerName: peerName, text: text)
        window.subtitle = controlIndicator.message
    }

    /// In a window, Cmd+Tab keeps switching Mac apps.
    private func updateCmdTabTap() {
        guard sendsAltTab, window.isKeyWindow, window.styleMask.contains(.fullScreen) else {
            cmdTabTap = nil
            return
        }
        if cmdTabTap == nil { cmdTabTap = ViewerCmdTabTap(window: window) }
        if cmdTabTap == nil { ViewerCmdTabTap.requestAccessOnce() }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        displayRateMayHaveChanged()
    }

    private func displayRateMayHaveChanged() {
        Task { [weak webView] in
            // The display takes a moment to settle on its new rate.
            try? await Task.sleep(for: .seconds(2))
            _ = try? await webView?.evaluateJavaScript(Self.displayChangeScript)
        }
    }

    func windowWillClose(_ notification: Notification) {
        powerObserver.map(NotificationCenter.default.removeObserver)
        cmdTabTap = nil
        webView.stopLoading()
        // Tears down the page so the remote session ends with the window.
        webView.loadHTMLString("", baseURL: nil)
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        onClose()
        ViewerWindows.hideDockIconIfNoWindows(closing: window)
    }
}

extension WKPreferences {
    /// WebKit holds page updates near 60 Hz, and near 30 Hz in Low Power Mode, so the viewer would never ask the
    /// host for more than 60 fps. Safari offers the same switch, but WKWebView only has it as a private feature.
    @discardableResult
    func allowFullRefreshRate() -> Bool {
        let list = NSSelectorFromString("_features")
        let set = NSSelectorFromString("_setEnabled:forFeature:")
        guard WKPreferences.responds(to: list), responds(to: set),
              let features = WKPreferences.perform(list)?.takeUnretainedValue() as? [NSObject],
              let feature = features.first(where: {
                  $0.responds(to: NSSelectorFromString("key"))
                      && $0.value(forKey: "key") as? String == "PreferPageRenderingUpdatesNear60FPSEnabled"
              })
        else { return false }
        typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(method(for: set), to: SetEnabled.self)(self, set, false, feature)
        return true
    }
}
