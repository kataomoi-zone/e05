import AppKit
import GhosttyKit
import os.log

private let logger = Logger(subsystem: LogSubsystem.app, category: "Focus")

/// What a layout menu item does when chosen.
@MainActor
private final class LayoutMenuAction {
  let run: () -> Void

  init(_ run: @escaping () -> Void) {
    self.run = run
  }
}

extension PaneContainerViewController {
  // MARK: - Focus

  /// Move the focused pane to `(columnIndex, paneIndex)`.
  ///
  /// Focus alone never wakes a suspended browser pane — the user has
  /// to ask explicitly through a reload action (URL bar reload
  /// button, shortcut, palette `Reload` action, or the placeholder's
  /// Reload button). A suspended pane that takes focus stays on its
  /// placeholder; the responder chain routes through the placeholder
  /// view, which `acceptsFirstResponder` for exactly this reason.
  public func setFocus(
    columnIndex: Int, paneIndex: Int, scroll: Bool = true
  ) {
    logger.info(
      "setFocus entry col=\(columnIndex) pane=\(paneIndex) scroll=\(scroll ? "yes" : "no", privacy: .public) currentWs=\(self.focusedWorkspaceIndex)"
    )
    guard columns.indices.contains(columnIndex) else {
      logger.error("setFocus guard: bad columnIndex")
      return
    }
    guard let column = columns[safe: columnIndex],
      column.panes.indices.contains(paneIndex)
    else {
      logger.error("setFocus guard: bad paneIndex")
      return
    }
    // The keyboard is going back to a pane, which is one of the ways a
    // sidebar opened from the keyboard closes.
    sidebarVC?.endKeyPeek()
    let previouslyFocused = focusedPane

    // Per-pane find bar persistence: pane focus moves no longer
    // dismiss any pane's bar. Each pane keeps its own searchText,
    // visibility, and highlight state across ⌘⌃Tab cycles. Bars on
    // previously focused panes stay visible as passive overlays and
    // accept direct interaction via the per-bar callbacks bound in
    // `wireFindBarCallbacks`. Workspace slides dismiss every visible
    // bar in the outgoing workspace (see `+Workspaces.swift`)
    // because find panels are children of the host window and don't
    // follow `topConstraint` slide animation.
    let incomingPaneId = column.panes[paneIndex].id

    // Stamp the incoming pane active. `setFocus` is the single focus
    // funnel (the AppKit path routes through `handleFocusChange` →
    // `focusPane` → here), so this keeps `lastActiveAt` a true
    // last-focused timestamp rather than relying on the periodic
    // suspend-sweep bump — read by the idle-suspend clock and the
    // "inherit from latest finder" new-pane default.
    column.panes[paneIndex].lastActiveAt = .init()

    // Collapse any ⌘L peek on the outgoing pane — the URL bar
    // belongs to the user's current focus, so it shouldn't linger
    // on a pane the user has just navigated away from. Pinned panes
    // are owned by the global toggle and stay put (`setURLBarPeek`
    // is a no-op for `.pinned`). Hide the outgoing pane's top-edge
    // hit zone too so only the focused pane reacts to hover.
    if let outgoing = focusedPane, outgoing.id != incomingPaneId {
      outgoing.setURLBarPeek(false)
      outgoing.urlBarTopEdgeHitZone.isHidden = true
      // Reset the hover scheduler at the focus funnel. Hiding the
      // outgoing hit zone makes AppKit fire a synthetic
      // `mouseExited` on its way down, which would otherwise queue a
      // hover-out for the outgoing pane and burn a generation right
      // before the incoming pane wants to schedule its own hover-in.
      // Wiping both timers here keeps the new pane's scheduling on a
      // clean counter.
      cancelAllURLBarHoverScheduling()
    }

    // Clear ghostty focus on every terminal surface in the current
    // workspace except the incoming pane before we arm it via
    // makeFirstResponder below. AppKit's resignFirstResponder cascade
    // from makeFirstResponder only reaches the surface whose view is
    // the window's current first responder — menu, palette, and
    // sidebar dispatch paths leave the responder outside the pane
    // hierarchy, so outgoing surfaces keep reporting
    // ghostty_surface_set_focus(true) and caret blinks on two panes
    // at once. The incoming pane has to be skipped: makeFirstResponder
    // is a no-op when the target is already the first responder, so
    // if we cleared its flag here it would never be re-armed through
    // becomeFirstResponder and the caret would render as an
    // unfocused hollow box even though keyboard input is routed
    // correctly.
    for col in columns {
      for pane in col.panes where pane.id != incomingPaneId {
        pane.terminalView?.clearSurfaceFocus()
      }
    }

    if let previousPane = focusedPane {
      logger.debug(
        "setFocus clearing previous pane=\(String(describing: previousPane.id), privacy: .public)")
      clearFocusBorder(previousPane)
      hideHeaderForPane(previousPane)
    }

    focusedColumnIndex = columnIndex
    column.focusedPaneIndex = paneIndex

    let pane = column.panes[paneIndex]
    logger.info(
      "setFocus applying pane=\(String(describing: pane.id), privacy: .public) addr=\(pane.address.description, privacy: .public)"
    )
    // Inform the WKWebExtension bridge of the focus change up front
    // so the sticky "active browser pane" tracker stays current
    // regardless of what subsequent UI work (popup webView, find bar,
    // URL field editor) does to first responder. Apple's
    // `chrome.tabs.query({active})` is sourced from this sticky state.
    ExtensionController.shared.noteFocusChanged(pane)
    applyFocusBorder(pane)
    // Activate the incoming pane's top-edge hit zone so the hover
    // scheduler (wireURLBarHoverScheduler) observes the next hover near
    // the pane top and peeks the URL bar.
    pane.urlBarTopEdgeHitZone.isHidden = false
    urlFieldAwaitingStrip = nil
    if pane.isBlankBrowser || pane.startView != nil {
      // A blank or start pane focuses the URL bar so the user can type a
      // destination immediately (the start page's buttons stay
      // mouse-clickable). Use a peek (not a pin) so the regular
      // `onNavigate` / `onCancel` paths can collapse it —
      // `setURLBarVisible(true)` would lock the bar into `.pinned`,
      // which the peek-release call sites (PaneModel.setURLBarPeek(false)
      // and friends) skip by design, leaving it stuck open after the
      // navigate completes.
      if !pane.isURLBarVisible {
        pane.setURLBarPeek(true)
      }
      focusURLFieldWhenStripSettles(pane)
    } else {
      let result = view.window?.makeFirstResponder(pane.preferredFirstResponder) ?? false
      logger.debug(
        "setFocus makeFirstResponder result=\(result ? "true" : "false", privacy: .public) actualFirstResponder=\(String(describing: self.view.window?.firstResponder), privacy: .public)"
      )
    }
    updateHandleActiveStates()
    showHeaderForFocusedPane()
    // Keep the OS-visible window title in step with the focused pane,
    // masking private-workspace panes. A plain focus change doesn't
    // re-fire a title event, so without this switching into a private
    // workspace would keep surfacing the previously focused public
    // pane's title (and switching back out would leave "Private
    // Browsing" stranded) until the next navigation.
    view.window?.title = maskedWindowTitle(for: pane)
    if scroll {
      scrollToColumn(at: columnIndex)
    }
    // Funnel point for sidebar refresh: every pane/column/workspace
    // mutation (addColumn, removePane, splitVertical, switchWorkspace,
    // createWorkspace, closeCurrentWorkspace, movePane, moveColumn*,
    // movePane*, undoClosePane) eventually calls setFocus, so hooking
    // here covers them all without sprinkling notify calls.
    notifySidebarWorklaneDidChange()
    // Same funnel point for the extension controller — every focus
    // move that promotes a browser pane fires `chrome.tabs.onActivated`,
    // which Bitwarden / autofill extensions key off to refresh their
    // popup contents. `notifyTabActivated` filters the previous-tab
    // when the outgoing pane wasn't a browser, so terminal-focus
    // round-trips don't synthesize phantom transitions.
    if previouslyFocused?.id != pane.id {
      ExtensionController.shared.notifyTabActivated(next: pane, previous: previouslyFocused)
    }
  }

