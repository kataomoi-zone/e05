import Foundation

/// Phrases the search engine suggests for what is typed in the URL bar.
///
/// What is typed leaves the machine here, so a request waits for typing
/// to pause, carries no cookies, and a later keystroke cancels it. The
/// caller decides what may be sent at all
/// (`PaneContainerViewController.searchPhrases(for:in:)`).
@MainActor
final class SearchSuggestionService {
  typealias Fetch = @Sendable (URL) async throws -> Data

  /// At most this many phrases are offered for one query.
  static let maxPhrases = 3

  private let fetch: Fetch
  private let delay: Duration
  /// Phrases by request URL, so a query typed again, or backspaced to,
  /// shows its phrases without asking again.
  private var cache: [URL: [String]] = [:]
  /// The last phrases to arrive, whatever they were for.
  private var latest: [String] = []
  private var pending: Task<Void, Never>?

  init(delay: Duration = .milliseconds(100), fetch: @escaping Fetch = fetchWithoutCookies) {
    self.delay = delay
    self.fetch = fetch
  }

  /// The phrases already fetched for `query`, or nil when they have not
  /// been asked for (or the engine has no endpoint).
  func cached(query: String, searchTemplate: String) -> [String]? {
    Self.endpoint(forSearchTemplate: searchTemplate, query: query).flatMap { cache[$0] }
  }

  /// The last phrases to arrive that `query` is still the start of:
  /// what typing on from an earlier query keeps showing until its own
  /// phrases come, so a row only goes when the text rules it out.
  func latest(startingWith query: String) -> [String] {
    let typed = query.lowercased()
    return latest.filter { $0.lowercased().hasPrefix(typed) }
  }

  /// Ask for `query`'s phrases once typing pauses, replacing any request
  /// still waiting or in flight. `completion` runs once they are cached,
  /// unless a later call or ``cancel()`` replaced the request.
  func request(
    query: String, searchTemplate: String, completion: @escaping @MainActor () -> Void
  ) {
    cancel()
    guard let url = Self.endpoint(forSearchTemplate: searchTemplate, query: query) else { return }
    pending = Task { [weak self, fetch, delay] in
      do {
        try await Task.sleep(for: delay)
        let phrases = Self.phrases(from: try await fetch(url))
        guard let self, !Task.isCancelled else { return }
        // LIMITATION: the cache only grows within a session; cleared
        // wholesale past a bound rather than aged.
        if self.cache.count >= 256 { self.cache.removeAll() }
        self.cache[url] = phrases
        self.latest = phrases
        completion()
      } catch {
        // Cancelled, offline or refused: the list keeps what it has.
      }
    }
  }

  func cancel() {
    pending?.cancel()
    pending = nil
  }

  /// The engine's suggestion endpoint for `query`, chosen by the search
  /// template's host. Nil for an engine without one that answers an app
  /// (Brave turns such requests away) or a custom template.
  nonisolated static func endpoint(forSearchTemplate template: String, query: String) -> URL? {
    guard let host = URLComponents(string: template)?.host?.lowercased() else { return nil }
    // google.<country code or com>, with or without `www.`: not any
    // host that happens to have a `google` label.
    let labels = host.split(separator: ".").drop { $0 == "www" }
    let isGoogle =
      labels.first == "google" && (2...3).contains(labels.count)
      && labels.dropFirst().allSatisfy { $0.count <= 3 }
    let base: String
    if host == "duckduckgo.com" || host.hasSuffix(".duckduckgo.com") {
      base = "https://duckduckgo.com/ac/?type=list&q="
    } else if isGoogle {
      base = "https://suggestqueries.google.com/complete/search?client=firefox&ie=utf-8&oe=utf-8&q="
    } else if host == "bing.com" || host.hasSuffix(".bing.com") {
      base = "https://www.bing.com/osjson.aspx?query="
    } else {
      return nil
    }
    // `+` reads as a space in a query string, so it is encoded too.
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "+&=")
    guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else {
      return nil
    }
    return URL(string: base + encoded)
  }

  /// The phrases in an OpenSearch suggestion response,
  /// `["query", ["phrase", …], …]`; empty for anything else.
  nonisolated static func phrases(from data: Data) -> [String] {
    guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
      array.count >= 2, let phrases = array[1] as? [String]
    else { return [] }
    return phrases
  }

  nonisolated private static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 3
    // Bing answers an empty body to a request without one.
    configuration.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh; e05)"]
    return URLSession(configuration: configuration)
  }()

  nonisolated static func fetchWithoutCookies(_ url: URL) async throws -> Data {
    let (data, response) = try await session.data(from: url)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
      throw URLError(.badServerResponse)
    }
    return data
  }
}
