import Foundation
import Testing

@testable import E05Lib

/// `navigate(to:)` launches packages instead of listing them, and the
/// choice rests on `FinderPaneView.isPackage`.
@Suite("FinderPaneView.isPackage")
struct FinderPackageTests {
  @Test("an .app directory is a package and a plain folder is not")
  func appIsPackage() throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("e05-package-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = dir.appendingPathComponent("Some.app")
    let folder = dir.appendingPathComponent("Some")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    #expect(FinderPaneView.isPackage(app))
    #expect(!FinderPaneView.isPackage(folder))
  }
}
