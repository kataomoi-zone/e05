import AppKit

/// A column's width as a share of its workspace's width. Four fixed
/// shares rather than any number: the cycle, the drag's snapping and the
/// saved session all compare them as values.
public enum ColumnWidthFraction: String, Codable, CaseIterable, Sendable {
  // Largest first: the order the cycle steps through.
  case full = "1"
  case twoThirds = "2/3"
  case half = "1/2"
  case third = "1/3"

  public var value: CGFloat {
    switch self {
    case .full: 1
    case .twoThirds: 2.0 / 3
    case .half: 1.0 / 2
    case .third: 1.0 / 3
    }
  }

  /// The next share down, wrapping from the smallest back to the whole.
  public var next: ColumnWidthFraction {
    let all = Self.allCases
    return all[(all.firstIndex(of: self)! + 1) % all.count]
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

  /// Whether the column is folded (collapsed to a narrow strip showing
  /// only its title). ``widthFraction`` keeps the share it unfolds to.
  public var isFolded: Bool = false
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
  /// and folds, but never to `.full`: its width is the leading reserve
  /// the scrolling columns sit beside. The `heightPin` to the stack is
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

  /// Equal height constraints between panes. Deactivated when user drags to resize.
  var equalHeightConstraints: [NSLayoutConstraint] = []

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
