import AppKit
import Foundation
import Testing

@testable import E05Lib

@Suite("PaneURLBar")
struct PaneURLBarTests {
  @Test("setZoomPercent hides the indicator at the default zoom")
  @MainActor func hiddenAtDefault() {
    let bar = PaneURLBar(frame: .zero)
    bar.setZoomPercent(1.0)
    #expect(bar.zoomContainer.isHidden)
    #expect(bar.extensionsTrailingToFold?.isActive == true)
    #expect(bar.extensionsTrailingToZoom?.isActive == false)
  }

  @Test("setZoomPercent reveals the indicator and renders a rounded percent")
  @MainActor func shownAtZoom() {
    let bar = PaneURLBar(frame: .zero)
    bar.setZoomPercent(1.25)
    #expect(!bar.zoomContainer.isHidden)
    #expect(bar.extensionsTrailingToFold?.isActive == false)
    #expect(bar.extensionsTrailingToZoom?.isActive == true)
    #expect(bar.zoomPercentLabel.stringValue == "125%")
  }

  @Test("setZoomPercent swaps constraints on toggle between default and scaled")
  @MainActor func constraintSwap() {
    let bar = PaneURLBar(frame: .zero)
    bar.setZoomPercent(1.5)
    #expect(bar.extensionsTrailingToZoom?.isActive == true)
    bar.setZoomPercent(1.0)
    #expect(bar.extensionsTrailingToFold?.isActive == true)
    #expect(bar.extensionsTrailingToZoom?.isActive == false)
  }

  @Test("setZoomPercent treats near-unity values as the default")
  @MainActor func nearUnityCollapsesToDefault() {
    let bar = PaneURLBar(frame: .zero)
    // Repeated 1.1× round-trips can leave pageZoom at ~1 + 4e-16.
    // The epsilon inside setZoomPercent should snap those back to
    // the hidden default without flashing the indicator.
    bar.setZoomPercent(1.0000001)
    #expect(bar.zoomContainer.isHidden)
  }

  @Test("setZoomPercent rounds to the nearest integer percent")
  @MainActor func roundsToNearestPercent() {
    let bar = PaneURLBar(frame: .zero)
    bar.setZoomPercent(0.826)
    #expect(bar.zoomPercentLabel.stringValue == "83%")
    bar.setZoomPercent(1.331)
    #expect(bar.zoomPercentLabel.stringValue == "133%")
  }

  @Test("setReloadButtonLoading(true) advertises the stop affordance")
  @MainActor func reloadButtonEntersLoading() {
    let bar = PaneURLBar(frame: .zero)
    bar.setReloadButtonLoading(true)
    #expect(bar.isReloadLoading)
    #expect(bar.reloadButton.toolTip == "Stop")
    #expect(bar.reloadButton.image?.accessibilityDescription == "Stop")
  }

  @Test("setReloadButtonLoading(false) restores the reload affordance")
  @MainActor func reloadButtonLeavesLoading() {
    let bar = PaneURLBar(frame: .zero)
    bar.setReloadButtonLoading(true)
    bar.setReloadButtonLoading(false)
    #expect(!bar.isReloadLoading)
    #expect(bar.reloadButton.toolTip == "Reload")
    #expect(bar.reloadButton.image?.accessibilityDescription == "Reload")
  }

  @Test("setReloadButtonLoading follows repeated toggles")
  @MainActor func reloadButtonToggleSequence() {
    let bar = PaneURLBar(frame: .zero)
    for expected in [true, false, true, false] {
      bar.setReloadButtonLoading(expected)
      #expect(bar.isReloadLoading == expected)
    }
  }

  @Test("reload button starts in the idle state")
  @MainActor func reloadButtonStartsIdle() {
    let bar = PaneURLBar(frame: .zero)
    // `setReloadButtonLoading(_:)` hasn't been invoked yet, so the
    // flag should reflect the factory-initialised idle state.
    #expect(!bar.isReloadLoading)
    #expect(bar.reloadButton.toolTip == "Reload")
  }

