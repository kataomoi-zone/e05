import Foundation

/// The URL bar's history candidates — every page in the history, folded
/// across URL variants, scored for frecency and lowered for matching —
/// built once and kept until the history changes, so a keystroke only
/// scans them. Building takes tens of milliseconds over a year of
/// history; scanning, a few.
@MainActor
final class HistorySuggestionPool {
  struct Entry {
    let suggestion: Suggestion
    /// `URLCanonicalizer.canonicalKey`, for dropping a page a bookmark
    /// already offers.
    let key: String
    let haystack: URLMatcher.Haystack
  }

  struct Contents {
    let entries: [Entry]
    let frecencyByURL: [String: Int]
  }

  /// Frecency decays with age, so a pool no visit has invalidated is
  /// still rebuilt now and then to let old pages sink.
  private static let maxAge: TimeInterval = 3600

  /// Lookups closer together than this are one burst of typing, which
  /// keeps the pool it started with. A page retitling itself in the
  /// background changes the history as often as every second, and a
  /// rebuild on each of those would land on the keystroke after it.
  private static let typingGap: TimeInterval = 2

  private let history: BrowsingHistory
  private var cached: (contents: Contents, builtAt: Date)?
  private var historyChanged = false
  private var lastLookup: Date?

  init(history: BrowsingHistory) {
    self.history = history
    // Lives as long as the window's controller, which is as long as
    // the app, so the listener is never removed.
    history.addListener { [weak self] in self?.historyChanged = true }
  }

  /// The pool, rebuilt first if the history changed or it has aged —
  /// unless the previous lookup was part of the same burst of typing.
  func contents(at now: Date = Date()) -> Contents {
    defer { lastLookup = now }
    if let cached {
      let typing = lastLookup.map { now.timeIntervalSince($0) < Self.typingGap } ?? false
      let current = !historyChanged && now.timeIntervalSince(cached.builtAt) < Self.maxAge
      if current || typing { return cached.contents }
    }
    let built = Self.build(from: history.mostRecentAggregated(), now: now)
    cached = (built, now)
    historyChanged = false
    return built
  }

  /// Bring the pool up to date before a burst of typing starts.
  func prepare() {
    lastLookup = nil
    _ = contents()
  }

  static func build(from aggregated: [BrowsingHistory.AggregatedEntry], now: Date) -> Contents {
    var entries: [Entry] = []
    var frecencyByURL: [String: Int] = [:]
    for entry in PaneContainerViewController.foldHistoryByCanonicalKey(aggregated)
    where !PaneContainerViewController.isErrorTitle(entry.title) {
      entries.append(
        Entry(
          suggestion: Suggestion(url: entry.url, title: entry.title, isBookmark: false),
          key: entry.key,
          haystack: URLMatcher.Haystack(title: entry.title, url: entry.url)))
      frecencyByURL[entry.url] = Frecency.score(
        visits: entry.visits, typedVisits: entry.typedVisits, lastVisit: entry.lastVisit, now: now)
    }
    return Contents(entries: entries, frecencyByURL: frecencyByURL)
  }
}
