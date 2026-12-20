import Foundation
import Testing

@testable import E05Lib

/// `PaneContainerViewController.restoredPaneState` turns a saved pane
/// into the one that reopens.
@MainActor
@Suite("PaneContainerViewController.restoredPaneState")
struct RestoredPaneStateTests {
  @Test("a saved start page reopens as a fresh blank page")
  func startPageBecomesBlank() {
    var saved = SessionState.PaneState(address: "e05://start")
    saved.title = "Start"
    saved.interactionState = Data([1, 2, 3])
    let restored = PaneContainerViewController.restoredPaneState(saved)
    #expect(restored.address == PaneAddress.blankBrowser.description)
    #expect(restored.title == nil)
    #expect(restored.interactionState == nil)
  }

  @Test("other panes reopen as saved")
  func othersPassThrough() {
    var saved = SessionState.PaneState(address: "https://example.com/start")
    saved.title = "Example"
    let restored = PaneContainerViewController.restoredPaneState(saved)
    #expect(restored.address == saved.address)
    #expect(restored.title == "Example")
  }
}