  @Test("setReloadEnabled toggles the reload button availability")
  @MainActor func reloadEnableToggle() {
    let bar = PaneURLBar(frame: .zero)
    // Factory default is enabled; the terminal pane setup path
    // disables it so non-browser panes don't advertise a click
    // that routes to a nil web view.
    #expect(bar.reloadButton.isEnabled)
    bar.setReloadEnabled(false)
    #expect(!bar.reloadButton.isEnabled)
    bar.setReloadEnabled(true)
    #expect(bar.reloadButton.isEnabled)
  }

  @Test("accepting a suggestion with no open pane navigates")
  @MainActor func acceptNavigates() {
    let bar = PaneURLBar(frame: .zero)
    var navigated: String?
    var switched: ULID?
    bar.entry.onNavigate = { navigated = $0 }
    bar.entry.onSwitchToPane = { switched = $0 }
    bar.entry.acceptSuggestion(Suggestion(url: "https://x.com", title: "X", isBookmark: false))
    #expect(navigated == "https://x.com")
    #expect(switched == nil)
  }

  @Test("accepting a suggestion open elsewhere switches instead of navigating")
  @MainActor func acceptSwitches() {
    let bar = PaneURLBar(frame: .zero)
    var navigated: String?
    var switched: ULID?
    let paneID = ULID()
    bar.entry.onNavigate = { navigated = $0 }
    bar.entry.onSwitchToPane = { switched = $0 }
    bar.entry.acceptSuggestion(
      Suggestion(url: "https://x.com", title: "X", isBookmark: false, openPaneID: paneID))
    #expect(switched == paneID)
    #expect(navigated == nil)
  }

  @Test("a bar at a pane's floor hides the trailing extension buttons that do not fit")
  @MainActor func extensionButtonsOverflowHidden() {
    let bar = PaneURLBar(frame: .zero)
    bar.translatesAutoresizingMaskIntoConstraints = false
    let buttons = (0..<5).map { _ in
      let button = NSButton()
      button.translatesAutoresizingMaskIntoConstraints = false
      button.widthAnchor.constraint(equalToConstant: 22).isActive = true
      bar.appendExtensionButton(button)
      return button
    }
    // Pinned as a column's width is, just under required.
    let width = bar.widthAnchor.constraint(
      equalToConstant: PaneContainerViewController.minPaneWidth)
    width.priority = .init(999)
    width.isActive = true
    bar.layoutSubtreeIfNeeded()
    #expect(bar.frame.width == PaneContainerViewController.minPaneWidth)
    let detached = bar.extensionsContainer.detachedViews
    #expect(!detached.isEmpty)
    #expect(detached.allSatisfy { view in buttons.suffix(detached.count).contains { $0 === view } })
    // A rebuild of the row clears the hidden buttons too.
    bar.showsExtensionsRow = false
    #expect(bar.extensionsContainer.arrangedSubviews.isEmpty)
    for button in buttons { bar.appendExtensionButton(button) }
    bar.layoutSubtreeIfNeeded()
    width.constant = 600
    bar.layoutSubtreeIfNeeded()
    #expect(bar.extensionsContainer.detachedViews.isEmpty)
  }

  @Test("accepting a suggestion reports the chosen url for learning")
  @MainActor func acceptReportsLearning() {
    let bar = PaneURLBar(frame: .zero)
    var recordedURL: String?
    bar.entry.onSuggestionAccepted = { _, url in recordedURL = url }
    bar.entry.acceptSuggestion(Suggestion(url: "https://k.com", title: "K", isBookmark: false))
    #expect(recordedURL == "https://k.com")
  }

  /// Type `text` as the field would report it, and count the
  /// suggestion lookups `wait` later.
  @MainActor
  private func lookups(
    typing text: String, wait: Duration, dismissing: Bool = false
  ) async throws -> Int {
    let bar = PaneURLBar(frame: .zero)
    var count = 0
    bar.entry.onTextChanged = { _, _ in
      count += 1
      return []
    }
    bar.setDisplayURL(text)
    bar.entry.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    if dismissing { bar.dismissSuggestionDropdown() }
    try await Task.sleep(for: wait)
    return count
  }

