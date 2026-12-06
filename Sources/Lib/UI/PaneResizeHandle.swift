import AppKit

/// Thin view between panes/columns that handles drag-to-resize.
/// Transparent by default, shows indicator on hover.
@MainActor
public final class PaneResizeHandle: NSView {
  public enum Orientation {
    case horizontal  // between columns (left-right drag)
    case vertical  // between panes within a column (up-down drag)
  }

  /// Current handle thickness, driven by the ``PaneGapPreset`` the
  /// user has selected. Read at handle-creation time and re-read on
  /// the live-update fan-out (see ``PaneContainerViewController``
  /// `applyPaneGap`). Defaults to the historical 6pt when no
  /// preference is set.
  static var handleSize: CGFloat {
    PaneGapPreset.resolve(PreferencesStore.shared.preferences.paneGap).value
  }

  public let orientation: Orientation

  /// Active width (`.horizontal`) or height (`.vertical`) constraint
  /// for this handle. Held weakly because the constraint is owned by
  /// the layout; the gap preset rewrites `.constant` through this
  /// reference to drive a live update without rebuilding the handle.
  public weak var sizeConstraint: NSLayoutConstraint?

  /// Called once as a drag starts, before the first ``onDrag``. Lets the
  /// owner resolve what the gesture resizes and hold that answer for the
  /// length of the drag: focus can move while the button is down (a hover
  /// focus timer armed just before the press still fires, and the keyboard
  /// bindings keep working), and a per-delta lookup would hand the rest of
  /// the drag to whatever the focus landed on.
  public var onDragBegan: (() -> Void)?

  /// Called during drag with the delta along the resize axis.
  public var onDrag: ((_ delta: CGFloat) -> Void)?

  /// Called on a double click instead of starting a drag. Handles without
  /// one fall through to the drag, so a fast second click on a handle that
  /// has no double-click meaning still resizes rather than doing nothing.
  ///
  /// Every press past the second answers too: AppKit keeps counting a run
  /// of quick clicks, so a triple click would otherwise start a drag on a
  /// gesture the user meant as another double click, and the tremor before
  /// the button comes up would undo what the double click just did.
  public var onDoubleClick: (() -> Void)?

  /// The context menu for a right click, built when it is asked for so it
  /// reflects the layout at that moment.
  public var onMenu: (() -> NSMenu?)?

  /// Only active handles show the resize cursor and respond to drag. What
  /// makes a handle active is the owner's call — see
  /// `PaneContainerViewController.updateHandleActiveStates`.
  public var isActive: Bool = false {
    didSet { window?.invalidateCursorRects(for: self) }
  }

  private var dragStartPos: CGFloat = 0
  private var isHovering = false
  private var isDragging = false
  private var cursorPushed = false

  public init(orientation: Orientation) {
    self.orientation = orientation
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = nil
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) {
    fatalError()
  }

  private var resizeCursor: NSCursor {
    orientation == .horizontal ? .resizeLeftRight : .resizeUpDown
  }

  // MARK: - Tracking & Cursor

  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(
      NSTrackingArea(
        rect: bounds,
        options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
        owner: self
      ))
  }

  public override func mouseEntered(with _: NSEvent) {
    guard isActive else { return }
    isHovering = true
    layer?.backgroundColor = NSColor.separatorColor.cgColor(under: effectiveAppearance)
    if !cursorPushed {
      resizeCursor.push()
      cursorPushed = true
    }
  }

  public override func mouseExited(with _: NSEvent) {
    guard isHovering else { return }
    isHovering = false
    guard !isDragging else { return }
    layer?.backgroundColor = nil
    if cursorPushed {
      NSCursor.pop()
      cursorPushed = false
    }
  }

  public override func resetCursorRects() {
    if isActive {
      addCursorRect(bounds, cursor: resizeCursor)
    }
  }

  public override func menu(for _: NSEvent) -> NSMenu? {
    onMenu?()
  }

  // MARK: - Drag

  public override func mouseDown(with event: NSEvent) {
    guard isActive else { return }
    if event.clickCount >= 2, let onDoubleClick {
      onDoubleClick()
      return
    }
    isDragging = true
    dragStartPos =
      orientation == .horizontal
      ? event.locationInWindow.x
      : event.locationInWindow.y
    onDragBegan?()
  }

  public override func mouseDragged(with event: NSEvent) {
    guard isActive, isDragging else { return }
    let currentPos =
      orientation == .horizontal
      ? event.locationInWindow.x
      : event.locationInWindow.y
    let delta = currentPos - dragStartPos
    dragStartPos = currentPos
    onDrag?(delta)
  }

  public override func mouseUp(with event: NSEvent) {
    isDragging = false
    // AppKit suppresses mouseEntered/Exited while a button is held, so the
    // resize drag often ends with the cursor pushed off the handle (the
    // divider moved out from under it) without an exit ever firing. Re-derive
    // hover state from the actual pointer location instead of trusting the
    // stale flag, otherwise the highlight and resize cursor get stranded.
    isHovering = bounds.contains(convert(event.locationInWindow, from: nil))
    if !isHovering {
      layer?.backgroundColor = nil
      if cursorPushed {
        NSCursor.pop()
        cursorPushed = false
      }
    }
  }

  // MARK: - Constraints

  public static func makeConstraints(for handle: PaneResizeHandle) -> [NSLayoutConstraint] {
    handle.translatesAutoresizingMaskIntoConstraints = false
    let sizeConstraint: NSLayoutConstraint =
      switch handle.orientation {
      case .horizontal:
        handle.widthAnchor.constraint(equalToConstant: handleSize)
      case .vertical:
        handle.heightAnchor.constraint(equalToConstant: handleSize)
      }
    handle.sizeConstraint = sizeConstraint
    return [sizeConstraint]
  }
}
