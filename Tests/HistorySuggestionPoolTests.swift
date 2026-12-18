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
    let urls = HistorySuggestionPool(history: history).contents().entries.map(\.suggestion.url)
    #expect(urls.count == 601)
    #expect(urls.contains("https://old.example.org/"))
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
}
