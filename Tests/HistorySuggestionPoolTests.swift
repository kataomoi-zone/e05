import Foundation
import Testing

@testable import E05Lib

@MainActor
@Suite("HistorySuggestionPool")
struct HistorySuggestionPoolTests {
  /// A site visited often but not lately has to come back when its name
  /// is typed, however many pages were visited since.
  @Test("the pool holds every page in the history, not only the latest")
  func holdsEveryPage() {
    let history = BrowsingHistory(inMemory: true)
    history.deleteAll()
    history.recordVisit(url: "https://old.example.org/", title: "Old")
    for i in 0..<600 {
      history.recordVisit(url: "https://new.example.com/\(i)", title: "New \(i)")
    }
    let urls = Set(HistorySuggestionPool(history: history).contents().entries.map(\.suggestion.url))
    #expect(urls.contains("https://old.example.org/"))
    #expect((0..<600).allSatisfy { urls.contains("https://new.example.com/\($0)") })
  }

  @Test("a visit reaches the pool after a pause in typing")
  func visitInvalidates() {
    let history = BrowsingHistory(inMemory: true)
    history.deleteAll()
    history.recordVisit(url: "https://a.example.com/", title: "A")
    let pool = HistorySuggestionPool(history: history)
    let start = Date()
    #expect(pool.contents(at: start).entries.count == 1)

    history.recordVisit(url: "https://b.example.com/", title: "B")
    // Still the same burst of typing: the list holds still.
    #expect(pool.contents(at: start.addingTimeInterval(0.5)).entries.count == 1)
    // A pause, or the field taking the keyboard again, picks it up.
    #expect(
      pool.contents(at: start.addingTimeInterval(5)).entries.map(\.suggestion.url)
        .contains("https://b.example.com/"))
    history.recordVisit(url: "https://c.example.com/", title: "C")
    pool.prepare()
    #expect(pool.contents().entries.map(\.suggestion.url).contains("https://c.example.com/"))
  }

  /// Typing a site's name should reach the site, even when the history
  /// only holds pages deep inside it — and complete it inline.
  @Test("a site's front page is offered and leads when only its deeper pages were visited")
  func frontPageFromDeepVisits() {
    let history = BrowsingHistory(inMemory: true)
    history.deleteAll()
    // GitHub is where the user goes; the GitLab page was seen once.
    for _ in 0..<6 {
      history.recordVisit(url: "https://github.com/notifications", title: "Notifications")
      history.recordVisit(url: "https://github.com/pulls", title: "Pull requests")
    }
    history.recordVisit(url: "https://gitlab.example.com/", title: "GitLab")
    let contents = HistorySuggestionPool(history: history).contents()

    let ranked = Suggestion.rank(
      query: "git", prepared: contents.entries.map { ($0.suggestion, $0.haystack) },
      frecencyByURL: contents.frecencyByURL)
    #expect(ranked.first?.url == "https://github.com/")
    #expect(
      URLBarInlineCompletion.hostSuffix(forQuery: "git", candidateURL: ranked[0].url) == "hub.com")
  }

  @Test("a visited front page carries the visits of the pages under it")
  func frontPageSumsItsPages() {
    let history = BrowsingHistory(inMemory: true)
    history.deleteAll()
    history.recordVisit(url: "https://a.example.com/", title: "A")
    history.recordVisit(url: "https://a.example.com/x", title: "X")
    history.recordVisit(url: "https://a.example.com/y", title: "Y")
    let contents = HistorySuggestionPool(history: history).contents()
    #expect(contents.entries.count == 3)
    #expect(contents.frecencyByURL["https://a.example.com/"] == 3)
  }

  @Test("a site passed through once gets no front page of its own")
  func noFrontPageForPassingVisit() {
    let history = BrowsingHistory(inMemory: true)
    history.deleteAll()
    history.recordVisit(url: "https://accounts.example.com/signin?next=x", title: "Sign in")
    let urls = HistorySuggestionPool(history: history).contents().entries.map(\.suggestion.url)
    #expect(urls == ["https://accounts.example.com/signin?next=x"])
  }

  /// A bookmark is often saved under another spelling of a page the
  /// history knows (`www.`, a trailing slash); its visits still count.
  @Test("scores are also found by canonical key")
  func scoresByCanonicalKey() {
    let history = BrowsingHistory(inMemory: true)
    history.deleteAll()
    history.recordVisit(url: "https://example.com/docs", title: "Docs")
    history.recordVisit(url: "https://example.com/blog", title: "Blog")
    history.recordVisit(url: "https://example.com/docs", title: "Docs")
    let contents = HistorySuggestionPool(history: history).contents()
    let key = URLCanonicalizer.canonicalKey("https://www.example.com/docs/")
    #expect(key.flatMap { contents.frecencyByKey[$0] } == 2)
  }
}
