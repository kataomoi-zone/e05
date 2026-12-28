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

  @Test("a dragged width's share resolves back to that width", arguments: [CGFloat(1), 2])
  func fractionRoundTrips(scale: CGFloat) throws {
    // Every width on the device-pixel grid, as laid-out widths are: a
    // share computed without care comes back a pixel short on many.
    for dragged in stride(from: CGFloat(200), to: 1160, by: 1 / scale) {
      let fraction = try #require(
        PaneContainerViewController.columnFraction(
          width: dragged, baseWidth: 1180, perimeter: 6, handle: 6, scale: scale))
      #expect(width(fraction, base: 1180, scale: scale) == dragged)
    }
  }
}

@Suite("ColumnWidthFraction")
struct ColumnWidthFractionTests {
  @Test("the cycle steps down through the presets and wraps to the whole")
  func cycleOrder() {
    #expect(ColumnWidthFraction.full.next == .twoThirds)
    #expect(ColumnWidthFraction.twoThirds.next == .half)
    #expect(ColumnWidthFraction.half.next == .third)
    #expect(ColumnWidthFraction.third.next == .full)
  }

  @Test("a dragged share steps to the preset below it")
  func cycleFromDragged() {
    #expect(ColumnWidthFraction(0.6).next == .half)
    #expect(ColumnWidthFraction(0.9).next == .twoThirds)
    #expect(ColumnWidthFraction(0.2).next == .full)
  }

  @Test("a preset is saved as the fraction it reads as, any other share as a number")
  func encoding() throws {
    let shares = [ColumnWidthFraction.twoThirds, ColumnWidthFraction(0.25)]
    let data = try JSONEncoder().encode(shares)
    #expect(String(decoding: data, as: UTF8.self) == #"["2\/3",0.25]"#)
    #expect(try JSONDecoder().decode([ColumnWidthFraction].self, from: data) == shares)
  }

  @Test("an unknown fraction fails to decode")
  func unknownLabel() {
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode([ColumnWidthFraction].self, from: Data(#"["3/4"]"#.utf8))
    }
  }

  @Test("labels")
  func labels() {
    #expect(ColumnWidthFraction.half.label == "1/2")
    #expect(ColumnWidthFraction(0.625).label == "63%")
  }
}

@Suite("PaneContainerViewController.draggedWidth")
struct DraggedWidthTests {
  /// The plan's 1440pt window, sidebar pinned, no drawer.
  private let roomy: [(fraction: ColumnWidthFraction, width: CGFloat)] = [
    (.full, 1168), (.twoThirds, 776), (.half, 581), (.third, 385),
  ]

  private func drag(
    _ requested: CGFloat, minimum: CGFloat = 200, maximum: CGFloat = 1168,
    _ presets: [(fraction: ColumnWidthFraction, width: CGFloat)]? = nil
  ) -> (preset: ColumnWidthFraction?, width: CGFloat)? {
    PaneContainerViewController.draggedWidth(
      requestedWidth: requested, minimumWidth: minimum, maximumWidth: maximum,
      presets: presets ?? roomy, snapDistance: 12)
  }

  @Test("the width follows the pointer away from the presets")
  func follows() {
    #expect(drag(700)?.preset == nil)
    #expect(drag(700)?.width == 700)
    #expect(drag(470)?.width == 470)
  }

  @Test("near a preset the width is held at it")
  func snaps() {
    #expect(drag(770)?.preset == .twoThirds)
    #expect(drag(770)?.width == 776)
    #expect(drag(593)?.preset == .half)
    #expect(drag(594)?.preset == nil)
  }

  @Test("the width stays between the bounds")
  func clamps() {
    #expect(drag(50)?.width == 200)
    #expect(drag(2000)?.preset == .full)
    #expect(drag(2000, maximum: 776)?.preset == .twoThirds)
    #expect(drag(900, maximum: 850)?.width == 850)
  }

  @Test("a preset below the minimum does not pull the width past it")
  func minimumHolds() {
    #expect(drag(585, minimum: 656)?.width == 656)
    #expect(drag(585, minimum: 656)?.preset == nil)
  }

  @Test("crossed bounds leave the column alone")
  func nothingFits() {
    #expect(drag(600, minimum: 1200) == nil)
  }

