import Foundation
import Testing

@testable import E05Lib

@Suite("PaneContainerViewController.columnScrollTargetX")
struct ColumnScrollTargetTests {
  /// Defaults model a 1000pt viewport holding 3000pt of columns, no
  /// sidebar inset, and the 6pt inter-column gap. The 400pt column at
  /// minX 1000 sits one viewport-width into the content.
  private func target(
    mode: PaneContainerViewController.ColumnScrollMode,
    currentX: CGFloat = 0,
    columnMinX: CGFloat,
    columnWidth: CGFloat,
    visibleWidth: CGFloat = 1000,
    contentWidth: CGFloat = 3000,
    insetLeft: CGFloat = 0,
    insetRight: CGFloat = 0,
    gap: CGFloat = 6
  ) -> CGFloat? {
    PaneContainerViewController.columnScrollTargetX(
      mode: mode, currentX: currentX, columnMinX: columnMinX,
      columnWidth: columnWidth, visibleWidth: visibleWidth,
      contentWidth: contentWidth, insetLeft: insetLeft,
      insetRight: insetRight, gap: gap)
  }

  @Test("whole content fits: no scroll for any mode")
  func contentFitsIsNoOp() {
    let modes: [PaneContainerViewController.ColumnScrollMode] = [
      .frameIn, .alignLeft, .alignRight, .center, .settle,
    ]
    for mode in modes {
      #expect(target(mode: mode, columnMinX: 0, columnWidth: 400, contentWidth: 900) == nil)
    }
  }

  @Test("frame-in leaves an already-visible column untouched")
  func frameInAlreadyVisible() {
    #expect(target(mode: .frameIn, currentX: 994, columnMinX: 1000, columnWidth: 400) == nil)
  }

  @Test("frame-in scrolls right just enough when the column overflows the right edge")
  func frameInOverflowRight() {
    #expect(target(mode: .frameIn, currentX: 0, columnMinX: 1000, columnWidth: 400) == 406)
  }

  @Test("frame-in scrolls left just enough when the column overflows the left edge")
  func frameInOverflowLeft() {
    #expect(target(mode: .frameIn, currentX: 2000, columnMinX: 1000, columnWidth: 400) == 994)
  }

  @Test("frame-in pins the leading edge (with the full gap) for a column wider than the viewport")
  func frameInWiderThanViewport() {
    // Oversized columns can't fit either way, so they keep the full 6pt
    // gutter rather than kissing the viewport edge: 1000 - 0 - 6.
    #expect(target(mode: .frameIn, currentX: 0, columnMinX: 1000, columnWidth: 1200) == 994)
  }

  @Test("frame-in breaks an equal-distance tie toward the leading edge")
  func frameInTieGoesLeft() {
    // A 992pt column plus its 4pt padding on each side spans exactly the
    // 1000pt band, so overflowing the right edge from currentX 0 leaves
    // identical left/right correction distances.
    #expect(target(mode: .frameIn, currentX: 0, columnMinX: 1000, columnWidth: 992) == 996)
  }

  @Test("align-left seats the column against the leading edge regardless of current scroll")
  func alignLeft() {
    #expect(target(mode: .alignLeft, currentX: 500, columnMinX: 1000, columnWidth: 400) == 994)
  }

  @Test("align-right seats the column against the trailing edge regardless of current scroll")
  func alignRight() {
    #expect(target(mode: .alignRight, currentX: 500, columnMinX: 1000, columnWidth: 400) == 406)
  }

  @Test("center places the column at the post-inset midpoint")
  func center() {
    #expect(target(mode: .center, columnMinX: 1000, columnWidth: 400) == 700)
  }

  @Test("center pins an oversized column to the leading edge keeping the full gap")
  func centerOversizedFlushesLeft() {
    #expect(target(mode: .center, columnMinX: 1000, columnWidth: 1200) == 994)
  }

