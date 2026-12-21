import AppKit

extension PaneContainerViewController {
  // MARK: - URL Bar

  /// Directory completions for an `e05://finder/...` URL-bar query.
  ///
  /// Returns `nil` when the query is not a finder-path entry, so the
  /// normal history / bookmark suggestions run. Otherwise lists the
  /// parent directory and returns the directories whose name matches the
  /// trailing path component (possibly empty when the parent doesn't
  /// exist or nothing matches — the finder pane handles a dead path on
  /// commit). Directories only: finder navigates folders, whereas a file
  /// would open externally and isn't a useful completion target.
  private func finderPathSuggestions(for query: String) -> [Suggestion]? {
    let scheme = "\(PaneAddress.internalScheme)://finder"
    let trimmed = query.trimmingCharacters(in: .whitespaces)
    guard trimmed.lowercased().hasPrefix(scheme.lowercased()) else { return nil }

    // Filesystem path after `e05://finder`; the bare scheme means root.
    // Require a path boundary so `e05://finderXYZ` falls through to the
    // normal suggestions instead of being treated as a finder query.
    var path = String(trimmed.dropFirst(scheme.count))
    guard path.isEmpty || path.hasPrefix("/") else { return nil }
    if path.isEmpty { path = "/" }

    let nsPath = path as NSString
    let parentDir: String
    let namePrefix: String
    if path.hasSuffix("/") {
      parentDir = path.count == 1 ? "/" : String(path.dropLast())
      namePrefix = ""
    } else {
      parentDir = nsPath.deletingLastPathComponent
      namePrefix = nsPath.lastPathComponent
    }

    let fm = FileManager.default
    let parentURL = URL(fileURLWithPath: parentDir.isEmpty ? "/" : parentDir, isDirectory: true)
    // Hidden entries surface only when the user has started typing a dot.
    let includeHidden = namePrefix.hasPrefix(".")
    let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
    guard
      let urls = try? fm.contentsOfDirectory(
        at: parentURL, includingPropertiesForKeys: [.isDirectoryKey], options: options)
    else { return [] }

    let lowerPrefix = namePrefix.lowercased()
    return
      urls
      .filter { url in
        let name = url.lastPathComponent
        guard lowerPrefix.isEmpty || name.lowercased().hasPrefix(lowerPrefix) else { return false }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
      }
      .sorted {
        $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent)
          == .orderedAscending
      }
      .prefix(Self.maxSuggestionRows)
      .map { url in
        // Use the decoded display form (e05://finder/<readable path>) as
        // the suggestion URL so drilling fills readable text; navigation
        // re-encodes through `PaneAddress.fromUserInput`.
        Suggestion(
          url: PaneAddress.finder(path: url.path(percentEncoded: false)).displayString,
          title: url.lastPathComponent, isBookmark: false, isDirectoryCompletion: true)
      }
  }

  /// Search history and bookmarks for URL bar suggestions.
  ///
  /// Collects all bookmarks plus every page in the history
  /// (`HistorySuggestionPool`), and runs the combined pool through
  /// `Suggestion.rank`, which matches with `URLMatcher` (word starts)
  /// and adds bookmark and frecency bonuses.
  ///
  /// Runs on the main thread on every keystroke. The history side is
  /// prepared ahead, so a keystroke over a year of history (about
  /// 10,000 pages) costs a few milliseconds; the first one after the
  /// history changes rebuilds the pool, which costs tens.
  func searchSuggestions(
    query: String, preferSearchTop: Bool = false, searchPhrases: [String]? = nil
  ) -> [Suggestion] {
    // An `e05://finder/...` query completes against the filesystem
    // instead of the history / bookmark pool.
    if let paths = finderPathSuggestions(for: query) {
      return paths
    }
    // Folder rows in the bookmarks store have a `nil` url; suggestion
    // ranking only deals with destinations, so drop them up front.
    let bookmarkEntries = bookmarks.all().filter { !$0.isFolder }
    let history = historySuggestionPool.contents()

    // Bookmarks first, deduped by canonical key; track the keys so a
    // page that's already starred is dropped from the history pass and
    // appears once, as a bookmark — carrying its visits, so a bookmark
    // in daily use outranks one never opened.
    var seenKeys: Set<String> = []
    var candidates: [(Suggestion, URLMatcher.Haystack)] = []
    var frecencyByURL = history.frecencyByURL
    for entry in bookmarkEntries {
      guard let url = entry.url, !Self.isErrorTitle(entry.title) else { continue }
      let key = URLCanonicalizer.canonicalKey(url) ?? url
      guard seenKeys.insert(key).inserted else { continue }
      frecencyByURL[url] = history.frecencyByKey[key]
      candidates.append(
        (
          Suggestion(url: url, title: entry.title, isBookmark: true),
          URLMatcher.Haystack(title: entry.title, url: url)
        ))
    }
    for entry in history.entries where !seenKeys.contains(entry.key) {
      candidates.append((entry.suggestion, entry.haystack))
    }

    let inputBoosts = InputHistoryStore.shared.boosts(forQueryPrefix: query)
    var results = Suggestion.rank(
      query: query,
      prepared: candidates,
      frecencyByURL: frecencyByURL,
      inputBoosts: inputBoosts
    )

    // Collapse search-engine results that point at the same query
    // through different peripheral parameters (`&ia=web`, ad
    // tracking tokens, …) to a single row. Without this, history
    // entries for `duckduckgo.com/?q=foo` and
    // `duckduckgo.com/?q=foo&ia=web` both surface and crowd out
    // genuinely distinct candidates.
    let activeSearchHosts = Self.currentSearchEngineHosts()
    var seenSearchKeys: Set<String> = []
    results = results.filter { suggestion in
      guard
        let key = Self.searchEngineQueryKey(
          for: suggestion.url, hosts: activeSearchHosts)
      else {
        return true
      }
      return seenSearchKeys.insert(key).inserted
    }

    // Brave-style: when the input itself is a direct-navigable URL
    // (explicit scheme https/http/e05/about, or a bare host/IP
    // that passes PaneAddress.looksLikeHostname), surface an
    // "Open URL" row at the very top. Auto-selecting index 0 then
    // makes Enter open the typed URL instead of deferring to the
    // DuckDuckGo search fallback below. Any existing row with the
    // same URL is removed first so the entry doesn't appear twice
    // when the typed URL is also present in history/bookmarks.
    let direct = directOpenSuggestion(query: query)
    // Origin autofill (Brave/Firefox): when the typed text is a prefix
    // of a host-root candidate's host, float that origin to the top so
    // the inline completion (which fills the top candidate's host) and
    // the auto-selected default match point at the same page. Without it
    // a deeper page ranked #1 by frecency stays selected while the field
    // shows only its origin, and Enter would open the deep page instead
    // of the completed host. Skipped when the input is itself a direct
    // URL — the Open URL row leads there.
    if direct == nil,
      let originIdx = results.firstIndex(where: { sugg in
        !sugg.isSearch && sugg.openPaneID == nil
          && URLBarInlineCompletion.hostSuffix(forQuery: query, candidateURL: sugg.url) != nil
      }), originIdx != 0
    {
      results.insert(results.remove(at: originIdx), at: 0)
    }
    if let direct {
      // Dedup on the canonical key, matching the candidate pool's own
      // folding — otherwise a history entry that differs only by
      // trailing slash / scheme from the typed URL surfaces twice (the
      // "Open URL" row plus its history twin).
      let directKey = URLCanonicalizer.canonicalKey(direct.url) ?? direct.url
      results.removeAll { (URLCanonicalizer.canonicalKey($0.url) ?? $0.url) == directKey }
      results.insert(direct, at: 0)
    }

    // A search-engine entry so the user can always search, even when
    // history and bookmarks match.
    var searchIndex: Int?
    if let searchAddr = PaneAddress.searchURL(query: query) {
      // Engine-agnostic label so the row stays correct regardless of
      // which search template the preferences point at. Spelling out
      // the engine name would either hard-code DuckDuckGo or require
      // a per-preset display table at every URL bar interaction.
      let searchEntry = Suggestion(
        url: searchAddr.url.absoluteString,
        title: "\(query) \u{2014} Search",
        isBookmark: false,
        isSearch: true
      )
      let index = Self.searchRowIndex(
        in: results, query: query, opensTypedAddress: direct != nil,
        learnedURLs: Set(inputBoosts.keys), completionDeclined: preferSearchTop)
      results.insert(searchEntry, at: index)
      searchIndex = index
    }

    // "terminal" and "finder" are words a search engine would happily
    // take, but typed into a pane's URL bar they name destinations this
    // app has. High in the list, never at the top: the first row is
    // auto-selected, and a prefix is not enough to make Return switch
    // what kind of pane the user is looking at. Right under the search
    // for what was typed, or under the Open URL row or the best real
    // match when there is no search.
    let internalStart = searchIndex.map { $0 + 1 } ?? (direct == nil ? 1 : 2)
    for row in internalPaneSuggestions(query: query).reversed() {
      results.removeAll { $0.url == row.url }
      results.insert(row, at: min(internalStart, results.count))
    }

    // For any suggestion whose URL is also open in another pane,
    // append a sibling "Switch to Pane" row right after the
    // navigate row. The user can pick whichever they want with
    // arrow keys / mouse — the navigate row stays unchanged so a
    // duplicate-on-purpose tab open is still one Enter press away.
    // The currently focused pane is excluded so typing the active
    // page's URL doesn't add a confusing "switch to self" entry.
    let openByURL = openPanesByURL(excluding: focusedPane?.id)
    if !openByURL.isEmpty {
      var augmented: [Suggestion] = []
      augmented.reserveCapacity(results.count)
      for suggestion in results {
        augmented.append(suggestion)
        let key = URLCanonicalizer.canonicalKey(suggestion.url) ?? suggestion.url
        if let paneID = openByURL[key] {
          augmented.append(
            Suggestion(
              url: suggestion.url,
              title: suggestion.title,
              isBookmark: suggestion.isBookmark,
              openPaneID: paneID
            )
          )
        }
      }
      results = augmented
    }

    return Self.addingPhraseRows(searchPhrases, to: results, query: query)
  }

  /// Where the search for what was typed goes among `rows`, ranked best
  /// first. Above every page unless the page is plainly what was meant,
  /// as in Chromium's omnibox:
  ///
  /// - An address names its page, so the search follows every page.
  /// - Otherwise it follows only the pages leading the list that are
  ///   plainly meant: the site the field is completing to, and pages
  ///   picked before for this input. A page that merely matches the
  ///   words stays under it, since Return takes the top row.
  /// - Once the user has turned the field's completion down, first.
  static func searchRowIndex(
    in rows: [Suggestion], query: String, opensTypedAddress: Bool,
    learnedURLs: Set<String>, completionDeclined: Bool
  ) -> Int {
    if completionDeclined { return 0 }
    if opensTypedAddress || PaneAddress.fromUserInput(query) != nil { return rows.count }
    return rows.enumerated().prefix { index, row in
      learnedURLs.contains(row.url)
        || (index == 0
          && URLBarInlineCompletion.hostSuffix(forQuery: query, candidateURL: row.url) != nil)
    }.count
  }

  /// `rows` cut to the list's height, with the search engine's phrases
  /// at the bottom. When the engine is asked (`phrases` not nil, even
  /// while it has not answered), their room is kept from the start, so
  /// phrases arriving only ever fill it: no row already shown is pushed
  /// out or moved.
  static func addingPhraseRows(
    _ phrases: [String]?, to rows: [Suggestion], query: String
  ) -> [Suggestion] {
    let room = maxSuggestionRows - (phrases == nil ? 0 : SearchSuggestionService.maxPhrases)
    var kept = Array(rows.prefix(room))
    // The search for what was typed can sit past the cut, after the
    // pages for an address or pushed down by rows for panes already
    // open; it takes the last place instead.
    if let search = rows.first(where: { $0.isSearch && $0.searchPhrase == nil }),
      !kept.contains(search), !kept.isEmpty
    {
      kept[kept.count - 1] = search
    }
    return kept + searchPhraseRows(phrases ?? [], query: query)
  }

  /// One page's history rolled up across canonical-key-equivalent URLs
  /// (trailing-slash / utm / www variants). Visit counts sum so a page
  /// reached through many variants ranks as one popular entry;
  /// representative `url` / `title` come from the most recent visit.
  struct FoldedHistoryEntry: Equatable {
    /// `URLCanonicalizer.canonicalKey` shared by every URL folded in.
    let key: String
    let url: String
    let title: String
    let visits: Int
    let typedVisits: Int
    let lastVisit: Date
  }

  /// Fold URL-exact aggregated history into canonical-key groups,
  /// preserving the input's recency order — one entry per key, at the
  /// position of its first member (the most recent, since the input is
  /// last-visit descending).
  nonisolated static func foldHistoryByCanonicalKey(
    _ entries: [BrowsingHistory.AggregatedEntry]
  ) -> [FoldedHistoryEntry] {
    var byKey: [String: FoldedHistoryEntry] = [:]
    var order: [String] = []
    for entry in entries {
      let key = URLCanonicalizer.canonicalKey(entry.url) ?? entry.url
      if let existing = byKey[key] {
        let entryIsNewer = entry.lastVisit > existing.lastVisit
        byKey[key] = FoldedHistoryEntry(
          key: key,
          url: entryIsNewer ? entry.url : existing.url,
          title: entryIsNewer ? entry.title : existing.title,
          visits: existing.visits + entry.visits,
          typedVisits: existing.typedVisits + entry.typedVisits,
          lastVisit: max(existing.lastVisit, entry.lastVisit)
        )
      } else {
        byKey[key] = FoldedHistoryEntry(
          key: key, url: entry.url, title: entry.title, visits: entry.visits,
          typedVisits: entry.typedVisits, lastVisit: entry.lastVisit)
        order.append(key)
      }
    }
    return order.compactMap { byKey[$0] }
  }

  /// Map every pane's canonical URL key to its pane id. Cross-workspace
  /// because the URL bar suggestion list spans every browser pane in
  /// the window, not just the current workspace's. The key folds
  /// trailing-slash / fragment / tracking-param differences
  /// (`URLCanonicalizer`) so a suggestion still matches an open pane
  /// whose URL differs only in those incidentals; panes whose URL
  /// doesn't canonicalize (e05://, extension pages) fall back to their
  /// raw absolute string. The optional `excluding` filter drops a
  /// single pane (typically the focused one) so the URL bar doesn't
  /// offer to "switch" to itself when the user types their own address.
  private func openPanesByURL(excluding excludedID: ULID?) -> [String: ULID] {
    var byKey: [String: ULID] = [:]
    for workspace in workspaces {
      for column in workspace.columns {
        for pane in column.panes {
          if pane.id == excludedID { continue }
          let url = pane.address.url.absoluteString
          guard !url.isEmpty else { continue }
          let key = URLCanonicalizer.canonicalKey(url) ?? url
          // First write wins. Multiple panes on the same page is
          // rare but possible; arbitrary tie-breaking is fine here
          // since the user gets focused at one of them either way.
          if byKey[key] == nil {
            byKey[key] = pane.id
          }
        }
      }
    }
    return byKey
  }

  /// Focus the pane with `id`, switching workspaces if the pane
  /// lives outside the current one. No-op when the id doesn't
  /// resolve (the pane was closed between suggestion build and
  /// click). Cross-workspace focus is deferred until the slide
  /// animation completes so the focus indicator lands on a column
  /// whose layout has already settled into place.
  public func switchToPane(id: ULID) {
    for (wsIndex, workspace) in workspaces.enumerated() {
      for (colIndex, column) in workspace.columns.enumerated() {
        guard let paneIndex = column.panes.firstIndex(where: { $0.id == id }) else {
          continue
        }
        if wsIndex == focusedWorkspaceIndex {
          setFocus(columnIndex: colIndex, paneIndex: paneIndex)
        } else {
          // Dropped if a later switch takes the slide over.
          switchWorkspace(to: wsIndex) { [weak self] in
            self?.setFocus(columnIndex: colIndex, paneIndex: paneIndex)
          }
        }
        return
      }
    }
  }

  /// Rows for the phrases the search engine suggested. A phrase that is
  /// the query again is left out, and so is a phrase there is no search
  /// URL for. At most ``SearchSuggestionService/maxPhrases``.
  static func searchPhraseRows(_ phrases: [String], query: String) -> [Suggestion] {
    let typed = query.trimmingCharacters(in: .whitespaces).lowercased()
    var seen: Set<String> = [typed]
    let rows = phrases.compactMap { phrase -> Suggestion? in
      guard seen.insert(phrase.lowercased()).inserted,
        let address = PaneAddress.searchURL(query: phrase)
      else { return nil }
      return Suggestion(
        url: address.url.absoluteString, title: phrase, isBookmark: false, isSearch: true,
        searchPhrase: phrase)
    }
    return Array(rows.prefix(SearchSuggestionService.maxPhrases))
  }

  /// The search engine's phrases for `query`, typed `privately` or not,
  /// or nil when the engine is not asked: the ones already fetched,
  /// else those of an earlier query that still fit, while a request,
  /// if needed, goes out once typing pauses and refreshes the list on
  /// arrival.
  ///
  /// What is typed reaches the engine only when it reads as a search —
  /// never an address or a path — with the setting on, and never from
  /// a private workspace.
  func searchPhrases(for query: String, privately: Bool) -> [String]? {
    let preferences = PreferencesStore.shared.preferences
    guard
      Self.mayAskSearchEngine(
        query, enabled: preferences.suggestsSearches, inPrivateWorkspace: privately),
      SearchSuggestionService.endpoint(
        forSearchTemplate: preferences.searchTemplate, query: query) != nil
    else {
      searchSuggestionService.cancel()
      return nil
    }
    if let cached = searchSuggestionService.cached(
      query: query, searchTemplate: preferences.searchTemplate)
    {
      searchSuggestionService.cancel()
      return cached
    }
    searchSuggestionService.request(query: query, searchTemplate: preferences.searchTemplate) {
      [weak self] in
      self?.floatingURLBar.entry.refreshSuggestions(for: query)
    }
    return searchSuggestionService.latest(startingWith: query)
  }

  /// Whether the engine may see `query`: suggestions are on, the bar
  /// is not in a private workspace, and the query reads as a search —
  /// not empty, not long enough to be pasted text, and not an address
  /// or a path (anything the URL bar would open rather than search for).
  static func mayAskSearchEngine(
    _ query: String, enabled: Bool, inPrivateWorkspace: Bool
  ) -> Bool {
    let trimmed = query.trimmingCharacters(in: .whitespaces)
    return enabled && !inPrivateWorkspace && !trimmed.isEmpty && trimmed.count <= 100
      && PaneAddress.fromUserInput(trimmed) == nil && !trimmed.contains(":")
  }

  /// Upper bound on the number of rows shown in the URL bar dropdown.
  /// Kept in sync with `SuggestionListView.maxVisibleRows` so the list
  /// never scrolls.
  static let maxSuggestionRows = 8

  /// Built-in search engines whose `?q=` parameter is the canonical
  /// identity of the page. Two visits to such a host with different
  /// peripheral query params (`&ia=web`, `&prevq=…`) are visits to
  /// the same search and should collapse to a single suggestion;
  /// non-search hosts return nil so their suggestions are never
  /// collapsed. Augmented at call time with the user's current
  /// custom template host via ``currentSearchEngineHosts()``.
  ///
  /// `nonisolated` so the `Set<String>` literal can be reached as a
  /// default-argument value from the nonisolated `searchEngineQueryKey`;
  /// the class's MainActor isolation would otherwise capture it.
  /// Stored as base domains; `searchEngineQueryKey` matches them by
  /// suffix so subdomains and locale hosts (`html.duckduckgo.com`,
  /// `www.google.com`) collapse onto the same engine without being
  /// enumerated here.
  nonisolated static let searchEngineHosts: Set<String> = [
    "duckduckgo.com",
    "google.com",
    "bing.com",
    "search.brave.com",
  ]

  /// Built-in set unioned with the host of the user's configured
  /// search template, so a Custom engine still benefits from
  /// suggestion-row collapsing. Live read each call to follow
  /// preferences changes without restart.
  @MainActor
  static func currentSearchEngineHosts() -> Set<String> {
    var hosts = searchEngineHosts
    let template = PreferencesStore.shared.preferences.searchTemplate
    if let url = URL(string: template),
      let host = url.host(percentEncoded: false)?.lowercased(),
      !host.isEmpty
    {
      hosts.insert(host)
    }
    return hosts
  }

  /// Canonical "this is the same search" key for `urlString`, or
  /// nil when the URL doesn't belong to a recognised search engine.
  /// Matched on host (lowercased) plus the `q` parameter only,
  /// which is the user-visible query string for every engine in
  /// the allowlist.
  ///
  /// `nonisolated` because the body is pure URL parsing — no main-
  /// actor state is touched. Without it, the `.first(where:)` closure
  /// inherits the implicit `@MainActor` isolation that NSViewController
  /// propagates to its subclass, and the Swift 6 runtime traps when a
  /// non-MainActor caller (the suggestion-filter unit tests) invokes
  /// the closure off the main queue.
  ///
  /// The `hosts:` parameter lets MainActor callers pass
  /// ``currentSearchEngineHosts()`` so a Custom template host gets
  /// collapsed too. Defaulting to the static set keeps the existing
  /// nonisolated test callers working unchanged.
  nonisolated static func searchEngineQueryKey(
    for urlString: String,
    hosts: Set<String> = searchEngineHosts
  ) -> String? {
    guard let url = URL(string: urlString),
      let host = url.host(percentEncoded: false)?.lowercased(),
      // Suffix match so subdomains / locale hosts collapse onto the
      // same base engine as the bare host; key off `base` (not the
      // raw host) so `www.google.com` and `google.com` share one key.
      let base = hosts.first(where: { host == $0 || host.hasSuffix("." + $0) })
    else {
      return nil
    }
    let q =
      URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?
      .first(where: { $0.name == "q" })?
      .value ?? ""
    return "\(base)|\(q)"
  }

  /// Whether `title` looks like an HTTP error page that the user
  /// should never see in URL-bar suggestions ("Error 400 (Bad
  /// Request)!", "404 Not Found", …). Both shapes require the
  /// status code to be in the 4xx / 5xx range — bare 3-digit
  /// prefixes outside that range (`100% guide`, `1234 ways`,
  /// `300 Multiple Choices`) belong to legitimate page titles and
  /// stay in the suggestion pool. The bare-prefix form also
  /// requires a trailing whitespace so a host-like literal
  /// (`404Found.com`) isn't filtered.
  static func isErrorTitle(_ title: String) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespaces).lowercased()
    guard !trimmed.isEmpty else { return false }
    if trimmed.hasPrefix("error ") {
      let codePart = trimmed.dropFirst("error ".count).prefix(3)
      return Self.isHTTPErrorCodePrefix(codePart)
    }
    let leading = trimmed.prefix(3)
    guard Self.isHTTPErrorCodePrefix(leading) else { return false }
    let afterDigits = trimmed.dropFirst(3)
    return afterDigits.first?.isWhitespace == true
  }

  /// `s` is a 3-character HTTP status code in the error range
  /// (400–599). The first digit alone is enough to gate on, since
  /// the matcher only cares whether to filter the row.
  private static func isHTTPErrorCodePrefix(_ s: Substring) -> Bool {
    guard s.count == 3, s.allSatisfy(\.isNumber) else { return false }
    let first = s.first!
    return first == "4" || first == "5"
  }

  /// Build the optional "Open URL" suggestion shown at the top of the
  /// dropdown when the user typed a direct-navigable URL.
  ///
  /// Direct-navigable covers both explicit-scheme inputs
  /// (`https://…`, `http://…`, `e05://…`, `about:…`) that resolve to
  /// a known `PaneAddress.Kind`, and bare hostnames / IPv4 addresses
  /// that pass `PaneAddress.looksLikeHostname` (2+ alphabetic TLD or
  /// all-digit last label). See `PaneAddress.asDirectNavigation` for
  /// the full heuristic and its Chromium `README.md` quirk.
  ///
  /// Title is the plain role label "Open URL" so the cell matches
  /// the rest of the list (primary = what the row represents,
  /// secondary = URL) instead of embedding the URL twice.
  func directOpenSuggestion(query: String) -> Suggestion? {
    guard let addr = PaneAddress.asDirectNavigation(query) else { return nil }
    return Suggestion(
      url: addr.url.absoluteString,
      title: "Open URL",
      isBookmark: false
    )
  }

  /// Rows for the panes that have no browsing history to be found
  /// through. A terminal or a finder is as much a destination as a
  /// page, but the only way to reach one from the URL bar was to know
  /// the internal scheme and type `e05://terminal` in full. These are
  /// ordinary suggestions carrying that address, so selecting one
  /// travels the same `onNavigate` → `PaneAddress.fromUserInput` path a
  /// typed URL does.
  ///
  /// These rows never take the top slot, and the inline completion
  /// refuses their scheme (``URLBarInlineCompletion/hostSuffix``). Both
  /// matter because the match is a prefix: without them, typing "te"
  /// would fill the field to "terminal" — an `e05://` address parses
  /// with the pane's name as its host — and Return would replace the
  /// page with a terminal instead of searching or completing a site.
  func internalPaneSuggestions(query: String) -> [Suggestion] {
    Self.internalPaneMatches(query: query).map { destination in
      // The finder row resolves through `newFinderPaneAddress()` so it
      // lands in the folder the New Finder Pane action would open,
      // rather than at the bare `e05://finder` root.
      let address: PaneAddress =
        switch destination {
        case .terminal: .terminal
        case .finder: newFinderPaneAddress()
        }
      return Suggestion(
        url: address.url.absoluteString,
        title: destination.title,
        isBookmark: false
      )
    }
  }

  /// A pane kind reachable from the URL bar by name.
  enum InternalPaneDestination: String, CaseIterable {
    case terminal
    case finder

    /// Row label. Named for what selecting the row produces, not for
    /// the address behind it — the address is an implementation detail
    /// the user shouldn't have to know to find the pane.
    var title: String {
      switch self {
      case .terminal: "Terminal Pane"
      case .finder: "Finder Pane"
      }
    }
  }

  /// Destinations a URL-bar query names, in listing order. Split out of
  /// ``internalPaneSuggestions`` so the matching rule is testable
  /// without a live controller (the finder row needs one to resolve its
  /// folder).
  /// The scheme names the whole set — someone typing `e05` is asking
  /// what it has to offer — and anything after it narrows by name, the
  /// same way a bare word does. The punctuation variants are what a
  /// half-typed address leaves behind between keystrokes.
  ///
  /// A bare word needs two characters: one letter prefixes too much of
  /// the alphabet to mean anything, and the row would turn up on every
  /// first keystroke. A name typed after the scheme has no minimum,
  /// because the scheme already said what the user is looking for.
  static func internalPaneMatches(query: String) -> [InternalPaneDestination] {
    var needle = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !needle.isEmpty else { return [] }
    let scheme = PaneAddress.internalScheme
    var schemeTyped = false
    for prefix in ["\(scheme)://", "\(scheme):/", "\(scheme):", scheme]
    where needle.hasPrefix(prefix) {
      needle = String(needle.dropFirst(prefix.count))
      schemeTyped = true
      break
    }
    guard schemeTyped || needle.count >= 2 else { return [] }
    guard !needle.isEmpty else { return InternalPaneDestination.allCases }
    return InternalPaneDestination.allCases.filter { $0.rawValue.hasPrefix(needle) }
  }

  /// Where typed `input` leads.
  enum TypedDestination: Equatable {
    /// A pane address to open.
    case address(PaneAddress)
    /// Handed to another app; nothing is left to open here.
    case openedElsewhere
    /// Nothing; the user has been told why.
    case nothing
  }

  /// Resolve what was typed into the URL bar to a destination.
  func resolveTypedInput(_ input: String) -> TypedDestination {
    var newAddress: PaneAddress
    if let parsed = PaneAddress.fromUserInput(input) {
      // Accept any parsed URL, including `.unknown`-kind e05 hosts.
      // `PaneModel.init(.unknown)` lands the pane on a blank-browser
      // fallback with a warning log — the same feedback a typed
      // URL would get in a mainstream browser when the destination
      // can't be rendered. Silently rewriting such URLs to a search
      // query would hide the user's stated intent to navigate.
      newAddress = parsed
    } else if let search = PaneAddress.searchURL(query: input) {
      // `fromUserInput` returned nil, so the input doesn't parse
      // as a URL at all (bare word, disallowed scheme, …) — fall
      // through to search like any other free-form query.
      newAddress = search
    } else {
      // Neither a URL nor a usable search query (e.g. a malformed
      // search template) — tell the user instead of swallowing it.
      showToast("Couldn't open \"\(input)\"", style: .error)
      return .nothing
    }

    // A local path names one of four destinations and only the
    // filesystem knows which; resolve it before anything downstream
    // treats the address as a pane. Shares `PaneAddress.fileRoute` with
    // the `e05 open` CLI so typing a path and passing it on the command
    // line land in the same place.
    if newAddress.url.isFileURL {
      switch PaneAddress.fileRoute(newAddress.url) {
      case .pane(let addr):
        newAddress = addr
      case .externalOpen(let url):
        NSWorkspace.shared.open(url)
        return .openedElsewhere
      case .missing(let url):
        // Same wording as the finder pane's own dead-path toast below:
        // typing a path that isn't there is one mistake and deserves one
        // message, whichever pane the URL bar happens to be attached to.
        showToast("No such path: \(url.path(percentEncoded: false))", style: .error)
        return .nothing
      }
    }
    return .address(newAddress)
  }

  /// Open what was typed in a new column. False when nothing opened.
  func openTypedInputInNewColumn(_ input: String) -> Bool {
    switch resolveTypedInput(input) {
    case .nothing: return false
    case .openedElsewhere: return true
    case .address(let address):
      addColumn(address: address, dependencies: typedPaneDependencies(for: address))
      return true
    }
  }

  /// How a pane opened at a typed `address` starts: a terminal where
  /// New Terminal Pane would start it, a page as a typed visit.
  private func typedPaneDependencies(for address: PaneAddress) -> PaneDependencies {
    address.kind == .terminal ? newTerminalPaneDependencies : .init(initialTransition: .typed)
  }

  /// Open what was typed in `pane`: same-type navigates in place,
  /// cross-type switches content. False when nothing opened (the input
  /// names nothing, or a path that isn't there), so the bar can stay up
  /// for the user to fix it.
  func handleURLBarNavigate(pane: PaneModel, input: String) -> Bool {
    let newAddress: PaneAddress
    switch resolveTypedInput(input) {
    case .nothing: return false
    case .openedElsewhere: return true
    case .address(let address): newAddress = address
    }

    if pane.address.requiresContentSwitch(to: newAddress) {
      // Cross-type: build a fresh PaneModel for the new kind and
      // splice it into the column at the same index.
      replacePane(
        pane,
        with: makePane(address: newAddress, dependencies: typedPaneDependencies(for: newAddress)))
      return true
    }
    // Same type: navigate in place
    // Browser → browser: load new URL. Terminal → terminal: no-op
    // (address update only). Finder → finder: navigate the file
    // browser to the new path; the pane.address rebuild then comes
    // back through `FinderPaneView.onPathChange` so the URL bar
    // ends up displaying whatever path the finder actually resolved
    // to (handles symlinks and trailing-slash normalisation).
    var navigated = true
    if let bv = pane.browserView {
      pane.address = newAddress
      bv.navigate(to: newAddress.url.absoluteString, transition: .typed)
    } else if let fv = pane.finderView, newAddress.kind == .finder {
      let path = newAddress.currentPath
      if path.isEmpty {
        navigated = false
      } else if fv.navigate(
        // A typed path is where to go, as in Finder's Go to Folder,
        // not something to launch.
        to: URL(fileURLWithPath: path, isDirectory: true), intoPackage: true)
      {
        pane.address = newAddress
      } else {
        // Surface the dead path instead of silently ignoring it, and
        // keep the URL bar on the finder's actual location rather
        // than the path that doesn't exist.
        showToast("No such path: \(path)", style: .error)
        pane.urlBar.setDisplayURL(pane.address.displayString)
        navigated = false
      }
    } else {
      pane.address = newAddress
    }
    if navigated {
      view.window?.makeFirstResponder(pane.preferredFirstResponder)
    }
    return navigated
  }

  // MARK: - Back/forward history dropdown

  enum HistoryMenuDirection { case back, forward }

  /// Target carried by a history `NSMenuItem`: the pane to navigate and
  /// the offset (relative to its current entry) to jump to.
  private final class HistoryMenuTarget {
    weak var pane: PaneModel?
    let offset: Int
    init(pane: PaneModel?, offset: Int) {
      self.pane = pane
      self.offset = offset
    }
  }

  /// Build and pop up the back/forward history dropdown for `pane`'s
  /// browser, anchored under the long-pressed nav button. Browser-only.
  /// Works while suspended — items come from the captured history, so
  /// merely viewing them does not resume the pane.
  func showBrowserHistoryMenu(
    pane: PaneModel?, direction: HistoryMenuDirection, anchor: NSView
  ) {
    guard let pane, let bv = pane.browserView else { return }
    let items = direction == .back ? bv.backHistoryItems : bv.forwardHistoryItems
    guard !items.isEmpty else { return }

    // A private pane's back/forward hosts must not warm the persistent
    // favicon cache (it writes `<host>.bin` to disk), matching the
    // prefetch/ingest skip inside `BrowserPaneView`. Cached-icon reads
    // stay; only the miss-path prefetch is suppressed.
    let isPrivatePane = workspaceContaining(pane: pane)?.isPrivate ?? false

    let menu = NSMenu()
    for item in items {
      let menuItem = NSMenuItem(
        title: item.title, action: #selector(historyMenuItemSelected(_:)), keyEquivalent: "")
      menuItem.target = self
      menuItem.representedObject = HistoryMenuTarget(pane: pane, offset: item.offset)
      // Decorate with the host's cached favicon (Safari/Brave style),
      // falling back to a globe so the list never mixes favicon rows
      // with naked text rows. WKBackForwardListItem exposes no favicon,
      // so reuse the host-keyed FaviconCache; on a miss, warm it with a
      // prefetch (the menu runs modal, so this drop won't repaint, but
      // the next one picks up the cached icon) and show the globe
      // meanwhile. A browser back/forward list only holds web
      // navigations, so the host is essentially always present — hence
      // a single globe placeholder rather than the URL bar's
      // scheme-aware fallback.
      let host = item.url.host(percentEncoded: false)
      if let host, !host.isEmpty, let icon = FaviconCache.shared.image(for: host) {
        menuItem.image = Self.menuFaviconImage(icon)
      } else {
        if let host, !host.isEmpty, !isPrivatePane { FaviconCache.shared.prefetch(for: host) }
        menuItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
      }
      menu.addItem(menuItem)
    }
    // Drop the menu from the button's bottom edge. NSButton is a
    // non-flipped view, so its visual bottom is `minY`; nudge clear.
    let origin = NSPoint(
      x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + 2 : anchor.bounds.minY - 2)
    menu.popUp(positioning: nil, at: origin, in: anchor)
  }

  /// Downscale a cached favicon to a crisp 16pt menu glyph. Rasterises
  /// immediately rather than via an `NSImage(size:flipped:)` drawing
  /// handler: that handler re-runs every time the menu draws the image,
  /// possibly off the main thread, which would re-read the `@MainActor`
  /// FaviconCache image off its isolation. Drawing now into a standalone
  /// bitmap severs that reference, and the fixed 16pt size keeps a large
  /// source icon from inflating the menu row height.
  private static func menuFaviconImage(_ icon: NSImage) -> NSImage {
    let size = NSSize(width: 16, height: 16)
    let image = NSImage(size: size)
    image.lockFocus()
    icon.draw(
      in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1)
    image.unlockFocus()
    return image
  }

  @objc private func historyMenuItemSelected(_ sender: NSMenuItem) {
    guard let target = sender.representedObject as? HistoryMenuTarget,
      let pane = target.pane
    else { return }
    if let mods = Self.newTargetModifiers() {
      openHistoryEntryInNewSurface(pane: pane, offset: target.offset, modifiers: mods)
    } else {
      handleFocusChange(from: pane)
      pane.browserView?.goToHistory(offset: target.offset)
    }
  }

  /// Modifiers (⌘ / ⇧) currently held, or `nil` when neither — a plain
  /// click then navigates in place. ⌘ → new background column, ⇧ → new
  /// workspace, mirroring browser new-tab / new-window conventions.
  /// Reads the live modifier state (`NSEvent.modifierFlags`) so it works
  /// from both button actions and menu-item selections.
  static func newTargetModifiers() -> NSEvent.ModifierFlags? {
    let mods = NSEvent.modifierFlags.intersection([.command, .shift])
    return mods.isEmpty ? nil : mods
  }

  /// Duplicate `pane` (full back/forward history) into a new surface and
  /// reposition onto its history entry at `offset`: ⇧ → new workspace
  /// (foreground), otherwise (⌘) → new background column in the current
  /// workspace.
  func openHistoryEntryInNewSurface(
    pane: PaneModel, offset: Int, modifiers: NSEvent.ModifierFlags
  ) {
    guard let bv = pane.browserView, let url = bv.currentURLForDuplication else { return }
    openDuplicatedBrowser(
      url: url, interactionState: bv.interactionStateForDuplication,
      inNewWorkspace: modifiers.contains(.shift), focus: false, repositionOffset: offset)
  }

  /// Open the floating bar for the focused pane (⌘L).
  public func focusURLBar() {
    guard let pane = focusedPane else { return }
    openFloatingURLBar(for: pane)
  }

  /// Open the floating bar holding `pane`'s address, for Enter to
  /// take `pane` somewhere else.
  func openFloatingURLBar(for pane: PaneModel) {
    floatingURLBarPane = pane
    floatingURLBarOpensColumn = false
    showFloatingURLBar(text: pane.isBlankBrowser ? "" : pane.address.displayString)
  }

  /// Open an empty floating bar whose Enter opens a new column (⌘T).
  func openNewColumnBar() {
    floatingURLBarPane = nil
    floatingURLBarOpensColumn = true
    showFloatingURLBar(text: "")
  }

  /// Open the floating bar on a command search (⌘⇧P). Clearing the
  /// prefix turns it into the focused pane's address bar.
  public func openCommandBar() {
    floatingURLBarPane = focusedPane
    floatingURLBarOpensColumn = false
    showFloatingURLBar(text: URLEntryController.commandPrefix)
  }

  /// Open the ⌘T bar for the workspace `wsId`, switching to it first
  /// when it is in the background so the column opens in sight.
  func openNewColumnBar(inWorkspaceId wsId: ULID) {
    guard let wsIdx = workspaces.firstIndex(where: { $0.id == wsId }) else { return }
    if wsIdx == focusedWorkspaceIndex {
      openNewColumnBar()
    } else {
      switchWorkspace(to: wsIdx) { [weak self] in self?.openNewColumnBar() }
    }
  }

  private func showFloatingURLBar(text: String) {
    guard let window = view.window else { return }
    floatingURLBar.show(in: window, text: text)
    prepareSuggestions()
  }

  /// The pane what is chosen in the floating bar opens in; nil opens a
  /// new column, as does a pane closed while the bar was up (a shell that
  /// exited). Looked up, since the undo stash keeps a closed pane alive
  /// for a while.
  private var floatingURLBarTarget: PaneModel? {
    floatingURLBarOpensColumn ? nil : Self.livePane(floatingURLBarPane, in: workspaces)
  }

  /// `pane` while one of `workspaces` still holds it.
  static func livePane(_ pane: PaneModel?, in workspaces: [WorkspaceModel]) -> PaneModel? {
    workspaces.lazy.flatMap(\.columns).flatMap(\.panes).first { $0.id == pane?.id }
  }

  /// Whether the floating bar offers a terminal and a finder pane: it
  /// opens a new column, or is for a blank page, which they can replace.
  private var floatingURLBarOffersNewPanes: Bool {
    floatingURLBarTarget?.isBlankBrowser ?? true
  }

  /// Whether what is typed into the floating bar stays out of the
  /// search engine and the learning store: it is for a private
  /// workspace. A pane not found in any workspace counts as private.
  private var floatingURLBarIsPrivate: Bool {
    if floatingURLBarOpensColumn { return currentWorkspace.isPrivate }
    guard let pane = floatingURLBarPane else { return true }
    return workspaceContaining(pane: pane)?.isPrivate ?? true
  }

  /// The rows of the ⌘T bar, or a blank page's, before anything is
  /// typed: the two panes that have no address to type, under the keys
  /// that open them, then the pages visited last.
  func newPaneSuggestions() -> [Suggestion] {
    let panes = [
      Suggestion(
        url: PaneAddress.terminal.url.absoluteString,
        title: InternalPaneDestination.terminal.title, isBookmark: false, accessory: "\u{2318}1"),
      Suggestion(
        url: newFinderPaneAddress().displayString,
        title: InternalPaneDestination.finder.title, isBookmark: false, accessory: "\u{2318}2"),
    ]
    let recent = Self.recentPages(
      in: historySuggestionPool.contents().entries.map(\.suggestion),
      searchHosts: Self.currentSearchEngineHosts(), limit: Self.maxSuggestionRows - panes.count)
    return panes + recent
  }

  /// The first `limit` pages of `history` (newest first), each search
  /// once however many of its variants were visited.
  static func recentPages(in history: [Suggestion], searchHosts: Set<String>, limit: Int)
    -> [Suggestion]
  {
    var pages: [Suggestion] = []
    var seenSearchKeys: Set<String> = []
    for page in history where !page.title.isEmpty {
      if let key = searchEngineQueryKey(for: page.url, hosts: searchHosts),
        !seenSearchKeys.insert(key).inserted
      {
        continue
      }
      pages.append(page)
      if pages.count == limit { break }
    }
    return pages
  }

  /// Wire the floating bar to the panes. Called once from `viewDidLoad`.
  func setupFloatingURLBar() {
    let entry = floatingURLBar.entry
    entry.onNavigate = { [weak self] input in
      // Enter on an empty field with nothing selected opens nothing.
      guard let self, !input.trimmingCharacters(in: .whitespaces).isEmpty else { return }
      let opened =
        if let pane = self.floatingURLBarTarget {
          self.handleURLBarNavigate(pane: pane, input: input)
        } else {
          self.openTypedInputInNewColumn(input)
        }
      if opened { self.floatingURLBar.dismiss() }
    }
    entry.onSwitchToPane = { [weak self] paneID in
      self?.floatingURLBar.dismiss()
      self?.switchToPane(id: paneID)
    }
    entry.onCancel = { [weak self] in self?.floatingURLBar.dismiss() }
    entry.onEditingEnded = { [weak self] in self?.floatingURLBar.dismiss() }
    // Reinforce input→selection learning when a suggestion is committed.
    // Private workspaces are excluded, mirroring the history recordVisit
    // skip — a private session shouldn't leave a trail.
    entry.onSuggestionAccepted = { [weak self] input, url in
      guard let self, !self.floatingURLBarIsPrivate, !input.isEmpty else { return }
      InputHistoryStore.shared.record(input: input, url: url)
    }
    entry.onBeginEditing = { [weak self] in self?.prepareSuggestions() }
    // A query typed and abandoned (Esc, a click away) within the pause
    // never reaches the search engine.
    entry.onSuggestionsDismissed = { [weak self] in self?.searchSuggestionService.cancel() }
    entry.onTextChanged = { [weak self] query, preferSearchTop in
      guard let self, !query.isEmpty else { return [] }
      return self.searchSuggestions(
        query: query, preferSearchTop: preferSearchTop,
        searchPhrases: self.searchPhrases(for: query, privately: self.floatingURLBarIsPrivate))
    }
    entry.commandRows = { [weak self] query in
      (self?.searchActions(query: query) ?? []).map { action in
        (
          action.id,
          SuggestionCellModel(primary: action.title, secondary: "", accessory: action.keyLabel)
        )
      }
    }
    // The bar closes first, so a command that opens it again (New
    // Pane…) finds it closed.
    entry.onRunCommand = { [weak self] id in
      guard let self, let action = self.cachedAllActions.first(where: { $0.id == id }) else {
        return
      }
      self.floatingURLBar.dismiss()
      self.run(action)
    }
    entry.emptyTextSuggestions = { [weak self] in
      guard let self, self.floatingURLBarOffersNewPanes else { return [] }
      return self.newPaneSuggestions()
    }
    // ⌘1 / ⌘2 open a terminal / finder, what the two rows offer,
    // without reaching for them.
    floatingURLBar.onKeyEquivalent = { [weak self] event in
      guard let self, self.floatingURLBarOffersNewPanes,
        event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
      else { return false }
      let address: PaneAddress
      switch event.charactersIgnoringModifiers {
      case "1": address = .terminal
      case "2": address = self.newFinderPaneAddress()
      default: return false
      }
      let target = self.floatingURLBarTarget
      self.floatingURLBar.dismiss()
      if let target {
        self.replacePane(
          target,
          with: self.makePane(
            address: address, dependencies: self.typedPaneDependencies(for: address)))
      } else {
        self.addColumn(address: address, dependencies: self.typedPaneDependencies(for: address))
      }
      return true
    }
    floatingURLBar.onDismiss = { [weak self] in
      guard let self else { return }
      self.floatingURLBarPane = nil
      self.floatingURLBarOpensColumn = false
      self.cachedAllActions = []
      self.focusCurrentPane()
    }
  }

  /// Bring the history pool up to date for a new editing session. Run
  /// when the field takes the keyboard, so the first keystroke doesn't
  /// pay for the build, and again on that keystroke (`onBeginEditing`),
  /// which covers a field focused by a click.
  func prepareSuggestions() {
    historySuggestionPool.prepare()
  }

  /// Apply the URL bar visibility the preferences now name, to every
  /// pane in lockstep so the user gets the same chrome treatment across
  /// the whole window, regardless of which pane currently has focus.
  public func applyURLBarVisibilityPreference() {
    let visibility = URLBarVisibilityPreset.resolve(
      PreferencesStore.shared.preferences.urlBarVisibility)
    guard visibility != urlBarVisibility else { return }
    urlBarVisibility = visibility
    // Stop the hover scheduler before applying the new state so a
    // collapse that was about to fire from an earlier peek can't
    // race with the just-applied `.pinned` writes. Without this, a
    // 300ms hover-out queued just before the user pinned everything
    // would land afterwards as a stale `setURLBarPeek(false)` —
    // currently a no-op against `.pinned` but a fragile invariant
    // to lean on for future changes.
    cancelAllURLBarHoverScheduling()
    // Apply to panes across ALL workspaces so the setting is consistent
    // after workspace switch. Previously this only touched the current
    // workspace, leaving the URL bar of other workspaces out of sync.
    // `lazy` avoids a materialized intermediate Array on each toggle.
    for pane in workspaces.lazy.flatMap({ $0.columns.lazy.flatMap { $0.panes } }) {
      pane.setURLBarVisible(urlBarVisible)
    }
    // When hiding URL bar, show header overlay for focused pane as fallback
    if !urlBarVisible {
      showHeaderForFocusedPane()
    } else if let pane = focusedPane {
      pane.headerView.hideImmediately()
    }
  }

  // MARK: - Fold

  static let foldedColumnWidth: CGFloat = 30

  /// The folded strip's text: the focused pane's title — its address
  /// until the page reports one (e.g. a blank browser pane) — and the
  /// pane count when there is more than one.
  func refreshFoldedLabel(_ column: ColumnModel) {
    let base =
      (column.focusedPane ?? column.panes.first).map {
        $0.title.isEmpty ? $0.address.description : $0.title
      } ?? ""
    column.foldedLabelView.text =
      column.panes.count > 1 ? "\(base) (\(column.panes.count))" : base
  }

  /// Toggle fold state of the focused column. Folded columns collapse to a
  /// narrow strip with vertical title text (Watchtower-style). The width
  /// slides there and back as the strip, the panes hidden throughout: they
  /// need more width than the strip, and come back once the column has it.
  public func toggleFold() {
    guard let column = columns[safe: focusedColumnIndex],
      let constraint = column.widthConstraint
    else { return }
    // A pinned column's width is the strip's leading inset, which does not
    // animate (see `slideColumnWidths`).
    let animated = canSlideColumnWidths && !column.isPinned
    // From where it is on screen: a column still sliding turns back
    // midway, and a share below the floor shows at the floor.
    let start =
      (column.isAnimatingWidth ? column.containerView.layer?.presentation()?.bounds.width : nil)
      ?? column.containerView.frame.width
    column.foldTurns += 1
    column.widthSlide += 1
    // A slide still running no longer owns the column, and will not clear
    // this when it ends.
    if !animated { column.isAnimatingWidth = false }
    let turn = column.foldTurns
    let slide = column.widthSlide
    let originX = scrollView.contentView.bounds.origin.x

    // Off the floor and promoted to `.required` while the width moves, so
    // the width can pass below the floor to the strip; the unfold puts
    // both back once its panes show.
    column.minimumWidthConstraint?.isActive = false
    constraint.priority = .required
    if column.isFolded {
      column.isFolded = false
      setWidthFraction(column.widthFraction, of: column)
      // The width the floor will lift it to once the panes show.
      if let floor = column.minimumWidthConstraint?.constant, constraint.constant < floor {
        constraint.constant = floor
      }
    } else {
      // The share stays for the unfold.
      constraint.constant = Self.foldedColumnWidth
      column.isFolded = true
      refreshFoldedLabel(column)
      column.foldedLabelView.isHidden = false
      // Pane containers and the resize handles between them.
      for sub in column.containerView.arrangedSubviews {
        sub.isHidden = true
      }
    }
    view.layoutSubtreeIfNeeded()

    if animated {
      // Read at the end width; see `insertColumn`. A strip that shrank
      // there had its scroll clamped to fit, and slides to it with the width.
      let endX = scrollView.contentView.bounds.origin.x
      let scrollTarget =
        column.isFolded
        ? (endX == originX ? nil : endX)
        : computeScrollTargetX(for: column, mode: .frameIn)
      let end = constraint.constant
      constraint.constant = start
      column.isAnimatingWidth = true
      view.layoutSubtreeIfNeeded()
      scrollView.contentView.setBoundsOrigin(NSPoint(x: originX, y: 0))
      let unfolding = !column.isFolded
      let land: @MainActor @Sendable () -> Void = { [weak self, column] in
        if column.widthSlide == slide { column.isAnimatingWidth = false }
        if unfolding, column.foldTurns == turn { self?.showUnfoldedPanes(of: column) }
      }
      animatePaneLayoutChange(completion: land) {
        constraint.animator().constant = end
      }
      if let scrollTarget { animateScroll(toX: scrollTarget) }
    } else if !column.isFolded {
      showUnfoldedPanes(of: column)
      // A folded column takes only the strip, so the rest of the workspace
      // moved up into its width; unfolding can push it off screen.
      scrollToColumn(at: focusedColumnIndex)
    }
    // Re-apply focus indicators so folded label gets the border (or removes it)
    if let pane = column.focusedPane {
      applyFocusBorder(pane)
    }
    // Refresh the resize handles — folding the focused column hands every
    // handle back to its own left neighbour (see `columnResizeTarget`), so
    // a fold/unfold transition has to repaint the active flag (otherwise
    // the arrow chrome and mouseDown gate stay tied to the pre-toggle
    // state).
    updateHandleActiveStates()
    // A pinned column's width drives its leading reserve, so recompute
    // it after a fold / unfold so the scrolling columns track the new
    // (folded-strip or restored) width.
    if column.isPinned {
      applyLeadingInset(in: currentWorkspaceVC)
    }
    sidebarVC?.refreshWorklaneColumnIndicators(
      columnId: column.id, singlePaneId: column.panes.first?.id)
  }

  /// Show an unfolded column's panes at the width it has come back to,
  /// with the floor back under that width.
  private func showUnfoldedPanes(of column: ColumnModel) {
    column.foldedLabelView.isHidden = true
    column.widthConstraint?.priority = NSLayoutConstraint.Priority(rawValue: 999)
    column.minimumWidthConstraint?.isActive = true
    // The window may have changed width while the column unfolded.
    if !column.isAnimatingWidth { setWidthFraction(column.widthFraction, of: column) }
    for sub in column.containerView.arrangedSubviews {
      sub.isHidden = false
    }
    // `syncMetrics` was suppressed by the hidden-ancestor guard
    // throughout the fold, and the pane's bounds may match their pre-fold
    // value so `setFrameSize` does not fire it again: push the size into
    // ghostty so the scrollback redraws at full width.
    view.layoutSubtreeIfNeeded()
    for pane in column.panes {
      pane.terminalView?.resyncSurfaceSize()
    }
    // Fold didn't fire resignFirstResponder on any hidden pane, so every
    // terminal surface in the column still carries the
    // ghostty_surface_set_focus value it had at fold time. Clear them all,
    // then hand first responder back to the focused pane so
    // `becomeFirstResponder` re-arms focus on exactly one surface. Without
    // this a split column reappears with the focused pane's caret drawn as
    // a hollow box while the other pane blinks, and keys go nowhere.
    for pane in column.panes {
      pane.terminalView?.clearSurfaceFocus()
    }
    // Focus may have moved on while the column unfolded.
    if columns[safe: focusedColumnIndex] === column, let pane = column.focusedPane {
      pane.containerView.window?.makeFirstResponder(pane.preferredFirstResponder)
    }
  }

  /// Restore a column to a folded state from a persisted session: the
  /// fold branch of `toggleFold` without its layout and focus passes,
  /// which the restore runs once for the whole layout.
  public func applyRestoredFoldState(to column: ColumnModel) {
    column.isFolded = true
    column.minimumWidthConstraint?.isActive = false
    // Promote to `.required` for the same reason `toggleFold` does
    // on the fold path — see that comment for the chain explanation.
    column.widthConstraint?.priority = .required
    column.widthConstraint?.constant = Self.foldedColumnWidth
    refreshFoldedLabel(column)
    column.foldedLabelView.isHidden = false
    for sub in column.containerView.arrangedSubviews {
      sub.isHidden = true
    }
  }

  // MARK: - Browser Navigation

  /// Reload the focused browser pane's current page. Routes through
  /// `BrowserPaneView.reload()` so the suspended → restore branch
  /// stays centralised.
  public func reloadFocusedBrowser() {
    focusedPane?.browserView?.reload()
  }

  /// Manually suspend the focused browser pane. Mirrors what the 1
  /// Hz tick and the memory-pressure handler do, just kicked from a
  /// user-driven trigger (palette / IPC) instead of an idle /
  /// pressure event.
  /// Returns the underlying `suspend()` result so callers that
  /// reach the helper without going through `canSuspendFocusedBrowser`
  /// can react to a refused suspend instead of silently dropping it.
  @discardableResult
  public func suspendFocusedBrowser() -> Bool {
    focusedPane?.browserView?.suspend() ?? false
  }

  /// True when the focused pane is a browser whose `WKWebView` can
  /// currently accept a suspend. Single source of truth
  /// for both the palette action's `validate` (decides enabled-ness)
  /// and its `handler` (gates the actual call), so the two stay in
  /// lock-step when the underlying conditions evolve.
  public var canSuspendFocusedBrowser: Bool {
    isFocusedPaneBrowser
      && (focusedPane?.browserView?.canSuspend ?? false)
  }

  /// Reload the focused browser pane bypassing the HTTP cache.
  /// Routes through `BrowserPaneView.reloadFromOrigin()` for the
  /// same reason `reloadFocusedBrowser` does.
  public func reloadFocusedBrowserFromOrigin() {
    focusedPane?.browserView?.reloadFromOrigin()
  }

  /// Stop in-flight loading on the focused browser pane.
  public func stopFocusedBrowser() {
    focusedPane?.browserView?.stopLoading()
  }

  /// Whether the focused browser pane has a load in flight.
  public var isFocusedBrowserLoading: Bool {
    focusedPane?.browserView?.isCurrentlyLoading ?? false
  }

  /// Navigate back in the focused browser pane's session history.
  public func goBackFocusedBrowser() {
    focusedPane?.browserView?.goBack()
  }

  /// Navigate forward in the focused browser pane's session history.
  public func goForwardFocusedBrowser() {
    focusedPane?.browserView?.goForward()
  }

  /// Whether the focused browser pane has any back history.
  public var canFocusedBrowserGoBack: Bool {
    focusedPane?.browserView?.canNavigateBack ?? false
  }

  /// Whether the focused browser pane has any forward history.
  public var canFocusedBrowserGoForward: Bool {
    focusedPane?.browserView?.canNavigateForward ?? false
  }

  /// Run Back / Forward for a ⌘← / ⌘→ struck on the focused browser
  /// pane, as ⌘[ / ⌘] do, and return whether it did. Not while the caret
  /// is in something editable on the page: a web view has an input
  /// context only then, and the keys move the caret there.
  ///
  /// Not left to WebKit, which goes back on these keys itself only
  /// until an accessibility client turns on the app's enhanced user
  /// interface. From then on, for the rest of the run and in every
  /// pane, WebKit moves a selection on the page instead.
  public func handleBackForwardArrow(isBack: Bool) -> Bool {
    guard let bv = focusedPane?.browserView,
      case let target = bv.firstResponderTarget, view.window?.firstResponder === target,
      target.inputContext == nil
    else { return false }
    return dispatchAction(id: isBack ? "browser_back" : "browser_forward")
  }

  // MARK: - Browser Zoom

  /// Multiplicative step applied to `WKWebView.pageZoom` per zoom
  /// keystroke. 1.1x matches the step Safari and Chrome use; reaching
  /// the next preset in one keystroke without visibly overshooting.
  private static let browserZoomStep: CGFloat = 1.1
  /// Lower clamp on `pageZoom`. Below ~0.25 the page becomes unusable
  /// and the underlying WebKit rendering starts to break glyph hinting.
  private static let browserZoomMin: CGFloat = 0.25
  /// Upper clamp on `pageZoom`. Matches Safari's "Make Text Larger"
  /// ceiling — past ~5x the viewport rarely fits meaningful content.
  private static let browserZoomMax: CGFloat = 5.0

  /// Scale up the focused browser pane's page zoom by one step. No-op
  /// on a suspended pane: its `webView` is a hidden placeholder, so
  /// zooming it would silently mutate nothing visible while a "Zoom
  /// 110%" toast claimed otherwise. The pane is dormant until Reload.
  public func zoomInFocusedBrowser() {
    guard let pane = focusedPane, let bv = pane.browserView, !bv.isSuspended else { return }
    let webView = bv.webView
    webView.pageZoom = min(webView.pageZoom * Self.browserZoomStep, Self.browserZoomMax)
    pane.urlBar.setZoomPercent(webView.pageZoom)
  }

  /// Scale down the focused browser pane's page zoom by one step.
  /// No-op on a suspended pane (see ``zoomInFocusedBrowser()``).
  public func zoomOutFocusedBrowser() {
    guard let pane = focusedPane, let bv = pane.browserView, !bv.isSuspended else { return }
    let webView = bv.webView
    webView.pageZoom = max(webView.pageZoom / Self.browserZoomStep, Self.browserZoomMin)
    pane.urlBar.setZoomPercent(webView.pageZoom)
  }

  /// Reset the focused browser pane's page zoom to 1.0. Clears both
  /// the `pageZoom` (driven by `⌘+` / `⌘-`, reflows the layout) and
  /// the rendering-layer `magnification` (driven by the pinch
  /// gesture, no reflow) so the user lands at the baseline regardless
  /// of which input accumulated the zoom — matching Safari's `⌘0`
  /// semantics. `⌘+` / `⌘-` still step `pageZoom` alone, so the
  /// per-gesture independence the two surfaces have is preserved.
  /// On extension-hosted panes `setMagnification` is a no-op because
  /// `allowsMagnification` is false there, so the call is safe to
  /// issue unconditionally.
  public func resetFocusedBrowserZoom() {
    guard let pane = focusedPane, let bv = pane.browserView, !bv.isSuspended else { return }
    let webView = bv.webView
    webView.pageZoom = 1.0
    webView.setMagnification(1.0, centeredAt: .zero)
    pane.urlBar.setZoomPercent(1.0)
  }

  /// Read the focused pane's current page zoom and surface it as a
  /// toast like "Zoom 110%". Called from the zoom-in / zoom-out
  /// action handlers so the post-step value is shown rather than the
  /// generic action label.
  func showZoomToast() {
    guard let pane = focusedPane,
      let bv = pane.browserView, !bv.isSuspended
    else { return }
    let percent = Int((bv.webView.pageZoom * 100).rounded())
    showToast("Zoom \(percent)%")
  }

  // MARK: - Web Inspector

  /// Toggle Web Inspector inline in the focused browser pane.
  public func toggleInspector() {
    focusedPane?.browserView?.toggleInspector()
  }

  /// Whether the focused browser pane's Web Inspector is currently open.
  public var isFocusedInspectorOpen: Bool {
    focusedPane?.browserView?.isInspectorOpen ?? false
  }

  // MARK: - Bookmarks

  /// Outcome of ``toggleBookmark()``, distinguishing a persisted change
  /// from a write that failed (e.g. the bookmarks database could not be
  /// opened) so the caller doesn't report a phantom success.
  public enum BookmarkToggleResult {
    case added
    case removed
    case failed
  }

  /// Toggle bookmark for the focused browser pane's current URL.
  /// Returns the persisted outcome, or `nil` when the focused pane is
  /// not a browser pane.
  @discardableResult
  public func toggleBookmark() -> BookmarkToggleResult? {
    guard isFocusedPaneBrowser, let pane = focusedPane else { return nil }
    let url = pane.address.url.absoluteString
    if bookmarks.isBookmarked(url: url) {
      return bookmarks.remove(url: url) ? .removed : .failed
    } else {
      return bookmarks.add(url: url, title: pane.title) ? .added : .failed
    }
  }

  /// Whether the focused pane is a browser pane with http/https.
  public var isFocusedPaneBrowser: Bool {
    guard let pane = focusedPane else { return false }
    return pane.browserView != nil && pane.address.kind == .browser
  }

  /// Whether the focused pane's URL is bookmarked.
  public var isFocusedPaneBookmarked: Bool {
    guard let pane = focusedPane,
      pane.address.kind == .browser
    else { return false }
    return bookmarks.isBookmarked(url: pane.address.url.absoluteString)
  }

  // MARK: - Header

  /// The `NSWindow.title` to surface for `pane`, masked to a fixed
  /// string when the pane lives in a private workspace so its URL /
  /// page title never reaches Mission Control, the ⌘-Tab switcher, or a
  /// screen recording — all of which read `NSWindow.title`, which e05
  /// keeps populated even though the titlebar text itself is hidden
  /// (`titleVisibility = .hidden`). A non-private pane with no title yet
  /// falls back to the app name (the window's initial title) rather than
  /// blanking — and, critically, rather than leaving a prior "Private
  /// Browsing" stranded when focus leaves a private workspace for a
  /// still-untitled public pane.
  func maskedWindowTitle(for pane: PaneModel) -> String {
    if workspaceContaining(pane: pane)?.isPrivate == true {
      return "Private Browsing"
    }
    return pane.title.isEmpty ? "e05" : pane.title
  }

  func showHeaderForFocusedPane() {
    guard !urlBarVisible else { return }
    guard let pane = focusedPane, !pane.title.isEmpty else { return }
    lastShownTitle = pane.title
    pane.headerView.show(title: pane.title, autoHide: true)
  }

  func hideHeaderForPane(_ pane: PaneModel) {
    pane.headerView.hideImmediately()
  }

  /// Update a pane's title, refresh the worklane, and — for the focused
  /// pane — show the header overlay once the title settles.
  ///
  /// The worklane refresh is throttled and the header overlay is
  /// debounced; the two use separate timers (see the schedulers below)
  /// because they want opposite things from a `SET_TITLE` storm: the
  /// worklane must keep updating so a churning pane can't starve
  /// another, while the header must stay hidden until the title stops
  /// changing so a shell prompt / build progress bar doesn't flicker on
  /// top of the content.
  ///
  /// Callers pass the `PaneModel` directly so cross-workspace SET_TITLE
  /// events stay correctly routed: the surface → view → pane path is
  /// resolved once at pane creation in `setupPaneCallbacks` and captured
  /// weakly, so events for panes parked in non-current workspaces still
  /// update their titles instead of being dropped.
  public func handleTitleChange(pane: PaneModel, title: String) {
    let titleChanged = pane.title != title
    pane.title = title

    let isFocused = pane.id == focusedPane?.id

    // Window title: immediate (matches ghostty behavior), masked for
    // private-workspace panes (see `maskedWindowTitle`).
    if isFocused {
      view.window?.title = maskedWindowTitle(for: pane)
    }

    guard titleChanged else { return }
    scheduleWorklaneTitleRefresh()
    if isFocused {
      scheduleHeaderTitleOverlay()
    }
  }

  /// Throttle the worklane rebuild on a `SET_TITLE` storm. A pure
  /// debounce reset on every call, and a single shared timer meant a
  /// second pane spamming titles perpetually postponed the flush and
  /// starved the first pane's worklane update. Here an already-scheduled
  /// timer is left to fire — it reads live state when it does — so the
  /// worklane refreshes at least once per interval no matter how many
  /// panes are updating, while still collapsing bursts into one rebuild.
  private func scheduleWorklaneTitleRefresh() {
    guard worklaneTitleTimer == nil else { return }
    worklaneTitleTimer = Timer.scheduledTimer(
      withTimeInterval: Self.titleDebounceInterval, repeats: false
    ) { [weak self] _ in
      DispatchQueue.main.async {
        guard let self else { return }
        self.worklaneTitleTimer = nil
        self.notifySidebarWorklaneDidChange()
      }
    }
  }

  /// Debounce the focused pane's header overlay: reset on every focused-
  /// pane title change so the overlay only appears once the title
  /// settles, filtering out the rapid churn a shell prompt or build
  /// progress bar writes into the title. Reset (not throttle) is correct
  /// here — this timer only follows the focused pane, so an unfocused
  /// pane's storm can't starve it the way the old shared timer did.
  private func scheduleHeaderTitleOverlay() {
    headerTitleTimer?.invalidate()
    headerTitleTimer = Timer.scheduledTimer(
      withTimeInterval: Self.titleDebounceInterval, repeats: false
    ) { [weak self] _ in
      DispatchQueue.main.async {
        guard let self, let focused = self.focusedPane, !self.urlBarVisible,
          focused.title != self.lastShownTitle
        else { return }
        self.lastShownTitle = focused.title
        focused.headerView.show(title: focused.title, autoHide: true)
      }
    }
  }
}