  @Test("presets the floor squeezed together land on the largest")
  func tiesGoToLargest() {
    let squeezed: [(fraction: ColumnWidthFraction, width: CGFloat)] = [
      (.full, 775), (.twoThirds, 514), (.half, 320), (.third, 320),
    ]
    #expect(drag(315, squeezed)?.preset == .half)
  }
}

@Suite("PaneContainerViewController.columnResizeTarget")
@MainActor
struct ColumnResizeTargetTests {
  private let columns = (0..<3).map { _ in
    ColumnModel(pane: PaneModel(address: .blankBrowser, ghosttyApp: nil))
  }

  private func target(grip: Int, focus: Int) -> (index: Int?, pullsLeadingEdge: Bool)? {
    PaneContainerViewController.columnResizeTarget(
      grippedBy: columns[grip], focused: columns[focus], in: columns
    ).map { found in
      (columns.firstIndex { $0 === found.column }, found.pullsLeadingEdge)
    }
  }

  @Test("a divider left of the focused column pulls its leading edge")
  func leadingEdge() {
    #expect(target(grip: 1, focus: 2)?.index == 2)
    #expect(target(grip: 1, focus: 2)?.pullsLeadingEdge == true)
  }

  @Test("the focused column's own divider and those past it pull its trailing edge")
  func trailingEdge() {
    #expect(target(grip: 1, focus: 1)?.index == 1)
    #expect(target(grip: 1, focus: 1)?.pullsLeadingEdge == false)
    #expect(target(grip: 2, focus: 0)?.index == 0)
    #expect(target(grip: 2, focus: 0)?.pullsLeadingEdge == false)
  }

  @Test("a focused column that is folded or pinned leaves the drag to the divider's own")
  func fallsBack() {
    columns[2].isFolded = true
    #expect(target(grip: 1, focus: 2)?.index == 1)
    #expect(target(grip: 2, focus: 2) == nil)
    columns[0].isPinned = true
    #expect(target(grip: 1, focus: 0)?.index == 1)
    #expect(target(grip: 1, focus: 0)?.pullsLeadingEdge == false)
  }
}

@Suite("PaneContainerViewController.ColumnDrag.scrollX")
struct ColumnDragScrollTests {
  private var drag = PaneContainerViewController.ColumnDrag(
    startWidth: 500, pullsLeadingEdge: true)

  /// A 1000pt view behind a 200pt sidebar.
  private func range(content: CGFloat) -> ClosedRange<CGFloat> {
    PaneContainerViewController.scrollRange(
      visibleWidth: 1000, contentWidth: content, insetLeft: 200, insetRight: 0)
  }

  @Test("the scroll follows the width, so the far edge holds still")
  mutating func follows() {
    #expect(drag.scrollX(from: 100, widthChange: 50, within: range(content: 1500)) == 150)
  }

  @Test("a pull past the leading end comes back the way it went")
  mutating func leadingEnd() {
    #expect(drag.scrollX(from: -150, widthChange: -120, within: range(content: 1200)) == -200)
    #expect(drag.scrollX(from: -200, widthChange: 70, within: range(content: 1270)) == -200)
    #expect(drag.scrollX(from: -200, widthChange: 50, within: range(content: 1320)) == -150)
  }

  @Test("a strip that fits scrolls only once it outgrows the window, and back")
  mutating func fits() {
    #expect(drag.scrollX(from: -200, widthChange: 50, within: range(content: 600)) == -200)
    #expect(drag.scrollX(from: -200, widthChange: 250, within: range(content: 850)) == -150)
    #expect(drag.scrollX(from: -150, widthChange: -300, within: range(content: 550)) == -200)
  }

  @Test("a scroll from elsewhere during the drag is kept")
  mutating func movedMeanwhile() {
    #expect(drag.scrollX(from: 100, widthChange: 50, within: range(content: 1500)) == 150)
    #expect(drag.scrollX(from: 400, widthChange: 10, within: range(content: 1510)) == 410)
  }
}

@Suite("ColumnLayout")
struct ColumnLayoutTests {
  @Test("every layout adds up to the whole window")
  func fillsWindow() {
    for layout in ColumnLayout.allCases {
      let sum = layout.fractions.reduce(0) { $0 + $1.value }
      #expect(abs(sum - 1) < 1e-9, "\(layout.rawValue)")
    }
  }
}

@Suite("PaneContainerViewController.layoutRun")
struct LayoutRunTests {
  final class Column {
    let name: String
    var isFolded = false
    init(_ name: String) { self.name = name }
  }

  private let order = ["a", "b", "c", "d"].map(Column.init)

  private func run(_ count: Int, from start: Int) -> [String]? {
    PaneContainerViewController.layoutRun(
      count: count, from: order[start], in: order, isFolded: \.isFolded
    )?.map(\.name)
  }