  @Test("the target is clamped to the maximum scroll origin")
  func clampsToMax() {
    #expect(
      target(mode: .alignRight, columnMinX: 2900, columnWidth: 400, contentWidth: 3300) == 2300)
  }

  @Test("the target is clamped to the minimum scroll origin")
  func clampsToMin() {
    #expect(target(mode: .alignLeft, columnMinX: 0, columnWidth: 400) == 0)
  }

  @Test("the sidebar inset shifts the leading-edge alignment")
  func honoursLeftInset() {
    #expect(target(mode: .alignLeft, columnMinX: 1000, columnWidth: 400, insetLeft: 50) == 944)
  }

  @Test("frame-in resolves the leading edge against the post-inset band")
  func frameInHonoursLeftInset() {
    // The most common real path: a pinned sidebar reserves a 60pt left
    // inset and the focused column sits off the left of the band, so
    // frame-in seats it at columnMinX - insetLeft - gap = 1000 - 60 - 6.
    #expect(
      target(mode: .frameIn, currentX: 2000, columnMinX: 1000, columnWidth: 400, insetLeft: 60)
        == 934)
  }

  @Test("align-right resolves the trailing edge against the right inset")
  func alignRightHonoursRightInset() {
    // The visible band's right edge is `visibleWidth - insetRight`, so a
    // 40pt right inset pulls the trailing-edge seat in by that much:
    // 1000 + 400 + 6 - (1000 - 40).
    #expect(
      target(mode: .alignRight, columnMinX: 1000, columnWidth: 400, insetRight: 40) == 446)
  }

  @Test("frame-in treats a column inside the doubly-inset band as visible")
  func frameInBothInsetsAlreadyVisible() {
    // Insets on both sides shrink the band to 900pt; the column at
    // [1000, 1400] with 6pt padding fits inside the band [750, 1650]
    // when scrolled to 700, so frame-in leaves it be.
    #expect(
      target(
        mode: .frameIn, currentX: 700, columnMinX: 1000, columnWidth: 400,
        insetLeft: 50, insetRight: 50) == nil)
  }

  // MARK: - settle

  @Test("settle leaves a seated column alone")
  func settleAlreadySeated() {
    #expect(target(mode: .settle, currentX: 700, columnMinX: 1000, columnWidth: 400) == nil)
  }

  @Test("settle rounds a narrow column back the same way frame-in fits it")
  func settleMatchesFrameInWhenNarrow() {
    // The separate case exists for the oversized column; for anything
    // that fits, settle must not invent a second answer.
    for currentX in stride(from: CGFloat(0), through: 2000, by: 250) {
      for width in [CGFloat(200), 400, 900] {
        #expect(
          target(mode: .settle, currentX: currentX, columnMinX: 1000, columnWidth: width)
            == target(mode: .frameIn, currentX: currentX, columnMinX: 1000, columnWidth: width),
          "settle and frame-in disagree at currentX \(currentX), width \(width)")
      }
    }
  }

  @Test("settle leaves a scroll inside an oversized column untouched")
  func settleOversizedKeepsPosition() {
    // The column spans [1000, 2200] against a 1000pt viewport. Origins
    // from 1000 (leading edge flush) to 1200 (trailing edge flush) all
    // have it covering the whole band, so scrolling through its far side
    // has to survive the settle — this is what frame-in gets wrong, and
    // the reason for the extra case.
    for currentX in [CGFloat(1000), 1100, 1200] {
      #expect(
        target(mode: .settle, currentX: currentX, columnMinX: 1000, columnWidth: 1200) == nil,
        "settle moved an oversized column at currentX \(currentX)")
    }
    // Frame-in, by contrast, drags every one of those back to the leading edge.
    #expect(target(mode: .frameIn, currentX: 1100, columnMinX: 1000, columnWidth: 1200) == 994)
  }

  @Test("settle pulls an oversized column back once an edge comes into the band")
  func settleOversizedFlushesNearestEdge() {
    // Scrolled past the trailing edge: seat it there rather than dragging
    // all the way back to the column's start.
    #expect(target(mode: .settle, currentX: 1400, columnMinX: 1000, columnWidth: 1200) == 1200)
    // Scrolled before the leading edge: seat that edge instead.
    #expect(target(mode: .settle, currentX: 800, columnMinX: 1000, columnWidth: 1200) == 1000)
  }

  @Test("settle seats against the post-inset band")
  func settleHonoursInsets() {
    // A 60pt sidebar and a 40pt trailing inset shrink the band to 900pt,
    // which seats the 400pt column at minX 1000 across origins
    // [trailing 446, leading 934]. Every `.settle` case above runs with
    // both insets at zero, where a swapped bound would still pass.
    func settle(_ currentX: CGFloat) -> CGFloat? {
      target(
        mode: .settle, currentX: currentX, columnMinX: 1000, columnWidth: 400,
        insetLeft: 60, insetRight: 40)
    }
    #expect(settle(700) == nil)
    #expect(settle(300) == 446)
    #expect(settle(1200) == 934)
  }

  @Test("settle never answers with the origin it was handed")
  func settleNeverReturnsANoOp() {
    // Non-nil is what tells the caller to scroll, so a target equal to
    // `currentX` queues a tween to where the view already is — and a
    // hover resting on a seated column would start one on every check.
    // The clamp is where one could come from, so this sweeps a column at
    // each end of the content as well as the middle.
    for insetLeft in [CGFloat(0), 60] {
      for insetRight in [CGFloat(0), 40] {
        for width in [CGFloat(200), 400, 900, 1200, 2400] {
          for columnMinX in [CGFloat(6), 1000, 3000 - 6 - width] {
            for currentX in stride(from: CGFloat(-100), through: 2100, by: 50) {
              guard
                let x = target(
                  mode: .settle, currentX: currentX, columnMinX: columnMinX,
                  columnWidth: width, insetLeft: insetLeft, insetRight: insetRight)
              else { continue }
              #expect(
                x != currentX,
                """
                settle returned its own input at currentX \(currentX), \
                minX \(columnMinX), width \(width), insets \(insetLeft)/\(insetRight)
                """)
            }
          }
        }
      }
    }
  }

  @Test("settling a settled scroll moves nothing")
  func settleIsIdempotent() {
    // Hover re-arms its check whenever the origin moves, so a settle
    // landing somewhere that would settle again gives the next check a
    // reason to scroll, and the one after that, without the pointer ever
    // moving.
    for width in [CGFloat(400), 900, 1200, 2400] {
      for currentX in stride(from: CGFloat(0), through: 2400, by: 120) {
        guard
          let once = target(
            mode: .settle, currentX: currentX, columnMinX: 1000, columnWidth: width)
        else { continue }
        #expect(
          target(mode: .settle, currentX: once, columnMinX: 1000, columnWidth: width) == nil,
          "settle moved again from \(once) for width \(width)")
      }
    }
  }
}

