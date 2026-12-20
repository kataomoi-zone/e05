import AppKit

/// Typing an address or a search into a text field over a list of
/// suggestions: the lookup on every keystroke, the inline completion,
/// previewing the highlighted row, and what Enter, Esc, the arrows and
/// Tab do. Whoever hosts the field and the list places them and shows
/// the list (`onListUpdated`); the host app answers the lookups and
/// acts on what is chosen.
@MainActor
public final class URLEntryController: NSObject, NSTextFieldDelegate {
  public let field: NSTextField
  public let suggestionList: SuggestionListView

  /// Domain objects backing the current dropdown. `SuggestionListView`
  /// only knows about cell models (index-addressable), so we retain the
  /// originals here and translate between index ↔ `Suggestion` at the
  /// boundary.
  private(set) var currentSuggestions: [Suggestion] = []
  /// The user-typed text that produced ``currentSuggestions`` at the
  /// last rebuild. Compared against ``lastUserTypedText`` on Enter to
  /// detect "the list is lagging behind the field" (= Enter landed
  /// before the rebuild, or within a finder path's debounce), in which
  /// case the auto-selected URL row encodes a query a keystroke or word older
  /// than the live text and the host re-classification of the live
  /// text is preferred over `acceptSuggestion`.
  private var lastBuiltSuggestionsText = ""
  /// The `rejectedCompletion` that last rebuild was asked with, so a
  /// refresh of the same list orders it the same way.
  private var lastBuiltRejectedCompletion = false
  private var searchDebounceTimer: Timer?
  static let searchDebounceInterval: TimeInterval = 0.15
  /// Bumped by every dismissal, so a rebuild queued before it finds the
  /// list closed and leaves it so.
  private var suggestionGeneration = 0

  /// Guards `controlTextDidChange` against the synthetic change our own
  /// inline-completion edit posts, which would otherwise recurse.
  private var isApplyingInlineCompletion = false
  /// Field length at the previous change, used to detect deletion so a
  /// completion the user is backspacing away isn't re-applied.
  private var lastFieldLength = 0
  /// What the user actually typed, sans inline completion, so a
  /// committed suggestion reinforces the typed prefix rather than the
  /// auto-filled host.
  private var lastUserTypedText = ""
  /// Whether the previous change applied an inline completion, so the
  /// next change can tell "backspaced the completion away" (a rejection)
  /// from an ordinary deletion.
  private var hadInlineCompletion = false
  /// Whether the field currently shows a previewed suggestion (from ↑/↓
  /// navigation) rather than the user's own text. Esc restores the typed
  /// text; continued editing clears it.
  private var isPreviewingSelection = false
  /// True for the first change after focusing, so the all-select replace
  /// that ⌘L sets up isn't misread as a deletion (which would suppress
  /// the inline completion on the first keystroke).
  private var justBeganEditing = false

  /// Called when user submits a URL (presses Enter).
  public var onNavigate: ((String) -> Void)?
  /// Called when user presses ESC to dismiss URL field.
  public var onCancel: (() -> Void)?
  /// Called when text changes in the URL field. Returns suggestions to
  /// display. The Bool is true when the user just backspaced an inline
  /// completion away — the host then floats a search row to the top so
  /// a rejected autofill becomes a search instead of re-surfacing the
  /// same destination.
  public var onTextChanged: ((String, Bool) -> [Suggestion])?
  /// Called on the first edit of an editing session, before its lookup.
  public var onBeginEditing: (() -> Void)?
  /// Called whenever the list is closed (Enter, Esc, the field losing
  /// focus, the text emptied), so work still on its way to it can stop.
  public var onSuggestionsDismissed: (() -> Void)?
  /// Called when the user accepts a suggestion whose URL is already
  /// open in another pane. The host focuses that pane (cross-WS if
  /// needed) instead of triggering a duplicate navigation.
  public var onSwitchToPane: ((ULID) -> Void)?
  /// Called when the user commits a suggestion, with the text they had
  /// typed and the chosen URL, so the host can reinforce the
  /// input→selection association. Fires for both navigate and
  /// switch-to-pane picks.
  public var onSuggestionAccepted: ((_ input: String, _ url: String) -> Void)?
  /// Rows to list while the field is empty, none selected, so Enter on
  /// nothing typed opens nothing. Nil or empty closes the list instead.
  public var emptyTextSuggestions: (() -> [Suggestion])?
  /// What a command search starts with; the rest of the text names the
  /// command.
  public static let commandPrefix = ">"
  /// The commands whose name matches `query` (the text after
  /// ``commandPrefix``), best first, each with the row that shows it.
  /// Nil leaves text starting with the prefix to the address lookup.
  public var commandRows: ((_ query: String) -> [(id: String, row: SuggestionCellModel)])?
  /// Called with a listed command's id when the user picks it.
  public var onRunCommand: ((String) -> Void)?
  /// The ids of the commands listed, in row order; empty while the
  /// list holds addresses.
  private var listedCommandIDs: [String] = []

