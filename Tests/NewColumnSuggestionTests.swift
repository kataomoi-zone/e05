import Foundation
import Testing

@testable import E05Lib

@Suite("Recent pages for the new-column bar")
struct NewColumnSuggestionTests {
  private static func page(_ url: String, _ title: String) -> Suggestion {
    Suggestion(url: url, title: title, isBookmark: false)
  }

  @Test("keeps the history's order up to the limit")
  @MainActor func keepsOrderToLimit() {
    let history = (1...5).map { Self.page("https://e\($0).com/", "E\($0)") }
    let recent = PaneContainerViewController.recentPages(
      in: history, searchHosts: [], limit: 3)
    #expect(recent.map(\.url) == ["https://e1.com/", "https://e2.com/", "https://e3.com/"])
  }

  @Test("skips a site's untitled front page, which was never visited itself")
  @MainActor func skipsUntitled() {
    let history = [Self.page("https://a.com/", ""), Self.page("https://b.com/", "B")]
    let recent = PaneContainerViewController.recentPages(
      in: history, searchHosts: [], limit: 8)
    #expect(recent.map(\.url) == ["https://b.com/"])
  }

  @Test("lists a search once however many of its variants were visited")
  @MainActor func foldsSearchVariants() {
    let history = [
      Self.page("https://duckduckgo.com/?q=swift", "swift at DuckDuckGo"),
      Self.page("https://duckduckgo.com/?q=swift&ia=web", "swift at DuckDuckGo"),
      Self.page("https://b.com/", "B"),
    ]
    let recent = PaneContainerViewController.recentPages(
      in: history, searchHosts: PaneContainerViewController.searchEngineHosts, limit: 8)
    #expect(recent.map(\.url) == ["https://duckduckgo.com/?q=swift", "https://b.com/"])
  }
}
