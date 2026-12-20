import AppKit
import Foundation
import Testing

@testable import E05Lib

@Suite("URLEntryController")
struct URLEntryControllerTests {
  @MainActor private static func makeEntry() -> URLEntryController {
    URLEntryController(field: NSTextField(), suggestionList: SuggestionListView())
  }

  @Test("accepting a suggestion with no open pane navigates")
  @MainActor func acceptNavigates() {
    let entry = Self.makeEntry()
    var navigated: String?
    var switched: ULID?
    entry.onNavigate = { navigated = $0 }
    entry.onSwitchToPane = { switched = $0 }
    entry.acceptSuggestion(Suggestion(url: "https://x.com", title: "X", isBookmark: false))
    #expect(navigated == "https://x.com")
    #expect(switched == nil)
  }

  @Test("accepting a suggestion open elsewhere switches instead of navigating")
  @MainActor func acceptSwitches() {
    let entry = Self.makeEntry()
    var navigated: String?
    var switched: ULID?
    let paneID = ULID()
    entry.onNavigate = { navigated = $0 }
    entry.onSwitchToPane = { switched = $0 }
    entry.acceptSuggestion(
      Suggestion(url: "https://x.com", title: "X", isBookmark: false, openPaneID: paneID))
    #expect(switched == paneID)
    #expect(navigated == nil)
  }

  @Test("accepting a suggestion reports the chosen url for learning")
  @MainActor func acceptReportsLearning() {
    let entry = Self.makeEntry()
    var recordedURL: String?
    entry.onSuggestionAccepted = { _, url in recordedURL = url }
    entry.acceptSuggestion(Suggestion(url: "https://k.com", title: "K", isBookmark: false))
    #expect(recordedURL == "https://k.com")
  }

