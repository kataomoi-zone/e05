import AppKit
import Testing

@testable import E05Lib

@MainActor
@Suite("Browser suspend focus")
struct BrowserSuspendFocusTests {
  @Test("the keyboard follows the pane through suspend and restore")
  func keyboardFollowsSuspendAndRestore() {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let pane = BrowserPaneView(frame: window.contentView!.bounds)
    window.contentView!.addSubview(pane)
    defer {
      pane.removeFromSuperview()
      window.close()
    }
    pane.navigate(to: "about:blank")
    window.makeFirstResponder(pane.firstResponderTarget)
    #expect(window.firstResponder === pane.webView)

    #expect(pane.suspend())
    #expect(window.firstResponder === pane.firstResponderTarget)
    #expect(window.firstResponder !== window)

    #expect(pane.restore())
    #expect(window.firstResponder === pane.webView)
  }
}
