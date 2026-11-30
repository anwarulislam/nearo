import SwiftUI
import WebKit
import XCTest
@testable import Nearo

@MainActor
final class DesktopWorkspaceTests: XCTestCase {
    func testDesktopUsesBundledWorkspaceWithoutBrowserListener() async throws {
        let model = NearoAppModel.mock()
        let root = DesktopWorkspace(model: model, initialPage: "Overview", selected: model.selectedDeviceId,
                                    tab: nil, connect: false, remoteInput: { _ in })
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func webView(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap { webView(in: $0) }.first
        }
        host.layoutSubtreeIfNeeded()
        let web = try XCTUnwrap(webView(in: host))
        func waitFor(_ condition: String) async throws {
            let deadline = ContinuousClock.now + .seconds(12)
            while (try? await web.evaluateJavaScript(condition) as? Bool) != true {
                guard ContinuousClock.now < deadline else {
                    let content = try? await web.evaluateJavaScript("document.body.innerText.slice(0, 300)")
                    XCTFail("Timed out waiting for \(condition). Document: \(String(describing: content))")
                    return
                }
                try await Task.sleep(for: .milliseconds(70))
            }
        }
        try await waitFor("document.querySelector('.device-summary') !== null")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-page=Messages]').click()")
        try await waitFor("document.querySelector('[data-action=newSMS]') !== null")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=newSMS]').click()")
        try await waitFor("document.querySelector('#recipient-contacts option[label]') !== null")
        _ = try await web.evaluateJavaScript("document.getElementById('modal').close()")
        XCTAssertEqual(web.url?.scheme, "nearo")
        XCTAssertFalse(model.webAccess.enabled)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-page=Settings]').click()")
        try await waitFor("document.querySelector('[data-action=tab][data-id=Themes]') !== null")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=tab][data-id=Themes]').click()")
        try await waitFor("document.querySelectorAll('.theme-choice').length === 13 && document.body.style.getPropertyValue('--bg') !== ''")
        XCTAssertFalse(model.webAccess.enabled)
    }
}