  /// Type `text` as the field would report it, and count the
  /// suggestion lookups `wait` later.
  @MainActor
  private func lookups(
    typing text: String, wait: Duration, dismissing: Bool = false
  ) async throws -> Int {
    let entry = Self.makeEntry()
    var count = 0
    entry.onTextChanged = { _, _ in
      count += 1
      return []
    }
    entry.setDisplayedText(text)
    entry.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    if dismissing { entry.dismissSuggestions() }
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
    let entry = Self.makeEntry()
    var count = 0
    entry.onTextChanged = { _, _ in
      count += 1
      return []
    }
    let typed = ContinuousClock.now
    entry.setDisplayedText("e05://finder/Us")
    entry.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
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

  /// Typing keys into a focused field in an offscreen window, with a
  /// history that knows one site.
  @MainActor
  private final class TypingHarness {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 40), styleMask: [.titled],
      backing: .buffered, defer: false)
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 600, height: 22))
    let entry: URLEntryController
    /// The `rejectedCompletion` flag of each lookup, in order.
    var rejections: [Bool] = []
    /// What each lookup answers.
    var suggestions = [Suggestion(url: "https://github.com/", title: "GitHub", isBookmark: false)]

    init() {
      entry = URLEntryController(field: field, suggestionList: SuggestionListView())
      window.isReleasedWhenClosed = false
      window.contentView!.addSubview(field)
      entry.onTextChanged = { [unowned self] _, rejected in
        rejections.append(rejected)
        return suggestions
      }
      window.makeFirstResponder(field)
      field.selectText(nil)
    }

    var editor: NSTextView { window.fieldEditor(false, for: nil) as! NSTextView }

    /// Type `text` as one keystroke, then let the queued lookup run.
    func type(_ text: String) async throws {
      editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
      try await Task.sleep(for: .milliseconds(30))
    }

    func close() {
      entry.dismissSuggestions()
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
    harness.entry.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.rejections == [false])
    #expect(harness.editor.hasMarkedText())
    #expect(harness.editor.string == "g")
  }

  @Test("backspacing through a previewed address does not complete it again")
  @MainActor func previewBackspaceStaysPut() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    harness.entry.onTextChanged = { _, _ in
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
    harness.entry.onBeginEditing = { events.append("begin") }
    let lookup = harness.entry.onTextChanged
    harness.entry.onTextChanged = { text, rejected in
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
    harness.entry.refreshSuggestions(for: "swift")
    #expect(harness.rejections.count == 2)
    // Late for what is now typed: the list it was for is gone.
    try await harness.type("y")
    harness.entry.refreshSuggestions(for: "swift")
    #expect(harness.rejections.count == 3)
  }

  @Test("phrases arriving leave the completed top row where it is")
  @MainActor func refreshKeepsTopRow() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var navigated: String?
    harness.entry.onNavigate = { navigated = $0 }
    try await harness.type("gi")
    #expect(harness.editor.string == "github.com")
    // The history changed meanwhile, and now ranks another site first.
    harness.suggestions = [
      Suggestion(url: "https://gitlab.com/", title: "GitLab", isBookmark: false), Self.phraseRow,
    ]
    harness.entry.refreshSuggestions(for: "gi")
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
    harness.entry.refreshSuggestions(for: "swift")
    #expect(harness.rejections.count == 1)
  }

  @Test("an engine phrase row previews its phrase and searches for it")
  @MainActor func phraseRowSearchesItsPhrase() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var navigated: String?
    harness.entry.onNavigate = { navigated = $0 }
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
    let entry = Self.makeEntry()
    var recorded: String?
    entry.onSuggestionAccepted = { _, url in recorded = url }
    entry.acceptSuggestion(Self.phraseRow)
    #expect(recorded == nil)
  }

  @Test("the list closing is announced, whatever closed it")
  @MainActor func dismissalIsAnnounced() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var dismissed = 0
    harness.entry.onSuggestionsDismissed = { dismissed += 1 }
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

  /// The rows an empty field lists in these tests.
  @MainActor private static let emptyRows = [
    Suggestion(url: "e05://terminal", title: "Terminal Pane", isBookmark: false),
    Suggestion(url: "https://example.com/", title: "Example", isBookmark: false),
  ]

  @Test("an emptied field lists its rows with none picked, so Enter picks nothing")
  @MainActor func emptiedFieldListsRowsUnselected() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    harness.entry.emptyTextSuggestions = { Self.emptyRows }
    var navigated: [String] = []
    harness.entry.onNavigate = { navigated.append($0) }
    try await harness.type("x")
    harness.editor.deleteBackward(nil)
    try await Task.sleep(for: .milliseconds(30))
    #expect(!harness.entry.suggestionList.isHidden)
    #expect(harness.entry.suggestionList.selectedIndex == nil)
    harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    #expect(navigated == [""])
  }

  @Test("a row picked from the empty field's list is the one opened")
  @MainActor func emptyFieldRowIsAccepted() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    harness.entry.emptyTextSuggestions = { Self.emptyRows }
    var navigated: [String] = []
    harness.entry.onNavigate = { navigated.append($0) }
    harness.entry.showEmptyTextSuggestions()
    harness.editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
    harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    #expect(navigated == ["e05://terminal"])
  }

  @Test("text typed in an earlier session is not what a row picked first opens")
  @MainActor func newSessionForgetsTypedText() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    harness.entry.emptyTextSuggestions = { Self.emptyRows }
    var navigated: [String] = []
    harness.entry.onNavigate = { navigated.append($0) }
    try await harness.type("github")
    harness.entry.dismissSuggestions()
    harness.entry.setDisplayedText("")
    harness.entry.showEmptyTextSuggestions()
    harness.editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
    harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    #expect(navigated == ["e05://terminal"])
  }

  @Test("without rows for it, an emptied field closes the list")
  @MainActor func emptiedFieldWithoutRowsCloses() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    try await harness.type("x")
    #expect(!harness.entry.suggestionList.isHidden)
    harness.editor.deleteBackward(nil)
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.entry.suggestionList.isHidden)
  }

  /// Commands named "Split" and "Close Pane", answering every query.
  @MainActor private static let commands = [("split", "Split"), ("close_pane", "Close Pane")].map {
    (id: $0.0, row: SuggestionCellModel(primary: $0.1, secondary: "", accessory: nil))
  }

  @Test("text after the prefix searches commands, not addresses, and Enter runs the top one")
  @MainActor func commandSearchRunsTopCommand() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    var queries: [String] = []
    harness.entry.commandRows = {
      queries.append($0)
      return Self.commands
    }
    var ran: [String] = []
    var navigated: [String] = []
    harness.entry.onRunCommand = { ran.append($0) }
    harness.entry.onNavigate = { navigated.append($0) }
    try await harness.type(">sp")
    #expect(queries == ["sp"])
    #expect(harness.rejections.isEmpty)
    #expect(harness.entry.suggestionList.selectedIndex == 0)
    harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    #expect(ran == ["split"])
    #expect(navigated.isEmpty)
  }

  @Test("moving down a command list picks the command without writing it into the field")
  @MainActor func commandListMoveDown() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    harness.entry.commandRows = { _ in Self.commands }
    var ran: [String] = []
    harness.entry.onRunCommand = { ran.append($0) }
    try await harness.type(">")
    harness.editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
    #expect(harness.entry.field.stringValue == ">")
    harness.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    #expect(ran == ["close_pane"])
  }

  @Test("without commands to search, the prefix is looked up as an address")
  @MainActor func prefixWithoutCommandsIsAnAddress() async throws {
    let harness = TypingHarness()
    defer { harness.close() }
    try await harness.type(">")
    #expect(harness.rejections == [false])
  }
}