@Suite("PaneContainerViewController scroll anchor")
struct ScrollAnchorTests {
  /// Three 400pt columns behind a 6pt perimeter, with 6pt handles.
  private let columns: [(id: String, frame: CGRect)] = [
    ("a", CGRect(x: 6, y: 0, width: 400, height: 100)),
    ("b", CGRect(x: 412, y: 0, width: 400, height: 100)),
    ("c", CGRect(x: 818, y: 0, width: 400, height: 100)),
  ]

  private func anchor(bandMinX: CGFloat, focused: Int = 1) -> ScrollAnchor? {
    PaneContainerViewController.scrollAnchor(
      columns: columns, focusedIndex: focused, bandMinX: bandMinX, bandMaxX: bandMinX + 600)
  }

  @Test("the band starting in the gap anchors to the column after it")
  func gapAnchorsToNextColumn() {
    #expect(anchor(bandMinX: 408) == ScrollAnchor(columnId: "b", offset: -4, focusSeated: true))
  }

  @Test("the band starting inside a column anchors to that column")
  func insideAnchorsToColumn() {
    #expect(anchor(bandMinX: 106)?.columnId == "a")
    #expect(anchor(bandMinX: 106)?.offset == 100)
  }

  @Test("a focused column past the band is not seated")
  func focusOutsideBand() {
    #expect(anchor(bandMinX: 0, focused: 2)?.focusSeated == false)
    #expect(anchor(bandMinX: 0, focused: 0)?.focusSeated == true)
  }

  @Test("no columns, no anchor")
  func empty() {
    #expect(
      PaneContainerViewController.scrollAnchor(
        columns: [], focusedIndex: 0, bandMinX: 0, bandMaxX: 600) == nil)
  }

  @Test("the band comes back the same distance from its column after a resize")
  func resolvesAgainstMovedColumn() {
    let a = ScrollAnchor(columnId: "b", offset: -4, focusSeated: true)
    let moved = CGRect(x: 600, y: 0, width: 300, height: 100)
    #expect(PaneContainerViewController.bandMinX(for: a, columnFrame: moved) == 596)
  }

  @Test("an offset past a column that narrowed is held to the column")
  func offsetClampsToWidth() {
    let a = ScrollAnchor(columnId: "b", offset: 350, focusSeated: false)
    let narrowed = CGRect(x: 412, y: 0, width: 320, height: 100)
    #expect(PaneContainerViewController.bandMinX(for: a, columnFrame: narrowed) == 732)
  }
}

@Suite("PaneContainerViewController sidebar slide")
struct SidebarSlideTests {
  @Test("the ease-out curve starts and ends where the slide does, and only rises")
  func easeOutShape() {
    #expect(abs(PaneContainerViewController.easeOut(0)) < 0.0001)
    #expect(abs(PaneContainerViewController.easeOut(1) - 1) < 0.0001)
    var last: CGFloat = 0
    for step in 1...20 {
      let value = PaneContainerViewController.easeOut(CGFloat(step) / 20)
      #expect(value >= last)
      last = value
    }
    // Ease-out runs ahead of linear time.
    #expect(PaneContainerViewController.easeOut(0.5) > 0.5)
  }

  /// Two 558pt columns behind a pinned sidebar on a 1394pt clip view.
  private func origin(
    anchor: ScrollAnchor?, focused: Int = 1, widths: [CGFloat] = [558, 558]
  ) -> CGFloat {
    PaneContainerViewController.anchoredOrigin(
      anchor: anchor,
      columns: widths.enumerated().map { ("c\($0.offset)", $0.element) },
      focusedIndex: focused, perimeter: 6, handle: 6, clipWidth: 1394,
      insetLeft: 260, insetRight: 0)
  }

  @Test("a strip that fits starts at its leading end, past the sidebar")
  func fitsAtLeadingEnd() {
    let a = ScrollAnchor(columnId: "c0", offset: -6, focusSeated: true)
    #expect(origin(anchor: a) == -260)
  }

  @Test("the anchor's column keeps its distance from the band's leading edge")
  func keepsAnchor() {
    let a = ScrollAnchor(columnId: "c1", offset: -6, focusSeated: false)
    // Three columns so the strip can scroll: c1 starts at 570.
    let got = origin(anchor: a, widths: [558, 558, 558])
    #expect(abs(got - (570 - 6 - 260)) < 0.001)
  }

  @Test("no anchor: the leading end, with the focused column framed in")
  func noAnchor() {
    #expect(origin(anchor: nil, focused: 0) == -260)
  }
}