  @Test("history suggestions follow a keystroke without waiting for a pause")
  @MainActor func historyLookupIsImmediate() async throws {
    // The lookup is queued on the main queue before the sleep starts, so
    // however busy the run, it runs before the sleep's wake-up does.
    #expect(try await lookups(typing: "git", wait: .milliseconds(30)) == 1)
  }

  @Test("a finder path lists its directory only once typing pauses")
  @MainActor func finderPathLookupWaits() async throws {
    let bar = PaneURLBar(frame: .zero)
    var count = 0
    bar.entry.onTextChanged = { _, _ in
      count += 1
      return []
    }
    let typed = ContinuousClock.now
    bar.setDisplayURL("e05://finder/Us")
    bar.entry.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    try await Task.sleep(for: .milliseconds(30))
    // A busy run can oversleep past the pause itself; only a wake-up
    // before it says whether the lookup waited.
    if ContinuousClock.now - typed < .seconds(URLEntryController.searchDebounceInterval) {
      #expect(count == 0)
    }
    // The pause is a timer on the main run loop; give a busy test run
    // room to get to it.
    for _ in 0..<100 where count == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(count == 1)
  }

  @Test("a lookup queued before the list was dismissed leaves it closed")
  @MainActor func dismissalCancelsQueuedLookup() async throws {
    #expect(try await lookups(typing: "git", wait: .milliseconds(30), dismissing: true) == 0)
  }

