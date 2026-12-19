import Foundation
import Testing

@testable import E05Lib

@MainActor
@Suite("SearchSuggestionService")
struct SearchSuggestionServiceTests {
  private let duckDuckGo = "https://duckduckgo.com/?q={query}"

  @Test(
    "each built-in engine has its endpoint, found by the template's host",
    arguments: [
      ("https://duckduckgo.com/?q={query}", "https://duckduckgo.com/ac/?type=list&q=swift"),
      (
        "https://www.google.com/search?q={query}",
        "https://suggestqueries.google.com/complete/search?client=firefox&ie=utf-8&oe=utf-8&q=swift"
      ),
      (
        "https://www.google.co.jp/search?q={query}",
        "https://suggestqueries.google.com/complete/search?client=firefox&ie=utf-8&oe=utf-8&q=swift"
      ),
      ("https://www.bing.com/search?q={query}", "https://www.bing.com/osjson.aspx?query=swift"),
    ])
  func endpoints(template: String, expected: String) {
    #expect(
      SearchSuggestionService.endpoint(forSearchTemplate: template, query: "swift")?.absoluteString
        == expected)
  }

  @Test(
    "an engine that turns apps away, or an unknown one, is not asked",
    arguments: [
      "https://search.brave.com/search?q={query}", "https://example.com/?q={query}",
      "https://google.corp.example/search?q={query}", "not a url",
    ])
  func noEndpoint(template: String) {
    #expect(SearchSuggestionService.endpoint(forSearchTemplate: template, query: "swift") == nil)
  }

  @Test("the query is encoded whole, `+` and `&` included")
  func encodesQuery() {
    let url = SearchSuggestionService.endpoint(forSearchTemplate: duckDuckGo, query: "C++ & 東京")
    #expect(url?.query == "type=list&q=C%2B%2B%20%26%20%E6%9D%B1%E4%BA%AC")
  }

  @Test("phrases are read from an OpenSearch response, and from nothing else")
  func parsesPhrases() {
    let response = #"["swift",["swift code","swiftui"],[],{"google:x":1}]"#
    #expect(
      SearchSuggestionService.phrases(from: Data(response.utf8)) == ["swift code", "swiftui"])
    #expect(SearchSuggestionService.phrases(from: Data("<!DOCTYPE html>".utf8)).isEmpty)
    #expect(SearchSuggestionService.phrases(from: Data(#"{"q":"swift"}"#.utf8)).isEmpty)
  }

  /// Records what was asked, and answers each query with one phrase
  /// after `latency`.
  private final class FakeEngine: @unchecked Sendable {
    let latency: Duration
    private(set) var asked: [String] = []
    init(latency: Duration = .zero) { self.latency = latency }

    func fetch(_ url: URL) async throws -> Data {
      let query =
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "q" }?.value ?? ""
      asked.append(query)
      try await Task.sleep(for: latency)
      return Data(#"["\#(query)",["\#(query) answer"]]"#.utf8)
    }
  }

  @Test("only the query typing paused on is sent, and its phrases are kept")
  func asksOnceTypingPauses() async throws {
    let engine = FakeEngine()
    let service = SearchSuggestionService(delay: .milliseconds(20), fetch: engine.fetch)
    var arrived = 0
    service.request(query: "sw", searchTemplate: duckDuckGo) { arrived += 1 }
    service.request(query: "swi", searchTemplate: duckDuckGo) { arrived += 1 }
    for _ in 0..<100 where arrived == 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(engine.asked == ["swi"])
    #expect(arrived == 1)
    #expect(service.cached(query: "swi", searchTemplate: duckDuckGo) == ["swi answer"])
    #expect(service.cached(query: "sw", searchTemplate: duckDuckGo) == nil)
  }

  @Test("an answer to a request already replaced is dropped")
  func dropsStaleAnswer() async throws {
    let engine = FakeEngine(latency: .milliseconds(50))
    let service = SearchSuggestionService(delay: .zero, fetch: engine.fetch)
    var arrived = false
    service.request(query: "swift", searchTemplate: duckDuckGo) { arrived = true }
    for _ in 0..<100 where engine.asked.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    service.cancel()
    try await Task.sleep(for: .milliseconds(100))
    #expect(engine.asked == ["swift"])
    #expect(!arrived)
    #expect(service.cached(query: "swift", searchTemplate: duckDuckGo) == nil)
  }

  @Test(
    "the engine sees only what reads as a search",
    arguments: [
      ("swift concurrency", true),
      ("東京 天気", true),
      ("github.com", false),
      ("github.com/pulls", false),
      ("/Users/me/notes", false),
      ("~/notes", false),
      ("e05://finder/Users", false),
      ("localhost:3000", false),
      ("  ", false),
      (String(repeating: "a", count: 101), false),
    ])
  func sendsOnlySearches(query: String, sent: Bool) {
    #expect(
      PaneContainerViewController.mayAskSearchEngine(
        query, enabled: true, inPrivateWorkspace: false) == sent)
  }

  @Test("nothing is sent with suggestions off, or from a private workspace")
  func respectsSettingAndPrivacy() {
    #expect(
      !PaneContainerViewController.mayAskSearchEngine(
        "swift", enabled: false, inPrivateWorkspace: false))
    #expect(
      !PaneContainerViewController.mayAskSearchEngine(
        "swift", enabled: true, inPrivateWorkspace: true))
  }

  @Test("suggestions are on unless turned off")
  func onByDefault() throws {
    #expect(E05Preferences().suggestsSearches)
    let stored = try JSONDecoder().decode(
      E05Preferences.self, from: Data(#"{"searchTemplate":"x","alwaysPromptDownload":true}"#.utf8))
    #expect(stored.suggestsSearches)
    #expect(!E05Preferences(searchSuggestions: false).suggestsSearches)
  }

  @Test("phrase rows search for their phrase, leave out the query, and stop at three")
  func phraseRows() {
    let rows = PaneContainerViewController.searchPhraseRows(
      ["Swift", "swift code", "swiftui", "swift code", "swift 6", "swift playgrounds"],
      query: "swift")
    #expect(rows.map(\.searchPhrase) == ["swift code", "swiftui", "swift 6"])
    #expect(rows.allSatisfy { $0.isSearch })
    #expect(rows.first?.url == PaneAddress.searchURL(query: "swift code")?.url.absoluteString)
  }

  @Test("typing on keeps the last phrases that still start with the text")
  func carriesLatestPhrasesOver() async throws {
    let service = SearchSuggestionService(delay: .zero) { _ in
      Data(#"["gi",["github","gitlab","giphy"]]"#.utf8)
    }
    var arrived = false
    service.request(query: "gi", searchTemplate: duckDuckGo) { arrived = true }
    for _ in 0..<100 where !arrived { try await Task.sleep(for: .milliseconds(5)) }
    #expect(service.latest(startingWith: "Git") == ["github", "gitlab"])
    #expect(service.latest(startingWith: "go").isEmpty)
  }

  @Test("phrases fill room kept for them at the bottom, never pushing a row out")
  func phrasesKeepTheirRoom() {
    let rows = (1...8).map {
      Suggestion(url: "https://example.com/\($0)", title: "\($0)", isBookmark: false)
    }
    let notAsked = PaneContainerViewController.addingPhraseRows(nil, to: rows, query: "ex")
    #expect(notAsked == rows)
    let waiting = PaneContainerViewController.addingPhraseRows([], to: rows, query: "ex")
    let answered = PaneContainerViewController.addingPhraseRows(
      ["example", "exit"], to: rows, query: "ex")
    #expect(waiting == Array(rows.prefix(5)))
    #expect(Array(answered.prefix(5)) == waiting)
    #expect(answered.dropFirst(5).map(\.searchPhrase) == ["example", "exit"])
  }

  @Test("the search for what was typed is never cut to make room for phrases")
  func keepsTypedSearch() {
    let search = Suggestion(
      url: "https://duckduckgo.com/?q=ex", title: "ex — Search", isBookmark: false,
      isSearch: true)
    // Two rows for open panes have pushed the search row to seventh.
    let rows =
      (1...6).map {
        Suggestion(url: "https://example.com/\($0)", title: "\($0)", isBookmark: false)
      } + [search]
    let shown = PaneContainerViewController.addingPhraseRows(["example"], to: rows, query: "ex")
    #expect(shown.prefix(4) == rows.prefix(4))
    #expect(shown[4] == search)
    #expect(shown.count == 6)
  }
}
