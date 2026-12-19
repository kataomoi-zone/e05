import Testing

@testable import E05Lib

@MainActor
@Suite("URL bar search row placement")
struct SearchRowPlacementTests {
  private func page(_ url: String) -> Suggestion {
    Suggestion(url: url, title: url, isBookmark: false)
  }

  private func index(
    _ rows: [Suggestion], _ query: String, opensTypedAddress: Bool = false,
    learned: Set<String> = [], declined: Bool = false
  ) -> Int {
    PaneContainerViewController.searchRowIndex(
      in: rows, query: query, opensTypedAddress: opensTypedAddress,
      learnedURLs: learned, completionDeclined: declined)
  }

  @Test("words lead with the search, above pages that only match them")
  func wordsLeadWithSearch() {
    let rows = [page("https://example.com/swift-concurrency"), page("https://example.org/")]
    #expect(index(rows, "swift concurrency") == 0)
    #expect(index(rows, "swift") == 0)
  }

  @Test("the site the field completes to stays above the search")
  func completedSiteStaysOnTop() {
    let rows = [page("https://github.com/"), page("https://gist.github.com/")]
    #expect(index(rows, "gi") == 1)
  }

  @Test("pages picked before for the input stay above the search")
  func learnedPagesStayOnTop() {
    let rows = [
      page("https://github.com/"), page("https://example.com/issues"), page("https://other.com/x"),
    ]
    #expect(index(rows, "gi", learned: ["https://example.com/issues"]) == 2)
    #expect(index(rows, "issues", learned: ["https://example.com/issues"]) == 0)
  }

  @Test("an address puts the search after every page")
  func addressPutsSearchLast() {
    let rows = [page("https://example.com/docs"), page("https://example.com/")]
    #expect(index(rows, "example.com/docs") == 2)
    #expect(index(rows, "localhost", opensTypedAddress: true) == 2)
  }

  @Test("a turned-down completion puts the search first")
  func declinedCompletionLeadsWithSearch() {
    #expect(index([page("https://github.com/")], "gi", declined: true) == 0)
  }

  @Test("a search placed after the pages is kept when the list is cut")
  func searchAfterPagesSurvivesCut() {
    let search = Suggestion(
      url: "https://duckduckgo.com/?q=example.com", title: "example.com — Search",
      isBookmark: false, isSearch: true)
    let rows = (1...9).map { page("https://example.com/\($0)") } + [search]
    let shown = PaneContainerViewController.addingPhraseRows(nil, to: rows, query: "example.com")
    #expect(shown.count == PaneContainerViewController.maxSuggestionRows)
    #expect(shown.last == search)
  }
}
