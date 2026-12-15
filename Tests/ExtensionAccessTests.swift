import Testing
import WebKit

@testable import E05Lib

/// The install prompt's body names what `activate` will grant.
@Suite("ExtensionAccess.summary")
@MainActor
struct ExtensionAccessTests {
  private func patterns(_ strings: String...) throws -> [WKWebExtension.MatchPattern] {
    try strings.map { try WKWebExtension.MatchPattern(string: $0) }
  }

  @Test("an all-sites pattern reads as all websites, ahead of the permissions")
  func allSites() throws {
    let access = ExtensionAccess(
      permissions: ["tabs", "storage"], sites: try patterns("*://*/*", "https://a.example/*"))
    #expect(
      access.summary
        == "It will be able to:\n• Read and change your data on all websites\n• Use storage, tabs")
  }

  @Test("specific sites are named, past five as a count")
  func someSites() throws {
    let access = ExtensionAccess(
      permissions: [],
      sites: try patterns(
        "https://f.example/*", "https://a.example/*", "https://b.example/*",
        "https://c.example/*", "https://d.example/*", "https://e.example/*"))
    #expect(
      access.summary
        == "It will be able to:\n• Read and change your data on a.example, b.example, c.example, d.example, e.example and 1 more"
    )
  }

  @Test("nothing asked reads as such")
  func nothing() {
    #expect(
      ExtensionAccess(permissions: [], sites: []).summary == "It asks for no special access.")
  }
}
