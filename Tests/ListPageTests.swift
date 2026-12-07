import AppKit
import Testing

@testable import E05Lib

@Suite("ListPaneView search")
@MainActor
struct ListPageSearchTests {
  private func search(_ page: ListPaneView, for text: String) {
    page.searchField.stringValue = text
    _ = (page.searchField.target as? NSObject)?.perform(page.searchField.action)
  }

  @Test("the search field narrows the history to matching pages, under their day")
  func history() throws {
    let history = BrowsingHistory(inMemory: true)
    history.recordVisit(url: "https://github.com/a", title: "Repo")
    history.recordVisit(url: "https://example.com", title: "Example")
    let page = ListPaneView(history: history)
    let list = try #require(page.historyList)

    search(page, for: "github")
    // The "Today" header and the one page.
    #expect(list.numberOfRows(in: NSTableView()) == 2)

    search(page, for: "")
    #expect(list.numberOfRows(in: NSTableView()) == 3)
  }

  @Test("a search lists matching bookmarks flat, out of their folders")
  func bookmarks() throws {
    let bookmarks = Bookmarks(databasePath: ":memory:")
    let folder = try #require(bookmarks.createFolder(title: "Work", parentId: nil))
    _ = bookmarks.add(url: "https://github.com/a", title: "Repo", parentId: folder)
    _ = bookmarks.add(url: "https://example.com", title: "Example")
    let page = ListPaneView(bookmarks: bookmarks)
    let list = try #require(page.bookmarksList)

    search(page, for: "repo")
    #expect(list.outlineView(NSOutlineView(), numberOfChildrenOfItem: nil) == 1)
  }
}

@Suite("PaneContainerViewController.firstPane")
struct FirstPaneTests {
  private let workspaces = [["a1", "b1"], ["a2"], ["b3", "a3"]]

  private func first(_ prefix: Character, from start: Int) -> String? {
    PaneContainerViewController.firstPane(in: workspaces, startingAt: start) {
      $0.first == prefix
    }
  }

  @Test("the focused workspace is looked through first")
  func focusedFirst() {
    #expect(first("a", from: 2) == "a3")
    #expect(first("b", from: 2) == "b3")
  }

  @Test("then the others, in order")
  func othersInOrder() {
    #expect(first("b", from: 1) == "b1")
    #expect(first("a", from: 1) == "a2")
  }

  @Test("no match: nothing to focus")
  func none() {
    #expect(first("c", from: 0) == nil)
  }

  @Test("a focus index out of range looks through every workspace")
  func outOfRange() {
    #expect(first("b", from: 9) == "b1")
  }
}
