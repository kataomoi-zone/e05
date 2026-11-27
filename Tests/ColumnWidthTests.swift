import Foundation
import Testing

@testable import E05Lib

@Suite("PaneContainerViewController.columnWidth")
struct ColumnWidthTests {
  private func width(_ fraction: CGFloat, base: CGFloat, scale: CGFloat = 1) -> CGFloat? {
    PaneContainerViewController.columnWidth(
      fraction: fraction, baseWidth: base, perimeter: 6, handle: 6, scale: scale)
  }

  /// The strip as laid out: leading perimeter, then each column with the
  /// handle after it.
  private func stripWidth(_ widths: [CGFloat]) -> CGFloat {
    6 + widths.reduce(0) { $0 + $1 + 6 }
  }

  @Test("fractions adding up to one fill the band to the pixel", arguments: [CGFloat(1), 2])
  func tilesFill(scale: CGFloat) throws {
    let base: CGFloat = 1000
    for split: [CGFloat] in [[1], [1.0 / 2, 1.0 / 2], [2.0 / 3, 1.0 / 3]] {
      let widths = try split.map { try #require(width($0, base: base, scale: scale)) }
      // Each share floors on its own, so a split can come up a pixel per
      // column short, but never long.
      #expect(stripWidth(widths) <= base)
      #expect(base - stripWidth(widths) < CGFloat(split.count) / scale)
    }
    let half = try #require(width(1.0 / 2, base: base, scale: scale))
    #expect(stripWidth([half, half]) == base)
  }

  @Test("thirds floor to a device pixel and never overflow", arguments: [CGFloat(1), 2])
  func thirdsStayInside(scale: CGFloat) throws {
    let base: CGFloat = 1001
    let third = try #require(width(1.0 / 3, base: base, scale: scale))
    #expect((third * scale).rounded() == third * scale)
    #expect(stripWidth([third, third, third]) <= base)
    #expect(base - stripWidth([third, third, third]) < 3 / scale)
  }

  @Test("the plan's 1440pt row: sidebar pinned, no drawer")
  func planTable() {
    // Base = 1440 - 260 (pinned sidebar).
    #expect(width(1, base: 1180) == 1168)
    #expect(width(2.0 / 3, base: 1180) == 776)
    #expect(width(1.0 / 2, base: 1180) == 581)
    #expect(width(1.0 / 3, base: 1180) == 385)
  }

  @Test("no band yet: nothing to resolve")
  func zeroBase() {
    #expect(width(1.0 / 2, base: 0) == nil)
    #expect(width(1.0 / 2, base: 6) == nil)
  }
}
