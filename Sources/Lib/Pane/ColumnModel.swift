import AppKit

/// A column's width as a share of its workspace's width, kept as a share
/// rather than points so it follows the window. A drag leaves any share;
/// the cycle, the width actions and the layouts pick from ``presets``.
public struct ColumnWidthFraction: Hashable, Sendable {
  public let value: CGFloat

  public init(_ value: CGFloat) {
    self.value = min(max(value, 0), 1)
  }

  public static let full = Self(1)
  public static let twoThirds = Self(2.0 / 3)
  public static let half = Self(1.0 / 2)
  public static let third = Self(1.0 / 3)

  /// Largest first: the order the cycle steps through.
  public static let presets: [Self] = [.full, .twoThirds, .half, .third]

  private static let presetLabels: [Self: String] = [
    .full: "1", .twoThirds: "2/3", .half: "1/2", .third: "1/3",
  ]

  /// "1/2" for a preset, a percentage for any other share.
  public var label: String {
    Self.presetLabels[self] ?? "\(Int((value * 100).rounded()))%"
  }

  /// The largest preset below this share, wrapping from the smallest back
  /// to the whole.
  public var next: Self {
    Self.presets.first { $0.value < value } ?? .full
  }
}

/// A preset is saved as the fraction it reads as, so a saved session reads
/// the same in a build that knows only the presets; any other share as a
/// number.
extension ColumnWidthFraction: Codable {
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let label = try? container.decode(String.self) {
      guard let preset = Self.presetLabels.first(where: { $0.value == label })?.key else {
        throw DecodingError.dataCorruptedError(
          in: container, debugDescription: "Unknown width fraction \(label)")
      }
      self = preset
    } else {
      self.init(CGFloat(try container.decode(Double.self)))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    if let label = Self.presetLabels[self] {
      try container.encode(label)
    } else {
      try container.encode(Double(value))
    }
  }
}

/// Shares for a run of neighbouring columns, left to right. Each adds up
/// to the whole window, so the run fills the screen when it starts at the
/// leading edge.
public enum ColumnLayout: String, CaseIterable, Sendable {
  case halves = "1:1"
  case thirds = "1:1:1"
  case thirdThenTwoThirds = "1:2"
  case twoThirdsThenThird = "2:1"

  public var fractions: [ColumnWidthFraction] {
    switch self {
    case .halves: [.half, .half]
    case .thirds: [.third, .third, .third]
    case .thirdThenTwoThirds: [.third, .twoThirds]
    case .twoThirdsThenThird: [.twoThirds, .third]
    }
  }
}

/// A column in the horizontal scroll container, holding one or more vertically-stacked panes.
@MainActor
public final class ColumnModel {
  /// Stable identity across reloads — also persisted through
  /// `SessionState.ColumnState.id` so the sidebar's `collapsedIds`
  /// set survives a save/restore round-trip.
  public let id: ULID
  public var panes: [PaneModel]
  public var focusedPaneIndex: Int = 0

  /// Width constraint for the column's container view. Created at
  /// `required - 1` priority so the minimum-width floor below wins
  /// when the requested constant is below the floor; this constraint
  /// then expresses the column's preferred width.
  public var widthConstraint: NSLayoutConstraint?
  /// Minimum-width floor enforced by Auto Layout regardless of which
  /// path writes to `widthConstraint.constant`. Deactivated by the fold
  /// path so the 30pt folded strip is allowed; reactivated on unfold.
  public var minimumWidthConstraint: NSLayoutConstraint?
  /// Height constraint pinning the column to its hosting workspace's
  /// stack view, with the constant set to `-(outerMargin * 2)` so the
  /// outer perimeter reserves room on top and bottom. Held weakly
  /// because the constraint is owned by the active layout, not by
  /// this model. Live-updating the gap rewrites `constant` through
  /// this reference.
  public weak var heightPin: NSLayoutConstraint?
  /// The share of its workspace's width the column takes. The constant on
  /// ``widthConstraint`` is this resolved against the workspace, so the
  /// fraction is what is kept; the points follow from it.
  public var widthFraction: ColumnWidthFraction = .half
  /// Set while the column's width is animating in from zero (a new column,
  /// an undone close), so resolving the workspace's widths leaves that
  /// constant to the animation. The animation resolves it when it ends.
  var isAnimatingWidth = false
  /// Counts the width slides the column has been given, so a slide that
  /// ends after a newer one began leaves the column to the newer one.
  var widthSlide = 0

