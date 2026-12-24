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

    func testClipboardImageKeepsItsBytes() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        let webView = await page()
        let size = try await run("""
        const [item] = await navigator.clipboard.read();
        return (await item.getType('image/png')).size;
        """, in: webView)
        XCTAssertEqual(size as? Int, png.count)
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

    func testConnectionTextUsesTheWebTranslations() {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("../../../../web").standardizedFileURL
        XCTAssertEqual(ViewerText(webRoot: webRoot, code: "pt")("conn.connectingTo", name: "PC"), "Conectando a PC…")
        XCTAssertEqual(ViewerText(webRoot: webRoot, code: "en")("conn.connectingTo", name: "PC"), "Connecting to PC…")
        for code in ["pt", "es", "fr", "de", "ja", "ko", "zh-Hans", "zh-Hant"] {
            for key in ["conn.connectingTo", "conn.failed", "conn.reconnect"] {
                XCTAssertNotEqual(ViewerText(webRoot: webRoot, code: code)(key), ViewerText(webRoot: nil)(key), "\(code) \(key)")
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
}
