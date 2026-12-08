import Foundation
import Testing

@testable import E05Lib

@Suite("DownloadsPanel")
@MainActor
struct DownloadsPanelTests {
  @Test("opens for a saving download, lingers once it settles, closes when it is removed")
  func followsDownloads() throws {
    let store = DownloadsStore(inMemory: true)
    let id = store.insert(
      url: "https://example.com/a.zip", filename: "a.zip",
      destination: "/tmp/a.zip", state: DownloadState.completed.rawValue)
    _ = store.insert(
      url: "https://example.com/b.zip", filename: "", destination: "",
      state: DownloadState.completed.rawValue)
    let manager = DownloadsManager(store: store)
    let panel = DownloadsPanelView(manager: manager)

    panel.update()
    #expect(panel.isHidden, "settled downloads from before do not open it")

    let entries = manager.all()
    for entry in entries { entry.state = .downloading }
    panel.update()
    #expect(panel.shownIDs == [id], "one still waiting for its save location stays off")
    #expect(!panel.isHidden)

    try #require(entries.first { $0.id == id }).state = .completed
    panel.update()
    #expect(panel.shownIDs == [id], "a finished one stays for its Show button")

    manager.remove(id: id)
    panel.update()
    #expect(panel.shownIDs.isEmpty)
  }
}
