import AppKit
import WebKit
import XCTest
@testable import TailRemote

@MainActor
final class ViewerWindowTests: XCTestCase {
    private final class LoadWaiter: NSObject, WKNavigationDelegate {
        let finished = XCTestExpectation(description: "page loaded")
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished.fulfill() }
    }

    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        _ = NSApplication.shared
        pasteboard = NSPasteboard.withUniqueName()
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
    }

    private func page(allowedHost: String = "peer.test", active: Bool = true) async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            WKUserScript(source: ViewerClipboard.script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        configuration.userContentController.addScriptMessageHandler(
            ViewerClipboard(host: allowedHost, pasteboard: pasteboard, isActive: { active }),
            contentWorld: .page,
            name: ViewerClipboard.handlerName
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<p>viewer</p>", baseURL: URL(string: "https://peer.test:7443/"))
        await fulfillment(of: [waiter.finished], timeout: 20)
        return webView
    }

    private func run(_ script: String, in webView: WKWebView) async throws -> Any? {
        try await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
    }

    func testClipboardTextRoundTrip() async throws {
        let webView = await page()
        pasteboard.clearContents()
        pasteboard.setString("do Mac ✓", forType: .string)
        let read = try await run("return await navigator.clipboard.readText()", in: webView)
        XCTAssertEqual(read as? String, "do Mac ✓")

        _ = try await run("await navigator.clipboard.writeText('do PC ✓')", in: webView)
        XCTAssertEqual(pasteboard.string(forType: .string), "do PC ✓")
    }

    private func samplePNG() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testClipboardImageKeepsItsBytes() async throws {
        let png = try samplePNG()
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        let webView = await page()
        let size = try await run("""
        const [item] = await navigator.clipboard.read();
        return (await item.getType('image/png')).size;
        """, in: webView)
        XCTAssertEqual(size as? Int, png.count)
    }

    private func writeImage(_ data: Data, in webView: WKWebView) async throws -> String? {
        try await run("""
        const bytes = Uint8Array.from(atob('\(data.base64EncodedString())'), (c) => c.charCodeAt(0));
        const blob = Promise.resolve(new Blob([bytes], { type: 'image/png' }));
        try {
          await navigator.clipboard.write([new ClipboardItem({ 'image/png': blob })]);
          return 'written';
        } catch (error) { return String(error?.message ?? error); }
        """, in: webView) as? String
    }

    func testClipboardImageWriteReachesMacApps() async throws {
        let png = try samplePNG()
        let result = try await writeImage(png, in: await page())
        XCTAssertEqual(result, "written")
        XCTAssertEqual(pasteboard.data(forType: .png), png)
        XCTAssertEqual(NSImage(pasteboard: pasteboard)?.representations.first?.pixelsWide, 2)
    }

    func testClipboardImageWriteRefusalsKeepThePasteboard() async throws {
        pasteboard.clearContents()
        pasteboard.setString("kept", forType: .string)
        let png = try samplePNG()
        let tiff = try XCTUnwrap(NSBitmapImageRep(data: png)?.tiffRepresentation)
        for (webView, data) in [
            (await page(allowedHost: "other.test"), png),
            (await page(), tiff),
            (await page(), Data("not an image".utf8))
        ] {
            let result = try await writeImage(data, in: webView)
            XCTAssertNotEqual(result, "written")
            XCTAssertEqual(pasteboard.string(forType: .string), "kept")
        }
    }

    func testAnUnfocusedWindowCanWriteTheClipboardButNotReadIt() async throws {
        let webView = await page(active: false)
        let flag = try await run("return navigator.clipboard.writesInBackground", in: webView)
        XCTAssertEqual(flag as? Bool, true)
        _ = try await run("await navigator.clipboard.writeText('do PC ✓')", in: webView)
        XCTAssertEqual(pasteboard.string(forType: .string), "do PC ✓")
        for read in ["readText", "read"] {
            let result = try await run("try { await navigator.clipboard.\(read)(); return 'read' } catch { return 'refused' }", in: webView)
            XCTAssertEqual(result as? String, "refused", read)
        }
        let png = try samplePNG()
        let result = try await writeImage(png, in: webView)
        XCTAssertEqual(result, "written")
        XCTAssertEqual(pasteboard.data(forType: .png), png)
    }

    func testClipboardImagesAreBounded() throws {
        let png = try samplePNG()
        XCTAssertEqual(ViewerClipboard.png(fromBase64: png.base64EncodedString(), maxBytes: png.count), png)
        XCTAssertNil(ViewerClipboard.png(fromBase64: png.base64EncodedString(), maxBytes: png.count - 1))
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        XCTAssertNotNil(ViewerClipboard.contents(of: pasteboard, maxImageBytes: png.count))
        XCTAssertNil(ViewerClipboard.contents(of: pasteboard, maxImageBytes: png.count - 1))
    }

    /// Finder adds the file's icon, which the pasteboard also offers as an image.
    func testCopiedFilesAreNotReadAsTheirIcon() throws {
        let icon = try Data(contentsOf: URL(fileURLWithPath:
            "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns"))
        let icns = NSPasteboard.PasteboardType("com.apple.icns")
        pasteboard.declareTypes([.fileURL, .string, icns], owner: nil)
        pasteboard.setString("file:///etc/hosts", forType: .fileURL)
        pasteboard.setString("hosts", forType: .string)
        pasteboard.setData(icon, forType: icns)
        XCTAssertNotNil(pasteboard.data(forType: .tiff))
        XCTAssertEqual(ViewerClipboard.contents(of: pasteboard), ["text/plain": "hosts"])
    }

    func testClipboardRefusesOtherOriginsAndUnfocusedWindows() async throws {
        pasteboard.clearContents()
        pasteboard.setString("secret", forType: .string)
        for webView in [await page(allowedHost: "other.test"), await page(active: false)] {
            let result = try await run(
                "try { return await navigator.clipboard.readText() } catch { return 'refused' }", in: webView
            )
            XCTAssertEqual(result as? String, "refused")
        }
    }

    func testWebViewSupportsTheHostVideoCodecs() async throws {
        let webView = await page()
        let codecs = try await run(
            "return RTCRtpReceiver.getCapabilities('video').codecs.map((c) => c.mimeType.toLowerCase())", in: webView
        ) as? [String]
        XCTAssertTrue(try XCTUnwrap(codecs).contains("video/h264"))
        print("viewer codecs:", Set(codecs ?? []).sorted())
    }

    func testPageCannotChangeTheJitterBufferTarget() async throws {
        let webView = await page()
        let present = "'jitterBufferTarget' in RTCRtpReceiver.prototype"
        let before = try await webView.evaluateJavaScript(present) as? Bool
        try XCTSkipIf(before == false, "This WebKit has no jitterBufferTarget")
        _ = try await webView.evaluateJavaScript("\(ViewerWindowController.videoScript); 0")
        let after = try await webView.evaluateJavaScript(present) as? Bool
        XCTAssertEqual(after, false)
    }

    func testUnreachableDesktopOffersRetry() async throws {
        var closed = false
        // Nothing listens on this port, so the connection is refused at once.
        let url = try XCTUnwrap(URL(string: "https://127.0.0.1:59999/"))
        let viewer = ViewerWindowController(url: url, peerName: "alienware") { closed = true }
        XCTAssertTrue(viewer.retryButton.isHidden)
        for _ in 0..<200 where viewer.retryButton.isHidden { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(viewer.retryButton.isHidden)
        XCTAssertTrue(viewer.webView.isHidden)
        viewer.window.close()
        XCTAssertTrue(closed)
    }

    func testViewerTextIsTranslated() {
        let language = AppLanguage.shared
        let saved = language.overrideCode
        defer { language.overrideCode = saved }
        language.overrideCode = "pt"
        XCTAssertEqual(AppLanguage.t("conn.connectingTo", ["name": "PC"]), "Conectando a PC…")
        XCTAssertEqual(AppLanguage.t("control.mac"), "Controlando este Mac")
        for code in ["pt", "es", "fr", "de", "ja", "ko", "zh-Hans", "zh-Hant"] {
            for key in ["conn.connectingTo", "conn.failed", "conn.reconnect", "control.peer", "control.mac"] {
                XCTAssertNotNil(AppLanguage.strings[code]?[key], "\(code) \(key)")
                XCTAssertNotEqual(AppLanguage.strings[code]?[key], AppLanguage.strings["en"]?[key], "\(code) \(key)")
            }
        }
    }

    func testEditMenuIsInstalledOnce() {
        let menu = NSMenu()
        ViewerWindows.installEditMenu(in: menu)
        ViewerWindows.installEditMenu(in: menu)
        XCTAssertEqual(menu.items.count, 1)
        XCTAssertEqual(menu.items.first?.submenu?.items.map(\.keyEquivalent), ["x", "c", "v", "a"])
    }

    func testOnlyThePeerOriginStaysInTheWindow() throws {
        let peer = try XCTUnwrap(URL(string: "https://peer.test:7443/"))
        let cases = [
            ("https://peer.test:7443/api/files/download?token=x", true),
            ("https://peer.test/", false),
            ("http://peer.test:7443/", false),
            ("https://tailremote.com/", false),
        ]
        for (target, expected) in cases {
            XCTAssertEqual(ViewerWindowController.isSameOrigin(try XCTUnwrap(URL(string: target)), as: peer), expected, target)
        }
    }

    func testDownloadNamesStayInDownloadsAndNeverOverwrite() {
        let directory = URL(fileURLWithPath: "/downloads", isDirectory: true)
        let taken: Set<String> = ["/downloads/a.txt", "/downloads/a 2.txt"]
        func name(_ suggested: String) -> String {
            ViewerWindowController.availableURL(for: suggested, in: directory) { taken.contains($0.path) }.path
        }
        XCTAssertEqual(name("a.txt"), "/downloads/a 3.txt")
        XCTAssertEqual(name("../../etc/passwd"), "/downloads/passwd")
        XCTAssertEqual(name(".."), "/downloads/download")
    }

    func testOnlyControlCommandFTogglesFullScreen() throws {
        func event(_ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3
            ))
        }
        XCTAssertTrue(ViewerNSWindow.isFullScreenShortcut(try event([.command, .control])))
        XCTAssertFalse(ViewerNSWindow.isFullScreenShortcut(try event(.command)))
        XCTAssertFalse(ViewerNSWindow.isFullScreenShortcut(try event([.command, .control, .shift])))
    }

    func testCmdTabReachesThePageAsAltTabUntilCmdIsReleased() async throws {
        let webView = await page()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.makeFirstResponder(webView)
        _ = try await run("""
        window.seen = [];
        for (const type of ['keydown', 'keyup']) {
          window.addEventListener(type, (e) => { seen.push(type + ' ' + e.code); e.preventDefault(); });
        }
        """, in: webView)

        var switcher = ViewerAppSwitch()
        func press(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: code == 48 ? "\t" : "", charactersIgnoringModifiers: code == 48 ? "\t" : "",
                isARepeat: false, keyCode: code
            ))
            guard let events = switcher.translate(event, windowNumber: window.windowNumber) else { return false }
            events.forEach { window.sendEvent($0) }
            return true
        }
        XCTAssertFalse(try press(.flagsChanged, 55, .command))
        XCTAssertTrue(try press(.keyDown, 48, .command))
        XCTAssertTrue(try press(.keyUp, 48, .command))
        XCTAssertTrue(try press(.keyDown, 48, .command))
        XCTAssertTrue(try press(.keyUp, 48, .command))
        XCTAssertTrue(try press(.flagsChanged, 56, [.command, .shift]))
        XCTAssertTrue(try press(.flagsChanged, 56, .command))
        XCTAssertTrue(try press(.flagsChanged, 55, []))
        XCTAssertFalse(try press(.keyDown, 48, []))
        let expected = [
            "keydown AltLeft", "keyup MetaLeft", "keydown Tab", "keyup Tab", "keydown Tab", "keyup Tab",
            "keydown ShiftLeft", "keyup ShiftLeft", "keyup AltLeft",
        ]
        var seen: [String] = []
        for _ in 0..<100 where seen.count < expected.count {
            try await Task.sleep(nanoseconds: 20_000_000)
            seen = try await run("return seen", in: webView) as? [String] ?? []
        }
        XCTAssertEqual(seen, expected)
    }

    func testOnlyCmdTabStartsAnAppSwitch() throws {
        func starts(_ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> Bool {
            var switcher = ViewerAppSwitch()
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
            ))
            return switcher.translate(event, windowNumber: 0) != nil
        }
        XCTAssertTrue(try starts(48, .command))
        XCTAssertTrue(try starts(48, [.command, .shift]))
        XCTAssertFalse(try starts(48, .option))
        XCTAssertFalse(try starts(48, .control))
        XCTAssertFalse(try starts(48, [.command, .option]))
        XCTAssertFalse(try starts(49, .command))
    }

    func testTheIndicatorSaysWhichComputerHasTheKeyboard() {
        let indicator = ViewerControlIndicator()
        let saved = AppLanguage.shared.overrideCode
        defer { AppLanguage.shared.overrideCode = saved }
        AppLanguage.shared.overrideCode = "en"
        func update(connected: Bool, focused: Bool) {
            indicator.update(connected: connected, focused: focused, peerName: "PC")
        }
        update(connected: false, focused: true)
        XCTAssertFalse(indicator.showsBorder)
        XCTAssertEqual(indicator.message, "")
        update(connected: true, focused: true)
        XCTAssertTrue(indicator.showsBorder)
        XCTAssertEqual(indicator.message, "Controlling PC")
        update(connected: true, focused: false)
        XCTAssertFalse(indicator.showsBorder)
        XCTAssertEqual(indicator.message, "Controlling this Mac")
        indicator.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        XCTAssertNil(indicator.hitTest(NSPoint(x: 100, y: 50)))
    }

    func testThePageReportsItsConnectionScreen() async throws {
        var reports: [Bool] = []
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            WKUserScript(source: ViewerConnection.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        configuration.userContentController.add(ViewerConnection { reports.append($0) }, name: ViewerConnection.handlerName)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<div id=connection></div>", baseURL: URL(string: "https://peer.test:7443/"))
        await fulfillment(of: [waiter.finished], timeout: 20)
        for (hidden, count) in [("true", 2), ("false", 3)] {
            _ = try await run("document.getElementById('connection').hidden = \(hidden)", in: webView)
            for _ in 0..<100 where reports.count < count { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertEqual(reports, [false, true, false])
    }

    func testTheDisconnectButtonClosesTheViewerWindow() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            WKUserScript(source: ViewerDisconnect.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        var closed = false
        let controller = ViewerWindowController(url: URL(string: "http://127.0.0.1:1/")!, peerName: "PC") { closed = true }
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.uiDelegate = controller
        webView.loadHTMLString("<nav id=toolbar></nav>", baseURL: URL(string: "https://peer.test:7443/"))
        await fulfillment(of: [waiter.finished], timeout: 20)
        _ = try await run("document.querySelector('#toolbar #disconnect').click()", in: webView)
        for _ in 0..<100 where !closed { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(closed)
    }

    func testTheRefreshRateSwitchStillExistsInWebKit() {
        XCTAssertTrue(WKPreferences().allowFullRefreshRate())
    }
}