  /// Whether the column is folded (collapsed to a narrow strip showing
  /// only its title). ``widthFraction`` keeps the share it unfolds to.
  public var isFolded: Bool = false
  /// Counts the folds and unfolds, so an unfold that ends after the column
  /// was folded again leaves its panes hidden. Not ``widthSlide``: a width
  /// slide begun while the column unfolds does not show the panes itself.
  var foldTurns = 0
  /// The width the column gets, not the one it asks for: a constant below
  /// the floor is lifted to it by Auto Layout (fold turns the floor off
  /// for its strip).
  public var laidOutWidth: CGFloat? {
    guard let width = widthConstraint?.constant else { return nil }
    guard let floor = minimumWidthConstraint, floor.isActive else { return width }
    return max(width, floor.constant)
  }

  /// Whether the column is pinned: lifted out of the horizontal scroll
  /// flow into a fixed leading overlay so it stays on screen while the
  /// other columns scroll *under* it (CSS `position: sticky`). At most
  /// one column per workspace is pinned. A pinned column still resizes
  /// and folds, but no wider than two thirds: its width is the leading
  /// reserve the scrolling columns sit beside. The `heightPin` to the stack is
  /// swapped for an overlay top/bottom pin in `pinColumn`, and
  /// `unpinColumn` puts it back in the stack.
  /// Persisted across session restore via `SessionState.ColumnState.isPinned`.
  public var isPinned: Bool = false
  /// Overlay top / bottom / leading constraints active only while
  /// `isPinned`. Held so `unpinColumn` can deactivate them before the
  /// column rejoins the scrolling stack.
  var pinConstraints: [NSLayoutConstraint] = []
  /// The leading overlay constraint among `pinConstraints`, kept
  /// separately so its `constant` can track the sidebar's leading
  /// inset as the sidebar reveals / hides.
  var pinLeadingConstraint: NSLayoutConstraint?
  /// Resize handle pinned to the column's trailing edge while pinned, so
  /// a pinned column can be dragged wider / narrower in place. Held so
  /// unpin / teardown can remove it from the overlay.
  var pinResizeHandle: PaneResizeHandle?

  /// Vertical stack view holding the pane terminal views.
  public let containerView: NSStackView = {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.spacing = 0  // vertical resize handles serve as spacing
    stack.distribution = .fill
    // Keep hidden panes in the arrangedSubviews when folded so
    // `equalHeightConstraints` between pane hosts stay intact for
    // unfold (the alternative — auto-detach + reattach — would risk
    // dropping those user-managed constraints because AppKit only
    // re-derives the stack's own auto-pins). The intrinsic-width
    // leak this introduces (pane subtree at required compression
    // resistance raising the stack floor) is contained by the fold
    // path as a pair: cv pins sit one priority notch below the
    // column's `widthConstraint` so they yield when the fold path
    // promotes `widthConstraint` to `.required` (see the cv pin
    // priority in `+Panes.swift`), and the cv hosts are themselves
    // `isHidden` during the fold so the residual overflow never
    // renders. Removing either half breaks the fold strip.
    stack.detachesHiddenViews = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
  }()

  /// Height constraints tying each pane after the first to the first:
  /// equal, or in the proportions of ``paneHeights``.
  var equalHeightConstraints: [NSLayoutConstraint] = []
  /// Each pane's height in proportion to the others, by pane id, once the
  /// heights have been set unevenly; empty while the column divides
  /// evenly. Kept apart from the constraints so the proportions outlive a
  /// rebuild of the column, which a pane leaving or moving causes.
  var paneHeights: [ULID: CGFloat] = [:]

  /// Vertical-text label shown when the column is folded.
  public let foldedLabelView: FoldedLabelView = {
    let label = FoldedLabelView()
    label.translatesAutoresizingMaskIntoConstraints = false
    label.isHidden = true
    return label
  }()

  /// Keeps `foldedLabelView.layer.cornerRadius` in sync with the
  /// active `CornerRadiusPreset`. Without this observer the folded
  /// strip kept the OS default (no rounding) and visibly diverged
  /// from the rest of the pane chrome after a preset change. Held
  /// as a stored property so the listener stays registered for the
  /// column's lifetime; the observer unregisters itself in `deinit`.
  private let foldedLabelCornerObserver: SurfaceCornerObserver

  public var focusedPane: PaneModel? {
    panes[safe: focusedPaneIndex]
  }

  public init(pane: PaneModel, id: ULID = ULID()) {
    self.id = id
    self.panes = [pane]
    self.foldedLabelCornerObserver = SurfaceCornerObserver(applyingTo: foldedLabelView)
  }
}