  /// Typing keys into a focused bar in an offscreen window, with a
  /// history that knows one site.
  @MainActor
  private final class TypingHarness {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 40), styleMask: [.titled],
      backing: .buffered, defer: false)
    let bar = PaneURLBar(frame: NSRect(x: 0, y: 0, width: 600, height: 40))
    /// The `rejectedCompletion` flag of each lookup, in order.
    var rejections: [Bool] = []
    /// What each lookup answers.
    var suggestions = [Suggestion(url: "https://github.com/", title: "GitHub", isBookmark: false)]

    init() {
      window.isReleasedWhenClosed = false
      window.contentView!.addSubview(bar)
      bar.entry.onTextChanged = { [unowned self] _, rejected in
        rejections.append(rejected)
        return suggestions
      }
      bar.focusURLField()
    }

    var editor: NSTextView { window.fieldEditor(false, for: nil) as! NSTextView }

    /// Type `text` as one keystroke, then let the queued lookup run.
    func type(_ text: String) async throws {
      editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
      try await Task.sleep(for: .milliseconds(30))
    }

    func close() {
      bar.dismissSuggestionDropdown()
      window.makeFirstResponder(nil)
      window.close()
    }
  }

  @Test("typing on through an inline completion keeps completing")
  @MainActor func typingThroughCompletion() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    try await harness.type("g")
    #expect(harness.editor.string == "github.com")
    // The next key replaces the selected completion: the field is
    // shorter than it was, but nothing typed was taken back.
    try await harness.type("i")
    #expect(harness.rejections == [false, false])
    #expect(harness.editor.string == "github.com")
  }

  @Test("text still being composed by an input method is looked up but left alone")
  @MainActor func compositionSurvivesLookup() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    // The romaji stage of a Japanese input, which `github.com` extends.
    harness.editor.setMarkedText(
      "g", selectedRange: NSRange(location: 1, length: 0),
      replacementRange: NSRange(location: NSNotFound, length: 0))
    // An input method reports the change itself; this harness has none.
    harness.bar.entry.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.rejections == [false])
    #expect(harness.editor.hasMarkedText())
    #expect(harness.editor.string == "g")
  }

  @Test("backspacing through a previewed address does not complete it again")
  @MainActor func previewBackspaceStaysPut() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    harness.bar.entry.onTextChanged = { _, _ in
      [
        Suggestion(url: "https://github.com/", title: "GitHub", isBookmark: false),
        Suggestion(url: "https://github.com/pulls", title: "Pulls", isBookmark: false),
      ]
    }
    try await harness.type("gi")
    harness.editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
    #expect(harness.editor.string == "https://github.com/pulls")
    for _ in 0..<7 { harness.editor.deleteBackward(nil) }
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.editor.string == "https://github.co")
  }

  @Test("the first keystroke of an editing session is announced before its lookup")
  @MainActor func beginEditingPrecedesLookup() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var events: [String] = []
    harness.bar.entry.onBeginEditing = { events.append("begin") }
    let lookup = harness.bar.entry.onTextChanged
    harness.bar.entry.onTextChanged = { text, rejected in
      events.append("lookup")
      return lookup?(text, rejected) ?? []
    }
    try await harness.type("g")
    try await harness.type("i")
    #expect(events == ["begin", "lookup", "lookup"])
  }

  @Test("backspacing an inline completion away rejects it")
  @MainActor func backspaceRejectsCompletion() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    try await harness.type("gi")
    harness.editor.deleteBackward(nil)
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.rejections == [false, true])
    #expect(harness.editor.string == "gi")
  }

  @MainActor private static let phraseRow = Suggestion(
    url: "https://duckduckgo.com/?q=swift%20code", title: "swift code", isBookmark: false,
    isSearch: true, searchPhrase: "swift code")

  @Test("phrases arriving after the keystroke join the list it is showing")
  @MainActor func refreshAddsLateRows() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    try await harness.type("swift")
    harness.suggestions.append(Self.phraseRow)
    harness.bar.entry.refreshSuggestions(for: "swift")
    #expect(harness.rejections.count == 2)
    // Late for what is now typed: the list it was for is gone.
    try await harness.type("y")
    harness.bar.entry.refreshSuggestions(for: "swift")
    #expect(harness.rejections.count == 3)
  }

  @Test("phrases arriving leave the completed top row where it is")
  @MainActor func refreshKeepsTopRow() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var navigated: String?
    harness.bar.entry.onNavigate = { navigated = $0 }
    try await harness.type("gi")
    #expect(harness.editor.string == "github.com")
    // The history changed meanwhile, and now ranks another site first.
    harness.suggestions = [
      Suggestion(url: "https://gitlab.com/", title: "GitLab", isBookmark: false), Self.phraseRow,
    ]
    harness.bar.entry.refreshSuggestions(for: "gi")
    harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    #expect(navigated == "https://github.com/")
  }

  @Test("a row the user moved to keeps the list from being rebuilt under it")
  @MainActor func refreshLeavesSelectionAlone() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    harness.suggestions = [
      Suggestion(url: "https://swift.org/", title: "Swift", isBookmark: false), Self.phraseRow,
    ]
    try await harness.type("swift")
    harness.editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
    harness.bar.entry.refreshSuggestions(for: "swift")
    #expect(harness.rejections.count == 1)
  }

  @Test("an engine phrase row previews its phrase and searches for it")
  @MainActor func phraseRowSearchesItsPhrase() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var navigated: String?
    harness.bar.entry.onNavigate = { navigated = $0 }
    harness.suggestions = [
      Suggestion(url: "https://swift.org/", title: "Swift", isBookmark: false), Self.phraseRow,
    ]
    try await harness.type("swift")
    harness.editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
    #expect(harness.editor.string == "swift code")
    harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    #expect(navigated == Self.phraseRow.url)
  }

  @Test("choosing an engine phrase is not learned as what the input means")
  @MainActor func phraseRowIsNotLearned() {
    let bar = PaneURLBar(frame: .zero)
    var recorded: String?
    bar.entry.onSuggestionAccepted = { _, url in recorded = url }
    bar.entry.acceptSuggestion(Self.phraseRow)
    #expect(recorded == nil)
  }

  @Test("the list closing is announced, whatever closed it")
  @MainActor func dismissalIsAnnounced() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var dismissed = 0
    harness.bar.entry.onSuggestionsDismissed = { dismissed += 1 }
    try await harness.type("swift")
    harness.editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    #expect(dismissed == 1)
  }

  @Test("a completion the caret moved past is deleted a character at a time")
  @MainActor func acceptedCompletionBackspaces() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    try await harness.type("gi")
    harness.editor.doCommand(by: #selector(NSResponder.moveToEndOfLine(_:)))
    harness.editor.deleteBackward(nil)
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.editor.string == "github.co")
  }
}