  @Test("the run starts at the given column")
  func startsAtColumn() {
    #expect(run(2, from: 1) == ["b", "c"])
    #expect(run(3, from: 0) == ["a", "b", "c"])
  }

  @Test("near the trailing end the run is pulled back to keep its count")
  func pulledBack() {
    #expect(run(2, from: 3) == ["c", "d"])
    #expect(run(3, from: 2) == ["b", "c", "d"])
  }

  @Test("too few columns: no run")
  func tooFew() {
    let two = Array(order.prefix(2))
    #expect(
      PaneContainerViewController.layoutRun(
        count: 3, from: two[0], in: two, isFolded: \.isFolded) == nil)
  }

  @Test("a folded column in the run blocks it")
  func foldedBlocks() {
    order[2].isFolded = true
    defer { order[2].isFolded = false }
    #expect(run(2, from: 1) == nil)
    #expect(run(2, from: 0) == ["a", "b"])
  }
}

@Suite("PaneContainerViewController.paneLayoutHeights")
struct PaneLayoutHeightsTests {
  private func heights(
    _ current: [CGFloat], run: [Int], _ fractions: [CGFloat], minimum: CGFloat = 50
  ) -> [CGFloat]? {
    PaneContainerViewController.paneLayoutHeights(
      current, run: run, fractions: fractions, minimum: minimum)
  }

  @Test("the run's combined height is shared out in the layout's proportions")
  func sharesRun() {
    #expect(heights([200, 400], run: [0, 1], [1.0 / 2, 1.0 / 2]) == [300, 300])
    #expect(heights([300, 300], run: [0, 1], [2.0 / 3, 1.0 / 3]) == [400, 200])
  }

  @Test("panes outside the run keep their heights")
  func leavesOthers() {
    #expect(
      heights([100, 200, 400, 300], run: [1, 2], [1.0 / 2, 1.0 / 2]) == [100, 300, 300, 300])
  }

  @Test("a pane pushed below the minimum blocks the layout")
  func minimumBlocks() {
    #expect(heights([60, 60], run: [0, 1], [2.0 / 3, 1.0 / 3]) == nil)
  }
}

@Suite("PaneContainerViewController.tradedWidths")
struct TradedWidthsTests {
  private func trade(
    _ leading: CGFloat, _ trailing: CGFloat, travel: CGFloat, maximum: CGFloat = 2000,
    scale: CGFloat = 1
  ) -> (leading: CGFloat, trailing: CGFloat)? {
    PaneContainerViewController.tradedWidths(
      startLeading: leading, startTrailing: trailing, travel: travel, minimum: 200,
      maximum: maximum, snapDistance: 12, scale: scale)
  }

  @Test("the pair's sum holds while the divider follows the pointer")
  func holdsSum() throws {
    let traded = try #require(trade(581, 581, travel: -40))
    #expect(traded.leading == 541)
    #expect(traded.trailing == 621)
  }

  @Test("near 1:2, 1:1 or 2:1 the split is held there")
  func snapsToSplits() throws {
    #expect(try #require(trade(500, 700, travel: 95)).leading == 600)
    #expect(try #require(trade(600, 600, travel: -190)).leading == 400)
    #expect(try #require(trade(600, 600, travel: 30)).leading == 630)
  }

  @Test("each side keeps the minimum")
  func keepsMinimum() throws {
    let traded = try #require(trade(400, 400, travel: 500))
    #expect(traded.leading == 600)
    #expect(traded.trailing == 200)
  }

  @Test("neither side grows past the whole window")
  func keepsMaximum() throws {
    let traded = try #require(trade(1168, 1168, travel: 300, maximum: 1168))
    #expect(traded.leading == 1168)
    #expect(traded.trailing == 1168)
  }

  @Test("a split outside the bounds does not pull a side past them")
  func snapStaysInBounds() throws {
    // 1:2 of 580 sits at 193.3, below the 200 minimum and within the snap
    // distance of it.
    let traded = try #require(trade(290, 290, travel: -200))
    #expect(traded.leading == 200)
    #expect(traded.trailing == 380)
  }

  @Test("the split lands on a device pixel")
  func pixelGrid() throws {
    let traded = try #require(trade(581, 581, travel: 33.3, scale: 2))
    #expect(traded.leading == 614)
    #expect(traded.leading + traded.trailing == 1162)
  }

  @Test("a pair too narrow for two minimums is left alone")
  func tooNarrow() {
    #expect(trade(150, 200, travel: 10) == nil)
  }
}
