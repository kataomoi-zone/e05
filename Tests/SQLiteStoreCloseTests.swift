import Foundation
import Testing

@testable import E05Lib

@Suite("SQLite stores closing")
@MainActor
struct SQLiteStoreCloseTests {
  /// Opens the named store at `path`, which writes its schema through
  /// the WAL, and returns the store's `close`.
  private func open(_ store: String, at path: String) -> () -> Void {
    switch store {
    case "history": BrowsingHistory(databasePath: path).close
    case "bookmarks": Bookmarks(databasePath: path).close
    case "downloads": DownloadsStore(databasePath: path).close
    default: InputHistoryStore(databasePath: path).close
    }
  }

  /// The WAL's size in bytes. macOS's SQLite keeps the file after the
  /// last close, emptied, rather than deleting it.
  private func walSize(_ path: String) throws -> Int {
    try FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int ?? -1
  }

  @Test(
    "closing writes the WAL back into the database",
    arguments: ["history", "bookmarks", "downloads", "input history"])
  func closeEmptiesWAL(store: String) throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("store.db").path

    let close = open(store, at: path)
    #expect(try walSize(path) > 0)
    close()
    #expect(try walSize(path) == 0)
    // A second close, as from a quit that runs twice, does nothing.
    close()
  }
}
