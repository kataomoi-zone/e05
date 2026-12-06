import Testing

@testable import E05Lib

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