  /// Whether `text` is a command search rather than an address.
  public func isCommandSearch(_ text: String) -> Bool {
    commandRows != nil && text.hasPrefix(Self.commandPrefix)
  }

  /// Called after the list's rows change or it closes, for the field's
  /// host to place and show it, or put it away.
  var onListUpdated: (() -> Void)?
  /// Called when the field has lost the keyboard to something outside
  /// it and its list, after the list closed.
  var onEditingEnded: (() -> Void)?

  init(field: NSTextField, suggestionList: SuggestionListView) {
    self.field = field
    self.suggestionList = suggestionList
    super.init()
    field.delegate = self
    // Without a content type, AutoFill's heuristics treat the field as
    // one that may take a one-time code and set up their list under it.
    field.contentType = .URL
    // The field editor is shared by the window, so it is told apart in
    // the handler rather than observed by object.
    NotificationCenter.default.addObserver(
      self, selector: #selector(fieldSelectionDidChange(_:)),
      name: NSTextView.didChangeSelectionNotification, object: nil)
    // The list reports an index into the cell model array — we look up
    // the matching Suggestion in our own backing array before acting on
    // it. No lag check here on purpose: a click is the user pointing at
    // a specific visible row, so the row's URL is exactly what they
    // asked for. The Enter path handles the typed-ahead-of-the-list case
    // where the auto-selected row may no longer reflect the live field
    // text.
    suggestionList.onSelectIndex = { [weak self] index in
      guard let self else { return }
      if self.listedCommandIDs.indices.contains(index) {
        self.runCommand(self.listedCommandIDs[index])
        return
      }
      guard self.currentSuggestions.indices.contains(index) else { return }
      let suggestion = self.currentSuggestions[index]
      // Clicking a folder completion drills deeper (keeps the dropdown
      // open) rather than navigating; Enter commits the path.
      if suggestion.isDirectoryCompletion {
        self.drillIntoPathCompletion(suggestion)
      } else {
        self.acceptSuggestion(suggestion)
      }
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  /// Show `text` in the field as the live address (not typed by the
  /// user), starting a new session: what was typed in the last one no
  /// longer counts. `controlTextDidBeginEditing` resets the same state,
  /// but only once the first key is typed, and ↓ or Enter can come first.
  public func setDisplayedText(_ text: String) {
    writeFieldText(text)
    lastFieldLength = text.count
    lastUserTypedText = text
    hadInlineCompletion = false
    isPreviewingSelection = false
  }

  func acceptSuggestion(_ suggestion: Suggestion) {
    // Reinforce learning with what the user actually typed, not the
    // inline-completed field text (which holds the filled host).
    let typedInput = lastUserTypedText.isEmpty ? field.stringValue : lastUserTypedText
    writeFieldText(suggestion.url)
    dismissSuggestions()
    // An engine phrase is a search for other words than were typed;
    // learning it would float that search to the top for this input.
    if suggestion.searchPhrase == nil {
      onSuggestionAccepted?(typedInput, suggestion.url)
    }
    if let paneID = suggestion.openPaneID {
      onSwitchToPane?(paneID)
    } else {
      onNavigate?(suggestion.url)
    }
  }

  /// Fill the field with a folder completion's path plus a trailing
  /// slash and re-run completion, without navigating — lets the user
  /// drill `e05://finder/Users/` → `…/you/` → … entirely in the bar
  /// (shell-style). Enter still commits the current path; this only
  /// extends it.
  private func drillIntoPathCompletion(_ suggestion: Suggestion) {
    let text = suggestion.url.hasSuffix("/") ? suggestion.url : suggestion.url + "/"
    writeFieldText(text)
    lastUserTypedText = text
    lastFieldLength = text.count
    isPreviewingSelection = false
    rebuildSuggestions(for: text, rejectedCompletion: false, allowInlineCompletion: false)
  }

  /// The highlighted directory completion, or the top one when nothing
  /// is highlighted; `nil` when the dropdown isn't showing path
  /// completions. Drives Tab / click drilling.
  private func highlightedOrTopPathCompletion() -> Suggestion? {
    guard !suggestionList.isHidden else { return nil }
    if let idx = suggestionList.selectedIndex, currentSuggestions.indices.contains(idx),
      currentSuggestions[idx].isDirectoryCompletion
    {
      return currentSuggestions[idx]
    }
    if let first = currentSuggestions.first, first.isDirectoryCompletion {
      return first
    }
    return nil
  }

  /// Hide the suggestion dropdown AND cancel any rebuild that hasn't
  /// run yet. Without the cancel, a fast type→Enter sequence dismisses
  /// the list before the rebuild runs, then the deferred
  /// `update(items:)` un-hides the dropdown over the page that
  /// navigation has already loaded.
  /// All call sites that intend "the dropdown should stay closed"
  /// must go through here rather than `suggestionList.dismiss()`
  /// directly.
  public func dismissSuggestions() {
    listedCommandIDs = []
    cancelPendingLookup()
    suggestionList.dismiss()
    onListUpdated?()
    onSuggestionsDismissed?()
  }

  /// Drop a lookup that is queued or waiting for typing to pause, so it
  /// never replaces the list.
  private func cancelPendingLookup() {
    searchDebounceTimer?.invalidate()
    searchDebounceTimer = nil
    suggestionGeneration &+= 1
  }

  /// Push `text` into the URL field while keeping the cell value and
  /// the field editor in sync. Writing only `field.stringValue`
  /// updates the cell but leaves the shared field editor's glyph
  /// store and selection untouched, so the next time the editor is
  /// re-attached (e.g. the user hits ⌘L again after a navigation)
  /// the stale glyphs paint on top of the fresh cell text and the
  /// caret reads as position 0. Routing through `currentEditor()`
  /// when one exists keeps both stores aligned.
  ///
  /// The end-of-text caret this parks is the safe default for
  /// callers writing into an actively edited field (the user keeps
  /// typing where the new text ends). Focus-shortcut paths that
  /// pre-fill and then focus the field get their final selection from
  /// `selectText(nil)` instead, matching mainstream browsers'
  /// "select all on ⌘L" behaviour.
  private func writeFieldText(_ text: String) {
    if let editor = field.currentEditor() {
      editor.string = text
      editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    } else {
      field.stringValue = text
    }
  }

  /// Project a `Suggestion` into the presentation-only model consumed by
  /// `SuggestionListView`. The primary line uses `displayTitle` (which
  /// already prefixes bookmarks with `★`); the URL becomes the secondary
  /// line. No accessory is set for URL-bar suggestions — that slot is
  /// reserved for the command-palette action keyboard shortcuts. The
  /// leading image is the host's cached favicon when available, or a
  /// generic `globe` SF Symbol as a placeholder while the fetch warms.
  /// `query` drives substring highlighting so the user sees which
  /// part of the title / URL the matcher anchored on.
  private static func cellModel(
    from suggestion: Suggestion, query: String
  ) -> SuggestionCellModel {
    let displayTitle = suggestion.displayTitle
    var primaryHighlights: [NSRange] = []
    var secondaryHighlights: [NSRange] = []
    if !query.isEmpty,
      let match = URLMatcher.match(
        query: query,
        title: suggestion.title,
        url: suggestion.url
      )
    {
      // `displayTitle` carries a `★ ` (2-character) prefix only on
      // bookmark rows; everything else renders the title verbatim.
      // Computing the offset from the rendered prefix policy keeps
      // the highlight aligned without depending on the matcher's
      // haystack length, which would mis-align if the matcher ever
      // produced a non-empty title-range against an empty title.
      let prefixOffset = suggestion.isBookmark ? 2 : 0
      let shifted = match.titleRanges.map { range in
        (range.lowerBound + prefixOffset)..<(range.upperBound + prefixOffset)
      }
      primaryHighlights = nsRanges(from: shifted, in: displayTitle)
      secondaryHighlights = nsRanges(from: match.urlRanges, in: suggestion.url)
    }
    // Suggestions whose URL is already open elsewhere render with a
    // trailing "Switch to Pane" hint so the user knows Enter (or a
    // click) lifts the existing pane into focus rather than queueing
    // a fresh navigation.
    let accessory = suggestion.accessory ?? (suggestion.openPaneID != nil ? "Switch to Pane" : nil)
    return SuggestionCellModel(
      primary: displayTitle,
      secondary: suggestion.url,
      accessory: accessory,
      leadingImage: faviconImage(for: suggestion.url),
      primaryHighlights: primaryHighlights,
      secondaryHighlights: secondaryHighlights
    )
  }

  /// Resolve the host from `urlString` and return the matching favicon
  /// from the shared cache. Falls back to a `globe` SF Symbol when the
  /// host is missing, untracked, or the cache hasn't resolved it yet —
  /// the same placeholder the sidebar worklane uses, so cold rows in
  /// both surfaces look consistent. Search-engine rows get a dedicated
  /// magnifying-glass icon so the row reads as an action rather than
  /// a navigation to the search engine's homepage.
  private static func faviconImage(for urlString: String) -> NSImage? {
    if PaneAddress.isSearchQuery(urlString: urlString) {
      return NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
    }
    if urlString.hasPrefix("\(PaneAddress.internalScheme)://finder") {
      return NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
    }
    if urlString.hasPrefix("\(PaneAddress.internalScheme)://terminal") {
      return NSImage(systemSymbolName: "apple.terminal", accessibilityDescription: nil)
    }
    if let url = URL(string: urlString),
      let host = url.host(percentEncoded: false),
      !host.isEmpty,
      let image = FaviconCache.shared.image(for: host)
    {
      return image
    }
    return NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
  }

  // MARK: - NSTextFieldDelegate

  public func controlTextDidBeginEditing(_ notification: Notification) {
    onBeginEditing?()
    // Reset inline-completion / preview state for the new editing
    // session so a stale field length (from a previously completed URL)
    // doesn't misread the first keystroke and suppress completion.
    lastFieldLength = field.stringValue.count
    lastUserTypedText = field.stringValue
    hadInlineCompletion = false
    isPreviewingSelection = false
    justBeganEditing = true
  }

  /// A completion the caret moved past (→, End, a click) is the user's
  /// text from then on, so a Backspace after it deletes rather than
  /// counting as a key typed over the completion.
  @objc private func fieldSelectionDidChange(_ notification: Notification) {
    guard hadInlineCompletion, !isApplyingInlineCompletion,
      let editor = field.currentEditor() as? NSTextView,
      notification.object as AnyObject? === editor,
      editor.selectedRange.length == 0, editor.string.count == lastFieldLength
    else { return }
    hadInlineCompletion = false
    lastUserTypedText = editor.string
  }

  public func controlTextDidChange(_ notification: Notification) {
    // Ignore the change our own inline-completion edit posts, or it
    // would recurse and try to complete the completion.
    if isApplyingInlineCompletion { return }
    let text = field.stringValue
    // A real edit ends any selection preview.
    isPreviewingSelection = false
    // Remember what the user actually typed (pre-completion) so a
    // committed suggestion learns the typed prefix, and detect deletion
    // so a completion being backspaced away isn't re-applied. The first
    // change after focusing is the ⌘L all-select replacement, not a
    // deletion, so it must not suppress the completion. Nor is a key
    // typed over a selected completion: it shortens the field, but
    // leaves more than was typed before.
    let typedOverCompletion = hadInlineCompletion && text.count > lastUserTypedText.count
    lastUserTypedText = text
    let isDeletion = !justBeganEditing && text.count < lastFieldLength && !typedOverCompletion
    justBeganEditing = false
    // Backspacing away a just-applied completion reads as rejecting that
    // destination; the host floats a search row to the top in response.
    let rejectedCompletion = isDeletion && hadInlineCompletion
    hadInlineCompletion = false
    lastFieldLength = text.count
    guard !text.isEmpty else {
      showEmptyTextSuggestions()
      return
    }
    if isCommandSearch(text) {
      showCommands(for: text)
      return
    }
    // History and bookmarks answer in a few milliseconds, so the list
    // follows every keystroke. A finder path lists a directory on disk,
    // which waits for the typing to pause. Either way the rebuild runs
    // after this change notification returns, since an inline
    // completion edits the field.
    searchDebounceTimer?.invalidate()
    let generation = suggestionGeneration
    let rebuild = { [weak self] in
      // Dismissed meanwhile (Enter, Esc, blur): the list stays closed.
      guard let self, self.suggestionGeneration == generation else { return }
      self.rebuildSuggestions(
        for: text, rejectedCompletion: rejectedCompletion, allowInlineCompletion: !isDeletion)
    }
    guard text.lowercased().hasPrefix("\(PaneAddress.internalScheme)://finder") else {
      DispatchQueue.main.async(execute: rebuild)
      return
    }
    searchDebounceTimer = Timer.scheduledTimer(
      withTimeInterval: Self.searchDebounceInterval, repeats: false
    ) { _ in
      DispatchQueue.main.async(execute: rebuild)
    }
  }

  /// List `emptyTextSuggestions` with none selected, or close the list
  /// when there are none. Also cancels a rebuild queued for text that
  /// has since been erased.
  public func showEmptyTextSuggestions() {
    let rows = emptyTextSuggestions?() ?? []
    guard !rows.isEmpty else {
      dismissSuggestions()
      return
    }
    cancelPendingLookup()
    lastBuiltSuggestionsText = ""
    lastBuiltRejectedCompletion = false
    listedCommandIDs = []
    currentSuggestions = rows
    suggestionList.update(
      items: rows.map { Self.cellModel(from: $0, query: "") }, autoSelectFirst: false)
    onListUpdated?()
  }

  /// List the commands `text` names, the best one selected, or close
  /// the list when it names none. Commands come from memory, so the
  /// list follows each keystroke without waiting.
  public func showCommands(for text: String) {
    let query = text.dropFirst(Self.commandPrefix.count).trimmingCharacters(in: .whitespaces)
    let rows = commandRows?(query) ?? []
    guard !rows.isEmpty else {
      dismissSuggestions()
      return
    }
    cancelPendingLookup()
    lastBuiltSuggestionsText = text
    currentSuggestions = []
    listedCommandIDs = rows.map(\.id)
    suggestionList.update(items: rows.map(\.row))
    onListUpdated?()
  }

  private func runCommand(_ id: String) {
    dismissSuggestions()
    onRunCommand?(id)
  }

  /// Put the search engine's phrases for `text` into the list, which
  /// arrive after the keystroke's own lookup. Only while that lookup's
  /// list is still the one shown, untouched: a row the user moved to
  /// stays theirs. Every other row stays as it is, since the field's
  /// inline completion was made from the top one.
  public func refreshSuggestions(for text: String) {
    guard let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText(),
      !suggestionList.isHidden, !isPreviewingSelection,
      lastUserTypedText == text, lastBuiltSuggestionsText == text
    else { return }
    let fresh = onTextChanged?(text, lastBuiltRejectedCompletion) ?? []
    show(
      currentSuggestions.filter { $0.searchPhrase == nil }
        + fresh.filter { $0.searchPhrase != nil },
      for: text)
  }

  /// Rebuild and show the suggestion dropdown for `text`. Shared by the
  /// text-change path and by path-completion drilling (which
  /// passes `allowInlineCompletion: false` since it already filled the
  /// field with the drilled path).
  private func rebuildSuggestions(
    for text: String, rejectedCompletion: Bool, allowInlineCompletion: Bool
  ) {
    let suggestions = onTextChanged?(text, rejectedCompletion) ?? []
    lastBuiltSuggestionsText = text
    lastBuiltRejectedCompletion = rejectedCompletion
    show(suggestions, for: text)
    if allowInlineCompletion {
      applyInlineCompletion(typed: text, suggestions: suggestions)
    }
  }

  private func show(_ suggestions: [Suggestion], for text: String) {
    listedCommandIDs = []
    currentSuggestions = suggestions
    // Directory completions don't auto-highlight a row: the typed path
    // must stay the Enter target so a fully typed folder (…/dotfiles/)
    // opens, not just its children. Tab / click / arrows still drill or
    // select explicitly.
    let isPathCompletion = suggestions.first?.isDirectoryCompletion == true
    suggestionList.update(
      items: suggestions.map { Self.cellModel(from: $0, query: text) },
      autoSelectFirst: !isPathCompletion)
    onListUpdated?()
  }

  /// Extend the field with the top suggestion's host suffix, selected so
  /// the next keystroke replaces it and Enter commits the top row.
  /// Skipped on deletion, during IME composition, when the user kept
  /// typing before the list was rebuilt, or when no anchored host completion
  /// applies.
  private func applyInlineCompletion(typed: String, suggestions: [Suggestion]) {
    guard field.stringValue == typed,
      let editor = field.currentEditor() as? NSTextView,
      !editor.hasMarkedText(),
      editor.selectedRange == NSRange(location: (typed as NSString).length, length: 0),
      let top = suggestions.first,
      let suffix = URLBarInlineCompletion.hostSuffix(forQuery: typed, candidateURL: top.url)
    else { return }
    isApplyingInlineCompletion = true
    defer { isApplyingInlineCompletion = false }
    field.stringValue = typed + suffix
    editor.selectedRange = NSRange(
      location: (typed as NSString).length, length: (suffix as NSString).length)
    // Record the *completed* length, not the typed length, so when the
    // user backspaces the selected completion away the next change reads
    // as a deletion. Otherwise deleting the completion lands the field
    // back at the typed length we'd recorded, looks like no deletion,
    // and the completion immediately reappears.
    lastFieldLength = (typed + suffix).count
    hadInlineCompletion = true
  }

  /// Reflect the highlighted suggestion in the URL field (Brave/Safari
  /// selection preview). A destination row fills its full URL; the
  /// synthetic search row keeps the typed query; the top row restores
  /// the typed text plus its inline completion. `lastUserTypedText` holds
  /// the original input, so Esc — and continued editing on the search or
  /// top row — recovers it; editing a destination-row preview continues
  /// from the filled URL, matching Brave/Safari.
  private func previewSelectedSuggestion() {
    guard let index = suggestionList.selectedIndex,
      currentSuggestions.indices.contains(index)
    else { return }
    let suggestion = currentSuggestions[index]
    isPreviewingSelection = true
    isApplyingInlineCompletion = true
    defer { isApplyingInlineCompletion = false }
    if suggestion.isSearch {
      // Search row: a search-engine URL in the field would be confusing;
      // show what it searches for — the typed query, or the engine's
      // phrase.
      let text = suggestion.searchPhrase ?? lastUserTypedText
      writeFieldText(text)
      lastFieldLength = text.count
      hadInlineCompletion = false
    } else if index == 0 {
      // Back at the top row: restore typed text + its inline completion
      // when an editor is attached and the host completes (origin root);
      // otherwise just the typed text — never the bare origin URL.
      if let editor = field.currentEditor() as? NSTextView,
        let suffix = URLBarInlineCompletion.hostSuffix(
          forQuery: lastUserTypedText, candidateURL: suggestion.url)
      {
        writeFieldText(lastUserTypedText + suffix)
        editor.selectedRange = NSRange(
          location: (lastUserTypedText as NSString).length,
          length: (suffix as NSString).length)
        lastFieldLength = (lastUserTypedText + suffix).count
        hadInlineCompletion = true
      } else {
        writeFieldText(lastUserTypedText)
        lastFieldLength = lastUserTypedText.count
        hadInlineCompletion = false
      }
    } else {
      // Destination row: show the full URL it would navigate to.
      writeFieldText(suggestion.url)
      lastFieldLength = suggestion.url.count
      hadInlineCompletion = false
    }
  }

  /// Restore the user's typed text after a selection preview (Esc), so
  /// the field reads what they entered rather than a previewed URL.
  private func restoreTypedText() {
    isApplyingInlineCompletion = true
    defer { isApplyingInlineCompletion = false }
    writeFieldText(lastUserTypedText)
    lastFieldLength = lastUserTypedText.count
    hadInlineCompletion = false
    isPreviewingSelection = false
  }

  public func control(_ control: NSControl, textView _: NSTextView, doCommandBy selector: Selector)
    -> Bool
  {
    if selector == #selector(NSResponder.insertNewline(_:)) {
      if isCommandSearch(field.stringValue) {
        // Enter runs the highlighted command; with none listed, nothing.
        if !suggestionList.isHidden, let index = suggestionList.selectedIndex,
          listedCommandIDs.indices.contains(index)
        {
          runCommand(listedCommandIDs[index])
        }
        return true
      }
      if !suggestionList.isHidden,
        let index = suggestionList.selectedIndex,
        currentSuggestions.indices.contains(index)
      {
        let selected = currentSuggestions[index]
        if lastUserTypedText != lastBuiltSuggestionsText {
          // The list is lagging behind the live typing — the user
          // pressed Enter before the list caught up. The row was built
          // from a query one keystroke or word older than the field,
          // so its URL-vs-search classification doesn't apply to what
          // was actually typed. Hand the live text to the host and let
          // it re-classify: a fast-typed full URL routes to itself
          // rather than to the row's one-keystroke-older URL, and a
          // query whose trailing character flips an invalid TLD into a
          // valid one (search row built mid-typing, live text is a real
          // URL) correctly navigates instead of searching. Ambiguous
          // live text like "foo/bar" gets URL-classified by the host's
          // looser heuristic (matches Chrome/Brave); once the list has
          // caught up, the search path (next branch) applies. With a row
          // preview active (↓ before the list caught up), the
          // field already holds the previewed URL, so the host
          // navigates to what the user could see — same outcome.
          onNavigate?(field.stringValue)
        } else if selected.isSearch, selected.searchPhrase == nil,
          let liveSearch = PaneAddress.searchURL(query: field.stringValue)
        {
          // No-lag search row: build the search URL directly so the
          // suggestion builder's stricter URL-vs-search classification
          // wins over the host's looser one — without this, a no-space
          // query containing "." or "/" (e.g. "foo/bar") that the
          // builder flagged as search would be navigated to instead.
          onNavigate?(liveSearch.url.absoluteString)
        } else {
          // No-lag URL / history / pane / engine-phrase row: trust the
          // row. Also feeds
          // the learning store the typed → URL mapping via
          // `onSuggestionAccepted` and dispatches pane rows as
          // switch-to-pane.
          acceptSuggestion(selected)
        }
      } else {
        // No selection (list still hidden inside the debounce window):
        // hand the host the live text and let it decide URL vs search.
        onNavigate?(field.stringValue)
      }
      dismissSuggestions()
      return true
    }
    if selector == #selector(NSResponder.cancelOperation(_:)) {
      // First Esc backs out of a selection preview to the typed text and
      // keeps the list open; a second Esc (no preview) dismisses.
      if isPreviewingSelection {
        restoreTypedText()
        return true
      }
      dismissSuggestions()
      onCancel?()
      return true
    }
    if selector == #selector(NSResponder.moveUp(_:)) {
      // Let the field editor move the caret when there's no list to walk.
      guard !suggestionList.isHidden else { return false }
      suggestionList.selectPrevious()
      previewSelectedSuggestion()
      return true
    }
    if selector == #selector(NSResponder.moveDown(_:)) {
      guard !suggestionList.isHidden else { return false }
      suggestionList.selectNext()
      previewSelectedSuggestion()
      return true
    }
    if selector == #selector(NSResponder.insertTab(_:)) {
      // Tab drills into the highlighted directory completion (fills the
      // path + a slash and re-completes) without navigating; falls back
      // to the default focus traversal when the rows aren't path
      // completions.
      if let completion = highlightedOrTopPathCompletion() {
        drillIntoPathCompletion(completion)
        return true
      }
      return false
    }
    return false
  }

  public func controlTextDidEndEditing(_ notification: Notification) {
    // Delay dismiss so that a click on the suggestion list can fire
    // handleClick before the list disappears. Without this delay,
    // clicking a suggestion triggers controlTextDidEndEditing (URL
    // field loses focus) → dismiss → list gone → click lost.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      // Focusing the field calls `selectText(nil)` right after
      // `makeFirstResponder`, which internally tears down and rebuilds
      // the shared field editor — that round-trip fires a transient
      // didEnd → didBegin pair while the user is still mid-focus. By
      // the time this async lands, the field editor has reattached and
      // `currentEditor()` is non-nil again. Bailing here keeps a real
      // blur from being indistinguishable from this re-attach blip.
      if self.field.currentEditor() != nil { return }
      // If the new first responder is inside the suggestion list,
      // the user clicked a row — don't dismiss yet; handleClick
      // will dismiss after accepting the selection.
      if let responder = self.field.window?.firstResponder as? NSView,
        responder.isDescendant(of: self.suggestionList)
      {
        return
      }
      self.dismissSuggestions()
      self.onEditingEnded?()
    }
  }
}