  /// Hand `pane`'s URL field the keyboard once the strip stops moving.
  /// A text field taking the keyboard activates the input method, which
  /// can hold the main thread for a few hundred ms waiting on its server;
  /// a strip animation running meanwhile gets no frames and lands in one
  /// jump. Until then the window keeps the keyboard, so keys don't reach
  /// the pane focus just left; typing hands the field the keyboard at
  /// once (`installKeyEventMonitor`).
  private func focusURLFieldWhenStripSettles(_ pane: PaneModel) {
    // Already typing in it: taking the keyboard away would end the edit.
    guard !pane.urlBar.isEditing else { return }
    urlFieldAwaitingStrip = pane
    view.window?.makeFirstResponder(nil)
    // A tick later: the caller's animation, if any, has begun by then.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.stripAnimationsInFlight == 0 else { return }
      self.focusURLFieldAwaitingStrip()
    }
  }

  func focusURLFieldAwaitingStrip() {
    guard let pane = urlFieldAwaitingStrip else { return }
    urlFieldAwaitingStrip = nil
    // Something else took the keyboard meanwhile (the palette, a find
    // bar, a rename): it keeps it.
    guard pane.id == focusedPane?.id, let window = view.window, window.firstResponder === window
    else { return }
    pane.urlBar.focusURLField()
    prepareSuggestions()
  }

  /// Count a strip animation as running until the returned closure is
  /// called; the last one to finish hands a waiting URL field the
  /// keyboard.
  func beginStripAnimation() -> @MainActor @Sendable () -> Void {
    stripAnimationsInFlight += 1
    return { [weak self] in
      guard let self else { return }
      self.stripAnimationsInFlight -= 1
      if self.stripAnimationsInFlight == 0 { self.focusURLFieldAwaitingStrip() }
    }
  }

  public func focusLeft() {
    guard focusedColumnIndex > 0 else { return }
    reclaimMainWindowKey()
    let newColIndex = focusedColumnIndex - 1
    let paneIndex = columns[newColIndex].focusedPaneIndex
    setFocus(columnIndex: newColIndex, paneIndex: paneIndex)
    showToast("Focus Left")
  }

  public func focusRight() {
    guard focusedColumnIndex < columns.count - 1 else { return }
    reclaimMainWindowKey()
    let newColIndex = focusedColumnIndex + 1
    let paneIndex = columns[newColIndex].focusedPaneIndex
    setFocus(columnIndex: newColIndex, paneIndex: paneIndex)
    showToast("Focus Right")
  }

  public func focusUp() {
    guard let column = columns[safe: focusedColumnIndex],
      column.focusedPaneIndex > 0
    else { return }
    reclaimMainWindowKey()
    setFocus(columnIndex: focusedColumnIndex, paneIndex: column.focusedPaneIndex - 1)
    showToast("Focus Up")
  }

  public func focusDown() {
    guard let column = columns[safe: focusedColumnIndex],
      column.focusedPaneIndex < column.panes.count - 1
    else { return }
    reclaimMainWindowKey()
    setFocus(columnIndex: focusedColumnIndex, paneIndex: column.focusedPaneIndex + 1)
    showToast("Focus Down")
  }

  /// Focus the column `index` places from the left, or the rightmost
  /// one when `index` is nil — a browser's ⌘1…⌘8 / ⌘9 tab chords, with
  /// the column as the tab. Lands on the pane the column last had.
  public func focusColumn(at index: Int?) {
    let target = index ?? columns.count - 1
    guard let column = columns[safe: target], !column.panes.isEmpty else { return }
    reclaimMainWindowKey()
    setFocus(columnIndex: target, paneIndex: column.focusedPaneIndex)
    showToast(index == nil ? "Focus Last Column" : "Focus Column \(target + 1)")
  }

  /// Advance focus across every pane in the current workspace, treating
  /// the column / pane grid as one flat sequence: walk down the panes
  /// of a column first, then jump to the top of the next column, and
  /// wrap from the last column's last pane back to (0, 0). Maps to
  /// the conventional "next tab" gesture in keyboard-driven apps.
  public func focusNextPane() {
    guard let column = columns[safe: focusedColumnIndex] else { return }
    reclaimMainWindowKey()
    if column.focusedPaneIndex < column.panes.count - 1 {
      setFocus(columnIndex: focusedColumnIndex, paneIndex: column.focusedPaneIndex + 1)
      showToast("Next Pane")
    } else if let nextColumnIndex = nextNonEmptyColumnIndex(
      from: focusedColumnIndex, step: 1,
      wrap: PreferencesStore.shared.preferences.wrapPaneFocus ?? true
    ) {
      setFocus(columnIndex: nextColumnIndex, paneIndex: 0)
      showToast("Next Pane")
    }
  }

  /// Reverse of `focusNextPane`: walk up panes within a column, then
  /// jump to the bottom of the previous column, and wrap from (0, 0)
  /// back to the last column's last pane.
  public func focusPreviousPane() {
    guard let column = columns[safe: focusedColumnIndex] else { return }
    reclaimMainWindowKey()
    if column.focusedPaneIndex > 0 {
      setFocus(columnIndex: focusedColumnIndex, paneIndex: column.focusedPaneIndex - 1)
      showToast("Previous Pane")
    } else if let prevColumnIndex = nextNonEmptyColumnIndex(
      from: focusedColumnIndex, step: -1,
      wrap: PreferencesStore.shared.preferences.wrapPaneFocus ?? true
    ) {
      let lastPaneIndex = columns[prevColumnIndex].panes.count - 1
      setFocus(columnIndex: prevColumnIndex, paneIndex: lastPaneIndex)
      showToast("Previous Pane")
    }
  }

  /// Pull key-window status back to the host window before a
  /// keyboard-driven pane focus change. A find bar panel left key
  /// from a prior `focusField` would otherwise keep eating Enter /
  /// Esc / typed characters even after `setFocus` redirects the
  /// main window's first responder. Mouse-driven focus paths (bar
  /// click, sidebar pane row click) intentionally skip this so the
  /// click's own key transfer wins.
  private func reclaimMainWindowKey() {
    guard let mainWindow = view.window, !mainWindow.isKeyWindow else { return }
    mainWindow.makeKey()
  }

  /// Walk the columns array in `step` direction (+1 / -1) starting
  /// from `start` and return the first index whose column has at least
  /// one pane. With `wrap` the walk runs modulo `columns.count` and
  /// returns `nil` only when **every** column is empty; without it the
  /// walk stops at the array edge and returns `nil` once the edge is
  /// crossed (the "stop at the first / last pane" preference). The
  /// empty-column skip is defensive either way: that state shouldn't
  /// survive `removePane`'s column-collapse path, but `setFocus`
  /// refuses an empty column with an error log.
  private func nextNonEmptyColumnIndex(from start: Int, step: Int, wrap: Bool) -> Int? {
    guard !columns.isEmpty else { return nil }
    let count = columns.count
    if wrap {
      var idx = ((start + step) % count + count) % count
      while columns[idx].panes.isEmpty {
        if idx == start { return nil }
        idx = ((idx + step) % count + count) % count
      }
      return idx
    }
    var idx = start + step
    while idx >= 0, idx < count {
      if !columns[idx].panes.isEmpty { return idx }
      idx += step
    }
    return nil
  }

  // MARK: - Column Width

  /// The width column fractions are shares of: the window, less a pinned
  /// sidebar. Read from the sidebar's target state rather than from the
  /// scroll view's inset, which a hover peek sets too and an animation is
  /// still moving.
  var columnBaseWidth: CGFloat {
    view.bounds.width - (currentLeadingInset - hoverPeekScrollCompensation)
  }

  /// The constant a column at `fraction` gets: its share of
  /// ``columnBaseWidth``, lifted to the floor here rather than left to
  /// Auto Layout, so shares the floor squeezes together compare equal.
  /// Nil before the window has a width.
  func resolvedWidth(_ fraction: ColumnWidthFraction) -> CGFloat? {
    Self.columnWidth(
      fraction: fraction.value,
      baseWidth: columnBaseWidth,
      perimeter: WorkspaceViewController.outerMargin,
      handle: PaneResizeHandle.handleSize,
      scale: backingScale
    ).map { max($0, Self.minPaneWidth) }
  }

  /// The share a column `width` points wide takes.
  func fraction(forWidth width: CGFloat) -> ColumnWidthFraction? {
    Self.columnFraction(
      width: width,
      baseWidth: columnBaseWidth,
      perimeter: WorkspaceViewController.outerMargin,
      handle: PaneResizeHandle.handleSize,
      scale: backingScale
    ).map(ColumnWidthFraction.init)
  }

  private var backingScale: CGFloat {
    view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
  }

  /// Of the shares that come out at the same width as `fraction`, the
  /// largest. That is the one kept when the floor squeezes several
  /// together: widening the window later then lands nearest the width
  /// the user was looking at.
  func largestFraction(matching fraction: ColumnWidthFraction) -> ColumnWidthFraction {
    let width = resolvedWidth(fraction)
    return ColumnWidthFraction.presets.first { resolvedWidth($0) == width } ?? fraction
  }

  /// The widest share `column` may take: two thirds for a pinned column,
  /// whose width is the reserve the strip rests beside — any wider and
  /// the strip would have next to no room left to show.
  func maximumFraction(for column: ColumnModel) -> ColumnWidthFraction {
    column.isPinned ? .twoThirds : .full
  }

  /// The presets `column` may take.
  func allowedFractions(for column: ColumnModel) -> [ColumnWidthFraction] {
    let maximum = maximumFraction(for: column).value
    return ColumnWidthFraction.presets.filter { $0.value <= maximum }
  }

  /// Give `column` the share `fraction` and the constant that goes with it.
  /// A folded column keeps its strip and takes the share on unfold.
  func setWidthFraction(_ fraction: ColumnWidthFraction, of column: ColumnModel) {
    column.widthFraction = fraction
    guard !column.isFolded, let width = resolvedWidth(fraction) else { return }
    column.widthConstraint?.constant = width
  }

  /// Write every column's constant in `vc` from its fraction. A column
  /// animating its width in is left to the animation.
  func resolveColumnWidths(in vc: WorkspaceViewController) {
    for column in vc.workspace.columns where !column.isAnimatingWidth {
      setWidthFraction(column.widthFraction, of: column)
    }
    // A pinned column's width is the reserve the strip rests against.
    if pinnedColumn(in: vc) != nil { applyLeadingInset(in: vc) }
  }

  /// Step the focused column to the next preset down, wrapping from the
  /// smallest to the whole window; a dragged width steps to the preset
  /// below it. Presets the floor has squeezed onto the width the column
  /// already has are stepped over: they would change nothing on screen,
  /// and so are presets the column may not take. A folded column's width
  /// is its strip's, so it is left alone.
  public func cycleColumnWidth() {
    guard let column = columns[safe: focusedColumnIndex], !column.isFolded else { return }
    let allowed = allowedFractions(for: column)
    let current = resolvedWidth(column.widthFraction)
    // One lap at most.
    let lap = sequence(first: column.widthFraction.next) { $0.next }
      .prefix(ColumnWidthFraction.presets.count)
    guard let fraction = lap.first(where: { resolvedWidth($0) != current && allowed.contains($0) })
    else {
      // Every preset is squeezed onto the current width: nothing to step
      // to, and the share is kept for when the window widens.
      showToast("Cycle Width (\(column.widthFraction.label))")
      return
    }
    setFocusedColumnWidth(fraction, toast: "Cycle Width")
  }

  /// Set the focused column to `fraction`, or the largest share it may
  /// take below that.
  public func setFocusedColumnWidth(_ fraction: ColumnWidthFraction, toast: String = "Width") {
    guard let column = columns[safe: focusedColumnIndex], !column.isFolded else { return }
    let allowed = allowedFractions(for: column)
    let largest = largestFraction(matching: fraction)
    let kept =
      allowed.contains(largest) ? largest : allowed.first { $0.value < largest.value } ?? .third
    slideColumnWidths([(column, kept)], thenScrollTo: focusedColumnIndex, mode: .frameIn)
    showToast("\(toast) (\(kept.label))")
  }

  /// Give each column its share, sliding the widths and the scroll to the
  /// column at `scrollIndex` there together. The scroll target is read
  /// from the layout at the new widths, before the widths go back to
  /// where the slide starts.
  ///
  /// LIMITATION: a change that takes in a pinned column lands at once. The
  /// strip's leading inset follows the pinned width, and an inset does not
  /// animate, so the strip would jump while the pinned column slid.
  func slideColumnWidths(
    _ changes: [(column: ColumnModel, fraction: ColumnWidthFraction)],
    thenScrollTo scrollIndex: Int, mode: ColumnScrollMode
  ) {
    let touchesPinned = changes.contains(where: \.column.isPinned)
    guard view.window != nil, !touchesPinned else {
      for change in changes { setWidthFraction(change.fraction, of: change.column) }
      if touchesPinned { applyLeadingInset(in: currentWorkspaceVC) }
      view.layoutSubtreeIfNeeded()
      scrollToColumn(at: scrollIndex, mode: mode)
      return
    }
    let slides = changes.compactMap { change in
      change.column.widthConstraint.map { constraint in
        // A column still sliding starts from where it is on screen; its
        // constant already holds where that slide was going.
        let shown =
          change.column.isAnimatingWidth
          ? change.column.containerView.layer?.presentation()?.bounds.width : nil
        return (column: change.column, constraint: constraint, start: shown ?? constraint.constant)
      }
    }
    let originX = scrollView.contentView.bounds.origin.x
    for change in changes { setWidthFraction(change.fraction, of: change.column) }
    view.layoutSubtreeIfNeeded()
    let scrollTarget = columns[safe: scrollIndex].flatMap {
      computeScrollTargetX(for: $0, mode: mode)
    }
    let ends = slides.map(\.constraint.constant)
    for slide in slides {
      slide.constraint.constant = slide.start
      slide.column.isAnimatingWidth = true
      slide.column.widthSlide += 1
    }
    view.layoutSubtreeIfNeeded()
    // A strip that shrank at the new widths had its scroll clamped to fit;
    // the slide starts from where the scroll was.
    scrollView.contentView.setBoundsOrigin(NSPoint(x: originX, y: 0))
    let landings = slides.map { (column: $0.column, slide: $0.column.widthSlide) }
    let land: @MainActor @Sendable () -> Void = { [weak self] in
      // A later slide of the same column owns it now, and lands it itself.
      // Anything else that wrote the width meanwhile, a drag or a fold, is
      // settled by resolving the share the column holds now.
      for landing in landings where landing.column.widthSlide == landing.slide {
        landing.column.isAnimatingWidth = false
        // The window may have changed width while the slide ran.
        self?.setWidthFraction(landing.column.widthFraction, of: landing.column)
        // The column may have been pinned while it slid.
        if landing.column.isPinned, let self { self.applyLeadingInset(in: self.currentWorkspaceVC) }
      }
    }
    animatePaneLayoutChange(completion: land) {
      for (slide, end) in zip(slides, ends) { slide.constraint.animator().constant = end }
    }
    if let scrollTarget { animateScroll(toX: scrollTarget) }
  }

  /// The columns `layout` sizes when started from `start`: as many as it
  /// has shares, in screen order (a pinned column first, then the strip).
  /// Near the trailing end the run is pulled back so it still has its
  /// count, which keeps every divider useful, the last one included.
  ///
  /// Nil when the workspace has too few columns, or when a folded column
  /// falls in the run — fold owns that column's width.
  nonisolated static func layoutRun<Column: AnyObject>(
    count: Int, from start: Column, in order: [Column], isFolded: (Column) -> Bool
  ) -> [Column]? {
    guard order.count >= count, let index = order.firstIndex(where: { $0 === start })
    else { return nil }
    let first = min(index, order.count - count)
    let run = Array(order[first..<first + count])
    return run.contains(where: isFolded) ? nil : run
  }

  func layoutRun(_ layout: ColumnLayout, from start: ColumnModel) -> [ColumnModel]? {
    Self.layoutRun(
      count: layout.fractions.count, from: start,
      in: columns.filter(\.isPinned) + columns.filter { !$0.isPinned },
      isFolded: \.isFolded)
  }

  /// Size the run of columns from `start` to `layout`'s shares and bring
  /// it to the leading edge, where its shares fill the window. A run
  /// beside a pinned column it leaves out shares what the pinned column
  /// leaves of the window instead.
  func applyColumnLayout(_ layout: ColumnLayout, from start: ColumnModel) {
    guard let run = layoutRun(layout, from: start),
      // A pinned column is already at the leading edge; the strip's part
      // of the run follows it there.
      let lead = run.first(where: { !$0.isPinned }),
      let index = columns.firstIndex(where: { $0 === lead })
    else { return }
    let pinnedOutside = columns.first { pinned in
      pinned.isPinned && !pinned.isFolded && !run.contains { $0 === pinned }
    }
    let room = 1 - (pinnedOutside?.widthFraction.value ?? 0)
    let fractions = layout.fractions.map {
      room == 1 ? $0 : ColumnWidthFraction($0.value * room)
    }
    slideColumnWidths(
      Array(zip(run, fractions)).map { (column: $0, fraction: $1) },
      thenScrollTo: index, mode: .alignLeft)
    showToast("Layout \(layout.rawValue)")
  }

  /// A divider's menu of layouts. A layout the divider cannot take is
  /// shown disabled rather than left out, so the menu reads the same on
  /// every divider. `stacked` draws the pictures as rows, for a divider
  /// between panes.
  func layoutMenu(
    stacked: Bool, isAvailable: (ColumnLayout) -> Bool,
    apply: @escaping @MainActor (ColumnLayout) -> Void
  ) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    for layout in ColumnLayout.allCases {
      let item = NSMenuItem(
        title: layout.rawValue, action: #selector(layoutMenuItemSelected(_:)),
        keyEquivalent: "")
      item.target = self
      item.representedObject = LayoutMenuAction { apply(layout) }
      item.image = Self.layoutImage(layout, stacked: stacked)
      item.isEnabled = isAvailable(layout)
      menu.addItem(item)
    }
    return menu
  }

  @objc private func layoutMenuItemSelected(_ sender: NSMenuItem) {
    (sender.representedObject as? LayoutMenuAction)?.run()
  }

  /// A small picture of the layout: one rounded block per share, as long
  /// as its share, side by side or `stacked` top to bottom.
  private static func layoutImage(_ layout: ColumnLayout, stacked: Bool) -> NSImage {
    let size = stacked ? NSSize(width: 16, height: 18) : NSSize(width: 30, height: 14)
    let gap: CGFloat = 2
    let image = NSImage(size: size, flipped: true) { rect in
      let length = stacked ? rect.height : rect.width
      let usable = length - gap * CGFloat(layout.fractions.count - 1)
      var offset: CGFloat = 0
      for fraction in layout.fractions {
        let share = usable * fraction.value
        let block =
          stacked
          ? NSRect(x: 0, y: offset, width: rect.width, height: share)
          : NSRect(x: offset, y: 0, width: share, height: rect.height)
        NSBezierPath(roundedRect: block, xRadius: 2, yRadius: 2).fill()
        offset += share + gap
      }
      return true
    }
    image.isTemplate = true
    return image
  }

  /// The width a column at `fraction` of `baseWidth` asks for.
  ///
  /// The strip is the leading perimeter, then each column followed by its
  /// own resize handle — the last one included, since it stands in for the
  /// trailing perimeter (``WorkspaceViewController/stripEdgeInsets``). So
  /// every column pays for exactly one handle, and fractions that add up to
  /// 1 fill the band whatever their denominators: `2/3 + 1/3` tiles as
  /// exactly as `1/2 + 1/2`.
  ///
  /// The share is floored to a device pixel before the handle comes off. A
  /// third is rarely a whole point, and a strip even a fraction of a point
  /// wider than the band would scroll, which also changes what a handle's
  /// leading-edge drag is offered (``columnResizeTarget(grippedBy:)``).
  ///
  /// Returns nil when there is no band to share (a view not laid out yet).
  nonisolated static func columnWidth(
    fraction: CGFloat, baseWidth: CGFloat, perimeter: CGFloat, handle: CGFloat,
    scale: CGFloat
  ) -> CGFloat? {
    let usable = baseWidth - perimeter
    guard usable > 0, scale > 0 else { return nil }
    return (fraction * usable * scale).rounded(.down) / scale - handle
  }

  /// The share ``columnWidth`` resolves back to `width`. Half a device
  /// pixel over, so the floor there lands on `width` rather than a pixel
  /// short of it.
  nonisolated static func columnFraction(
    width: CGFloat, baseWidth: CGFloat, perimeter: CGFloat, handle: CGFloat,
    scale: CGFloat
  ) -> CGFloat? {
    let usable = baseWidth - perimeter
    guard usable > 0, scale > 0 else { return nil }
    return (width + handle + 0.5 / scale) / usable
  }

  // MARK: - Column Reorder

  public func moveColumnLeft() {
    guard focusedColumnIndex > 0 else { return }
    let moved = columns[focusedColumnIndex]
    let displaced = columns[focusedColumnIndex - 1]
    // Pinned columns live in the leading overlay, outside the stack's
    // coordinate space — swapping one (or swapping past one) would feed
    // `animateLayerSwap` an overlay-relative frame and desync the pin.
    guard !moved.isPinned, !displaced.isPinned else { return }
    let oldMovedFrame = moved.containerView.frame
    let oldDisplacedFrame = displaced.containerView.frame

    columns.swapAt(focusedColumnIndex, focusedColumnIndex - 1)
    focusedColumnIndex -= 1
    rebuildStackView()
    view.layoutSubtreeIfNeeded()
    // Keep the scroll position where it was: both columns were
    // already on-screen before the swap, and re-centring on the
    // focused column would shove the other one off the edge.
    setFocus(
      columnIndex: focusedColumnIndex,
      paneIndex: columns[focusedColumnIndex].focusedPaneIndex,
      scroll: false)

    animateLayerSwap(
      moved.containerView, oldFrameA: oldMovedFrame,
      displaced.containerView, oldFrameB: oldDisplacedFrame)
    showToast("Move Column Left")
  }

  public func moveColumnRight() {
    guard focusedColumnIndex < columns.count - 1 else { return }
    let moved = columns[focusedColumnIndex]
    let displaced = columns[focusedColumnIndex + 1]
    // See `moveColumnLeft` — pinned columns are excluded from reordering.
    guard !moved.isPinned, !displaced.isPinned else { return }
    let oldMovedFrame = moved.containerView.frame
    let oldDisplacedFrame = displaced.containerView.frame

    columns.swapAt(focusedColumnIndex, focusedColumnIndex + 1)
    focusedColumnIndex += 1
    rebuildStackView()
    view.layoutSubtreeIfNeeded()
    setFocus(
      columnIndex: focusedColumnIndex,
      paneIndex: columns[focusedColumnIndex].focusedPaneIndex,
      scroll: false)

    animateLayerSwap(
      moved.containerView, oldFrameA: oldMovedFrame,
      displaced.containerView, oldFrameB: oldDisplacedFrame)
    showToast("Move Column Right")
  }

  // MARK: - Pane Reorder within Column

  public func movePaneUp() {
    guard let column = columns[safe: focusedColumnIndex],
      column.focusedPaneIndex > 0
    else { return }
    let idx = column.focusedPaneIndex
    let moved = column.panes[idx]
    let displaced = column.panes[idx - 1]
    let oldMovedFrame = moved.containerView.frame
    let oldDisplacedFrame = displaced.containerView.frame

    column.panes.swapAt(idx, idx - 1)
    column.focusedPaneIndex = idx - 1
    rebuildColumnView(column: column)
    view.layoutSubtreeIfNeeded()
    setFocus(
      columnIndex: focusedColumnIndex,
      paneIndex: column.focusedPaneIndex,
      scroll: false)

    animateLayerSwap(
      moved.containerView, oldFrameA: oldMovedFrame,
      displaced.containerView, oldFrameB: oldDisplacedFrame)
    showToast("Move Pane Up")
  }

  public func movePaneDown() {
    guard let column = columns[safe: focusedColumnIndex],
      column.focusedPaneIndex < column.panes.count - 1
    else { return }
    let idx = column.focusedPaneIndex
    let moved = column.panes[idx]
    let displaced = column.panes[idx + 1]
    let oldMovedFrame = moved.containerView.frame
    let oldDisplacedFrame = displaced.containerView.frame

    column.panes.swapAt(idx, idx + 1)
    column.focusedPaneIndex = idx + 1
    rebuildColumnView(column: column)
    view.layoutSubtreeIfNeeded()
    setFocus(
      columnIndex: focusedColumnIndex,
      paneIndex: column.focusedPaneIndex,
      scroll: false)

    animateLayerSwap(
      moved.containerView, oldFrameA: oldMovedFrame,
      displaced.containerView, oldFrameB: oldDisplacedFrame)
    showToast("Move Pane Down")
  }

  // MARK: - Stack View Rebuild

  /// Rebuild arrangedSubviews from the current workspace's columns.
  func rebuildStackView() {
    rebuildStackView(in: currentWorkspaceVC)
  }

  /// Rebuild a specific workspace's stackView. Used by `movePane` so that
  /// the source workspace (which may no longer be current after the move)
  /// gets its handles refreshed.
  func rebuildStackView(in vc: WorkspaceViewController) {
    let sv = vc.stackView
    // Pinned columns live in the leading overlay (see `+Pin.swift`),
    // not in the scrolling stack, so they get neither an arranged slot
    // nor a neighbouring resize handle here.
    let cols = vc.workspace.columns.filter { !$0.isPinned }
    for v in sv.arrangedSubviews.reversed() {
      sv.removeArrangedSubview(v)
      if v is PaneResizeHandle { v.removeFromSuperview() }
    }
    for (i, column) in cols.enumerated() {
      if i > 0 {
        let handle = makeColumnResizeHandle(for: cols[i - 1])
        sv.addArrangedSubview(handle)
        NSLayoutConstraint.activate(PaneResizeHandle.makeConstraints(for: handle))
      }
      sv.addArrangedSubview(column.containerView)
    }
    // Add a trailing resize handle on the last column so single-pane layouts can be resized
    if let lastColumn = cols.last {
      let handle = makeColumnResizeHandle(for: lastColumn)
      sv.addArrangedSubview(handle)
      NSLayoutConstraint.activate(PaneResizeHandle.makeConstraints(for: handle))
    }
  }

  /// A horizontal handle sits on the right edge of the column to its left,
  /// but it resizes the *focused* column wherever that sits in the strip.
  /// The pane being worked in is the one whose width is worth changing, and
  /// asking for it by name beats asking the user to first find the divider
  /// that happens to belong to it.
  ///
  /// Active state is `updateHandleActiveStates`, and `mouseDown` blocks the
  /// drag when `!isActive`, so `onDrag` only has to re-check the fold in
  /// case the column folded mid-gesture.
  private func makeColumnResizeHandle(for gripColumn: ColumnModel) -> PaneResizeHandle {
    let handle = PaneResizeHandle(orientation: .horizontal)
    // Resolved once per drag: focus can move while the button is held (see
    // `PaneResizeHandle.onDragBegan`), and the rest of the gesture belongs
    // to the column the user reached for, not to the new focus.
    weak var target: ColumnModel?
    var drag: ColumnDrag?
    var pair: ColumnPairDrag?
    handle.onDragBegan = { [weak self, weak gripColumn] in
      guard let self, let gripColumn else { return }
      pair =
        NSEvent.modifierFlags.contains(.option) ? self.beginPairDrag(grippedBy: gripColumn) : nil
      let resolved = pair == nil ? self.columnResizeTarget(grippedBy: gripColumn) : nil
      target = resolved?.column
      drag = resolved.flatMap {
        self.beginColumnDrag($0.column, pullingLeadingEdge: $0.pullsLeadingEdge)
      }
    }
    handle.onDrag = { [weak self] deltaX in
      drag?.travel += deltaX
      pair?.travel += deltaX
      guard let self else { return }
      if let pair {
        self.resizePair(following: pair)
      } else if let column = target, let drag {
        self.resizeColumn(column, following: drag)
      }
    }
    installColumnLayoutGestures(on: handle, from: gripColumn)
    return handle
  }

  /// The divider's layout gestures, started from the column on its left:
  /// a double click splits the pair in half, and the context menu offers
  /// every layout.
  func installColumnLayoutGestures(on handle: PaneResizeHandle, from gripColumn: ColumnModel) {
    handle.onDoubleClick = { [weak self, weak gripColumn] in
      guard let self, let gripColumn else { return }
      self.applyColumnLayout(.halves, from: gripColumn)
    }
    handle.onMenu = { [weak self, weak gripColumn] in
      guard let self, let gripColumn else { return nil }
      return self.layoutMenu(
        stacked: false,
        isAvailable: { self.layoutRun($0, from: gripColumn) != nil },
        // The column may close while the menu is up.
        apply: { [weak self, weak gripColumn] layout in
          guard let self, let gripColumn else { return }
          self.applyColumnLayout(layout, from: gripColumn)
        })
    }
  }

  /// One drag of a column's edge, from the press: the width it started at,
  /// how far the pointer has gone since, and the least the column may
  /// shrink to.
  struct ColumnDrag {
    let startWidth: CGFloat
    let pullsLeadingEdge: Bool
    /// The floor a leading-edge pull runs into: the start width less the
    /// scroll there was to give back at the press.
    let minimumWidth: CGFloat
    var travel: CGFloat = 0

    /// The width the pointer asks for.
    var requestedWidth: CGFloat { startWidth + (pullsLeadingEdge ? -travel : travel) }
  }

  func beginColumnDrag(_ column: ColumnModel, pullingLeadingEdge: Bool) -> ColumnDrag? {
    guard let width = column.laidOutWidth else { return nil }
    var minimumWidth: CGFloat = 0
    if pullingLeadingEdge {
      // How far the strip can still scroll back toward its leading end.
      // The scroll bottoms out at `-contentInsets.left` in logical
      // coordinates and the origin is live, hence the compensation term.
      let originX = scrollView.contentView.bounds.origin.x
      let slack = max(
        0, originX - (hoverPeekScrollCompensation - scrollView.contentInsets.left))
      minimumWidth = width - slack
    }
    return ColumnDrag(
      startWidth: width, pullsLeadingEdge: pullingLeadingEdge, minimumWidth: minimumWidth)
  }

  /// One ⌥-drag of a divider, trading width between the columns either
  /// side of it: what each started at, and how far the pointer has gone.
  struct ColumnPairDrag {
    weak var leading: ColumnModel?
    weak var trailing: ColumnModel?
    let startLeading: CGFloat
    let startTrailing: CGFloat
    var travel: CGFloat = 0
  }

  /// The pair a divider trades between: the column on its left and the one
  /// on its right. Nil for the last divider, which has nothing on its
  /// right, and when either column is folded, whose width is the fold's.
  /// The pinned column's handle has no strip column of its own beside it,
  /// so it is not offered one either.
  func beginPairDrag(grippedBy gripColumn: ColumnModel) -> ColumnPairDrag? {
    let strip = columns.filter { !$0.isPinned }
    guard let index = strip.firstIndex(where: { $0 === gripColumn }),
      let trailing = strip[safe: index + 1],
      !gripColumn.isFolded, !trailing.isFolded,
      let startLeading = gripColumn.laidOutWidth, let startTrailing = trailing.laidOutWidth
    else { return nil }
    return ColumnPairDrag(
      leading: gripColumn, trailing: trailing, startLeading: startLeading,
      startTrailing: startTrailing)
  }

  /// The two widths a pair drag lands on. Their sum stays what it started
  /// at, so the pair's outer edges hold still and only the divider moves.
  /// Each stays between `minimum` and `maximum`, and the split is held at
  /// 1:2, 1:1 or 2:1 once it comes within `snapDistance` of one inside
  /// those bounds. The leading width is floored to a device pixel, so both
  /// are whole pixels when the start widths are. Nil when the bounds leave
  /// the pair no split.
  nonisolated static func tradedWidths(
    startLeading: CGFloat, startTrailing: CGFloat, travel: CGFloat, minimum: CGFloat,
    maximum: CGFloat, snapDistance: CGFloat, scale: CGFloat
  ) -> (leading: CGFloat, trailing: CGFloat)? {
    let total = startLeading + startTrailing
    let lower = max(minimum, total - maximum)
    let upper = min(maximum, total - minimum)
    guard lower <= upper, scale > 0 else { return nil }
    var leading = min(max(startLeading + travel, lower), upper)
    let splits = [1.0 / 3, 1.0 / 2, 2.0 / 3].map { ((), total * $0) }
      .filter { (lower...upper).contains($0.1) }
    if let split = nearest(splits, to: leading, within: snapDistance) {
      leading = split.1
    }
    leading = (leading * scale).rounded(.down) / scale
    return (leading, total - leading)
  }

  /// Of `targets`, each a value with the width it stands for, the one whose
  /// width is nearest `width`, when that is within `distance`. Ties go to
  /// the first.
  nonisolated static func nearest<Target>(
    _ targets: [(Target, CGFloat)], to width: CGFloat, within distance: CGFloat
  ) -> (Target, CGFloat)? {
    // `min(by:)` keeps the first of equals.
    guard let nearest = targets.min(by: { abs($0.1 - width) < abs($1.1 - width) }),
      abs(nearest.1 - width) <= distance
    else { return nil }
    return nearest
  }

  /// Trade width between the pair to where the drag has the pointer. The
  /// strip is left-packed, so with the pair's sum unchanged nothing outside
  /// it moves and no scroll is needed.
  func resizePair(following drag: ColumnPairDrag) {
    guard let leading = drag.leading, let trailing = drag.trailing,
      !leading.isFolded, !trailing.isFolded,
      // Neither is pinned, so each may take the whole window.
      let maximum = resolvedWidth(.full),
      let widths = Self.tradedWidths(
        startLeading: drag.startLeading, startTrailing: drag.startTrailing,
        travel: drag.travel, minimum: Self.minPaneWidth, maximum: maximum,
        snapDistance: Self.columnSnapDistance, scale: backingScale),
      let leadingFraction = fractionKeepingPresets(forWidth: widths.leading),
      let trailingFraction = fractionKeepingPresets(forWidth: widths.trailing)
    else { return }
    setWidthFraction(leadingFraction, of: leading)
    setWidthFraction(trailingFraction, of: trailing)
  }

  /// The share for `width`, as a preset when one resolves to exactly that
  /// width, so a pair traded to 1:1 across the window reads as two halves.
  func fractionKeepingPresets(forWidth width: CGFloat) -> ColumnWidthFraction? {
    ColumnWidthFraction.presets.first { width > Self.minPaneWidth && resolvedWidth($0) == width }
      ?? fraction(forWidth: width)
  }

  /// How near a preset a dragged width has to come to be held there.
  static let columnSnapDistance: CGFloat = 12

  /// The width a drag lands on: `requestedWidth` held between the bounds,
  /// or the preset of `presets` (each with the width it resolves to,
  /// largest first) nearest it when that is within `snapDistance`. A
  /// preset comes back as itself, so presets adding up to one still fill
  /// the window exactly. Presets the floor has squeezed to the same width
  /// tie, and the largest of them wins. Nil when the bounds cross, which
  /// leaves the column as it is.
  nonisolated static func draggedWidth(
    requestedWidth: CGFloat, minimumWidth: CGFloat, maximumWidth: CGFloat,
    presets: [(fraction: ColumnWidthFraction, width: CGFloat)], snapDistance: CGFloat
  ) -> (preset: ColumnWidthFraction?, width: CGFloat)? {
    guard minimumWidth <= maximumWidth else { return nil }
    let width = min(max(requestedWidth, minimumWidth), maximumWidth)
    // The list runs largest first, so a tie goes to the largest.
    let inBounds = presets.filter { (minimumWidth...maximumWidth).contains($0.width) }
      .map { ($0.fraction, $0.width) }
    if let preset = nearest(inBounds, to: width, within: snapDistance) {
      return preset
    }
    return (nil, width)
  }

  /// What a horizontal handle's drag does: which column it resizes, and
  /// which of that column's edges it pulls.
  ///
  /// The column is the focused one, falling back to the handle's own grip
  /// column (the one on its left) when the focused column cannot take the
  /// drag. A pinned column is out of the scrolling strip and carries its
  /// own grip on the overlay, and a folded column's width belongs to the
  /// fold — without the fallback, focusing either kind would leave every
  /// divider in the workspace inert.
  ///
  /// A handle sitting to the left of its column pulls that column's
  /// leading edge; every other handle pulls the trailing edge. Either way
  /// the divider under the cursor travels with it (see ``resizeColumn``).
  ///
  /// A leading-edge pull is paid for in scroll, so it is only offered while
  /// the strip has scroll to spend. With the whole strip inside the
  /// viewport there is none — and the reason to reach past the divider for
  /// the focused column has gone with it, since every column is already on
  /// screen — so the handle goes back to being its own neighbour's grip.
  ///
  /// Returns nil when neither column can be resized, which is what makes
  /// the handle inactive. A folded column's own handle therefore stays
  /// live while the focus can take the drag — the fold only suppresses a
  /// handle once it is the thing being resized.
  func columnResizeTarget(
    grippedBy gripColumn: ColumnModel
  ) -> (column: ColumnModel, pullsLeadingEdge: Bool)? {
    // Pinned columns sit in the leading overlay rather than the strip, so
    // the handles are laid out against this filtered order (see
    // `rebuildStackView`) and the left-of / right-of test has to match it.
    let strip = columns.filter { !$0.isPinned }
    guard let gripIndex = strip.firstIndex(where: { $0 === gripColumn }) else { return nil }
    if let focused = columns[safe: focusedColumnIndex], !focused.isFolded,
      let focusedIndex = strip.firstIndex(where: { $0 === focused })
    {
      let pullsLeadingEdge = gripIndex < focusedIndex
      // The scrollable range is exactly `content - visible`, the same
      // quantity `columnScrollTargetX` reads as "nothing to scroll for any
      // mode".
      if !pullsLeadingEdge || stackView.frame.width > effectiveVisibleWidth(in: scrollView) {
        return (focused, pullsLeadingEdge)
      }
    }
    return gripColumn.isFolded ? nil : (gripColumn, false)
  }

  /// Size a column to where the drag has the pointer, held to a preset
  /// once it comes within ``columnSnapDistance`` of one.
  ///
  /// The width is measured from the press, not stepped per event: a width
  /// held at a preset would otherwise swallow every small step out of it.
  ///
  /// Pulling the trailing edge is the plain case: every divider to the
  /// right of the column moves with it.
  ///
  /// Pulling the leading edge needs the scroll. The strip is left-packed,
  /// so everything to the left of a column fixes where its leading edge
  /// sits and the edge cannot move on its own — a bare width change comes
  /// out of the far edge instead, which is both backwards and, for a
  /// column running past the window, invisible. Scrolling by the width
  /// change pins the far edge in place, which leaves the near edge and the
  /// grabbed divider moving with the cursor.
  ///
  /// LIMITATION: the scroll can only give back what it has taken, so
  /// shrinking from the leading edge stops once the strip is against its
  /// leading end, so the column goes no narrower than the start less that
  /// scroll. Letting the far edge start moving there is the
  /// behaviour the scroll exists to avoid, and growing again is what buys
  /// the next shrink back. ``columnResizeTarget`` keeps the pull off a
  /// strip that has no scroll at all.
  func resizeColumn(_ column: ColumnModel, following drag: ColumnDrag) {
    // Fold owns the width, should the column fold mid-drag.
    guard !column.isFolded, let previousWidth = column.laidOutWidth,
      let maximumWidth = resolvedWidth(maximumFraction(for: column))
    else { return }
    let presets = allowedFractions(for: column).compactMap { fraction in
      resolvedWidth(fraction).map { (fraction: fraction, width: $0) }
    }
    guard
      let dragged = Self.draggedWidth(
        requestedWidth: drag.requestedWidth,
        // Below the floor the column shows the floor; the share kept is
        // the one for the width on screen.
        minimumWidth: max(drag.minimumWidth, Self.minPaneWidth),
        maximumWidth: maximumWidth, presets: presets, snapDistance: Self.columnSnapDistance),
      let fraction = dragged.preset ?? fraction(forWidth: dragged.width),
      fraction != column.widthFraction
    else { return }
    let originX = scrollView.contentView.bounds.origin.x
    setWidthFraction(fraction, of: column)
    // A share that lands on the same pixel width moves nothing, and the
    // layout pass below is too dear to run on every mouse-move for it.
    guard drag.pullsLeadingEdge, let width = resolvedWidth(fraction), width != previousWidth
    else { return }
    let applied = width - previousWidth
    // The origin is written against the strip's new width, so the layout
    // has to settle first — the clip view would otherwise clamp the move to
    // the content size it still believes in. The scroll view's own subtree
    // is the whole of what has to settle, and a drag asks for this on every
    // mouse-move event, so the rest of the container is left out of it.
    scrollView.layoutSubtreeIfNeeded()
    scrollView.contentView.setBoundsOrigin(NSPoint(x: originX + applied, y: 0))
  }

  /// Rebuild the containerView of a column from its panes array.
  /// Inserts vertical resize handles between panes and ties the panes'
  /// heights together again.
  func rebuildColumnView(column: ColumnModel) {
    let sv = column.containerView

    // Drop previous height constraints before the loops below detach
    // and reorder the pane views they refer to, so Auto Layout never sees a
    // live constraint against a view on its way out of the stack.
    // The heights are tied again at the end, from ``ColumnModel/paneHeights``
    // rather than these constraints, and that clears the array again on its
    // way in — it has to stand on its own for its other callers, and
    // repeating an empty reset costs nothing.
    NSLayoutConstraint.deactivate(column.equalHeightConstraints)
    column.equalHeightConstraints.removeAll()

    // Resize handles are rebuilt from scratch every time so the
    // per-pair top/bottom index bindings stay consistent; the
    // pane containerViews, on the other hand, are preserved in
    // place to avoid triggering a layout + animation glitch.
    //
    // Under `allowsImplicitAnimation`, pulling a pane
    // containerView out of `arrangedSubviews` and putting it
    // back synchronously made the existing pane's frame tween
    // through an intermediate stack-view-empty layout — the
    // user saw it slide upwards (URL bar clipped off the top)
    // before settling at half height. Leaving in-place panes
    // untouched means the tween only sees the size change from
    // the new equal-height constraints.
    for v in sv.arrangedSubviews where v is PaneResizeHandle {
      sv.removeArrangedSubview(v)
      v.removeFromSuperview()
    }

    // Drop pane containerViews that no longer map to a live
    // pane. Those represent panes removed by `removePane`'s
    // animation path and should be fully detached here.
    let liveContainerIds = Set(column.panes.map { ObjectIdentifier($0.containerView) })
    for v in sv.arrangedSubviews.reversed() where !liveContainerIds.contains(ObjectIdentifier(v)) {
      sv.removeArrangedSubview(v)
      v.removeFromSuperview()
    }

    // Insert / reorder panes + handles so the sequence is
    // pane, handle, pane, handle, pane, …, matching
    // `column.panes`. Live panes already in `arrangedSubviews`
    // at the right index stay put.
    for (i, pane) in column.panes.enumerated() {
      let handleIndex = i == 0 ? nil : (i * 2 - 1)
      if let handleIndex {
        let handle = makeVerticalResizeHandle(column: column, topIndex: i - 1, bottomIndex: i)
        sv.insertArrangedSubview(handle, at: handleIndex)
        NSLayoutConstraint.activate(PaneResizeHandle.makeConstraints(for: handle))
      }

      let cv = pane.containerView
      let paneTargetIndex = i * 2
      if let currentIndex = sv.arrangedSubviews.firstIndex(of: cv) {
        if currentIndex != paneTargetIndex {
          // `removeArrangedSubview` + `insertArrangedSubview`
          // is the NSStackView-supported way to reorder; the
          // view's subview membership and its leading/trailing
          // constraints survive the round-trip.
          sv.removeArrangedSubview(cv)
          sv.insertArrangedSubview(cv, at: paneTargetIndex)
        }
      } else {
        sv.insertArrangedSubview(cv, at: paneTargetIndex)
        NSLayoutConstraint.activate([
          cv.leadingAnchor.constraint(equalTo: sv.leadingAnchor),
          cv.trailingAnchor.constraint(equalTo: sv.trailingAnchor),
        ])
      }
    }

    // Heights set unevenly stay so for the panes still here: a pane that
    // left gives its height to the rest in proportion, and one that moved
    // within the column takes its height along. A pane new to the column
    // has no height of its own yet, so the column evens out.
    let kept = column.panes.compactMap { column.paneHeights[$0.id] }
    if kept.count == column.panes.count {
      setPaneHeights(kept, in: column)
    } else {
      equalizePaneHeights(in: column)
    }

    // `insertArrangedSubview` appends into `subviews` near the
    // end, which would sink the folded-label overlay behind the
    // pane views. Re-hoist it so the overlay sits on top when
    // the column is folded.
    if column.foldedLabelView.superview === sv {
      sv.addSubview(column.foldedLabelView, positioned: .above, relativeTo: nil)
    }

    // Detach progress bars whose owning pane is no longer in this
    // column — a drag-move leaves the bar attached to the source
    // column even though its constraints now reference a pane that
    // belongs to a different column, which Auto Layout flags between
    // the source rebuild and the target rebuild.
    for sub in sv.subviews where sub is LoadingProgressBarView {
      let owned = column.panes.contains { $0.progressBar === sub }
      if !owned {
        sub.removeFromSuperview()
      }
    }

    // Re-anchor each pane's progress bar to the rebuilt
    // column. Drag-moves between columns and `splitVertical` both
    // route through here, so this is the single chokepoint that
    // keeps the bar following its pane across structural changes.
    for pane in column.panes {
      ensureProgressBarAttached(pane: pane, in: column)
    }

    // A folded column stays folded through a change of panes: the
    // handles just built and a pane that arrived are hidden like the
    // rest, and the strip shows the new count.
    if column.isFolded {
      for sub in sv.arrangedSubviews { sub.isHidden = true }
      refreshFoldedLabel(column)
    }
  }

  /// Give every pane in the column the same height, which is the state a
  /// fresh column is built in, and the one this puts it back to from
  /// uneven heights.
  func equalizePaneHeights(in column: ColumnModel) {
    tiePaneHeights(Array(repeating: 1, count: column.panes.count), in: column)
    column.paneHeights = [:]
  }

  /// Divide the column's height among its panes in the proportions of
  /// `heights`, one per pane. A height that is not there to divide (a pane
  /// saved before it was ever laid out) evens the column out instead.
  func setPaneHeights(_ heights: [CGFloat], in column: ColumnModel) {
    guard heights.count == column.panes.count, heights.allSatisfy({ $0 > 0 }) else {
      equalizePaneHeights(in: column)
      return
    }
    tiePaneHeights(heights, in: column)
    column.paneHeights = Dictionary(
      zip(column.panes.map(\.id), heights), uniquingKeysWith: { first, _ in first })
  }

  /// Each pane's height is tied to the first pane's rather than set in
  /// points, so the column follows the window.
  private func tiePaneHeights(_ heights: [CGFloat], in column: ColumnModel) {
    NSLayoutConstraint.deactivate(column.equalHeightConstraints)
    column.equalHeightConstraints.removeAll()
    guard let first = column.panes.first?.containerView, let firstHeight = heights.first
    else { return }
    for (pane, height) in zip(column.panes, heights).dropFirst() {
      let c = pane.containerView.heightAnchor.constraint(
        equalTo: first.heightAnchor, multiplier: height / firstHeight)
      c.isActive = true
      column.equalHeightConstraints.append(c)
    }
  }

  /// The heights `layout` gives the panes at `run` (consecutive indices
  /// into `heights`): their combined height shared out in the layout's
  /// proportions, every other pane left as it is. Nil when a pane in the
  /// run would come out shorter than `minimum`.
  nonisolated static func paneLayoutHeights(
    _ heights: [CGFloat], run: [Int], fractions: [CGFloat], minimum: CGFloat
  ) -> [CGFloat]? {
    let total = run.reduce(0) { $0 + heights[$1] }
    var result = heights
    for (index, fraction) in zip(run, fractions) {
      result[index] = total * fraction
    }
    return run.allSatisfy({ result[$0] >= minimum }) ? result : nil
  }

  /// The heights `layout` gives `column` when started from `start`, the
  /// pane above the divider. The run of panes is picked as
  /// ``layoutRun(count:from:in:isFolded:)`` picks columns, pulled back
  /// near the bottom.
  func paneLayoutHeights(
    _ layout: ColumnLayout, from start: PaneModel, in column: ColumnModel
  ) -> [CGFloat]? {
    guard
      let run = Self.layoutRun(
        count: layout.fractions.count, from: start, in: column.panes, isFolded: { _ in false })
    else { return nil }
    let indices = run.compactMap { pane in column.panes.firstIndex { $0 === pane } }
    return Self.paneLayoutHeights(
      column.panes.map(\.containerView.frame.height), run: indices,
      fractions: layout.fractions.map(\.value), minimum: minPaneHeight)
  }

  func applyPaneLayout(_ layout: ColumnLayout, from start: PaneModel, in column: ColumnModel) {
    guard let heights = paneLayoutHeights(layout, from: start, in: column) else { return }
    animatePaneLayoutChange { self.setPaneHeights(heights, in: column) }
    showToast("Layout \(layout.rawValue)")
  }

  private func makeVerticalResizeHandle(column: ColumnModel, topIndex: Int, bottomIndex: Int)
    -> PaneResizeHandle
  {
    let handle = PaneResizeHandle(orientation: .vertical)
    // Vertical handles are always active: every pane in a column can be
    // resized against its neighbour, with no folded-column case to gate on.
    handle.isActive = true
    // A double click answers the question the drag leaves open — what the
    // heights were before it started. Restoring the whole column rather
    // than the two panes either side of the divider means one gesture
    // clears the column however the splits got there.
    handle.onDoubleClick = { [weak self, weak column] in
      guard let self, let column else { return }
      self.animatePaneLayoutChange { self.equalizePaneHeights(in: column) }
    }
    let topPane = column.panes[topIndex]
    let topPaneId = topPane.id
    let bottomPaneId = column.panes[bottomIndex].id
    handle.onDrag = { [weak self, weak column] deltaY in
      guard let self, let column, column.panes.count > 1,
        let topIdx = column.panes.firstIndex(where: { $0.id == topPaneId }),
        let bottomIdx = column.panes.firstIndex(where: { $0.id == bottomPaneId })
      else { return }
      var heights = column.panes.map(\.containerView.frame.height)
      // AppKit Y is up, so dragging down (negative deltaY) should grow the top pane
      heights[topIdx] -= deltaY
      heights[bottomIdx] += deltaY
      guard heights[topIdx] >= self.minPaneHeight, heights[bottomIdx] >= self.minPaneHeight
      else { return }
      self.setPaneHeights(heights, in: column)
    }
    // The pane above the divider starts the run, as the column on a
    // column divider's left does.
    handle.onMenu = { [weak self, weak column, weak topPane] in
      guard let self, let column, let topPane else { return nil }
      return self.layoutMenu(
        stacked: true,
        isAvailable: { self.paneLayoutHeights($0, from: topPane, in: column) != nil },
        apply: { [weak self, weak column, weak topPane] layout in
          guard let self, let column, let topPane else { return }
          self.applyPaneLayout(layout, from: topPane, in: column)
        })
    }
    return handle
  }

  /// Update which horizontal resize handles are active. A handle is live
  /// whenever `columnResizeTarget(grippedBy:)` finds something for it to
  /// resize, which is the focused column for as long as that column can
  /// take a drag. Focus moves therefore repaint the affordance, and
  /// `setFocus` calls this.
  func updateHandleActiveStates() {
    let arranged = stackView.arrangedSubviews
    for (i, v) in arranged.enumerated() {
      guard let handle = v as? PaneResizeHandle else { continue }
      let leftView = arranged[safe: i - 1]
      let gripColumn = columns.first { $0.containerView === leftView }
      handle.isActive = gripColumn.map { columnResizeTarget(grippedBy: $0) != nil } ?? false
    }
  }

  // MARK: - Focus Indicator

  func applyFocusBorder(_ pane: PaneModel, in workspace: WorkspaceModel? = nil) {
    let cv = pane.containerView
    cv.wantsLayer = true
    // Resolve the pane's workspace explicitly so callers walking
    // every workspace (Appearance preset fan-outs) get the right
    // accent slot and the right columns to scan for the folded
    // label. Falling back to a lookup lets the simple
    // current-workspace callers stay terse.
    let resolvedWorkspace = workspace ?? workspaceContaining(pane: pane)
    let isPrivate = resolvedWorkspace?.isPrivate ?? false
    let borderColor: NSColor
    if let resolvedWorkspace,
      let index = workspaces.firstIndex(where: { $0.id == resolvedWorkspace.id })
    {
      borderColor = Self.accentColor(forWorkspaceAt: index)
    } else {
      borderColor = focusBorderColor
    }
    if isPrivate {
      cv.layer?.borderWidth = 0
      cv.layer?.borderColor = nil
      installDottedBorderOverlay(in: cv, color: borderColor)
    } else {
      removeDottedBorderOverlay(in: cv)
      cv.layer?.borderWidth = focusBorderWidth
      cv.layer?.borderColor = borderColor.cgColor
    }
    logger.debug(
      "applyFocusBorder paneId=\(String(describing: pane.id), privacy: .public) layerExists=\(cv.layer == nil ? "no" : "yes", privacy: .public) borderWidth=\(cv.layer?.borderWidth ?? -1) private=\(isPrivate ? "yes" : "no", privacy: .public)"
    )

    let searchColumns = resolvedWorkspace?.columns ?? self.columns
    if let column = searchColumns.first(where: {
      $0.panes.contains(where: { $0.id == pane.id })
    }), column.isFolded {
      column.foldedLabelView.wantsLayer = true
      if isPrivate {
        column.foldedLabelView.layer?.borderWidth = 0
        column.foldedLabelView.layer?.borderColor = nil
        installDottedBorderOverlay(in: column.foldedLabelView, color: borderColor)
      } else {
        removeDottedBorderOverlay(in: column.foldedLabelView)
        column.foldedLabelView.layer?.borderWidth = focusBorderWidth
        column.foldedLabelView.layer?.borderColor = borderColor.cgColor
      }
    }
  }

  func clearFocusBorder(_ pane: PaneModel) {
    let cv = pane.containerView
    let hadBorder =
      (cv.layer?.borderWidth ?? 0) > 0 || cv.subviews.contains(where: { $0 is DottedBorderOverlay })
    cv.layer?.borderWidth = 0
    cv.layer?.borderColor = nil
    removeDottedBorderOverlay(in: cv)
    if hadBorder {
      logger.debug(
        "clearFocusBorder paneId=\(String(describing: pane.id), privacy: .public) (had border)")
    }

    if let column = columns.first(where: { $0.panes.contains(where: { $0.id == pane.id }) }) {
      column.foldedLabelView.layer?.borderWidth = 0
      column.foldedLabelView.layer?.borderColor = nil
      removeDottedBorderOverlay(in: column.foldedLabelView)
    }
  }

  /// Install a dashed border overlay on `host`, replacing any existing
  /// instance. The overlay uses autoresizing so it tracks the host's
  /// bounds without explicit constraints; corner radius mirrors the
  /// host layer's so the dashed line traces the same rounded
  /// rectangle as the existing solid border.
  private func installDottedBorderOverlay(in host: NSView, color: NSColor) {
    let overlay =
      host.subviews.first(where: { $0 is DottedBorderOverlay }) as? DottedBorderOverlay
      ?? {
        let new = DottedBorderOverlay(frame: host.bounds)
        host.addSubview(new)
        return new
      }()
    overlay.borderColor = color
    overlay.borderWidth = focusBorderWidth
    overlay.cornerRadius = host.layer?.cornerRadius ?? 0
    overlay.frame = host.bounds
    overlay.needsDisplay = true
  }

  private func removeDottedBorderOverlay(in host: NSView) {
    for subview in host.subviews where subview is DottedBorderOverlay {
      subview.removeFromSuperview()
    }
  }

  // MARK: - Scrolling

  /// Returns whether a scroll was actually scheduled — `false` when the
  /// column is missing or already seated (nothing to move). Callers that
  /// surface feedback (the align actions' toast) gate on it.
  @discardableResult
  func scrollToColumn(at index: Int, mode: ColumnScrollMode = .frameIn) -> Bool {
    guard let column = columns[safe: index] else { return false }
    // A pinned column sits in the fixed leading overlay, always on
    // screen, so there is nothing to scroll it into view for.
    guard !column.isPinned else { return false }

    view.layoutSubtreeIfNeeded()
    // `.frameIn` (the default) scrolls the minimum to reveal the column
    // and leaves the position untouched when it is already visible, so a
    // focus hop keeps neighbouring columns on screen; the explicit align
    // / centre actions pass a fixed mode. `computeScrollTargetX` returns
    // a *logical* origin — the live compensation is added at apply time.
    guard let logicalX = computeScrollTargetX(for: column, mode: mode) else { return false }

    // Defer the apply to a fresh run-loop tick. Mouse-event-driven paths
    // (direct pane click, sidebar row click) call scrollToColumn from
    // inside `NSView.mouseDown(with:)`; an NSAnimationContext opened there
    // collapses to an instantaneous transition because AppKit flushes
    // layout within the same event dispatch. Deferring lets the mouse
    // event return first, then the animator produces a visible ease-out.
    // The command-palette path already runs outside mouseDown so the
    // ~0ms defer is a no-op for it.
    //
    // Overlapping animated calls (rapid-fire clicks) are resolved by
    // CoreAnimation animator reuse — writing the same property from a new
    // animator cancels the previous one, producing a smooth re-target.
    // Counted from here, not the apply: a URL field waiting on the strip
    // checks the count before this tick.
    let land = beginStripAnimation()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      // The live origin is `logical + hoverPeekScrollCompensation`, read
      // here at apply time. When `comp != 0` (a genuine hover-peek), snap
      // instead of animating: the peek retracts by offsetting the origin
      // by the compensation the instant the cursor leaves, and an
      // in-flight tween would win that race and leave the column a
      // sidebar-width off the edge. Snapping keeps `live == logical + comp`
      // true through the retract, and the peeked column sits under the
      // overlay so no visible tween is lost. A peek→pinned promotion
      // zeroes `comp` synchronously before this tick, so that path
      // animates (the column is no longer under an overlay there).
      let comp = self.hoverPeekScrollCompensation
      let liveTarget = logicalX + comp
      if comp != 0 {
        self.scrollView.contentView.setBoundsOrigin(NSPoint(x: liveTarget, y: 0))
        land()
        return
      }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.25
        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        self.scrollView.contentView.animator().bounds.origin.x = liveTarget
      } completionHandler: {
        MainActor.assumeIsolated { land() }
      }
    }
    return true
  }

  /// Scroll the focused column to an explicit alignment within the
  /// viewport — the deliberate counterpart of the frame-in scroll a
  /// focus hop performs. Backs the align-left / align-right /
  /// centre-column actions; focus is untouched, only the scroll moves.
  func scrollFocusedColumn(_ mode: ColumnScrollMode) {
    guard columns.indices.contains(focusedColumnIndex) else { return }
    // Only confirm with a toast when something actually scrolled — when
    // every column already fits on screen `scrollToColumn` is a no-op,
    // and a toast would then claim an alignment that never happened.
    guard scrollToColumn(at: focusedColumnIndex, mode: mode) else { return }
    switch mode {
    case .alignLeft: showToast("Align Column Left")
    case .alignRight: showToast("Align Column Right")
    case .center: showToast("Center Column")
    // Neither is an alignment the user asked for by name: frame-in backs
    // focus navigation, settle backs the end of a scroll.
    case .frameIn, .settle: break
    }
  }

  // MARK: - Event Handlers

  /// Called when a pane's content view (terminal/browser/list/downloads)
  /// gains focus — typically via click, but can also fire from programmatic
  /// `makeFirstResponder` (e.g. sidebar-driven focus). Delegates to
  /// `focusPane(id:)` so cross-workspace focus changes (clicking a pane
  /// after AppKit restores first responder on a non-current workspace)
  /// resolve correctly. The previous current-WS-only scan would silently
  /// drop focus updates for panes parked in non-current workspaces.
  func handleFocusChange(from pane: PaneModel) {
    logger.debug(
      "handleFocusChange paneId=\(String(describing: pane.id), privacy: .public) addr=\(pane.address.description, privacy: .public)"
    )
    // Cold-restore guard: while `pendingInitialFocus` is non-nil the
    // session restore is still in flight and `viewDidAppear` hasn't
    // re-applied the saved focus yet. AppKit's `_setUpFirstResponder`
    // cascade lands first responder on the leftmost keyboard-focusable
    // view during the window's initial responder selection, which
    // would otherwise route through here and trigger
    // `setFocus(scroll: true)` → a deferred `scrollToColumn(at: 0)`
    // animator that races `viewDidAppear`'s snap. The animator wins
    // because it dispatches onto a later run-loop tick, leaving the
    // viewport at column 0 — the "focus restored briefly, then forced
    // to leftmost" startup symptom. Dropping the AppKit-driven change
    // here keeps the saved scroll position intact; viewDidAppear's
    // `pendingInitialFocus` re-apply restores focus cleanly.
    if pendingInitialFocus != nil {
      logger.debug("handleFocusChange skipped: pending initial focus")
      return
    }
    // O(1) short-circuit: already the focused pane → nothing to do.
    // Any other case falls through to focusPane, which handles both
    // same-WS and cross-WS cases (and its own reentrancy guard).
    if focusedPane?.id == pane.id {
      logger.debug("handleFocusChange guard: already focused")
      return
    }
    focusPane(id: pane.id)
  }

  /// Focus a pane by id across all workspaces.
  ///
  /// - Same workspace: synchronous `setFocus`.
  /// - Different workspace: pre-seeds the target workspace's focused
  ///   indices and triggers `switchWorkspace(to:)`. The real focus
  ///   application happens ~0.25s later inside animateSlide's completion
  ///   handler (via `restoreFocusInCurrentWorkspace`). Pre-seeding is
  ///   essential — without it, switchWorkspace would restore the target
  ///   workspace's *previous* focused pane instead of the requested one.
  ///
  /// Avoids a double setFocus (visible border flicker + scroll animation
  /// thrash) that would happen if this method also applied setFocus
  /// synchronously in the cross-WS branch.
  ///
  /// Callers that need post-focus state (e.g. the sidebar) should observe
  /// via `onFocusChanged`, not read `focusedPane` immediately after.
  ///
  /// No-op while a workspace switch animation is in flight — protects
  /// against reentrancy (e.g. sidebar click-spam during a slide).
  /// Silently returns if no pane matches.
  public func focusPane(id: ULID) {
    guard !isAnimatingWorkspaceSwitch else {
      logger.debug("focusPane skipped: workspace switch animation in flight")
      return
    }
    for (wsIdx, ws) in workspaces.enumerated() {
      for (colIdx, col) in ws.columns.enumerated() {
        if let paneIdx = col.panes.firstIndex(where: { $0.id == id }) {
          if wsIdx != focusedWorkspaceIndex {
            // Pre-seed indices so animateSlide's completion
            // (restoreFocusInCurrentWorkspace → setFocus) lands
            // on the right pane. switchWorkspace itself drives
            // the single setFocus at animation end.
            //
            // restoreFocusInCurrentWorkspace calls setFocus
            // with scroll=false so the workspace's saved
            // scroll position is preserved on normal Ctrl+Tab. For
            // cross-WS pane focus we *do* want to scroll to
            // the target column once the slide finishes, so
            // kick scrollToColumn from the completion handler.
            ws.focusedColumnIndex = colIdx
            col.focusedPaneIndex = paneIdx
            switchWorkspace(to: wsIdx) { [weak self] in
              // Safe to reuse the captured colIdx across the
              // ~250ms slide: scrollToColumn guards with
              // `columns[safe: colIdx]`, so if the layout
              // changed mid-animation (blocked by
              // `isAnimatingWorkspaceSwitch` for most
              // mutations anyway) the call degrades to a
              // no-op instead of a crash.
              self?.scrollToColumn(at: colIdx)
            }
          } else {
            setFocus(columnIndex: colIdx, paneIndex: paneIdx)
          }
          return
        }
      }
    }
  }
}
